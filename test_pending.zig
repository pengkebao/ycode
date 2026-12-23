const std = @import("std");
const tui = @import("src/ui/tui.zig");
const agent = @import("src/core/agent.zig");
const config = @import("src/core/config.zig");
const tools = @import("src/tools/registry.zig");
const aiprovider = @import("src/ai/provider.zig");
const ai_json = @import("src/ai/json.zig");
const web = @import("src/tools/web.zig");
const width = @import("src/ui/width.zig");

test "pending queue rows render (steering + follow-up labels)" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();
    var t = tui.TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    defer t.deinit();
    t.working = true;

    session.queueSteering("STEER-XYZ");
    session.queueFollowUp("FOLLOW-XYZ");
    try std.testing.expectEqual(@as(usize, 2), t.session.queuedPeekLen());

    var frame: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (frame.items) |l| alloc.free(l);
        frame.deinit(alloc);
    }
    t.renderLiveQueue(&frame);
    try std.testing.expectEqual(@as(usize, 2), frame.items.len);
    try std.testing.expect(std.mem.indexOf(u8, frame.items[0], "Steering: STEER-XYZ") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame.items[1], "Follow-up: FOLLOW-XYZ") != null);
}

test "restoreQueued joins steering+follow-up into the editor" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();
    var t = tui.TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    defer t.deinit();

    session.queueSteering("AAA");
    session.queueFollowUp("BBB");
    t.editor.setText("current text") catch {};
    const text = t.session.restoreQueued() orelse return error.ExpectedSome;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("AAA\n\nBBB", text);
    try std.testing.expectEqual(@as(usize, 0), t.session.queuedPeekLen());
    // empty queues → null
    try std.testing.expect(t.session.restoreQueued() == null);
}

// ---- P1/P2 recovery helpers (empty-retry backoff, isRecoverableLength,
//      all-thinking detection) -------------------------------------------

fn makeSession(alloc: std.mem.Allocator, io: std.Io, model: *config.Config.Model) !agent.Session {
    const provider = try aiprovider.buildFromModel(alloc, io, model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    return agent.Session.init(alloc, io, model, &registry, provider, "test");
}

test "emptyRetryDelayMs is exponential 1s,2s,4s" {
    try std.testing.expectEqual(@as(i64, 1000), agent.Session.emptyRetryDelayMs(1));
    try std.testing.expectEqual(@as(i64, 2000), agent.Session.emptyRetryDelayMs(2));
    try std.testing.expectEqual(@as(i64, 4000), agent.Session.emptyRetryDelayMs(3));
    // attempt 0 is clamped to 1 (never negative exponent)
    try std.testing.expectEqual(@as(i64, 1000), agent.Session.emptyRetryDelayMs(0));
}

test "transportRetryDelayMs is exponential 2s,4s,8s (pi baseDelayMs=2000)" {
    try std.testing.expectEqual(@as(i64, 2000), agent.Session.transportRetryDelayMs(1));
    try std.testing.expectEqual(@as(i64, 4000), agent.Session.transportRetryDelayMs(2));
    try std.testing.expectEqual(@as(i64, 8000), agent.Session.transportRetryDelayMs(3));
    try std.testing.expectEqual(@as(i64, 2000), agent.Session.transportRetryDelayMs(0));
}

test "isRetryableTransportError allowlists transient failures only" {
    // transport-level failures get the second (agent-layer) retry budget.
    // HttpError is judged by the message text (retry_policy): a 5xx /
    // overload body retries, a quota body does not.
    try std.testing.expect(agent.Session.isRetryableTransportError(error.HttpError, "500 Internal Server Error"));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.HttpError, "503 service overloaded"));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.HttpError, "429 quota exceeded, plan limit reached"));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.ConnectionRefused, ""));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.ConnectionResetByPeer, ""));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.EndOfStream, ""));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.TimedOut, ""));
    // deterministic / user-caused errors fail fast (no retry)
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.Aborted, ""));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.OutOfMemory, ""));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.EmptyResponse, ""));
}

test "blocksAreAllThinking detects thinking-only rounds" {
    const msg = @import("src/core/message.zig");
    const alloc = std.heap.page_allocator;
    const only = [_]msg.ContentBlock{.{ .thinking = "hmm" }};
    try std.testing.expect(msg.blocksAreAllThinking(&only));

    const mixed = [_]msg.ContentBlock{
        .{ .thinking = "hmm" },
        .{ .text = "answer" },
    };
    try std.testing.expect(!msg.blocksAreAllThinking(&mixed));

    const empty = [_]msg.ContentBlock{};
    try std.testing.expect(!msg.blocksAreAllThinking(&empty));

    const tid = try alloc.dupe(u8, "t1");
    defer alloc.free(tid);
    const tname = try alloc.dupe(u8, "bash");
    defer alloc.free(tname);
    const targs = try alloc.dupe(u8, "{}");
    defer alloc.free(targs);
    const tool = [_]msg.ContentBlock{.{ .tool_call = .{ .id = tid, .name = tname, .arguments = targs } }};
    try std.testing.expect(!msg.blocksAreAllThinking(&tool));
}

test "isRecoverableLength matches pi overflow heuristic" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
        .max_tokens = 1000,
    };
    var session = try makeSession(alloc, io, &model);
    defer session.deinit();

    const ai = @import("src/ai/openai.zig");

    // finish != length → not recoverable
    session.stream_finish = .stop;
    session.stream_usage = .{ .output = 10 };
    try std.testing.expect(!session.isRecoverableLength());

    // finish == length, output < max_tokens → recoverable
    session.stream_finish = .length;
    session.stream_usage = .{ .output = 10 };
    try std.testing.expect(session.isRecoverableLength());

    // recoverable only once (flag set)
    session.length_recovered = true;
    try std.testing.expect(!session.isRecoverableLength());

    // output reached max_tokens → NOT recoverable (model used its full budget)
    session.length_recovered = false;
    session.stream_usage = .{ .output = 1000 };
    try std.testing.expect(!session.isRecoverableLength());

    // no usage → treated as 0 output → recoverable under length
    session.stream_usage = null;
    try std.testing.expect(session.isRecoverableLength());
    _ = ai.FinishReason.stop; // keep import referenced
}

test "pending rows wrap long text and budget counts the same wraps" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();
    var t = tui.TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    defer t.deinit();
    t.working = true;
    t.width = 40;

    // A long steering message that must wrap at width 40 (label "Steering: "
    // is 10 cols, so the text wraps at 30).
    const long = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda";
    session.queueSteering(long);

    // The render must produce MORE than one row (it used to be one, clipped).
    var frame: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (frame.items) |l| alloc.free(l);
        frame.deinit(alloc);
    }
    t.renderLiveQueue(&frame);
    try std.testing.expect(frame.items.len > 1);
    // First row carries the label; continuation rows align under the text.
    try std.testing.expect(std.mem.indexOf(u8, frame.items[0], "Steering: alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame.items[1], "Steering:") == null);
    // The whole message survived the wrap (nothing clipped).
    var all: std.ArrayListUnmanaged(u8) = .empty;
    defer all.deinit(alloc);
    for (frame.items) |r| all.appendSlice(alloc, r) catch unreachable;
    try std.testing.expect(std.mem.indexOf(u8, all.items, "lambda") != null);

    // The layout budget matches the rendered row count exactly.
    try std.testing.expectEqual(frame.items.len, session.queuedPeekRows(40));

    // A multi-line message keeps its explicit newlines (fresh session).
    var model2: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    var registry2 = tools.Registry.init(alloc);
    try tools.registerAll(&registry2);
    // Session owns its provider (frees it in deinit) — never share one.
    const provider2 = try aiprovider.buildFromModel(alloc, io, &model2);
    var session2 = try agent.Session.init(alloc, io, &model2, &registry2, provider2, "test");
    defer session2.deinit();
    var t2 = tui.TUI.init(io, alloc, &session2, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    defer t2.deinit();
    t2.working = true;
    t2.width = 40;
    session2.queueSteering("line one\nline two");
    var frame2: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (frame2.items) |l| alloc.free(l);
        frame2.deinit(alloc);
    }
    t2.renderLiveQueue(&frame2);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items[0], "Steering: line one") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items[1], "line two") != null);
}

test "steering drain: queued message emits steering_injected at injection, not queue time" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();

    // Queueing alone must NOT surface a turn event (no orphan transcript
    // blocks for messages that may be dequeued with alt+up).
    session.queueSteering("STEER-INJECT");
    try std.testing.expectEqual(@as(usize, 0), session.takeTurnEvents().len);

    // Drain (what runPrompt does before each LLM request) injects the user
    // message into the context AND emits steering_injected exactly once.
    const injected = try session.drainSteeringIntoContext();
    try std.testing.expectEqual(@as(usize, 1), injected);
    const events = session.takeTurnEvents();
    defer session.alloc.free(events);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("STEER-INJECT", events[0].steering_injected);

    // The message really is in the context now.
    const msgs = session.context.messages.items;
    try std.testing.expect(msgs.len >= 1);
    var found = false;
    for (msgs) |m| {
        if (m.role != .user) continue;
        for (m.blocks.items) |b| {
            if (std.mem.indexOf(u8, b.text, "STEER-INJECT") != null) found = true;
        }
    }
    try std.testing.expect(found);
}

test "estimateTextTokens: ASCII stays bytes/4, CJK is NOT under-counted 2x" {
    const compact = @import("src/core/compaction.zig");
    const alloc = std.testing.allocator;
    const ascii = try alloc.alloc(u8, 100);
    defer alloc.free(ascii);
    @memset(ascii, 'a');
    const cjk = try alloc.alloc(u8, 300); // 100 × "中" (3 bytes each)
    defer alloc.free(cjk);
    var i: usize = 0;
    while (i < cjk.len) : (i += 3) @memcpy(cjk[i .. i + 3], "中");
    // 100 ASCII chars → 25 tokens (unchanged behaviour).
    try std.testing.expectEqual(@as(u64, 25), compact.estimateTextTokens(ascii));
    // 100 Chinese chars = 300 bytes. bytes/4 said 75; real tokenizers give
    // ~100–150. Must be well above the old estimate (the under-count let a
    // 242k-token request through a window the estimate thought was fine).
    const c = compact.estimateTextTokens(cjk);
    try std.testing.expect(c >= 100 and c <= 160);
    // Mixed text is additive.
    const mixed = try std.mem.concat(alloc, u8, &.{ ascii, cjk });
    defer alloc.free(mixed);
    try std.testing.expectEqual(@as(u64, 25) + c, compact.estimateTextTokens(mixed));
}

// Regression: `@` file menu in a directory with MORE than FILE_MENU_ROWS
// (16) non-hidden entries. fillFileMenu used `menu_items.len` (64, grown
// for the slash menu) as its cap while the row buffers hold 16 — entries
// 16..63 were written past the stack arrays and smashed the caller's frame
// (crash in nextKey with a FILE NAME as the fault address, e.g.
// 0x2f7370756b636162 = "backups/").
test "@file menu: >16 entries caps at FILE_MENU_ROWS without overflow" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [1024]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(io, &path_buf);
    const cwd = path_buf[0..cwd_len];

    // 40 visible entries — well past 16 and past what a 64-row cap would
    // have "allowed" into the 16-row buffers.
    var name_buf: [64]u8 = undefined;
    for (0..40) |i| {
        const n = try std.fmt.bufPrint(&name_buf, "entry_{d:0>2}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = n, .data = "x" });
    }

    const cwd_dup = try alloc.dupe(u8, cwd);
    defer alloc.free(cwd_dup);
    var t = tui.TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", cwd_dup, null, null, .empty, null, null);
    defer t.deinit();
    t.cwd_abs = cwd_dup;

    t.fillFileMenu("", 0);
    try std.testing.expectEqual(tui.TUI.MenuMode.files, t.menu_mode);
    try std.testing.expectEqual(@as(usize, tui.TUI.FILE_MENU_ROWS), t.menu_len);
    try std.testing.expect(t.menu_len <= t.file_names.len);
    // Every row must point into the STATIC buffers (not a dead stack frame).
    for (0..t.menu_len) |k| {
        try std.testing.expect(t.menu_items[k].name.len > 0);
        try std.testing.expect(t.menu_items[k].name.len < tui.TUI.FILE_NAME_MAX);
        const inside = @intFromPtr(t.menu_items[k].name.ptr) >= @intFromPtr(&t.file_names) and
            @intFromPtr(t.menu_items[k].name.ptr) < @intFromPtr(&t.file_names) + @sizeOf(@TypeOf(t.file_names));
        try std.testing.expect(inside);
    }
}

// ---- End-to-end runPrompt steering / follow-up loop tests (pi runLoop parity) ----

const MockLlm = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    port: u16,
    session: *agent.Session,
    replies: []const []const u8,
    hook: ?*const fn (ctx: *anyopaque, req_idx: usize, body: []const u8, session: *agent.Session) void = null,
    hook_ctx: ?*anyopaque = null,
    quitting: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    req_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    bodies_mutex: std.Io.Mutex = std.Io.Mutex.init,
    bodies: std.ArrayListUnmanaged([]u8) = .empty,
    thread: ?std.Thread = null,
    /// When true, mimics strict OpenAI-compatible servers (e.g. llama.cpp):
    /// parse every historical `tool_calls[].function.arguments` as JSON and
    /// return HTTP 500 if any argument string is truncated/malformed.
    strict_tool_json: bool = false,
    bad_tool_json_500s: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Optional raw SSE payloads per request index (overrides `replies` when set).
    raw_sse: ?[]const []const u8 = null,
    /// When true on req 0 with `raw_sse`, flush the partial tool_call SSE chunk
    /// first so the client parses it, then trigger `requestAbort()` before `[DONE]`.
    abort_mid_stream: bool = false,

    fn start(
        self: *MockLlm,
        alloc: std.mem.Allocator,
        io: std.Io,
        session: *agent.Session,
        replies: []const []const u8,
        hook: ?*const fn (ctx: *anyopaque, req_idx: usize, body: []const u8, session: *agent.Session) void,
        hook_ctx: ?*anyopaque,
    ) !void {
        return self.startWithOpts(alloc, io, session, replies, hook, hook_ctx, .{});
    }

    const StartOpts = struct {
        strict_tool_json: bool = false,
        raw_sse: ?[]const []const u8 = null,
        abort_mid_stream: bool = false,
    };

    fn startWithOpts(
        self: *MockLlm,
        alloc: std.mem.Allocator,
        io: std.Io,
        session: *agent.Session,
        replies: []const []const u8,
        hook: ?*const fn (ctx: *anyopaque, req_idx: usize, body: []const u8, session: *agent.Session) void,
        hook_ctx: ?*anyopaque,
        opts: StartOpts,
    ) !void {
        var addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        const listener = try addr.listen(io, .{ .reuse_address = true });
        self.* = .{
            .alloc = alloc,
            .io = io,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .session = session,
            .replies = replies,
            .hook = hook,
            .hook_ctx = hook_ctx,
            .strict_tool_json = opts.strict_tool_json,
            .raw_sse = opts.raw_sse,
            .abort_mid_stream = opts.abort_mid_stream,
        };
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    fn stop(self: *MockLlm) void {
        if (self.quitting.swap(true, .acq_rel)) return;
        // Wake accept() with a self-connect if needed, then deinit.
        if (std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port)) |addr| {
            if (addr.connect(self.io, .{ .mode = .stream })) |s| {
                s.close(self.io);
            } else |_| {}
        } else |_| {}
        self.listener.deinit(self.io);
        if (self.thread) |t| t.join();
        self.thread = null;
        for (self.bodies.items) |b| self.alloc.free(b);
        self.bodies.deinit(self.alloc);
    }

    fn acceptLoop(self: *MockLlm) void {
        while (!self.quitting.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch return;
            if (self.quitting.load(.acquire)) {
                stream.close(self.io);
                return;
            }
            self.handleConn(stream);
        }
    }

    fn handleConn(self: *MockLlm, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);
        var read_buf: [16 * 1024]u8 = undefined;
        var write_buf: [8 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);

        var req = http.receiveHead() catch return;
        var body: std.ArrayListUnmanaged(u8) = .empty;
        defer body.deinit(self.alloc);
        const body_reader = req.readerExpectNone(&.{});
        body_reader.appendRemaining(self.alloc, &body, .limited(1 << 20)) catch return;

        const idx = self.req_count.fetchAdd(1, .acq_rel);
        const body_slice: []const u8 = if (body.toOwnedSlice(self.alloc)) |owned| blk: {
            self.bodies_mutex.lock(self.io) catch {};
            self.bodies.append(self.alloc, owned) catch self.alloc.free(owned);
            self.bodies_mutex.unlock(self.io);
            break :blk owned;
        } else |_| "";

        if (self.strict_tool_json) {
            if (!validateRequestToolArgsJson(self.alloc, body_slice)) {
                _ = self.bad_tool_json_500s.fetchAdd(1, .acq_rel);
                req.respond(
                    "{\"error\":{\"code\":500,\"message\":\"Failed to parse tool call arguments as JSON: invalid string: missing closing quote\"}}",
                    .{
                        .status = .internal_server_error,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "application/json" },
                            .{ .name = "connection", .value = "close" },
                        },
                    },
                ) catch return;
                return;
            }
        }

        if (self.hook) |h| {
            h(self.hook_ctx.?, idx, body_slice, self.session);
        }

        if (self.raw_sse) |payloads| {
            const payload = if (idx < payloads.len) payloads[idx] else "data: [DONE]\n\n";
            // If the hook requested abort on req_idx==0 while streaming a
            // partial tool_call, deliver the partial tool_call SSE event FIRST
            // so the client parses the truncated tool_call into stream_tools,
            // THEN trigger requestAbort() before delivering [DONE] — matching
            // the exact timing of pressing ESC mid-tool-call in the TUI.
            if (self.abort_mid_stream and idx == 0) {
                const part1 = payload;
                const part2 = "data: [DONE]\n\n";
                var hdr_buf: [256]u8 = undefined;
                const hdr = std.fmt.bufPrint(
                    &hdr_buf,
                    "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\ncontent-length: {d}\r\n\r\n",
                    .{part1.len + part2.len},
                ) catch return;
                writer.interface.writeAll(hdr) catch return;
                writer.interface.writeAll(part1) catch return;
                writer.interface.flush() catch return;
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(40), .real) catch {};
                self.session.requestAbort();
                writer.interface.writeAll(part2) catch return;
                writer.interface.flush() catch return;
                return;
            }
            req.respond(payload, .{
                .status = .ok,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/event-stream" },
                    .{ .name = "connection", .value = "close" },
                },
            }) catch return;
            return;
        }

        const reply = if (idx < self.replies.len) self.replies[idx] else "EXTRA-UNEXPECTED-CALL";
        var sse_buf: [2048]u8 = undefined;
        const sse_payload = std.fmt.bufPrint(
            &sse_buf,
            "data: {{\"id\":\"c\",\"choices\":[{{\"index\":0,\"delta\":{{\"role\":\"assistant\",\"content\":\"{s}\"}}}}]}}\n\n" ++
                "data: {{\"id\":\"c\",\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":10,\"completion_tokens\":5}}}}\n\n" ++
                "data: [DONE]\n\n",
            .{reply},
        ) catch return;
        req.respond(sse_payload, .{
            .status = .ok,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "connection", .value = "close" },
            },
        }) catch return;
    }
};

fn makeMockSession(
    alloc: std.mem.Allocator,
    io: std.Io,
    port: u16,
    model: *config.Config.Model,
    registry: *tools.Registry,
) !agent.Session {
    var url_buf: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{port});
    model.* = .{
        .provider = try alloc.dupe(u8, "mock"),
        .id = try alloc.dupe(u8, "mock-1"),
        .name = try alloc.dupe(u8, "Mock 1"),
        .base_url = try alloc.dupe(u8, base_url),
        .api_key = try alloc.dupe(u8, "sk-test"),
        .api = try alloc.dupe(u8, "openai-completions"),
        .context_window = 128000,
        .max_tokens = 4096,
    };
    const provider = try aiprovider.buildFromModel(alloc, io, model);
    try tools.registerAll(registry);
    return agent.Session.init(alloc, io, model, registry, provider, "test");
}

fn freeModel(alloc: std.mem.Allocator, model: *const config.Config.Model) void {
    alloc.free(model.provider);
    alloc.free(model.id);
    alloc.free(model.name);
    alloc.free(model.base_url);
    alloc.free(model.api_key);
    alloc.free(model.api);
}

test "runPrompt: steering queued during final summary continues working (pi runLoop parity)" {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    {
        const alloc = safe.allocator();
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const io = threaded.io();

        // Simulate user queuing a steering message while round 0 (the final
        // summary, 0 tool calls) is streaming. Round 1 must run with STEER-TASK
        // and produce its own assistant reply instead of ending after round 0.
        const Hook = struct {
            fn onReq(_: *anyopaque, req_idx: usize, _: []const u8, s: *agent.Session) void {
                if (req_idx == 0) s.queueSteering("STEER-TASK-1");
            }
        };
        var dummy: u8 = 0;

        var model: config.Config.Model = .{
            .provider = try alloc.dupe(u8, "mock"),
            .id = try alloc.dupe(u8, "mock-1"),
            .name = try alloc.dupe(u8, "Mock 1"),
            .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
            .api_key = try alloc.dupe(u8, "sk-test"),
            .api = try alloc.dupe(u8, "openai-completions"),
            .context_window = 128000,
            .max_tokens = 4096,
        };
        defer freeModel(alloc, &model);
        var registry = tools.Registry.init(alloc);
        defer registry.deinit();
        const provider = try aiprovider.buildFromModel(alloc, io, &model);
        try tools.registerAll(&registry);
        var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
        defer session.deinit();

        var mock: MockLlm = undefined;
        try mock.start(alloc, io, &session, &.{ "SUMMARY-DONE", "STEER-HANDLED" }, Hook.onReq, &dummy);
        defer mock.stop();
        var url_buf: [64]u8 = undefined;
        const new_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{mock.port});
        alloc.free(model.base_url);
        model.base_url = try alloc.dupe(u8, new_url);
        session.provider.deinit();
        session.provider = try aiprovider.buildFromModel(alloc, io, &model);

        try session.runPrompt("INITIAL-TASK");

        // Both round 0 (summary) and round 1 (steering continuation) must have run.
        try std.testing.expectEqual(@as(usize, 2), mock.req_count.load(.acquire));
        try std.testing.expectEqual(@as(usize, 2), mock.bodies.items.len);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[0], "INITIAL-TASK") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[0], "STEER-TASK-1") == null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "SUMMARY-DONE") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "STEER-TASK-1") != null);

        // Context ends with assistant's reply to the steering message (no dangling user msg).
        const msgs = session.context.messages.items;
        try std.testing.expectEqual(@as(usize, 4), msgs.len);
        try std.testing.expectEqual(@import("src/core/message.zig").Role.user, msgs[0].role);
        try std.testing.expectEqual(@import("src/core/message.zig").Role.assistant, msgs[1].role);
        try std.testing.expectEqual(@import("src/core/message.zig").Role.user, msgs[2].role);
        try std.testing.expectEqual(@import("src/core/message.zig").Role.assistant, msgs[3].role);

        // Steering queue is empty and steering_injected event was emitted.
        try std.testing.expectEqual(@as(usize, 0), session.queuedPeekLen());
        const evs = session.takeTurnEvents();
        defer {
            for (evs) |*ev| ev.deinit(alloc);
            alloc.free(evs);
        }
        var saw_steer = false;
        for (evs) |ev| {
            if (ev == .steering_injected and std.mem.eql(u8, ev.steering_injected, "STEER-TASK-1")) {
                saw_steer = true;
            }
        }
        try std.testing.expect(saw_steer);
    }
    try std.testing.expectEqual(@as(usize, 0), safe.deinit());
}

test "runPrompt: steering takes priority over follow-up at turn end (pi runLoop order)" {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    {
        const alloc = safe.allocator();
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var model: config.Config.Model = .{
            .provider = try alloc.dupe(u8, "mock"),
            .id = try alloc.dupe(u8, "mock-1"),
            .name = try alloc.dupe(u8, "Mock 1"),
            .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
            .api_key = try alloc.dupe(u8, "sk-test"),
            .api = try alloc.dupe(u8, "openai-completions"),
            .context_window = 128000,
            .max_tokens = 4096,
        };
        defer freeModel(alloc, &model);
        var registry = tools.Registry.init(alloc);
        defer registry.deinit();
        const provider = try aiprovider.buildFromModel(alloc, io, &model);
        try tools.registerAll(&registry);
        var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
        defer session.deinit();

        var mock: MockLlm = undefined;
        const Hook = struct {
            fn onReq(_: *anyopaque, req_idx: usize, _: []const u8, s: *agent.Session) void {
                if (req_idx == 0) {
                    // Queue follow-up FIRST and steering SECOND to verify steering
                    // STILL runs ahead of follow-up when round 0 ends.
                    s.queueFollowUp("FOLLOW-UP-1");
                    s.queueSteering("STEER-FIRST");
                }
            }
        };
        var dummy: u8 = 0;
        try mock.start(alloc, io, &session, &.{ "SUMMARY-0", "STEER-REPLY-1", "FOLLOWUP-REPLY-2" }, Hook.onReq, &dummy);
        defer mock.stop();
        var url_buf: [64]u8 = undefined;
        const new_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{mock.port});
        alloc.free(model.base_url);
        model.base_url = try alloc.dupe(u8, new_url);
        session.provider.deinit();
        session.provider = try aiprovider.buildFromModel(alloc, io, &model);

        try session.runPrompt("INITIAL");

        try std.testing.expectEqual(@as(usize, 3), mock.req_count.load(.acquire));
        // Req 1: steering ran FIRST; follow-up must NOT have been merged into req 1.
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "STEER-FIRST") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "FOLLOW-UP-1") == null);
        // Req 2: follow-up runs AFTER steering's assistant reply.
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[2], "STEER-REPLY-1") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[2], "FOLLOW-UP-1") != null);
        try std.testing.expectEqual(@as(usize, 0), session.queuedPeekLen());
    }
    try std.testing.expectEqual(@as(usize, 0), safe.deinit());
}

test "runPrompt: steeringMode one-at-a-time vs all at turn end" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Part 1: one-at-a-time — 2 steers queued during summary => 2 separate rounds.
    {
        var model: config.Config.Model = .{
            .provider = try alloc.dupe(u8, "mock"),
            .id = try alloc.dupe(u8, "mock-1"),
            .name = try alloc.dupe(u8, "Mock 1"),
            .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
            .api_key = try alloc.dupe(u8, "sk-test"),
            .api = try alloc.dupe(u8, "openai-completions"),
            .context_window = 128000,
            .max_tokens = 4096,
        };
        defer freeModel(alloc, &model);
        var registry = tools.Registry.init(alloc);
        const provider = try aiprovider.buildFromModel(alloc, io, &model);
        try tools.registerAll(&registry);
        var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
        session.steering_mode_all = false;

        var mock: MockLlm = undefined;
        const Hook = struct {
            fn onReq(_: *anyopaque, req_idx: usize, _: []const u8, s: *agent.Session) void {
                if (req_idx == 0) {
                    s.queueSteering("STEER-A");
                    s.queueSteering("STEER-B");
                }
            }
        };
        var dummy: u8 = 0;
        try mock.start(alloc, io, &session, &.{ "SUM-0", "REP-A", "REP-B" }, Hook.onReq, &dummy);
        defer mock.stop();
        var url_buf: [64]u8 = undefined;
        const new_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{mock.port});
        alloc.free(model.base_url);
        model.base_url = try alloc.dupe(u8, new_url);
        session.provider.deinit();
        session.provider = try aiprovider.buildFromModel(alloc, io, &model);
        defer session.deinit();
        defer registry.deinit();

        try session.runPrompt("START");
        try std.testing.expectEqual(@as(usize, 3), mock.req_count.load(.acquire));
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "STEER-A") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "STEER-B") == null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[2], "STEER-B") != null);
    }

    // Part 2: all mode — 2 steers queued during summary => delivered together in round 1.
    {
        var model: config.Config.Model = .{
            .provider = try alloc.dupe(u8, "mock"),
            .id = try alloc.dupe(u8, "mock-1"),
            .name = try alloc.dupe(u8, "Mock 1"),
            .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
            .api_key = try alloc.dupe(u8, "sk-test"),
            .api = try alloc.dupe(u8, "openai-completions"),
            .context_window = 128000,
            .max_tokens = 4096,
        };
        defer freeModel(alloc, &model);
        var registry = tools.Registry.init(alloc);
        const provider = try aiprovider.buildFromModel(alloc, io, &model);
        try tools.registerAll(&registry);
        var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
        session.steering_mode_all = true;

        var mock: MockLlm = undefined;
        const Hook = struct {
            fn onReq(_: *anyopaque, req_idx: usize, _: []const u8, s: *agent.Session) void {
                if (req_idx == 0) {
                    s.queueSteering("STEER-A");
                    s.queueSteering("STEER-B");
                }
            }
        };
        var dummy: u8 = 0;
        try mock.start(alloc, io, &session, &.{ "SUM-0", "REP-AB" }, Hook.onReq, &dummy);
        defer mock.stop();
        var url_buf: [64]u8 = undefined;
        const new_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{mock.port});
        alloc.free(model.base_url);
        model.base_url = try alloc.dupe(u8, new_url);
        session.provider.deinit();
        session.provider = try aiprovider.buildFromModel(alloc, io, &model);
        defer session.deinit();
        defer registry.deinit();

        try session.runPrompt("START");
        try std.testing.expectEqual(@as(usize, 2), mock.req_count.load(.acquire));
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "STEER-A") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "STEER-B") != null);
    }
}

test "runPrompt: second steer queued during steer-response also runs; abort stops draining" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Part 1: steer #2 queued while replying to steer #1 still runs in round 2.
    {
        var model: config.Config.Model = .{
            .provider = try alloc.dupe(u8, "mock"),
            .id = try alloc.dupe(u8, "mock-1"),
            .name = try alloc.dupe(u8, "Mock 1"),
            .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
            .api_key = try alloc.dupe(u8, "sk-test"),
            .api = try alloc.dupe(u8, "openai-completions"),
            .context_window = 128000,
            .max_tokens = 4096,
        };
        defer freeModel(alloc, &model);
        var registry = tools.Registry.init(alloc);
        const provider = try aiprovider.buildFromModel(alloc, io, &model);
        try tools.registerAll(&registry);
        var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
        session.steering_mode_all = false;

        var mock: MockLlm = undefined;
        const Hook = struct {
            fn onReq(_: *anyopaque, req_idx: usize, _: []const u8, s: *agent.Session) void {
                if (req_idx == 0) s.queueSteering("STEER-1");
                if (req_idx == 1) s.queueSteering("STEER-2");
            }
        };
        var dummy: u8 = 0;
        try mock.start(alloc, io, &session, &.{ "SUM-0", "REP-1", "REP-2" }, Hook.onReq, &dummy);
        defer mock.stop();
        var url_buf: [64]u8 = undefined;
        const new_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{mock.port});
        alloc.free(model.base_url);
        model.base_url = try alloc.dupe(u8, new_url);
        session.provider.deinit();
        session.provider = try aiprovider.buildFromModel(alloc, io, &model);
        defer session.deinit();
        defer registry.deinit();

        try session.runPrompt("START");
        try std.testing.expectEqual(@as(usize, 3), mock.req_count.load(.acquire));
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "STEER-1") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[2], "STEER-2") != null);
    }

    // Part 2: aborting during round 0 does NOT drain or continue queued steering/follow-up.
    {
        var model: config.Config.Model = .{
            .provider = try alloc.dupe(u8, "mock"),
            .id = try alloc.dupe(u8, "mock-1"),
            .name = try alloc.dupe(u8, "Mock 1"),
            .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
            .api_key = try alloc.dupe(u8, "sk-test"),
            .api = try alloc.dupe(u8, "openai-completions"),
            .context_window = 128000,
            .max_tokens = 4096,
        };
        defer freeModel(alloc, &model);
        var registry = tools.Registry.init(alloc);
        const provider = try aiprovider.buildFromModel(alloc, io, &model);
        try tools.registerAll(&registry);
        var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");

        var mock: MockLlm = undefined;
        const Hook = struct {
            fn onReq(_: *anyopaque, req_idx: usize, _: []const u8, s: *agent.Session) void {
                if (req_idx == 0) {
                    s.queueSteering("STEER-SHOULD-NOT-RUN");
                    s.queueFollowUp("FOLLOW-SHOULD-NOT-RUN");
                    s.requestAbort();
                }
            }
        };
        var dummy: u8 = 0;
        try mock.start(alloc, io, &session, &.{"PARTIAL"}, Hook.onReq, &dummy);
        defer mock.stop();
        var url_buf: [64]u8 = undefined;
        const new_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{mock.port});
        alloc.free(model.base_url);
        model.base_url = try alloc.dupe(u8, new_url);
        session.provider.deinit();
        session.provider = try aiprovider.buildFromModel(alloc, io, &model);
        defer session.deinit();
        defer registry.deinit();

        try session.runPrompt("START");
        try std.testing.expectEqual(@as(usize, 1), mock.req_count.load(.acquire));
        try std.testing.expect(session.isAborted());
        try std.testing.expectEqual(@as(usize, 2), session.queuedPeekLen());
    }
}

test "executeEdit: Chinese NFKC fuzzy match, stringified edits (UAF regression), and utf8Floor" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [1024]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(io, &path_buf);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/chinese_test.txt", .{path_buf[0..cwd_len]});
    defer alloc.free(file_path);

    try tmp.dir.writeFile(io, .{
        .sub_path = "chinese_test.txt",
        .data = "第一行：保持原样（勿动）\n注意：这里（测试），不要修改！\n第三行：结束\n",
    });

    var reg = tools.Registry.init(alloc);
    defer reg.deinit();
    try tools.registerAll(&reg);
    const edit_tool = reg.find("edit") orelse return error.MissingEditTool;

    var ctx = tools.ExecutionContext{
        .alloc = alloc,
        .io = io,
        .cwd = path_buf[0..cwd_len],
    };

    // 1. Stringified `edits` JSON array with Chinese (used to UAF when inner.deinit ran early!).
    {
        const args = try std.fmt.allocPrint(
            alloc,
            "{{\"path\":\"{s}\",\"edits\":\"[{{\\\"oldText\\\":\\\"注意:这里(测试),不要修改!\\\",\\\"newText\\\":\\\"注意：修改成功（通过）！\\\"}}]\"}}",
            .{file_path},
        );
        defer alloc.free(args);
        const res = edit_tool.execute(edit_tool, args, &ctx);
        defer alloc.free(res.content);
        try std.testing.expect(!res.is_error);
        const after = try tmp.dir.readFileAlloc(io, "chinese_test.txt", alloc, .limited(64 * 1024));
        defer alloc.free(after);
        try std.testing.expectEqualStrings(
            "第一行：保持原样（勿动）\n注意：修改成功（通过）！\n第三行：结束\n",
            after,
        );
    }

    // 2. Duplicate error gives actionable occurrence count and leaks nothing.
    {
        try tmp.dir.writeFile(io, .{ .sub_path = "chinese_test.txt", .data = "同\n同\n" });
        const args = try std.fmt.allocPrint(
            alloc,
            "{{\"path\":\"{s}\",\"edits\":[{{\"oldText\":\"同\",\"newText\":\"改\"}}]}}",
            .{file_path},
        );
        defer alloc.free(args);
        const res = edit_tool.execute(edit_tool, args, &ctx);
        defer alloc.free(res.content);
        try std.testing.expect(res.is_error);
        try std.testing.expect(std.mem.indexOf(u8, res.content, "Found 2 occurrences") != null);
    }

    // 3. utf8Floor never splits a 3-byte Chinese UTF-8 codepoint.
    try std.testing.expectEqual(@as(usize, 0), tools.utf8Floor("你好", 1));
    try std.testing.expectEqual(@as(usize, 0), tools.utf8Floor("你好", 2));
    try std.testing.expectEqual(@as(usize, 3), tools.utf8Floor("你好", 3));
    try std.testing.expectEqual(@as(usize, 3), tools.utf8Floor("你好", 4));
    try std.testing.expectEqual(@as(usize, 3), tools.utf8Floor("你好", 5));
    try std.testing.expectEqual(@as(usize, 6), tools.utf8Floor("你好", 6));
}

fn validateRequestToolArgsJson(alloc: std.mem.Allocator, body: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const msgs_v = parsed.value.object.get("messages") orelse return true;
    if (msgs_v != .array) return false;
    for (msgs_v.array.items) |m| {
        if (m != .object) continue;
        const tcs_v = m.object.get("tool_calls") orelse continue;
        if (tcs_v != .array) continue;
        for (tcs_v.array.items) |tc| {
            if (tc != .object) return false;
            const fn_v = tc.object.get("function") orelse return false;
            if (fn_v != .object) return false;
            const args_v = fn_v.object.get("arguments") orelse return false;
            if (args_v != .string) return false;
            if (!ai_json.isValidJsonObject(alloc, args_v.string)) return false;
        }
    }
    return true;
}

test "runPrompt: ESC abort mid-tool-call never poisons follow-up prompts with HTTP 500" {
    const msg = @import("src/core/message.zig");
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    {
        const alloc = safe.allocator();
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var model: config.Config.Model = .{
            .provider = try alloc.dupe(u8, "mock"),
            .id = try alloc.dupe(u8, "mock-1"),
            .name = try alloc.dupe(u8, "Mock 1"),
            .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
            .api_key = try alloc.dupe(u8, "sk-test"),
            .api = try alloc.dupe(u8, "openai-completions"),
            .context_window = 128000,
            .max_tokens = 4096,
        };
        defer freeModel(alloc, &model);
        var registry = tools.Registry.init(alloc);
        defer registry.deinit();
        const provider = try aiprovider.buildFromModel(alloc, io, &model);
        try tools.registerAll(&registry);
        var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
        defer session.deinit();
        session.retry_cfg.enabled = false;

        // Scenario 1: ESC during streaming of a truncated bash tool call (exact screenshot bug).
        // The server closes the SSE stream right after the partial tool_call delta while
        // session.requestAbort() is set — the exact path where sse.zig returns .ok cleanly.
        const truncated_tool_sse =
            "data: {\"id\":\"c0\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_abort_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"cd /tmp && python3 - << 'PYEOF'\\\\nm\"}}]}}]}\n\n";
        const ok_reply_sse =
            "data: {\"id\":\"c1\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"RECOVERED-AFTER-ESC\"}}]}\n\n" ++
            "data: {\"id\":\"c1\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5}}\n\n" ++
            "data: [DONE]\n\n";
        const raw_payloads = [_][]const u8{ truncated_tool_sse, ok_reply_sse, ok_reply_sse };

        var mock: MockLlm = undefined;
        try mock.startWithOpts(alloc, io, &session, &.{}, null, null, .{
            .strict_tool_json = true,
            .raw_sse = &raw_payloads,
            .abort_mid_stream = true,
        });
        defer mock.stop();

        var url_buf: [64]u8 = undefined;
        const new_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{mock.port});
        alloc.free(model.base_url);
        model.base_url = try alloc.dupe(u8, new_url);
        session.provider.deinit();
        session.provider = try aiprovider.buildFromModel(alloc, io, &model);

        try session.runPrompt("写个脚本");
        try std.testing.expectEqual(@as(usize, 1), mock.req_count.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), mock.bad_tool_json_500s.load(.acquire));
        try std.testing.expect(session.isAborted());

        // Aborted assistant turn must be marked stop_reason="aborted" (never "toolUse").
        var found_aborted_assistant = false;
        for (session.context.messages.items) |m| {
            if (m.role == .assistant) {
                try std.testing.expect(m.stop_reason != null);
                try std.testing.expectEqualStrings("aborted", m.stop_reason.?);
                found_aborted_assistant = true;
            }
        }
        try std.testing.expect(found_aborted_assistant);

        // User clears abort (next prompt in TUI) and sends a new instruction.
        session.clearAbort();
        try session.runPrompt("你用最早git里的版本去改");

        // Must succeed on first attempt with zero HTTP 500s!
        try std.testing.expectEqual(@as(usize, 2), mock.req_count.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), mock.bad_tool_json_500s.load(.acquire));
        // Wire request #1 skipped both the aborted assistant turn and its paired tool result.
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "你用最早git里的版本去改") != null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "call_abort_1") == null);
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "aborted by user") == null);

        // Scenario 2: Resumed legacy session already saved on disk with stop_reason="toolUse"
        // and truncated JSON arguments (from older buggy ycode). Provider sanitizer must
        // replace the broken arguments with "{}" so the server never returns HTTP 500.
        var legacy_msg = msg.Message.init(alloc);
        defer legacy_msg.deinit();
        legacy_msg.role = .assistant;
        legacy_msg.stop_reason = try alloc.dupe(u8, "toolUse");
        try legacy_msg.blocks.append(.{ .tool_call = .{
            .id = try alloc.dupe(u8, "call_legacy_bad"),
            .name = try alloc.dupe(u8, "bash"),
            .arguments = try alloc.dupe(u8, "{\"command\":\"cd /Users/pengkebao/Projects/waterled/waterleddesktop && python3 - << 'PYEOF'\\nm"),
        } });
        try session.context.append(legacy_msg);
        var legacy_tr = msg.Message.init(alloc);
        defer legacy_tr.deinit();
        legacy_tr.role = .tool;
        try legacy_tr.blocks.append(.{ .tool_result = .{
            .tool_call_id = try alloc.dupe(u8, "call_legacy_bad"),
            .content = try alloc.dupe(u8, "aborted by user"),
            .is_error = true,
            .tool_name = try alloc.dupe(u8, "bash"),
        } });
        try session.context.append(legacy_tr);

        try session.runPrompt("继续改吧");
        try std.testing.expectEqual(@as(usize, 3), mock.req_count.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), mock.bad_tool_json_500s.load(.acquire));
    }
    try std.testing.expectEqual(@as(usize, 0), safe.deinit());
}

test "runPrompt: non-aborted truncated tool_call JSON is never executed and recovers cleanly" {
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    {
        const alloc = safe.allocator();
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var model: config.Config.Model = .{
            .provider = try alloc.dupe(u8, "mock"),
            .id = try alloc.dupe(u8, "mock-1"),
            .name = try alloc.dupe(u8, "Mock 1"),
            .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
            .api_key = try alloc.dupe(u8, "sk-test"),
            .api = try alloc.dupe(u8, "openai-completions"),
            .context_window = 128000,
            .max_tokens = 4096,
        };
        defer freeModel(alloc, &model);
        var registry = tools.Registry.init(alloc);
        defer registry.deinit();
        const provider = try aiprovider.buildFromModel(alloc, io, &model);
        try tools.registerAll(&registry);
        var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
        defer session.deinit();
        session.retry_cfg.enabled = false;

        // Round 0: model hits output truncation mid-tool-call (no user abort).
        // Round 1: model sees the error tool result and replies cleanly.
        const truncated_len_sse =
            "data: {\"id\":\"c0\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_len_1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo SHOULD_NEVER_RUN > /tmp/rpi_trunc_guard\"}}]}}]}\n\n" ++
            "data: {\"id\":\"c0\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":4096}}\n\n" ++
            "data: [DONE]\n\n";
        const recovered_sse =
            "data: {\"id\":\"c1\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"REISSUED-OK\"}}]}\n\n" ++
            "data: {\"id\":\"c1\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":5}}\n\n" ++
            "data: [DONE]\n\n";
        const raw_payloads = [_][]const u8{ truncated_len_sse, recovered_sse };

        var mock: MockLlm = undefined;
        try mock.startWithOpts(alloc, io, &session, &.{}, null, null, .{
            .strict_tool_json = true,
            .raw_sse = &raw_payloads,
        });
        defer mock.stop();

        var url_buf: [64]u8 = undefined;
        const new_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/v1", .{mock.port});
        alloc.free(model.base_url);
        model.base_url = try alloc.dupe(u8, new_url);
        session.provider.deinit();
        session.provider = try aiprovider.buildFromModel(alloc, io, &model);

        try session.runPrompt("run script");
        try std.testing.expectEqual(@as(usize, 2), mock.req_count.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), mock.bad_tool_json_500s.load(.acquire));
        try std.testing.expect(std.mem.indexOf(u8, mock.bodies.items[1], "truncated or invalid JSON") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), safe.deinit());
}

test "fetch_content: gzip-compressed HTML response is decompressed cleanly and TUI width rejects invalid UTF-8" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Real gzip bytes of:
    // <html><head><title>测试标题</title></head><body><h1>你好世界</h1><p>&#20013;&#x6587; &mdash; OK</p></body></html>
    const gzipped_html = [_]u8{
        0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xb3, 0xc9, 0x28, 0xc9, 0xcd, 0xb1,
        0xb3, 0xc9, 0x48, 0x4d, 0x4c, 0xb1, 0xb3, 0x29, 0xc9, 0x2c, 0xc9, 0x49, 0xb5, 0x7b, 0xb6, 0xb5,
        0xfb, 0xc5, 0xfa, 0xa9, 0xcf, 0x16, 0xb4, 0xbf, 0x5c, 0x34, 0xc3, 0x46, 0x1f, 0x22, 0x66, 0xa3,
        0x0f, 0x51, 0x91, 0x94, 0x9f, 0x52, 0x09, 0x54, 0x6d, 0x68, 0xf7, 0x64, 0xef, 0x82, 0xa7, 0x4b,
        0xf7, 0x3e, 0xd9, 0x31, 0xed, 0xf9, 0xd4, 0x1e, 0xa0, 0xa4, 0xa1, 0x9d, 0x4d, 0x81, 0x9d, 0x9a,
        0xb2, 0x91, 0x81, 0x81, 0xa1, 0xb1, 0xb5, 0x9a, 0x72, 0x85, 0x99, 0xa9, 0x85, 0xb9, 0xb5, 0x82,
        0x5a, 0x6e, 0x4a, 0x62, 0x71, 0x86, 0xb5, 0x82, 0xbf, 0xb7, 0x8d, 0x7e, 0x01, 0xd0, 0x0c, 0x88,
        0x6e, 0x7d, 0xb0, 0x95, 0x00, 0xb7, 0x92, 0xcd, 0x6a, 0x79, 0x00, 0x00, 0x00,
    };

    const GzipServer = struct {
        alloc: std.mem.Allocator,
        io: std.Io,
        listener: std.Io.net.Server,
        port: u16,
        quitting: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        saw_identity_ae: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        thread: ?std.Thread = null,

        fn stop(self: *@This()) void {
            if (self.quitting.swap(true, .acq_rel)) return;
            if (std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port)) |addr| {
                if (addr.connect(self.io, .{ .mode = .stream })) |s| s.close(self.io) else |_| {}
            } else |_| {}
            self.listener.deinit(self.io);
            if (self.thread) |t| t.join();
        }

        fn acceptLoop(self: *@This()) void {
            while (!self.quitting.load(.acquire)) {
                const stream = self.listener.accept(self.io) catch return;
                if (self.quitting.load(.acquire)) {
                    stream.close(self.io);
                    return;
                }
                self.handle(stream);
            }
        }

        fn handle(self: *@This(), stream: std.Io.net.Stream) void {
            defer stream.close(self.io);
            var rbuf: [8192]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var reader = stream.reader(self.io, &rbuf);
            var writer = stream.writer(self.io, &wbuf);
            var http = std.http.Server.init(&reader.interface, &writer.interface);
            var req = http.receiveHead() catch return;
            var hit = req.iterateHeaders();
            while (hit.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "accept-encoding") and std.ascii.eqlIgnoreCase(h.value, "identity")) {
                    self.saw_identity_ae.store(true, .release);
                }
            }
            // Misbehaving server: ignores Accept-Encoding: identity and returns gzip!
            req.respond(&gzipped_html, .{
                .status = .ok,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
                    .{ .name = "content-encoding", .value = "gzip" },
                    .{ .name = "connection", .value = "close" },
                },
            }) catch return;
        }
    };

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    const listener = try addr.listen(io, .{ .reuse_address = true });
    var srv = GzipServer{
        .alloc = alloc,
        .io = io,
        .listener = listener,
        .port = listener.socket.address.getPort(),
    };
    srv.thread = try std.Thread.spawn(.{}, GzipServer.acceptLoop, .{&srv});
    defer srv.stop();

    const url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/", .{srv.port});
    defer alloc.free(url);
    const got = try web.httpGet(alloc, io, .empty, url, 1024 * 1024, null, null, null);
    defer alloc.free(got.body);
    defer alloc.free(got.content_type);

    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expect(srv.saw_identity_ae.load(.acquire));
    try std.testing.expect(!web.looksBinary(got.body));

    const decoded = try web.decodeBodyToUtf8(alloc, got.content_type, got.body);
    defer decoded.deinit(alloc);
    const title = web.htmlTitle(alloc, decoded.data) orelse return error.MissingTitle;
    defer alloc.free(title);
    const text = try web.htmlToText(alloc, decoded.data, 20_000);
    defer alloc.free(text);

    try std.testing.expectEqualStrings("测试标题", title);
    try std.testing.expectEqualStrings("你好世界\n中文 — OK", text);

    // TUI width.zig must treat ill-formed UTF-8 bytes as single columns (not swallow 2-4 bytes).
    // "\xff" (invalid) + "你" (2) + "\x80" (invalid) + "a" (1) = 5 columns!
    try std.testing.expectEqual(@as(u32, 5), width.visualWidth("\xff你\x80a"));
}
