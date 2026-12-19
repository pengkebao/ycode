//! Shared SSE request plumbing for all provider protocols (Phase 6).
//! One attempt = open connection, POST, pump `data:` lines into the
//! provider's parseSseData; retry/backoff lives in each adapter's
//! streamChat (same shape as openai.zig).

const std = @import("std");
const stream_guard = @import("stream_guard.zig");
const connect_guard = @import("connect_guard.zig");
const retry_policy = @import("retry_policy.zig");
pub const retry = retry_policy;

pub const SseOutcome = enum { ok, transport_error, retryable_status, fatal_status };

pub fn isRetryableStatus(status: u16) bool {
    return status == 408 or status == 429 or (status >= 500 and status <= 599);
}

/// pi provider-retry.js: the server's own backoff hint wins over our
/// exponential schedule. `retry-after-ms` (undici/Anthropic style) is read
/// first, then `retry-after` as plain seconds. (An HTTP-date
/// `retry-after` is rare on LLM APIs and needs a date parser; treated as no
/// hint — the exponential fallback still applies.) Returns null when the
/// header is absent or unparsable. `headers` is the raw head bytes
/// (`response.head.bytes`).
pub fn retryAfterMs(headers: []const u8) ?i64 {
    // HeaderIterator.init PANICS on a head that carries no CRLF (eqlBytes
    // over a null findPosLinear) — a malformed/intercepted response must
    // degrade to "no hint", never crash the process.
    if (std.mem.indexOf(u8, headers, "\r\n") == null) return null;
    var best: ?i64 = null;
    var it = std.http.HeaderIterator.init(headers);
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "retry-after-ms")) {
            if (parseLeadingInt(h.value)) |v| return v; // most specific: wins outright
        } else if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
            if (parseLeadingInt(h.value)) |secs| best = secs * 1000;
        }
    }
    return best;
}

/// pi: `x-should-retry: false` from the server means "do not retry this,
/// ever" even on a 5xx; `true` forces a retry even on a status we would not
/// retry. null = header absent.
pub fn shouldRetryHeader(headers: []const u8) ?bool {
    if (std.mem.indexOf(u8, headers, "\r\n") == null) return null;
    var it = std.http.HeaderIterator.init(headers);
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "x-should-retry")) {
            const v = std.mem.trim(u8, h.value, " \t");
            if (std.ascii.eqlIgnoreCase(v, "true")) return true;
            if (std.ascii.eqlIgnoreCase(v, "false")) return false;
        }
    }
    return null;
}

/// Leading decimal integer (allows surrounding whitespace, optional '+').
fn parseLeadingInt(s: []const u8) ?i64 {
    const t = std.mem.trim(u8, s, " \t");
    if (t.len == 0) return null;
    var end: usize = 0;
    if (t[0] == '+') end = 1;
    while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
    if (end == 0 or (end == 1 and t[0] == '+')) return null;
    return std.fmt.parseInt(i64, t[0..end], 10) catch null;
}

/// Server-requested delays above this fail immediately instead of sleeping
/// (pi DEFAULT_MAX_RETRY_DELAY_MS): a gateway asking for 10 minutes is not a
/// blip, and the user would rather see the error than a frozen "Retrying".
/// Configurable: settings.retry.provider.maxRetryDelayMs (main.zig installs
/// it at startup, like the stream_guard timeouts). 0 = no limit.
pub var max_server_retry_ms: i64 = 60_000;

/// Provider-layer attempts after the first, shared by all four adapters
/// (settings.retry.provider.maxRetries, default 3). pi leaves this to the
/// SDK; ycode's providers own their retry loop, so it lives here.
pub var provider_max_retries: usize = 3;

/// Set by postSse when the connect-phase budget (connect_guard) cut the
/// attempt instead of a normal transport error. The provider retry loops
/// check this and short-circuit: an unreachable gateway burns the whole 30 s
/// budget per attempt, so 3 retries × budget + backoff was 90+ s of silence.
/// Reset to false at the top of postSse (single agent thread per process).
pub var connect_budget_killed: bool = false;

/// Per-process handoff from the transport (which sees the response head) to
/// the provider retry loop (which only gets a StreamOutcome): the
/// `retry-after` of the most recent retryable response, 0 = none. Single
/// agent thread per process writes/reads it around a request, so a plain
/// atomic is enough.
var last_retry_after_ms = std.atomic.Value(i64).init(0);

pub fn noteRetryAfter(ms: i64) void {
    last_retry_after_ms.store(ms, .release);
}

/// Consume the hint recorded for the response that just failed (and clear
/// it so the next attempt starts clean).
pub fn takeRetryAfterMs() ?i64 {
    const v = last_retry_after_ms.swap(0, .acq_rel);
    return if (v > 0) v else null;
}

/// POST `body` to `url` and pump SSE `data:` lines to ctx.parseSseData(data,
/// session) — the same line-oriented streaming openai.zig uses (each line is
/// yielded the moment it lands; deltas flow at packet cadence). Non-2xx
/// responses are stored as "<status>: <body>" in err_buf (pi-ai
/// formatProviderError shape; empty bodies keep the bare status).
/// A 429/5xx body describing an exhausted QUOTA or BILLING limit
/// (weekly/monthly caps, insufficient credits) rather than a transient
/// rate blip: retrying cannot help until the window resets, so both the
/// provider and the agent retry loops must stop immediately. CN and EN
/// keywords; ASCII is lowercased before matching.
pub fn isQuotaExhausted(detail: []const u8) bool {
    return retry_policy.isQuotaExhausted(detail);
}

/// Collapse a stored error detail into a single truncated line for the
/// retry notice: trim, newlines → spaces, cap at `max` chars. Server
/// bodies can be multi-KB JSON with newlines; the notice is one line.
/// Make an HTTP error body safe to show in the transcript and the retry
/// notice. Servers sometimes answer 4xx/5xx with a gzip- or brotli-encoded
/// body (Content-Encoding is applied before the status is known); copying
/// that raw put binary garbage on screen and wrecked the diff renderer's
/// width math. Text passes through untouched; a body that is mostly
/// non-printable bytes becomes `<binary N bytes>` so the user still sees
/// that *something* came back.
pub fn sanitizeErrorBody(body: []const u8, buf: []u8) []const u8 {
    if (body.len == 0) return buf[0..0];
    var printable: usize = 0;
    for (body) |c| {
        if (c == '\t' or c == '\n' or c == '\r' or (c >= 0x20 and c < 0x7f) or c >= 0x80) printable += 1;
    }
    if (printable * 10 < body.len * 8) { // < 80 % printable → binary
        return std.fmt.bufPrint(buf, "<binary {d} bytes>", .{body.len}) catch buf[0..0];
    }
    // Text: keep it, but drop stray C0 controls (except tab / newline).
    var w: usize = 0;
    for (body) |c| {
        if (w >= buf.len) break;
        if (c < 0x20 and c != '\t' and c != '\n' and c != '\r') continue;
        buf[w] = c;
        w += 1;
    }
    return buf[0..w];
}

pub fn formatDetail(detail: []const u8, buf: []u8, max: usize) []const u8 {
    var out: []u8 = buf;
    var w: usize = 0;
    for (std.mem.trim(u8, detail, " \t\r\n")) |c| {
        if (w >= max) break;
        if (c == '\n' or c == '\r') {
            if (w > 0 and out[w - 1] != ' ') {
                out[w] = ' ';
                w += 1;
            }
        } else if (c < 0x20 and c != '\t') {
            // Drop stray control characters (binary error body).
            continue;
        } else {
            out[w] = c;
            w += 1;
        }
    }
    return out[0..w];
}

/// Advertise `accept-encoding: identity` only. std.http.Client's default
/// advertises gzip + deflate and then decompresses the *successful* body
/// through a flate reader — but a 4xx/5xx body is read raw by the error
/// paths, so a compressed error page reached the screen as binary garbage
/// (DeepSeek's 401 is gzipped). Streaming endpoints do not benefit from
/// compression anyway (it buffers and breaks chunk cadence). If a server
/// ignores this and compresses regardless, `receiveHead` fails with
/// `HttpContentEncodingUnsupported`, which callers report as fatal.
pub fn requestIdentityEncoding(request: anytype) void {
    // Override emits the literal header (the array-driven path writes a
    // malformed header when only identity is enabled — std skips the
    // identity tag and then undoes two bytes of the prefix); the array is
    // what receiveHead validates the response against, so a server that
    // compresses anyway fails with HttpContentEncodingUnsupported instead
    // of handing us raw gzip bytes.
    request.headers.accept_encoding = .{ .override = "identity" };
    request.accept_encoding = @splat(false);
    request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
}

pub fn postSse(
    client: *std.http.Client,
    alloc: std.mem.Allocator,
    url: []const u8,
    bearer_key: []const u8,
    extra_headers: []const std.http.Header,
    body: []const u8,
    /// Receives the formatted error text ("<status>: <body>"); the length is
    /// written to err_len so the provider's lastErrorText() can expose it.
    err_buf: ?[]u8,
    err_len: ?*usize,
    ctx: anytype,
    session: anytype,
) SseOutcome {
    // Every failure path records a human-readable reason so the retry
    // notice can show WHAT happened, not just that the stream died. HTTP
    // status failures fill the richer "<status>: <body>" form below;
    // transport failures get the error name.
    const store = struct {
        fn put(eb: ?[]u8, len: ?*usize, comptime fmt: []const u8, args: anytype) void {
            const buf = eb orelse return;
            const s = std.fmt.bufPrint(buf, fmt, args) catch return;
            if (len) |l| l.* = s.len;
        }
    };
    connect_budget_killed = false;
    const uri = std.Uri.parse(url) catch {
        store.put(err_buf, err_len, "bad url: {s}", .{@errorName(error.UriParse)});
        return .transport_error;
    };

    var auth_header: [512]u8 = undefined;
    var headers = std.array_list.Managed(std.http.Header).init(alloc);
    defer headers.deinit();
    if (bearer_key.len > 0) {
        const auth = std.fmt.bufPrint(&auth_header, "Bearer {s}", .{bearer_key}) catch return .transport_error;
        headers.append(.{ .name = "Authorization", .value = auth }) catch return .transport_error;
    }
    headers.appendSlice(extra_headers) catch return .transport_error;
    headers.append(.{ .name = "Accept", .value = "text/event-stream" }) catch return .transport_error;

    // Start the watchdog BEFORE the connection opens, not after receiveHead:
    // sendBodyComplete (a large context upload) and receiveHead (waiting for
    // the response head) are plain blocking socket writes/reads too — a
    // gateway that accepts the body and never answers left the process
    // blocked BEFORE the guard existed (observed 2026-11-19 20:02: tool
    // result logged, then 59 min of silence, no error, no UI change). Both
    // phases also need ESC aborts, which only the guard can deliver while
    // the main thread sits inside a blocking read. One guard now covers
    // connect → send → receiveHead → SSE body; stop() runs at scope end.
    const Guard = stream_guard.Guard(@TypeOf(session));
    var guard: Guard = .{};
    guard.start(session, null, client.io, stream_guard.idle_timeout_ms, stream_guard.data_timeout_ms);
    defer guard.stop();

    // The guard's shutdown(fd) needs an fd, which only exists AFTER
    // request() returns — but request() itself (DNS + TCP connect + TLS
    // handshake) is exactly where a black-holed network hangs forever with
    // no timeout and no ESC. Race it: worker thread runs request(), this
    // thread polls the abort flag + connect budget; on either trigger
    // Select.cancel signals the blocked syscall (EINTR → error.Canceled).
    const cg = connect_guard.run(
        client.io,
        client,
        .POST,
        uri,
        .{
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = headers.items,
            .keep_alive = false,
        },
        std.meta.Child(@TypeOf(session)).abortCheckPub,
        @constCast(@ptrCast(session)),
    );
    var request = cg.request catch |err| {
        if (session.isAborted()) return .ok;
        if (cg.verdict == .timeout) {
            connect_budget_killed = true;
            store.put(err_buf, err_len, "connect phase exceeded the {d}s budget (unreachable gateway?)", .{@divTrunc(connect_guard.connect_budget_ms, 1000)});
        } else {
            store.put(err_buf, err_len, "connect failed: {s}", .{@errorName(err)});
        }
        return .transport_error;
    };
    requestIdentityEncoding(&request);
    // keep_alive=false promises a fresh connection per request — enforce it
    // from the moment the request exists. std only sets closing=true inside
    // receiveHead on success; a failure before head (watchdog shutdown during
    // connect/send/head, gateway reset) leaves closing=false and deinit
    // releases the SHUTDOWN socket back into the client's connection pool,
    // where every later request finds it and fails instantly (observed: one
    // 5-min idle timeout, then HttpError on every turn until restart).
    if (request.connection) |conn| conn.closing = true;
    defer request.deinit();

    // The guard may now shut the socket down on abort/timeout; a tripped
    // shutdown surfaces here as a transport error (retry loop takes over).
    if (request.connection) |conn| guard.fd = conn.stream_reader.stream.socket.handle;

    request.sendBodyComplete(@constCast(body)) catch |err| {
        if (session.isAborted()) return .ok;
        switch (guard.tripped()) {
            .aborted => {},
            .none => store.put(err_buf, err_len, "send failed: {s}", .{@errorName(err)}),
            .idle => store.put(err_buf, err_len, "no response before the idle timeout ({d}s) while sending the request", .{@divTrunc(stream_guard.idle_timeout_ms, 1000)}),
            .stalled => store.put(err_buf, err_len, "no response before the data timeout ({d}s) while sending the request", .{@divTrunc(stream_guard.data_timeout_ms, 1000)}),
        }
        return .transport_error;
    };
    var response = request.receiveHead(&[_]u8{}) catch |err| {
        // Server ignored `accept-encoding: identity` and compressed anyway;
        // std refuses to hand out the head. Same answer on every retry.
        if (err == error.HttpContentEncodingUnsupported) {
            store.put(err_buf, err_len, "server sent a compressed response despite accept-encoding: identity", .{});
            return .fatal_status;
        }
        if (session.isAborted()) return .ok;
        switch (guard.tripped()) {
            .aborted => {},
            .none => store.put(err_buf, err_len, "no response: {s}", .{@errorName(err)}),
            .idle => store.put(err_buf, err_len, "no response headers before the idle timeout ({d}s)", .{@divTrunc(stream_guard.idle_timeout_ms, 1000)}),
            .stalled => store.put(err_buf, err_len, "no response headers before the data timeout ({d}s)", .{@divTrunc(stream_guard.data_timeout_ms, 1000)}),
        }
        return .transport_error;
    };

    if (response.head.status != .ok) {
        // head.bytes is invalidated by consuming the body — capture the
        // retry hints BEFORE reading it (see openai.zig).
        const retry_hint = retryAfterMs(response.head.bytes) orelse 0;
        const should_retry = shouldRetryHeader(response.head.bytes);
        var rbuf: [4096]u8 = undefined;
        var reader = response.reader(&rbuf);
        var ebuf: [4096]u8 = undefined;
        const elen: usize = reader.readSliceShort(&ebuf) catch 0;
        const status = @as(u16, @intFromEnum(response.head.status));
        const shown = sanitizeErrorBody(ebuf[0..elen], &ebuf);
        if (err_buf) |eb| {
            const head = if (shown.len > 0) std.fmt.bufPrint(eb, "{d}: ", .{status}) catch "" else
                std.fmt.bufPrint(eb, "HTTP {d}", .{status}) catch "";
            const n = @min(shown.len, eb.len - head.len);
            @memcpy(eb[head.len..head.len + n], shown[0..n]);
            if (err_len) |len| len.* = head.len + n;
        }
        std.debug.print("error: HTTP {d}\n", .{status});
        if (shown.len > 0) std.debug.print("{s}\n", .{shown});
        noteRetryAfter(retry_hint);
        if (should_retry) |sr| {
            return if (sr) .retryable_status else .fatal_status;
        }
        return if (isRetryableStatus(status)) .retryable_status else .fatal_status;
    }

    var rbuf: [16384]u8 = undefined;
    var reader = response.reader(&rbuf);
    // Watchdog already running from before the request was sent (covers
    // connect + send + receiveHead + body). fd is refreshed per connection.
    const guard_active = guard.thread != null;
    if (guard_active) {
        if (request.connection) |conn| guard.fd = conn.stream_reader.stream.socket.handle;
    }
    // A clean end is [DONE] / a terminal SSE event; a connection that just
    // drops (EndOfStream/ReadFailed without either) is a TRANSPORT error —
    // returning .ok here made truncated responses look like success and the
    // agent turn silently died mid-task.
    var done_cleanly = false;
    var read_err_name: ?[]const u8 = null;
    while (!done_cleanly) {
        if (session.isAborted()) break;
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => {
                read_err_name = @errorName(err);
                break;
            },
            error.StreamTooLong => {
                reader.toss(reader.end - reader.seek);
                continue;
            },
        };
        if (guard_active) guard.noteAny(); // bytes arrived: reset byte-idle window
        const trimmed = std.mem.trim(u8, line, " \r\n");
        if (trimmed.len == 0) continue;
        if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
        const data = std.mem.trim(u8, trimmed["data:".len..], " \r\n");
        if (std.mem.eql(u8, data, "[DONE]")) {
            done_cleanly = true;
            break;
        }
        // Real payload line: reset the DATA-line window (blank lines and SSE
        // comments never reach here — a keep-alive-only stall cannot hide).
        if (guard_active) guard.noteData();
        ctx.parseSseData(data, session) catch continue;
    }
    // (guard.stop() runs via defer — one owner, no double-join)
    if (session.isAborted()) return .ok;
    if (!done_cleanly) {
        // Protocols without [DONE] (anthropic/google/responses) signal the
        // clean end via a terminal event the parser records on the provider.
        const CT = @typeInfo(@TypeOf(ctx)).pointer.child;
        if (@hasDecl(CT, "stream_done") and ctx.stream_done) return .ok;
        // Content streamed then the socket died (retryable continues a
        // partial answer — the provider layer declines when output already
        // streamed) vs nothing at all arrived.
        std.debug.print("error: SSE stream ended without a completion marker\n", .{});
        switch (guard.tripped()) {
            .stalled => {
                std.debug.print("error: SSE stream stalled for {d}s (no data lines; keep-alive bytes do not count) — aborting stream\n", .{@divTrunc(stream_guard.data_timeout_ms, 1000)});
                store.put(err_buf, err_len, "stream stalled: no data for {d}s (keep-alive heartbeats only)", .{@divTrunc(stream_guard.data_timeout_ms, 1000)});
            },
            .idle => {
                std.debug.print("error: SSE stream idle for {d}s (no bytes) — aborting stream\n", .{@divTrunc(stream_guard.idle_timeout_ms, 1000)});
                store.put(err_buf, err_len, "stream idle: no bytes for {d}s", .{@divTrunc(stream_guard.idle_timeout_ms, 1000)});
            },
            .aborted => {},
            .none => {
                if (read_err_name) |name| store.put(err_buf, err_len, "stream ended without a completion marker: {s}", .{name})
                else store.put(err_buf, err_len, "stream ended without a completion marker (connection dropped)", .{});
            },
        }
        return .transport_error;
    }
    return .ok;
}


test "formatDetail: trims, flattens newlines, caps length" {
    var buf: [512]u8 = undefined;
    // Multi-line JSON body → one line, no newlines (\n becomes one space,
    // the body's own indentation spaces are preserved).
    try std.testing.expectEqualStrings(
        "429: {\"type\":\"error\",   \"error\":{\"message\":\"rate limited\"}}",
        formatDetail("429: {\"type\":\"error\",\n  \"error\":{\"message\":\"rate limited\"}}\n", &buf, 300),
    );
    // Truncated at the cap.
    var long: [400]u8 = undefined;
    @memset(&long, 'x');
    const capped = formatDetail(long[0..], &buf, 300);
    try std.testing.expectEqual(@as(usize, 300), capped.len);
    // Empty / whitespace-only → empty.
    try std.testing.expectEqual(@as(usize, 0), formatDetail("", &buf, 300).len);
    try std.testing.expectEqual(@as(usize, 0), formatDetail("  \n \t ", &buf, 300).len);
    // Consecutive newlines collapse to a single space.
    try std.testing.expectEqualStrings("a b", formatDetail("a\n\n\nb", &buf, 300));
}

test "sanitizeErrorBody: text passes through, binary becomes a placeholder" {
    var buf: [256]u8 = undefined;
    // Plain JSON error: untouched.
    try std.testing.expectEqualStrings(
        "{\"error\":{\"message\":\"Invalid API key\"}}",
        sanitizeErrorBody("{\"error\":{\"message\":\"Invalid API key\"}}", &buf),
    );
    // UTF-8 (Chinese error message from a CN provider) is printable.
    try std.testing.expectEqualStrings("认证失败", sanitizeErrorBody("认证失败", &buf));
    // Stray C0 controls inside otherwise-text bodies are dropped.
    try std.testing.expectEqualStrings("error: ab", sanitizeErrorBody("error: a\x00\x01b", &buf));
    // Mostly-control garbage is binary even without a gzip magic.
    try std.testing.expect(std.mem.startsWith(u8, sanitizeErrorBody("\x00\x01\x02\x03", &buf), "<binary "));
    // A gzip body (magic 1f 8b, mostly non-printable) is replaced.
    const gz = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03" ++ "M" ++ "\x90" ++ "Nj" ++ "\x90" ++ "\x8e" ++ "Vm";
    const out = sanitizeErrorBody(gz, &buf);
    try std.testing.expect(std.mem.startsWith(u8, out, "<binary "));
    try std.testing.expect(std.mem.endsWith(u8, out, " bytes>"));
    // Empty stays empty (callers render the bare status then).
    try std.testing.expectEqual(@as(usize, 0), sanitizeErrorBody("", &buf).len);
}

test "formatDetail drops control characters from binary error bodies" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a b", formatDetail("a\x00\x1f b", &buf, 300));
}

// ---- retry-after / x-should-retry (pi provider-retry.js parity) ----

test "retryAfterMs: retry-after-ms wins, retry-after is seconds, junk ignored" {
    const h1 = "HTTP/1.1 429 Too Many Requests\r\nContent-Type: text/plain\r\nRetry-After: 7\r\n\r\n";
    try std.testing.expectEqual(@as(?i64, 7000), retryAfterMs(h1));
    const h2 = "HTTP/1.1 429\r\nretry-after: 3\r\nRetry-After-Ms: 1500\r\n\r\n";
    try std.testing.expectEqual(@as(?i64, 1500), retryAfterMs(h2));
    const h3 = "HTTP/1.1 503\r\nRetry-After: Wed, 21 Oct 2015 07:28:00 GMT\r\n\r\n";
    try std.testing.expectEqual(@as(?i64, null), retryAfterMs(h3)); // HTTP-date: no hint
    const h4 = "HTTP/1.1 503\r\nX-Request-Id: abc\r\n\r\n";
    try std.testing.expectEqual(@as(?i64, null), retryAfterMs(h4));
    const h5 = "HTTP/1.1 429\r\nRetry-After:  2.5\r\n\r\n"; // fractional: leading int
    try std.testing.expectEqual(@as(?i64, 2000), retryAfterMs(h5));
}

test "shouldRetryHeader: explicit verdict overrides the status table" {
    const t = "HTTP/1.1 400\r\nX-Should-Retry: TRUE\r\n\r\n";
    try std.testing.expectEqual(@as(?bool, true), shouldRetryHeader(t));
    const f = "HTTP/1.1 503\r\nx-should-retry: false\r\n\r\n";
    try std.testing.expectEqual(@as(?bool, false), shouldRetryHeader(f));
    const none = "HTTP/1.1 503\r\n\r\n";
    try std.testing.expectEqual(@as(?bool, null), shouldRetryHeader(none));
}

test "takeRetryAfterMs: handoff is consume-once and 0 means none" {
    noteRetryAfter(0);
    try std.testing.expectEqual(@as(?i64, null), takeRetryAfterMs());
    noteRetryAfter(2500);
    try std.testing.expectEqual(@as(?i64, 2500), takeRetryAfterMs());
    // Consumed: the next attempt starts clean.
    try std.testing.expectEqual(@as(?i64, null), takeRetryAfterMs());
}
