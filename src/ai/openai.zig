//! OpenAI-compatible HTTP provider with SSE streaming.
//! Works with: OpenAI, GLM, DeepSeek, Moonshot, Ollama, vLLM, etc.

const std = @import("std");
const msg = @import("../core/message.zig");
const config = @import("../core/config.zig");
const json = @import("json.zig");
const stream_guard = @import("stream_guard.zig");
const connect_guard = @import("connect_guard.zig");
const sse = @import("sse.zig");
/// Re-exported so main.zig can install settings.retry.provider into the
/// shared provider-layer knobs without a second import.
pub const sse_settings = sse;

/// Debug: when set (main.zig reads $YCODE_DEBUG_BODY), every outgoing
/// chat-completions body is written to this path for inspection
/// (a .1, .2, ... suffix distinguishes successive requests).
pub var debug_body_path: ?[]const u8 = null;
var debug_body_n: usize = 0;

pub const StreamEvent = union(enum) {
    text_delta: []const u8,
    thinking_delta: []const u8,
    tool_call_delta: ToolCallDelta,
    usage: msg.Usage,
    done: FinishReason,
};

pub const ToolCallDelta = struct {
    index: usize,
    id: ?[]const u8,
    name: ?[]const u8,
    arguments_delta: ?[]const u8,
};

pub const FinishReason = enum { stop, tool_calls, length, content_filter };

/// Default cap on image blocks sent in ONE request (pi keeps every image;
/// GLM/ZAI rejects a request with too many image parts with a misleading
/// "图片输入格式/解析错误" 1210, and 30+ screenshots in a long session is
/// 15 MB of base64 re-uploaded on every turn). Images beyond the newest K
/// are replaced by a text placeholder so the model knows a picture was
/// there. Providers on the ZAI endpoints get the tighter cap.
pub const DEFAULT_MAX_IMAGES_PER_REQUEST: usize = 8;
pub const ZAI_MAX_IMAGES_PER_REQUEST: usize = 4;

/// Text standing in for an image dropped by the budget. Static buffer per
/// call site is unsafe (two messages in one body); the string is short, so
/// format into a thread-local static and copy out with the body allocator.
fn imagePlaceholder(img: anytype, ordinal: usize, budget: OpenAiProvider.ImageBudget) []const u8 {
    _ = ordinal;
    const S = struct {
        threadlocal var buf: [160]u8 = undefined;
    };
    const kb = img.data.len / 1024;
    return std.fmt.bufPrint(&S.buf, "[image omitted: {s}, ~{d} KB — an earlier image, only the newest {d} of {d} images are sent per request]", .{ img.mime, kb, budget.total - budget.keep_from, budget.total }) catch "[image omitted]";
}

pub const OpenAiProvider = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    base_url: []u8,
    api_key: []const u8,
    client: std.http.Client,
    /// Last HTTP error body (truncated) for overflow detection
    /// (pi reads the failed assistant error message; we keep the raw text).
    last_error_buf: [2048]u8 = undefined,
    last_error_len: usize = 0,
    /// Set by tryStream when the connect-phase budget (connect_guard) cut
    /// the attempt: the gateway is unreachable, so the retry loop must not
    /// spend its backoff cycles on more 30 s timeouts (3 × budget + backoff
    /// was over a minute of nothing before this flag). One attempt, then
    /// surface the error; the AGENT-layer retry (different knob, user
    /// visible notice) still applies if configured.
    connect_budget_killed: bool = false,

    /// Per-request override for the image budget (max images sent as image_url
    /// parts). null = use the base-URL default (8, or 4 on zai/bigmodel).
    /// Set to 0 by the agent for the FIRST request after a resume/cold-start
    /// replay: a resumed session's history can carry dozens of read-tool
    /// screenshots (megabytes of base64), and re-prefilling them on the first
    /// turn is pure latency — the text placeholders still tell the model a
    /// picture was there. Cleared right after that one request goes out.
    image_budget_override: ?usize = null,

    pub fn lastErrorText(self: *const OpenAiProvider) []const u8 {
        return self.last_error_buf[0..self.last_error_len];
    }

    /// Image budget for one request: only the newest K image blocks are
    /// sent as image parts; older ones become a text placeholder.
    pub const ImageBudget = struct {
        total: usize = 0,
        keep_from: usize = 0,

        pub fn compute(messages: []const ChatMessage, max_images: usize) ImageBudget {
            var total: usize = 0;
            for (messages) |m| {
                for (m.blocks) |b| {
                    if (b == .image) total += 1;
                }
            }
            return .{
                .total = total,
                .keep_from = if (total > max_images) total - max_images else 0,
            };
        }

        /// True when the image at `ordinal` (0 = oldest) is within budget.
        pub fn keeps(self: ImageBudget, ordinal: usize) bool {
            return ordinal >= self.keep_from;
        }
    };

    /// Record a transport failure reason (connect/send/head error name) so
    /// the retry notice can show WHAT happened, not just that it failed.
    fn noteTransport(self: *OpenAiProvider, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.last_error_buf, fmt, args) catch return;
        self.last_error_len = s.len;
    }

    /// Store a mid-stream error message (pi: errorMessage from the SSE
    /// error event); null clears.
    pub fn storeErrorText(self: *OpenAiProvider, text: ?[]const u8) void {
        if (text) |t| {
            const n = @min(t.len, self.last_error_buf.len);
            @memcpy(self.last_error_buf[0..n], t[0..n]);
            self.last_error_len = n;
        } else self.last_error_len = 0;
    }

    pub fn init(alloc: std.mem.Allocator, io: std.Io, base_url: []const u8, api_key: []const u8) !OpenAiProvider {
        return .{
            .alloc = alloc,
            .io = io,
            .base_url = alloc.dupe(u8, base_url) catch return error.OutOfMemory,
            .api_key = api_key,
            .client = .{ .allocator = alloc, .io = io },
        };
    }

    pub fn deinit(self: *OpenAiProvider) void {
        std.http.Client.deinit(&self.client);
        self.alloc.free(self.base_url);
    }

    pub const ChatMessage = struct {
        role: msg.Role,
        blocks: []const msg.ContentBlock,
    };

    pub const ChatTool = struct {
        schema_json: []const u8,
    };

    pub const StreamOutcome = enum { ok, transport_error, retryable_status, fatal_status };

    /// Provider-specific thinking parameter shape (pi-ai compat.thinkingFormat
    /// + model.thinkingLevelMap), threaded through streamChat from the model.
    pub const ThinkingInfo = struct {
        format: config.ThinkingFormat = .default,
        /// thinkingLevelMap slots (index = @intFromEnum(level)); null = unset.
        map: ?*const [6]?[]u8 = null,
        reasoning: bool = false,
        /// null = auto-detect from base URL (zai endpoints → false).
        supports_effort: ?bool = null,

        /// pi: mappedEffort ?? level name.
        fn effortFor(self: ThinkingInfo, level: config.ThinkingLevel) []const u8 {
            if (self.map) |m| {
                if (m[@intFromEnum(level)]) |mapped| return mapped;
            }
            return level.name();
        }
    };

        /// Emit a retry notice through the session's output callback (TUI
        /// shows it in the scrollback; print mode ignores tool_info).
        fn notifyRetry(self: *OpenAiProvider, session: anytype, attempt: usize, outcome: StreamOutcome) void {
            const what = switch (outcome) {
                .transport_error => "transport error",
                .retryable_status => "retryable status",
                else => "error",
            };
            // postSse records the concrete reason in lastErrorText (HTTP
            // status + body, or the transport error name) — show it so a
            // retry is never a mystery: which status, what the server said.
            var detail_buf: [512]u8 = undefined;
            const detail = sse.formatDetail(self.lastErrorText(), &detail_buf, 300);
            var what_buf: [400]u8 = undefined;
            const what_full = if (detail.len > 0)
                std.fmt.bufPrint(&what_buf, "{s}: {s}", .{ what, detail }) catch what
            else
                what;
            var buf: [1024]u8 = undefined;
            const m = std.fmt.bufPrint(&buf, "\n[connection lost ({s}) — retrying {d}/{d}]\n", .{ what_full, attempt, sse.provider_max_retries - 1 }) catch return;
            session.emit(.tool_info, m);
        }

    fn hasStreamedOutput(self: *OpenAiProvider, session: anytype) bool {
        _ = self;
        return session.stream_text.items.len > 0 or
            session.stream_thinking.items.len > 0 or
            session.stream_tools.items.len > 0;
    }

    /// Send a streaming chat completion request with retry (429/408/5xx and
    /// transport errors) and cooperative abort between chunks.
    pub fn streamChat(
        self: *OpenAiProvider,
        model: []const u8,
        messages: []const ChatMessage,
        tools_json: []const u8,
        supports_images: bool,
        thinking_level: config.ThinkingLevel,
        tinfo: ThinkingInfo,
        max_tokens: usize,
        session: anytype,
    ) !void {
        // Fresh verdict per agent-layer retry: a previous turn's budget kill
        // must not short-circuit this turn's first attempt.
        self.connect_budget_killed = false;
        // pi detected-compat defaults from the base URL: zai endpoints use
        // the thinking switch without reasoning_effort; other endpoints
        // default to accepting a (mapped) reasoning_effort.
        var info = tinfo;
        const is_zai_url = std.mem.indexOf(u8, self.base_url, "api.z.ai") != null or
            std.mem.indexOf(u8, self.base_url, "open.bigmodel.cn") != null;
        if (info.format == .default and is_zai_url) info.format = .zai;
        if (info.supports_effort == null) info.supports_effort = !is_zai_url;

        // Build JSON body
        var body = std.array_list.Managed(u8).init(self.alloc);
        defer body.deinit();
        try self.buildBody(&body, model, messages, tools_json, supports_images, thinking_level, .{
            .format = info.format,
            .map = info.map,
            .reasoning = info.reasoning,
            .supports_effort = info.supports_effort.?,
        }, max_tokens);

        // Build URL
        const url_str = std.fmt.allocPrint(self.alloc, "{s}/chat/completions", .{self.base_url}) catch return error.OutOfMemory;
        defer self.alloc.free(url_str);
        const uri = std.Uri.parse(url_str) catch return error.InvalidUri;

        var attempt: usize = 0;
        while (true) {
            attempt += 1;
            const had_output = self.hasStreamedOutput(session);
            const outcome = self.tryStream(uri, body.items, session);
            // Abort check BEFORE the .ok shortcut: the stream guard shuts the
            // socket down on ESC, which makes tryStream return .ok on a
            // truncated stream — that must surface as Aborted, not success.
            if (session.isAborted()) return error.Aborted;
            if (outcome == .ok) return;
            if (attempt >= sse.provider_max_retries) return error.HttpError;
            // The connect budget already burned 30 s on an unreachable
            // gateway — do not multiply it by the retry/backoff cycle (3 ×
            // budget + backoff was 90+ s of nothing). One attempt, surface
            // the error; the agent layer decides what to tell the user.
            if (self.connect_budget_killed) return error.HttpError;
            const retryable = outcome == .transport_error or
                (outcome == .retryable_status and !had_output);
            if (!retryable) return error.HttpError;
            // Exhausted quota/billing (weekly/monthly cap, insufficient
            // credits): retrying cannot help until the window resets —
            // stop now (no "retrying" notice) and let the agent surface
            // the server's message (which usually carries the reset time).
            if (sse.isQuotaExhausted(self.lastErrorText())) return error.HttpError;
            // pi onRetryableError: surface the retry so a mid-turn stall is
            // never a silent pause ("Working" with nothing happening).
            self.notifyRetry(session, attempt, outcome);
            // Discard the failed attempt's partial output: a retry appends
            // deltas to whatever is still in the stream buffers, which
            // duplicated text and misaligned tool-argument JSON after a
            // mid-stream drop.
            session.resetStream();
            // Exponential backoff: 1s, 2s, 4s (abort-aware) — 250/500ms
            // re-hit the same gateway the moment it blips; a real stall
            // needs a beat before the next attempt.
            // pi provider-retry getRetryDelayMs: the server's retry-after
            // wins; a hint above 60 s fails now instead of freezing the UI
            // for minutes (validateServerRetryDelayMs).
            const delay_ms: i64 = if (sse.takeRetryAfterMs()) |hint| blk: {
                if (sse.max_server_retry_ms > 0 and hint > sse.max_server_retry_ms) {
                    self.noteTransport("server asked for a {d}s retry delay (max {d}s)", .{ @divTrunc(hint, 1000), @divTrunc(sse.max_server_retry_ms, 1000) });
                    return error.HttpError;
                }
                break :blk hint;
            } else 1000 * @as(i64, @intCast(std.math.pow(u64, 2, attempt - 1)));
            var slept: i64 = 0;
            while (slept < delay_ms) {
                if (session.isAborted()) return error.Aborted;
                const step: i64 = @min(200, delay_ms - slept);
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(step), .real) catch break;
                slept += step;
            }
        }
    }

    fn tryStream(self: *OpenAiProvider, uri: std.Uri, body_items: []const u8, session: anytype) StreamOutcome {
        // Build request. The Authorization value is heap-allocated: a 256-byte
        // stack buffer silently truncated long API keys (OAuth/Bedrock-style
        // tokens run well past that) into an EMPTY header, which the server
        // answered with a baffling 401.
        var extra_headers = std.array_list.Managed(std.http.Header).init(self.alloc);
        defer extra_headers.deinit();
        var auth_value: ?[]u8 = null;
        // Freed at function exit, after the request (which borrows the header
        // list) is done — every early return below is covered.
        defer if (auth_value) |v| self.alloc.free(v);
        if (self.api_key.len > 0) {
            auth_value = std.fmt.allocPrint(self.alloc, "Bearer {s}", .{self.api_key}) catch return .transport_error;
            extra_headers.append(.{ .name = "Authorization", .value = auth_value.? }) catch return .transport_error;
        }
        extra_headers.append(.{ .name = "Accept", .value = "text/event-stream" }) catch return .transport_error;

        // Watchdog BEFORE the connection opens — same placement as sse.postSse.
        // connect + sendBodyComplete + receiveHead are plain blocking socket
        // ops; std.http.Client's connect timeout defaults to `.none` ("will
        // wait forever") and Zig 0.17's Threaded Io PANICS on
        // ConnectOptions.timeout != .none, so there is no timeout hook. The
        // stream guard's shutdown(fd) can't help here either: the fd only
        // exists after request() returns, and this is the window where a
        // black-holed network (SYN drop, unanswered TLS handshake) hung the
        // turn with no timeout and no ESC. Run the whole request() on a
        // worker thread and race it against the abort flag + a connect
        // budget; on either trigger Select.cancel signals the blocked
        // syscall (EINTR → error.Canceled) and the call unwinds cleanly.
        const Guard = stream_guard.Guard(@TypeOf(session));
        var guard: Guard = .{};
        guard.start(session, null, self.io, stream_guard.idle_timeout_ms, stream_guard.data_timeout_ms);
        const guard_active = guard.thread != null;
        defer if (guard_active) guard.stop();

        const cg = connect_guard.run(
            self.io,
            &self.client,
            .POST,
            uri,
            .{
                .headers = .{
                    .content_type = .{ .override = "application/json" },
                },
                .extra_headers = extra_headers.items,
                .keep_alive = false,
            },
            std.meta.Child(@TypeOf(session)).abortCheckPub,
            @constCast(@ptrCast(session)),
        );
        const raced = cg.request catch |err| {
            if (cg.verdict == .aborted) {
                if (session.isAborted()) return .transport_error;
            }
            if (cg.verdict == .timeout) {
                self.connect_budget_killed = true;
                self.noteTransport("connect phase exceeded the {d}s budget (unreachable gateway?)", .{@divTrunc(connect_guard.connect_budget_ms, 1000)});
            } else {
                self.noteTransport("connect failed: {s}", .{@errorName(err)});
            }
            return .transport_error;
        };
        var request = raced;
        // keep_alive=false, enforced: std only marks the connection closing
        // after a successful receiveHead — a pre-head failure (watchdog
        // shutdown / gateway reset) would otherwise release the shutdown
        // socket back into the pool and poison every later request.
        if (request.connection) |conn| conn.closing = true;
        defer request.deinit();
        // Now the socket exists: hand it to the watchdog so abort/idle can
        // shut it down during send / receiveHead / body.
        if (request.connection) |conn| guard.fd = conn.stream_reader.stream.socket.handle;
        // Ask for an uncompressed body. std's default advertises gzip +
        // deflate, and servers apply Content-Encoding to 4xx/5xx pages too
        // (DeepSeek's 401 is gzipped) — the error body then has to be read
        // through the decompressor or it shows up as binary garbage. We
        // never want compression on a streaming endpoint anyway (it breaks
        // chunk cadence); identity makes the error text readable.
        sse.requestIdentityEncoding(&request);

        // Debug: dump the outgoing body for inspection (YCODE_DEBUG_BODY=path,
        // wired from main.zig into `debug_body_path`).
        if (debug_body_path) |base| {
            debug_body_n += 1;
            if (std.fmt.allocPrint(self.alloc, "{s}.{d}", .{ base, debug_body_n }) catch null) |path| {
                defer self.alloc.free(path);
                std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = body_items }) catch {};
            }
        }
        request.sendBodyComplete(@constCast(body_items)) catch |err| {
            // A watchdog shutdown mid-upload surfaces as a broken pipe: name
            // the real cause (idle timeout / ESC) instead of "send failed".
            if (session.isAborted()) return .ok;
            switch (guard.tripped()) {
                .aborted => {},
                .none => {},
                .idle => {
                    self.noteTransport("no response before the idle timeout ({d}s) while sending the request", .{@divTrunc(stream_guard.idle_timeout_ms, 1000)});
                    return .transport_error;
                },
                .stalled => {
                    self.noteTransport("no response before the data timeout ({d}s) while sending the request", .{@divTrunc(stream_guard.data_timeout_ms, 1000)});
                    return .transport_error;
                },
            }
            self.noteTransport("send failed: {s}", .{@errorName(err)});
            return .transport_error;
        };
        var response = request.receiveHead(&[_]u8{}) catch |err| {
            if (session.isAborted()) return .ok;
            switch (guard.tripped()) {
                .aborted => {},
                .none => {},
                .idle => {
                    self.noteTransport("no response headers before the idle timeout ({d}s)", .{@divTrunc(stream_guard.idle_timeout_ms, 1000)});
                    return .transport_error;
                },
                .stalled => {
                    self.noteTransport("no response headers before the data timeout ({d}s)", .{@divTrunc(stream_guard.data_timeout_ms, 1000)});
                    return .transport_error;
                },
            }
            self.noteTransport("no response: {s}", .{@errorName(err)});
            // The server ignored `accept-encoding: identity` and compressed
            // the body anyway; std refuses to hand out the head. Not
            // retryable (same answer every time) — say what happened.
            if (err == error.HttpContentEncodingUnsupported) {
                self.storeErrorText("server sent a compressed response despite accept-encoding: identity");
                return .fatal_status;
            }
            return .transport_error;
        };

        if (response.head.status != .ok) {
            // head.bytes lives in the reader's internal buffer and is
            // INVALIDATED by any subsequent consumption of the stream —
            // capture the server's retry hints BEFORE reading the body.
            const retry_hint = sse.retryAfterMs(response.head.bytes) orelse 0;
            const should_retry = sse.shouldRetryHeader(response.head.bytes);
            var rbuf: [4096]u8 = undefined;
            var reader = response.reader(&rbuf);
            // Read to EOF via fixed buffer: readAllocAll can error out on
            // short keep-alive responses (empty bodies break detection).
            var ebuf: [4096]u8 = undefined;
            var sbuf: [4096]u8 = undefined;
            const elen: usize = reader.readSliceShort(&ebuf) catch 0;
            // "<status>: <body>" (pi-ai formatProviderError shape) for the
            // agent's overflow detector and the TUI error line; the body is
            // sanitized — gzip-encoded error pages must not reach the screen.
            const err_body: []const u8 = sse.sanitizeErrorBody(ebuf[0..elen], &sbuf);
            const status = @as(u16, @intFromEnum(response.head.status));
            const head = if (err_body.len > 0) std.fmt.bufPrint(&self.last_error_buf, "{d}: ", .{status}) catch "" else
                std.fmt.bufPrint(&self.last_error_buf, "HTTP {d}", .{status}) catch "";
            const n = @min(err_body.len, self.last_error_buf.len - head.len);
            @memcpy(self.last_error_buf[head.len..head.len + n], err_body[0..n]);
            self.last_error_len = head.len + n;
            std.debug.print("error: HTTP {d}\n", .{status});
            if (err_body.len > 0) {
                std.debug.print("{s}\n", .{err_body});
            }
            // pi provider-retry: honour the server's backoff hint and its
            // explicit retry verdict over our status table.
            sse.noteRetryAfter(retry_hint);
            if (should_retry) |sr| {
                return if (sr) .retryable_status else .fatal_status;
            }
            const retryable = status == 408 or status == 429 or (status >= 500 and status <= 599);
            return if (retryable) .retryable_status else .fatal_status;
        }

        // Parse SSE stream. Line-oriented on purpose: each line is yielded the
        // moment it lands in the read buffer, so deltas flow at packet cadence.
        // (readAllocShort(dest, 4096) filled its whole destination before
        // returning — only EOF returns short — batching ~70-100 ms of deltas
        // into one lump per read; streaming text arrived in visible jumps
        // even though the socket delivered smoothly.)
        // takeDelimiterInclusive consumes the newline; takeDelimiterExclusive
        // leaves it at the head of the buffer, so the next call returns an
        // empty slice forever (busy loop).
        var rbuf: [16384]u8 = undefined;
        var reader = response.reader(&rbuf);
        // Watchdog already running from before the request was sent (covers
        // connect + send + receiveHead + body); fd was patched in above.
        var done = false;
        // Oversized SSE lines are REASSEMBLED, not dropped: gateways merge
        // large content chunks into single events (a whole PRD section in
        // one "data:" line easily exceeds the 16 KiB read buffer). Dropping
        // the line silently lost output tokens — usage reported them, the
        // transcript never saw them, and the turn "completed" with a
        // truncated answer.
        var overflow: std.ArrayListUnmanaged(u8) = .empty;
        defer overflow.deinit(self.alloc);
        while (!done) {
            if (session.isAborted()) break;
            const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
                // Socket died mid-stream. ESC trips the watchdog's shutdown
                // (checked by the caller as Aborted); anything else is a
                // TRANSPORT error, not success — returning .ok here made
                // truncated responses look complete and the agent turn
                // silently died mid-task.
                error.EndOfStream, error.ReadFailed => {
                    if (session.isAborted()) return .ok;
                    // The watchdog shut the socket: name the timeout so the
                    // retry notice says WHY (pi: the undici error carries
                    // "body timeout"), not the generic "without [DONE]".
                    switch (guard.tripped()) {
                        .stalled => {
                            std.debug.print("error: SSE stream stalled for {d}s (no data lines; keep-alive bytes do not count) — aborting stream\n", .{@divTrunc(stream_guard.data_timeout_ms, 1000)});
                            self.noteTransport("stream stalled: no data for {d}s (keep-alive heartbeats only)", .{@divTrunc(stream_guard.data_timeout_ms, 1000)});
                            return .transport_error;
                        },
                        .idle => {
                            std.debug.print("error: SSE stream idle for {d}s (no bytes) — aborting stream\n", .{@divTrunc(stream_guard.idle_timeout_ms, 1000)});
                            self.noteTransport("stream idle: no bytes for {d}s", .{@divTrunc(stream_guard.idle_timeout_ms, 1000)});
                            return .transport_error;
                        },
                        .aborted => {},
                .none => {},
                    }
                    std.debug.print("error: SSE stream ended without [DONE]\n", .{});
                    self.noteTransport("stream ended without a completion marker: {s}", .{@errorName(err)});
                    return .transport_error;
                },
                error.StreamTooLong => {
                    // Buffer full mid-line: stash what's buffered and keep
                    // reading until the newline; the joined line is parsed
                    // once complete below.
                    overflow.appendSlice(self.alloc, reader.buffered()) catch {};
                    reader.toss(reader.end - reader.seek);
                    if (guard_active) guard.noteAny(); // a full buffer IS traffic
                    continue;
                },
            };
            if (guard_active) guard.noteAny(); // bytes arrived: reset byte-idle window
            if (overflow.items.len > 0) {
                // A previous takeDelimiterInclusive hit StreamTooLong; this
                // call returned the line's TAIL. Join head + tail and parse.
                overflow.appendSlice(self.alloc, line) catch {};
                const joined = self.alloc.dupe(u8, overflow.items) catch continue;
                overflow.clearRetainingCapacity();
                if (self.parseSseLine(joined, session, &done) and guard_active) guard.noteData();
                self.alloc.free(joined);
            } else {
                if (self.parseSseLine(line, session, &done) and guard_active) guard.noteData();
            }
            if (done) break;
        }
        // guard.stop() runs via the defer at the top of tryStream.
        // ESC (the guard unblocked the read) is checked by the caller before
        // treating .ok as success, so a truncated stream is never mistaken
        // for a clean end.
        return .ok;
    }

    pub fn buildBody(
        self: *const OpenAiProvider,
        body: *std.array_list.Managed(u8),
        model: []const u8,
        messages: []const ChatMessage,
        tools_json: []const u8,
        supports_images: bool,
        thinking_level: config.ThinkingLevel,
        tinfo: ThinkingInfo,
        max_tokens: usize,
    ) !void {
        // Image budget: only the newest K image blocks go out as image_url
        // parts; older ones become a text placeholder (see ImageBudget).
        // A per-request override (image_budget_override) wins over the
        // base-URL default — the agent sets it to 0 for the first request
        // after a resume replay so megabytes of historical screenshots are
        // not re-prefilled (see the field docs).
        const is_zai = std.mem.indexOf(u8, self.base_url, "api.z.ai") != null or
            std.mem.indexOf(u8, self.base_url, "open.bigmodel.cn") != null;
        const max_images: usize = self.image_budget_override orelse
            (if (is_zai) ZAI_MAX_IMAGES_PER_REQUEST else DEFAULT_MAX_IMAGES_PER_REQUEST);
        const budget = OpenAiProvider.ImageBudget.compute(messages, max_images);
        var img_ordinal: usize = 0;

        try body.appendSlice("{");
        const model_part = std.fmt.allocPrint(self.alloc, "\"model\":\"{s}\",", .{model}) catch return error.OutOfMemory;
        try body.appendSlice(model_part);
        self.alloc.free(model_part);
        // pi always caps the completion (model.maxTokens, default 16384):
        // without it, an uncapped reasoning phase can consume the whole
        // response and leave no answer and no tool call.
        if (max_tokens > 0) {
            var mt: [40]u8 = undefined;
            const mt_field: []const u8 = if (std.mem.indexOf(u8, self.base_url, "api.z.ai") != null or
                std.mem.indexOf(u8, self.base_url, "open.bigmodel.cn") != null or
                std.mem.indexOf(u8, self.base_url, "api.deepseek.com") != null or
                std.mem.indexOf(u8, self.base_url, "api.moonshot") != null) "max_tokens" else "max_completion_tokens";
            // model_part above already ends with a comma; this field must
            // close its own comma before the next key.
            const mt_part = std.fmt.bufPrint(&mt, "\"{s}\":{d},", .{ mt_field, max_tokens }) catch "";
            try body.appendSlice(mt_part);
        }
        try body.appendSlice("\"stream\":true,\"stream_options\":{\"include_usage\":true},");
        try body.appendSlice("\"messages\":[");
        for (messages, 0..) |m, i| {
            if (i > 0) try body.append(',');
            try body.append('{');
            const role_part = std.fmt.allocPrint(self.alloc, "\"role\":\"{s}\",", .{@tagName(m.role)}) catch return error.OutOfMemory;
            try body.appendSlice(role_part);
            self.alloc.free(role_part);

            switch (m.role) {
                .bash_execution => {
                    // pi convertToLlm: bashExecution → user text (excluded
                    // messages were already filtered by buildWireMessages).
                    try body.appendSlice("\"role\":\"user\",\"content\":\"");
                    var text_parts2 = std.array_list.Managed([]const u8).init(self.alloc);
                    defer text_parts2.deinit();
                    for (m.blocks) |block| {
                        switch (block) {
                            .text => |t| try text_parts2.append(t),
                            else => {},
                        }
                    }
                    const joined = std.mem.concat(self.alloc, u8, text_parts2.items) catch return error.OutOfMemory;
                    defer self.alloc.free(joined);
                    try writeJsonStr(body, joined);
                    try body.appendSlice("\",\"name\":null}");
                },
                .system, .user => {
                    // Multimodal user message: with vision, images ride as an
                    // OpenAI content array ({type:image_url,...}); text joins
                    // into one part. Without vision (or a system message),
                    // text-only as before — images are dropped here (the
                    // non-vision note is added later by the caller when the
                    // whole message list had images and the model cannot
                    // see them).
                    var has_image = supports_images and m.role == .user;
                    if (has_image) {
                        for (m.blocks) |block| {
                            if (block != .image) has_image = false;
                        }
                        // any image block?
                        has_image = false;
                        for (m.blocks) |block| {
                            if (block == .image) has_image = true;
                        }
                    }
                    if (has_image) {
                        try body.appendSlice("\"content\":[");
                        var first = true;
                        for (m.blocks) |block| {
                            switch (block) {
                                .text => |t| {
                                    if (!first) try body.append(',');
                                    first = false;
                                    try body.appendSlice("{\"type\":\"text\",\"text\":");
                                    try writeJsonStr(body, t);
                                    try body.append('}');
                                },
                                .image => |img| {
                                    if (!first) try body.append(',');
                                    first = false;
                                    const ord = img_ordinal;
                                    img_ordinal += 1;
                                    if (budget.keeps(ord)) {
                                        try body.appendSlice("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
                                        try body.appendSlice(img.mime);
                                        try body.appendSlice(";base64,");
                                        try body.appendSlice(img.data);
                                        try body.appendSlice("\"}}");
                                    } else {
                                        try body.appendSlice("{\"type\":\"text\",\"text\":");
                                        try writeJsonStr(body, imagePlaceholder(img, ord, budget));
                                        try body.append('}');
                                    }
                                },
                                else => {},
                            }
                        }
                        try body.appendSlice("]");
                        // fall through to the message-object close below
                    } else {
                    // Simple text content
                    var text_parts = std.array_list.Managed([]const u8).init(self.alloc);
                    defer text_parts.deinit();
                    for (m.blocks) |block| {
                        switch (block) {
                            .text => |t| try text_parts.append(t),
                            else => {},
                        }
                    }
                    if (text_parts.items.len == 0) {
                        try body.appendSlice("\"content\":\"\",");
                    } else if (text_parts.items.len == 1) {
                        try body.appendSlice("\"content\":");
                        try writeJsonStr(body, text_parts.items[0]);
                        try body.append(',');
                    } else {
                        try body.appendSlice("\"content\":");
                        const joined = std.mem.concat(self.alloc, u8, &.{ text_parts.items[0], " ", text_parts.items[1] }) catch "";
                        defer self.alloc.free(joined);
                        try writeJsonStr(body, joined);
                        try body.append(',');
                    }
                    }
                },
                .assistant => {
                    // Check for tool calls
                    var has_tool_calls = false;
                    var text_parts = std.array_list.Managed([]const u8).init(self.alloc);
                    defer text_parts.deinit();
                    for (m.blocks) |block| {
                        switch (block) {
                            .text => |t| try text_parts.append(t),
                            .tool_call => has_tool_calls = true,
                            else => {},
                        }
                    }
                    if (text_parts.items.len > 0) {
                        try body.appendSlice("\"content\":");
                        try writeJsonStr(body, text_parts.items[0]);
                        try body.append(',');
                    } else {
                        try body.appendSlice("\"content\":null,");
                    }
                    if (has_tool_calls) {
                        try body.appendSlice("\"tool_calls\":[");
                        var tc_first = true;
                        for (m.blocks) |block| {
                            switch (block) {
                                .tool_call => |tc| {
                                    if (!tc_first) try body.append(',');
                                    tc_first = false;
                                    try body.appendSlice("{\"id\":");
                                    try writeJsonStr(body, tc.id);
                                    try body.appendSlice(",\"type\":\"function\",\"function\":{\"name\":");
                                    try writeJsonStr(body, tc.name);
                                    try body.appendSlice(",\"arguments\":");
                                    try writeJsonStr(body, json.sanitizeToolArgs(self.alloc, tc.arguments));
                                    try body.appendSlice("}}");
                                },
                                else => {},
                            }
                        }
                        try body.appendSlice("],");
                    }
                },
                .tool => {
                    // Tool result
                    for (m.blocks) |block| {
                        switch (block) {
                            .tool_result => |tr| {
                                try body.appendSlice("\"tool_call_id\":");
                                try writeJsonStr(body, tr.tool_call_id);
                                try body.appendSlice(",\"content\":");
                                try writeJsonStr(body, tr.content);
                                try body.append(',');
                            },
                            else => {},
                        }
                    }
                },
            }

            // Remove trailing comma
            if (body.items.len > 0 and body.items[body.items.len - 1] == ',') {
                _ = body.pop();
            }
            try body.append('}');

            // Image follow-up: a tool result carrying image blocks is sent as
            // text only; the images go in a follow-up user message (pi parity).
            if (m.role == .tool and supports_images) {
                var has_image = false;
                for (m.blocks) |b| {
                    if (b == .image) has_image = true;
                }
                if (has_image) {
                    try body.append(',');
                    try body.appendSlice("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Attached image(s) from tool result:\"}");
                    for (m.blocks) |b| {
                        switch (b) {
                            .image => |img| {
                                const ord = img_ordinal;
                                img_ordinal += 1;
                                if (budget.keeps(ord)) {
                                    try body.append(',');
                                    try body.appendSlice("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
                                    try body.appendSlice(img.mime);
                                    try body.appendSlice(";base64,");
                                    try body.appendSlice(img.data);
                                    try body.appendSlice("\"}}");
                                } else {
                                    try body.append(',');
                                    try body.appendSlice("{\"type\":\"text\",\"text\":");
                                    try writeJsonStr(body, imagePlaceholder(img, ord, budget));
                                    try body.append('}');
                                }
                            },
                            else => {},
                        }
                    }
                    try body.appendSlice("]}");
                }
            }
        }
        try body.appendSlice("]");

        if (tools_json.len > 0) {
            try body.appendSlice(",\"tools\":");
            try body.appendSlice(tools_json);
        }

        // Thinking parameters (pi openai-completions thinkingFormat semantics).
        // .default sends reasoning_effort; zai sends thinking:{type} (GLM);
        // qwen sends enable_thinking (DashScope). Only sent when a thinking
        // level is active; off sends nothing so non-reasoning models are
        // unaffected (except zai/qwen reasoning models, which get an explicit
        // disabled switch).
        switch (tinfo.format) {
            .default => if (thinking_level != .off and (tinfo.supports_effort orelse true)) {
                // pi: reasoning_effort = thinkingLevelMap[level] ?? level
                // (xhigh/max pass through for models that support them).
                var effort_buf: [64]u8 = undefined;
                const effort = tinfo.effortFor(thinking_level);
                const part = std.fmt.bufPrint(&effort_buf, ",\"reasoning_effort\":\"{s}\"", .{effort}) catch "";
                try body.appendSlice(part);
            },
            .zai => if (tinfo.reasoning) {
                if (thinking_level == .off) {
                    try body.appendSlice(",\"thinking\":{\"type\":\"disabled\"}");
                } else {
                    try body.appendSlice(",\"thinking\":{\"type\":\"enabled\",\"clear_thinking\":false}");
                    if (tinfo.supports_effort orelse false) {
                        var effort_buf: [64]u8 = undefined;
                        const effort = tinfo.effortFor(thinking_level);
                        const part = std.fmt.bufPrint(&effort_buf, ",\"reasoning_effort\":\"{s}\"", .{effort}) catch "";
                        try body.appendSlice(part);
                    }
                }
            },
            .qwen => if (tinfo.reasoning) {
                if (thinking_level == .off) {
                    try body.appendSlice(",\"enable_thinking\":false");
                } else {
                    try body.appendSlice(",\"enable_thinking\":true");
                    if (tinfo.supports_effort orelse false) {
                        var effort_buf: [64]u8 = undefined;
                        const effort = tinfo.effortFor(thinking_level);
                        const part = std.fmt.bufPrint(&effort_buf, ",\"reasoning_effort\":\"{s}\"", .{effort}) catch "";
                        try body.appendSlice(part);
                    }
                }
            },
            .qwen_chat_template => if (tinfo.reasoning) {
                // pi qwen-chat-template: chat_template_kwargs with thinking
                // preserved across turns (local vLLM/SGLang Qwen endpoints).
                if (thinking_level == .off) {
                    try body.appendSlice(",\"chat_template_kwargs\":{\"enable_thinking\":false,\"preserve_thinking\":true}");
                } else {
                    try body.appendSlice(",\"chat_template_kwargs\":{\"enable_thinking\":true,\"preserve_thinking\":true}");
                }
            },
        }

        try body.append('}');
    }

/// One SSE wire line ("data: {...}" / "data: [DONE]" / comments). Shared by
/// the normal read path and the oversized-line reassembly path.
/// Returns true when the line was a real `data:` payload line (the stream
/// guard's data-line idle window resets on those ONLY — blank lines and SSE
/// comments are keep-alive traffic a stalled proxy uses to hide the stall).
fn parseSseLine(self: *OpenAiProvider, line: []const u8, session: anytype, done: *bool) bool {
    const trimmed = std.mem.trim(u8, line, " \r\n");
    if (trimmed.len == 0) return false;
    if (!std.mem.startsWith(u8, trimmed, "data:")) return false;
    const data = std.mem.trim(u8, trimmed["data:".len..], " \r\n");
    if (std.mem.eql(u8, data, "[DONE]")) {
        done.* = true;
        return false;
    }
    self.parseChunk(data, session) catch {};
    return true;
}

fn parseChunk(self: *OpenAiProvider, data: []const u8, session: anytype) !void {
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch return;
        defer parsed.deinit();

        const value = parsed.value;
        switch (value) {
            .object => |obj| {
                // Usage (final chunk with stream_options.include_usage; some
                // providers also send it per-choice)
                if (obj.get("usage")) |uv| {
                    switch (uv) {
                        .object => |uo| {
                            if (parseUsage(uo)) |u| session.onStreamEvent(.{ .usage = u });
                        },
                        else => {},
                    }
                }
                const choices = obj.get("choices") orelse {
                    // Mid-stream error chunk (some OpenAI-compatible servers
                    // send {"error":{...}} instead of closing): capture the
                    // message so the TUI can show it (pi: errorMessage).
                    if (obj.get("error")) |ev| {
                        switch (ev) {
                            .object => |eo| {
                                if (eo.get("message")) |mv| {
                                    switch (mv) {
                                        .string => |s| self.storeErrorText(s),
                                        else => {},
                                    }
                                }
                            },
                            .string => |s| self.storeErrorText(s),
                            else => {},
                        }
                    }
                    return;
                };
                switch (choices) {
                    .array => |arr| {
                        for (arr.items) |choice| {
                            switch (choice) {
                                .object => |cobj| {
                                    // finish_reason
                                    if (cobj.get("finish_reason")) |fr_val| {
                                        switch (fr_val) {
                                            .string => |s| {
                                                const reason = if (std.mem.eql(u8, s, "tool_calls"))
                                                    FinishReason.tool_calls
                                                else if (std.mem.eql(u8, s, "length"))
                                                    FinishReason.length
                                                else
                                                    FinishReason.stop;
                                                session.onStreamEvent(.{ .done = reason });
                                            },
                                            else => {},
                                        }
                                    }
                                    // delta
                                    if (cobj.get("delta")) |delta_val| {
                                        switch (delta_val) {
                                            .object => |delta| {
                                                // Thinking deltas (deepseek/qwen/openrouter styles)
                                                inline for (.{ "reasoning_content", "reasoning", "reasoning_text" }) |tfield| {
                                                    if (delta.get(tfield)) |tv| {
                                                        switch (tv) {
                                                            .string => |ts| {
                                                                if (ts.len > 0) {
                                                                    const tdup = self.alloc.dupe(u8, ts) catch ts;
                                                                    session.onStreamEvent(.{ .thinking_delta = tdup });
                                                                    self.alloc.free(tdup);
                                                                }
                                                            },
                                                            else => {},
                                                        }
                                                    }
                                                }
                                                if (delta.get("content")) |cv| {
                                                    switch (cv) {
                                                        .string => |text| {
                                                            if (text.len > 0) {
                                                                const dup = self.alloc.dupe(u8, text) catch text;
                                                                session.onStreamEvent(.{ .text_delta = dup });
                                                                self.alloc.free(dup);
                                                            }
                                                        },
                                                        else => {},
                                                    }
                                                }
                                                if (delta.get("tool_calls")) |tcs_val| {
                                                    switch (tcs_val) {
                                                        .array => |tcs_arr| {
                                                            var array_pos: usize = 0;
                                                            for (tcs_arr.items) |tc_val| {
                                                                defer array_pos += 1;
                                                                switch (tc_val) {
                                                                    .object => |tc_obj| {
                                                                        var d = ToolCallDelta{ .index = 0, .id = null, .name = null, .arguments_delta = null };
                                                                        var has_index = false;
                                                                        if (tc_obj.get("index")) |idx| {
                                                                            switch (idx) {
                                                                                .integer => |n| {
                                                                                    d.index = @intCast(n);
                                                                                    has_index = true;
                                                                                },
                                                                                else => {},
                                                                            }
                                                                        }
                                                                        // Providers that omit "index" (some
                                                                        // OpenAI-compatible gateways) send the WHOLE
                                                                        // call in one element — each array item is a
                                                                        // separate call, not a fragment of slot 0.
                                                                        // Defaulting them all to index 0 concatenated
                                                                        // their arguments into one invalid JSON blob
                                                                        // ("truncated or invalid JSON"). Give each
                                                                        // index-less element its own slot instead.
                                                                        if (!has_index) d.index = @intCast(array_pos);
                                                                        if (tc_obj.get("id")) |id_v| {
                                                                            switch (id_v) {
                                                                                .string => |s| d.id = s,
                                                                                else => {},
                                                                            }
                                                                        }
                                                                        if (tc_obj.get("function")) |fn_v| {
                                                                            switch (fn_v) {
                                                                                .object => |fn_obj| {
                                                                                    if (fn_obj.get("name")) |n_v| {
                                                                                        switch (n_v) {
                                                                                            .string => |s| d.name = s,
                                                                                            else => {},
                                                                                        }
                                                                                    }
                                                                                    if (fn_obj.get("arguments")) |a_v| {
                                                                                        switch (a_v) {
                                                                                            .string => |s| d.arguments_delta = s,
                                                                                            else => {},
                                                                                        }
                                                                                    }
                                                                                },
                                                                                else => {},
                                                                            }
                                                                        }
                                                                        session.onStreamEvent(.{ .tool_call_delta = d });
                                                                    },
                                                                    else => {},
                                                                }
                                                            }
                                                        },
                                                        else => {},
                                                    }
                                                }
                                            },
                                            else => {},
                                        }
                                    }
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
};

/// Parse an OpenAI-style usage object (prompt/completion tokens, cached
/// details). Tolerates anthropic-style cache fields some gateways emit.
fn parseUsage(o: std.json.ObjectMap) ?msg.Usage {
    var u = msg.Usage{};
    var got = false;
    if (intIn(o, "prompt_tokens")) |n| {
        u.input = n;
        // prompt_tokens ALREADY includes cached_tokens — the context for
        // this request is exactly this (the web usage bar shows
        // context/window; adding cache_read on top double-counted the
        // cached prefix).
        u.context = n;
        got = true;
    }
    if (intIn(o, "completion_tokens")) |n| { u.output = n; got = true; }
    if (intIn(o, "total_tokens")) |n| {
        u.total = n;
    } else if (got) {
        u.total = u.input + u.output;
    }
    if (o.get("prompt_tokens_details")) |pd| {
        switch (pd) {
            .object => |po| u.cache_read = intIn(po, "cached_tokens") orelse 0,
            else => {},
        }
    }
    if (u.cache_read == 0) u.cache_read = intIn(o, "cache_read_input_tokens") orelse 0;
    if (u.cache_read == 0) u.cache_read = intIn(o, "cache_read_tokens") orelse 0;
    if (o.get("cache_creation_input_tokens")) |cc| {
        switch (cc) {
            .integer => |n| u.cache_write = @intCast(@max(0, n)),
            else => {},
        }
    }
    if (!got and u.total == 0) return null;
    return u;
}

fn intIn(o: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @as(u64, @intCast(n)) else 0,
        .float => |n| if (n >= 0) @as(u64, @intFromFloat(n)) else 0,
        else => null,
    };
}

fn writeJsonStr(body: *std.array_list.Managed(u8), s: []const u8) !void {
    return json.writeJsonStr(body, s);
}



// ── Tests ────────────────────────────────────────────────────────────────

test "buildBody default format sends reasoning_effort" {
    var p = OpenAiProvider{
        .alloc = std.testing.allocator,
        .io = undefined,
        .base_url = @constCast("http://x"),
        .api_key = "",
        .client = undefined,
    };
    var body = std.array_list.Managed(u8).init(std.testing.allocator);
    defer body.deinit();
    var user_blocks = [_]msg.ContentBlock{.{ .text = "hi" }};
    var msgs = [_]OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &user_blocks }};
    try p.buildBody(&body, "m", &msgs, "", false, .high, .{}, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"reasoning_effort\":\"high\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"thinking\"") == null);
}

test "buildBody zai format sends thinking switch" {
    var p = OpenAiProvider{
        .alloc = std.testing.allocator,
        .io = undefined,
        .base_url = @constCast("http://x"),
        .api_key = "",
        .client = undefined,
    };
    var body = std.array_list.Managed(u8).init(std.testing.allocator);
    defer body.deinit();
    var user_blocks = [_]msg.ContentBlock{.{ .text = "hi" }};
    var msgs = [_]OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &user_blocks }};
    // reasoning model + thinking on → enabled switch
    try p.buildBody(&body, "m", &msgs, "", false, .high, .{ .format = .zai, .reasoning = true }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"thinking\":{\"type\":\"enabled\",\"clear_thinking\":false}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "reasoning_effort") == null);
    // off → explicit disabled switch
    body.clearRetainingCapacity();
    try p.buildBody(&body, "m", &msgs, "", false, .off, .{ .format = .zai, .reasoning = true }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"thinking\":{\"type\":\"disabled\"}") != null);
    // non-reasoning model → nothing
    body.clearRetainingCapacity();
    try p.buildBody(&body, "m", &msgs, "", false, .high, .{ .format = .zai, .reasoning = false }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"thinking\"") == null);
}

test "buildBody qwen format sends enable_thinking" {
    var p = OpenAiProvider{
        .alloc = std.testing.allocator,
        .io = undefined,
        .base_url = @constCast("http://x"),
        .api_key = "",
        .client = undefined,
    };
    var body = std.array_list.Managed(u8).init(std.testing.allocator);
    defer body.deinit();
    var user_blocks = [_]msg.ContentBlock{.{ .text = "hi" }};
    var msgs = [_]OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &user_blocks }};
    try p.buildBody(&body, "m", &msgs, "", false, .medium, .{ .format = .qwen, .reasoning = true }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"enable_thinking\":true") != null);
    body.clearRetainingCapacity();
    try p.buildBody(&body, "m", &msgs, "", false, .off, .{ .format = .qwen, .reasoning = true }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"enable_thinking\":false") != null);
}

test "buildBody qwen-chat-template sends chat_template_kwargs" {
    var p = OpenAiProvider{
        .alloc = std.testing.allocator,
        .io = undefined,
        .base_url = @constCast("http://x"),
        .api_key = "",
        .client = undefined,
    };
    var body = std.array_list.Managed(u8).init(std.testing.allocator);
    defer body.deinit();
    var user_blocks = [_]msg.ContentBlock{.{ .text = "hi" }};
    var msgs = [_]OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &user_blocks }};
    try p.buildBody(&body, "m", &msgs, "", false, .medium, .{ .format = .qwen_chat_template, .reasoning = true }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"chat_template_kwargs\":{\"enable_thinking\":true,\"preserve_thinking\":true}") != null);
    body.clearRetainingCapacity();
    try p.buildBody(&body, "m", &msgs, "", false, .off, .{ .format = .qwen_chat_template, .reasoning = true }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"chat_template_kwargs\":{\"enable_thinking\":false,\"preserve_thinking\":true}") != null);
    // non-reasoning model → nothing
    body.clearRetainingCapacity();
    try p.buildBody(&body, "m", &msgs, "", false, .medium, .{ .format = .qwen_chat_template, .reasoning = false }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "chat_template_kwargs") == null);
}

test "buildBody sends max_completion_tokens (max_tokens on zai endpoints)" {
    var p = OpenAiProvider{
        .alloc = std.testing.allocator,
        .io = undefined,
        .base_url = @constCast("http://x"),
        .api_key = "",
        .client = undefined,
    };
    var body = std.array_list.Managed(u8).init(std.testing.allocator);
    defer body.deinit();
    var user_blocks = [_]msg.ContentBlock{.{ .text = "hi" }};
    var msgs = [_]OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &user_blocks }};
    try p.buildBody(&body, "m", &msgs, "", false, .off, .{}, 16384);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"max_completion_tokens\":16384,\"stream\":true") != null);
    // The whole body must be valid JSON (catches comma/quote slips).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try std.json.parseFromSlice(std.json.Value, arena.allocator(), body.items, .{});
    // zai-style endpoint → legacy max_tokens field
    const pz = OpenAiProvider{
        .alloc = std.testing.allocator,
        .io = undefined,
        .base_url = @constCast("https://open.bigmodel.cn/api/coding/paas/v4"),
        .api_key = "",
        .client = undefined,
    };
    var bodyz = std.array_list.Managed(u8).init(std.testing.allocator);
    defer bodyz.deinit();
    try pz.buildBody(&bodyz, "m", &msgs, "", false, .off, .{}, 16384);
    try std.testing.expect(std.mem.indexOf(u8, bodyz.items, "\"max_tokens\":16384,\"stream\":true") != null);
    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    _ = try std.json.parseFromSlice(std.json.Value, arena2.allocator(), bodyz.items, .{});
    // 0 → omitted
    bodyz.clearRetainingCapacity();
    try pz.buildBody(&bodyz, "m", &msgs, "", false, .off, .{}, 0);
    try std.testing.expect(std.mem.indexOf(u8, bodyz.items, "max_tokens") == null);
}

test "buildBody thinkingLevelMap remaps effort" {
    var p = OpenAiProvider{
        .alloc = std.testing.allocator,
        .io = undefined,
        .base_url = @constCast("http://x"),
        .api_key = "",
        .client = undefined,
    };
    var map = [6]?[]u8{ null, null, null, null, std.testing.allocator.dupe(u8, "high_v2") catch unreachable, null };
    defer std.testing.allocator.free(map[4].?);
    var body = std.array_list.Managed(u8).init(std.testing.allocator);
    defer body.deinit();
    var user_blocks = [_]msg.ContentBlock{.{ .text = "hi" }};
    var msgs = [_]OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &user_blocks }};
    // zai + supports_effort + map[xhigh]="high_v2" → mapped string
    try p.buildBody(&body, "m", &msgs, "", false, .xhigh, .{ .format = .zai, .reasoning = true, .supports_effort = true, .map = &map }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"reasoning_effort\":\"high_v2\"") != null);
    // unmapped level falls back to the level name (pi: mappedEffort ?? level)
    body.clearRetainingCapacity();
    try p.buildBody(&body, "m", &msgs, "", false, .low, .{ .format = .zai, .reasoning = true, .supports_effort = true, .map = &map }, 0);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"reasoning_effort\":\"low\"") != null);
}

test "SSE oversized line is reassembled, not dropped" {
    // A real Reader over a tiny buffer: the data line exceeds the buffer,
    // so takeDelimiterInclusive errors StreamTooLong on the head and the
    // reassembly path must join head + tail before parsing.
    const alloc = std.testing.allocator;
    var p = OpenAiProvider{
        .alloc = alloc,
        .io = undefined,
        .base_url = @constCast("http://x"),
        .api_key = "",
        .client = undefined,
    };

    const Harness = struct {
        alloc: std.mem.Allocator,
        text: std.ArrayListUnmanaged(u8) = .empty,
        done_flag: bool = false,
        pub fn isAborted(_: *@This()) bool {
            return false;
        }
        pub const abortCheckPub = struct {
            fn check(_: ?*anyopaque) bool {
                return false;
            }
        }.check;
        pub fn onStreamEvent(self: *@This(), event: StreamEvent) void {
            switch (event) {
                .text_delta => |t| self.text.appendSlice(self.alloc, t) catch {},
                .done => self.done_flag = true,
                else => {},
            }
        }
    };

    // Build a wire body: one data line whose JSON payload is ~48 KiB
    // (3x the 16 KiB read buffer used in streamChat).
    const big_len: usize = 48 * 1024;
    const payload = try alloc.alloc(u8, big_len);
    defer alloc.free(payload);
    // ASCII 'x' is valid JSON inside the string value; escape nothing.
    @memset(payload, 'x');
    const wire = try std.fmt.allocPrint(alloc, "data: {{\"choices\":[{{\"delta\":{{\"content\":\"{s}\"}}}}]}}\n\ndata: [DONE]\n\n", .{payload});
    defer alloc.free(wire);

    const small = try alloc.dupe(u8, wire);
    defer alloc.free(small);

    // Drive the same state machine as streamChat: take lines with a 16 KiB
    // buffer, reassemble StreamTooLong heads via parseSseLine.
    var h = Harness{ .alloc = alloc };
    defer h.text.deinit(alloc);
    var rr = std.Io.Reader.fixed(small);
    var done = false;
    var overflow: std.ArrayListUnmanaged(u8) = .empty;
    defer overflow.deinit(alloc);
    var iters: usize = 0;
    while (!done and iters < 10000) : (iters += 1) {
        const line = rr.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            error.StreamTooLong => {
                overflow.appendSlice(alloc, rr.buffered()) catch {};
                rr.toss(rr.end - rr.seek);
                continue;
            },
            error.ReadFailed => break,
        };
        if (overflow.items.len > 0) {
            overflow.appendSlice(alloc, line) catch {};
            const joined = alloc.dupe(u8, overflow.items) catch continue;
            overflow.clearRetainingCapacity();
            _ = p.parseSseLine(joined, &h, &done);
            alloc.free(joined);
        } else {
            _ = p.parseSseLine(line, &h, &done);
        }
    }
    try std.testing.expect(done);
    try std.testing.expectEqual(big_len, h.text.items.len);
}

test "buildBody user image rides as multimodal content array" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var p = try OpenAiProvider.init(alloc, io, "http://localhost", "k");
    defer p.deinit();
    const img_block = msg.ContentBlock{ .image = .{ .data = @constCast("aGk="), .mime = @constCast("image/png") } };
    const txt_block = msg.ContentBlock{ .text = "看这张图" };
    var blocks = [_]msg.ContentBlock{ txt_block, img_block };
    const msgs = [_]OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &blocks }};
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    try p.buildBody(&body, "m", &msgs, "", true, .off, .{}, 1024);
    const s = body.items;
    try std.testing.expect(std.mem.indexOf(u8, s, "\"type\":\"image_url\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "data:image/png;base64,aGk=") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "看这张图") != null);
    // non-vision: images dropped, text only
    var body2 = std.array_list.Managed(u8).init(alloc);
    defer body2.deinit();
    try p.buildBody(&body2, "m", &msgs, "", false, .off, .{}, 1024);
    try std.testing.expect(std.mem.indexOf(u8, body2.items, "image_url") == null);
    try std.testing.expect(std.mem.indexOf(u8, body2.items, "看这张图") != null);
}

test "buildBody image budget keeps only the newest K images (zai cap 4)" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var p = try OpenAiProvider.init(alloc, io, "https://open.bigmodel.cn/api/paas/v4", "k");
    defer p.deinit();
    // 10 user messages, each one image + text — 10 images, cap 4 on a ZAI URL.
    var msgs: [10]OpenAiProvider.ChatMessage = undefined;
    var blocks: [10][2]msg.ContentBlock = undefined;
    for (0..10) |i| {
        blocks[i][0] = .{ .text = "see" };
        blocks[i][1] = .{ .image = .{ .data = @constCast("aGk="), .mime = @constCast("image/png") } };
        msgs[i] = .{ .role = .user, .blocks = &blocks[i] };
    }
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    try p.buildBody(&body, "glm-5.4", &msgs, "", true, .off, .{}, 1024);
    const s = body.items;
    // exactly 4 image parts
    var n_img: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, s, idx, "\"type\":\"image_url\"")) |k| {
        n_img += 1;
        idx = k + 1;
    }
    try std.testing.expectEqual(@as(usize, 4), n_img);
    // 6 placeholders
    var n_ph: usize = 0;
    idx = 0;
    while (std.mem.indexOfPos(u8, s, idx, "[image omitted")) |k| {
        n_ph += 1;
        idx = k + 1;
    }
    try std.testing.expectEqual(@as(usize, 6), n_ph);
    // the placeholders come FIRST (oldest dropped), images LAST
    const first_ph = std.mem.indexOf(u8, s, "[image omitted").?;
    const first_img = std.mem.indexOf(u8, s, "\"type\":\"image_url\"").?;
    try std.testing.expect(first_ph < first_img);
}

test "ImageBudget.compute math" {
    const B = OpenAiProvider.ImageBudget;
    const alloc = std.testing.allocator;
    _ = alloc;
    // 3 images, cap 8 → all kept
    var blocks = [_]msg.ContentBlock{ .{ .image = .{ .data = @constCast("x"), .mime = @constCast("image/png") } } };
    const msgs = [_]OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &blocks }};
    const b = B.compute(&msgs, 8);
    try std.testing.expectEqual(@as(usize, 1), b.total);
    try std.testing.expect(b.keeps(0));
    // 1 image, cap 0 → dropped
    const b0 = B.compute(&msgs, 0);
    try std.testing.expect(!b0.keeps(0));
}

test "buildBody image_budget_override=0 degrades every image to a placeholder" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    // Non-zai URL: default would be 8, but the override forces 0.
    var p = try OpenAiProvider.init(alloc, io, "https://api.example.com/v1", "k");
    defer p.deinit();
    // 10 user messages, each one image + text.
    var msgs: [10]OpenAiProvider.ChatMessage = undefined;
    var blocks: [10][2]msg.ContentBlock = undefined;
    for (0..10) |i| {
        blocks[i][0] = .{ .text = "see" };
        blocks[i][1] = .{ .image = .{ .data = @constCast("aGk="), .mime = @constCast("image/png") } };
        msgs[i] = .{ .role = .user, .blocks = &blocks[i] };
    }
    // Override to 0 → every image becomes a placeholder, none ride as image_url.
    p.image_budget_override = 0;
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    try p.buildBody(&body, "qwen4", &msgs, "", true, .off, .{}, 1024);
    const s = body.items;
    var n_img: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, s, idx, "\"type\":\"image_url\"")) |k| {
        n_img += 1;
        idx = k + 1;
    }
    try std.testing.expectEqual(@as(usize, 0), n_img);
    var n_ph: usize = 0;
    idx = 0;
    while (std.mem.indexOfPos(u8, s, idx, "[image omitted")) |k| {
        n_ph += 1;
        idx = k + 1;
    }
    try std.testing.expectEqual(@as(usize, 10), n_ph);
}

test "buildBody image_budget_override=null uses the base-url default" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    // Non-zai URL with no override → default cap 8 → 2 of 10 images ride.
    var p = try OpenAiProvider.init(alloc, io, "https://api.example.com/v1", "k");
    defer p.deinit();
    try std.testing.expectEqual(@as(?usize, null), p.image_budget_override);
    var msgs: [10]OpenAiProvider.ChatMessage = undefined;
    var blocks: [10][2]msg.ContentBlock = undefined;
    for (0..10) |i| {
        blocks[i][0] = .{ .text = "see" };
        blocks[i][1] = .{ .image = .{ .data = @constCast("aGk="), .mime = @constCast("image/png") } };
        msgs[i] = .{ .role = .user, .blocks = &blocks[i] };
    }
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    try p.buildBody(&body, "qwen4", &msgs, "", true, .off, .{}, 1024);
    const s = body.items;
    var n_img: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, s, idx, "\"type\":\"image_url\"")) |k| {
        n_img += 1;
        idx = k + 1;
    }
    try std.testing.expectEqual(@as(usize, 8), n_img);
}
