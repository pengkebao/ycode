//! Tests for the background cache warmer (agent.CacheWarmer). The scheduler's
//! no-op paths are exercised here — they return before spawning a thread, so
//! they are safe off the main thread and don't touch a live provider. The live
//! warm path is covered by the pure economics tests in test_cache_warming.zig.
const std = @import("std");
const agent = @import("core/agent.zig");
const config = @import("core/config.zig");
const aiprovider = @import("ai/provider.zig");
const tools = @import("tools/registry.zig");

fn makeModel(alloc: std.mem.Allocator, pc_short: ?u32, cost_in: ?f64, cost_cr: ?f64, cost_cw: ?f64) !config.Config.Model {
    return .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-model"),
        .name = try alloc.dupe(u8, "Test Model"),
        .base_url = try alloc.dupe(u8, "http://127.0.0.1:1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
        .prompt_cache_short_s = pc_short,
        .cost_input = cost_in,
        .cost_cache_read = cost_cr,
        .cost_cache_write = cost_cw,
    };
}

fn freeModel(alloc: std.mem.Allocator, m: config.Config.Model) void {
    alloc.free(m.provider);
    alloc.free(m.id);
    alloc.free(m.name);
    alloc.free(m.base_url);
    alloc.free(m.api_key);
    alloc.free(m.api);
}

/// Heap-allocate a Registry + Session so both outlive this helper. The session
/// owns the provider (released by deinit); the caller must call deinit().
const Ctx = struct {
    reg: *tools.Registry,
    session: *agent.Session,
    alloc: std.mem.Allocator,

    fn deinit(self: *Ctx) void {
        self.session.deinit();
        self.alloc.destroy(self.session);
        self.reg.deinit();
        self.alloc.destroy(self.reg);
    }
};

fn makeCtx(alloc: std.mem.Allocator, m: *const config.Config.Model) !Ctx {
    const reg = alloc.create(tools.Registry) catch return error.OutOfMemory;
    reg.* = tools.Registry.init(alloc);
    const io = std.Io.Threaded.global_single_threaded.io();
    const prov = aiprovider.buildFromModel(alloc, io, m) catch |e| {
        alloc.destroy(reg);
        return e;
    };
    const session = alloc.create(agent.Session) catch {
        prov.deinit();
        alloc.destroy(reg);
        return error.OutOfMemory;
    };
    session.* = agent.Session.init(alloc, io, m, reg, prov, "system") catch {
        prov.deinit();
        alloc.destroy(session);
        alloc.destroy(reg);
        return error.OutOfMemory;
    };
    return .{ .reg = reg, .session = session, .alloc = alloc };
}

test "start: no-op when mode is off" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, 300, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    c.session.cache_warm_mode = .off;
    c.session.cache_warmer.start(c.session, 1_000_000, "[]");
    try std.testing.expect(!c.session.cache_warmer.isRunning());
}

test "start: no-op when the model has no cache lifetime" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, null, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    c.session.cache_warm_mode = .idle;
    c.session.cache_warmer.start(c.session, 1_000_000, "[]");
    try std.testing.expect(!c.session.cache_warmer.isRunning());
}

test "start: no-op when economics say stop (no prompt tokens)" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, 300, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    c.session.cache_warm_mode = .idle;
    // prompt_tokens = 0 → economics unavailable → stop.
    c.session.cache_warmer.start(c.session, 0, "[]");
    try std.testing.expect(!c.session.cache_warmer.isRunning());
}

test "start: no-op when economics say stop (tiny prompt)" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, 300, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    c.session.cache_warm_mode = .idle;
    // 100 tokens: expected savings far below the $0.05 threshold → stop.
    c.session.cache_warmer.start(c.session, 100, "[]");
    try std.testing.expect(!c.session.cache_warmer.isRunning());
}

test "scheduler control methods are safe on an inactive warmer" {
    var w = agent.CacheWarmer.inactive();
    try std.testing.expect(!w.isRunning());
    w.onAgentSettled(.idle);
    w.onAgentSettled(.streaming);
    w.onModeChanged(.off);
    w.stop();
    w.join();
    try std.testing.expect(!w.isRunning());
    try std.testing.expect(w.lastPromptTokens() == 0);
}

// ---- retry countdown (Session.retryBegin/retryView, read by the TUI border) ----

test "retry countdown: publish, read back, clear" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, 300, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    const s = c.session;
    // Idle: no retry in progress.
    try std.testing.expect(s.retryView() == null);
    // Publish attempt 2 of 3, ending in 4 s, with a reason.
    s.retryBegin(2, 3, 10_000, "HttpError: stream stalled: no data for 5s");
    const rv = s.retryView() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 2), rv.attempt);
    try std.testing.expectEqual(@as(u32, 3), rv.max);
    try std.testing.expectEqual(@as(i64, 10_000), rv.deadline_ms);
    try std.testing.expectEqualStrings("HttpError: stream stalled: no data for 5s", rv.reason);
    // Overwrite with the next attempt: the reader sees the new values.
    s.retryBegin(3, 3, 20_000, "empty response");
    const rv2 = s.retryView() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 3), rv2.attempt);
    try std.testing.expectEqual(@as(i64, 20_000), rv2.deadline_ms);
    try std.testing.expectEqualStrings("empty response", rv2.reason);
    s.retryEnd();
    try std.testing.expect(s.retryView() == null);
}

test "retry countdown: reason is truncated into the fixed buffer, never overruns" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, 300, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    const s = c.session;
    var long_buf: [500]u8 = undefined;
    @memset(&long_buf, 'x');
    const long: []const u8 = &long_buf;
    s.retryBegin(1, 3, 0, long);
    const rv = s.retryView() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, s.retry_reason_buf.len), rv.reason.len);
    // A shorter reason after a longer one is not polluted by the tail.
    s.retryBegin(1, 3, 0, "short");
    try std.testing.expectEqualStrings("short", s.retryView().?.reason);
    s.retryEnd();
}

test "retry countdown: attempt/max survive the 16-bit packing at the edges" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, 300, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    const s = c.session;
    s.retryBegin(65535, 65535, -5, "neg deadline");
    const rv = s.retryView() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 65535), rv.attempt);
    try std.testing.expectEqual(@as(u32, 65535), rv.max);
    try std.testing.expectEqual(@as(i64, -5), rv.deadline_ms);
    s.retryEnd();
}

// ---- settings.retry (pi RetrySettingsSchema parity) ----

test "RetrySettings.agentDelayMs: 2s/4s/8s by default, capped by maxAgentDelayMs" {
    const d = config.RetrySettings{};
    try std.testing.expectEqual(@as(i64, 2000), d.agentDelayMs(1));
    try std.testing.expectEqual(@as(i64, 4000), d.agentDelayMs(2));
    try std.testing.expectEqual(@as(i64, 8000), d.agentDelayMs(3));
    // attempt 0 is treated as 1 (1-based contract).
    try std.testing.expectEqual(@as(i64, 2000), d.agentDelayMs(0));
    // Cap: base 2 s, attempt 10 → 1024 s raw, clamped to 60 s.
    try std.testing.expectEqual(@as(i64, 60_000), d.agentDelayMs(10));
    // Custom base / cap.
    var c = config.RetrySettings{ .base_delay_ms = 500, .max_agent_delay_ms = 3000 };
    try std.testing.expectEqual(@as(i64, 500), c.agentDelayMs(1));
    try std.testing.expectEqual(@as(i64, 3000), c.agentDelayMs(5));
    // A huge attempt index must not overflow the shift.
    try std.testing.expectEqual(@as(i64, 3000), c.agentDelayMs(1000));
}

test "settings.retry: the session reads enabled/maxRetries live" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, 300, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    // Default = pi's.
    try std.testing.expect(c.session.retry_cfg.enabled);
    try std.testing.expectEqual(@as(u32, 3), c.session.retry_cfg.max_retries);
    // Settings-panel toggle: "off" then "1" — the same field the TUI writes.
    c.session.retry_cfg = .{ .enabled = false };
    try std.testing.expect(!c.session.retry_cfg.enabled);
    c.session.retry_cfg = .{ .enabled = true, .max_retries = 1 };
    try std.testing.expectEqual(@as(u32, 1), c.session.retry_cfg.max_retries);
    // Provider-layer knobs are process globals; round-trip them.
    const old_n = aiprovider.sse_settings.provider_max_retries;
    const old_cap = aiprovider.sse_settings.max_server_retry_ms;
    defer {
        aiprovider.sse_settings.provider_max_retries = old_n;
        aiprovider.sse_settings.max_server_retry_ms = old_cap;
    }
    aiprovider.sse_settings.provider_max_retries = 5;
    aiprovider.sse_settings.max_server_retry_ms = 0;
    try std.testing.expectEqual(@as(usize, 5), aiprovider.sse_settings.provider_max_retries);
    try std.testing.expectEqual(@as(i64, 0), aiprovider.sse_settings.max_server_retry_ms);
}

test "retry policy: pi's two-table classification drives the agent retry decision" {
    const gpa = std.testing.allocator;
    const m = try makeModel(gpa, 300, 3, 0.3, 3.75);
    defer freeModel(gpa, m);
    var c = try makeCtx(gpa, &m);
    defer c.deinit();
    // HttpError is judged by its TEXT (pi _isRetryableError): overload retries.
    try std.testing.expect(agent.Session.isRetryableTransportError(error.HttpError, "HTTP 529: overloaded_error"));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.HttpError, "429: rate limit exceeded"));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.HttpError, "stream stalled: no data for 5s"));
    // ...while quota / billing / plan exhaustion does not.
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.HttpError, "429: quota exceeded"));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.HttpError, "HTTP 401: Unauthorized"));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.HttpError, "429: {\"error\":{\"code\":\"1310\"}}"));
    // Bare transport errors keep the allowlist (no text to judge).
    try std.testing.expect(agent.Session.isRetryableTransportError(error.ConnectionRefused, ""));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.EndOfStream, ""));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.OutOfMemory, ""));
}
