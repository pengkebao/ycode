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
