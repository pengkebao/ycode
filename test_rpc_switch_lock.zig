//! Regression: switching into a LOCKED session must not double-free the
//! holder's identity strings.
//!
//! Observed (zpi gui abort, "pointer being freed was not allocated"):
//! clicking a session that another live process held went through
//! cmdSwitchSession's `.locked` branch, which stored the Holder in
//! rpc.lock_holder AND then freeHolder()'d the same strings. The next
//! switch into a locked session (or Rpc teardown) freed them again →
//! malloc abort, the whole gui process died. "Click a few sessions and it
//! crashes" = the second locked click.
const std = @import("std");
const agent = @import("src/core/agent.zig");
const config = @import("src/core/config.zig");
const rpcmod = @import("src/core/rpc.zig");
const ss = @import("src/core/session_store.zig");
const sl = @import("src/core/session_lock.zig");
const tools = @import("src/tools/registry.zig");
const aiprovider = @import("src/ai/provider.zig");
const platform = @import("src/platform.zig");

fn myPid() i64 {
    return @intCast(platform.pid());
}

fn makeModel(alloc: std.mem.Allocator) !config.Config.Model {
    return .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
}

fn freeModel(alloc: std.mem.Allocator, m: *const config.Config.Model) void {
    alloc.free(m.provider);
    alloc.free(m.id);
    alloc.free(m.name);
    alloc.free(m.base_url);
    alloc.free(m.api_key);
    alloc.free(m.api);
}

/// A real session file with one user message so Store.open succeeds.
fn writeSession(io: std.Io, path: []const u8, cwd: []const u8, id: []const u8) !void {
    const line = try std.fmt.allocPrint(std.testing.allocator,
        "{{\"type\":\"session\",\"version\":3,\"id\":\"{s}\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"{s}\"}}\n" ++
            "{{\"type\":\"message\",\"id\":\"aaaa0001\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{{\"role\":\"user\",\"content\":\"hi\"}}}}\n",
        .{ id, cwd });
    defer std.testing.allocator.free(line);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = line });
}

test "switch_session into a locked session twice does not double-free the holder" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const sess_dir = try std.fmt.allocPrint(alloc, "{s}/sessions", .{root});
    defer alloc.free(sess_dir);
    try std.Io.Dir.cwd().createDirPath(io, sess_dir);

    // Session A: free. Session B: held by OUR pid (alive → acquire returns
    // .locked, exactly the GUI clicking into the TUI's open session).
    const path_a = try std.fmt.allocPrint(alloc, "{s}/a.jsonl", .{sess_dir});
    defer alloc.free(path_a);
    const path_b = try std.fmt.allocPrint(alloc, "{s}/b.jsonl", .{sess_dir});
    defer alloc.free(path_b);
    try writeSession(io, path_a, root, "aaaaaaaa-0000-0000-0000-000000000001");
    try writeSession(io, path_b, root, "bbbbbbbb-0000-0000-0000-000000000002");
    const lock_b = try sl.lockPath(alloc, path_b);
    defer alloc.free(lock_b);
    // Held by a DIFFERENT live process. pid 1 (launchd/init) always exists
    // and is never us — the real "TUI has this session open" case. (Using
    // our own pid here would hit acquire's own-pid-is-stale rule, which is
    // exactly what lets a user re-select a session they had open.)
    const foreign_pid: i64 = 1;
    var foreign = sl.acquireWithPid(alloc, io, lock_b, .tui, "mac", foreign_pid).acquired;
    defer foreign.deinit();

    var model = try makeModel(alloc);
    defer freeModel(alloc, &model);
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    defer registry.deinit();
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    // Order mirrors main.zig: the store outlives nothing — release it
    // BEFORE the session (Session.deinit itself doesn't own the store).
    defer if (session.store) |st| st.deinit();
    defer session.deinit();
    var cfg = config.Config{ .base_dir = @constCast(root), .models = .init(alloc), .special_models = .init(alloc), .permission = config.permissions.Config.init(alloc) };
    var rpc = rpcmod.Rpc.init(alloc, io, &session, &cfg, sess_dir, root, std.Io.File.stdout());
    defer rpc.deinit();
    rpc.lock_pid = myPid();

    // Boot on A (acquired), then click B (locked) TWICE, then back to A.
    // Each switch must answer and leave the Rpc in a consistent state; with
    // the double free the second click (or the deferred deinit) aborts.
    const seq = [_][]const u8{ path_a, path_b, path_b, path_a, path_b };
    for (seq) |p| {
        const job = rpcmod.Rpc.Job{ .type = "switch_session", .name = p };
        try rpc.cmdSwitchSession(&job);
        try std.testing.expect(session.store != null);
        try std.testing.expectEqualStrings(std.fs.path.basename(p), std.fs.path.basename(session.store.?.path));
        // A is ours (acquired); B is held by pid 1 (locked, read-only,
        // holder remembered for re-reporting).
        if (std.mem.eql(u8, std.fs.path.basename(p), "b.jsonl")) {
            try std.testing.expect(rpc.lock_holder != null);
            try std.testing.expectEqual(foreign_pid, rpc.lock_holder.?.pid);
            try std.testing.expect(rpc.lock == null);
        } else {
            try std.testing.expect(rpc.lock_holder == null);
            try std.testing.expect(rpc.lock != null);
        }
    }
}

// pi replays a session's recorded model_change / thinking_level_change on
// resume. The GUI's switch_session used to skip that, so the model stayed
// at whatever was selected before the switch (the user: "模型没有随历史
// 会话切换"). Session file B records model "b-id"; after switching into B
// the live session must use b-id, and get_state must advertise it.
test "switch_session applies the model recorded in the session file" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const sess_dir = try std.fmt.allocPrint(alloc, "{s}/sessions", .{root});
    defer alloc.free(sess_dir);
    try std.Io.Dir.cwd().createDirPath(io, sess_dir);

    const path_a = try std.fmt.allocPrint(alloc, "{s}/a.jsonl", .{sess_dir});
    defer alloc.free(path_a);
    const path_b = try std.fmt.allocPrint(alloc, "{s}/b.jsonl", .{sess_dir});
    defer alloc.free(path_b);
    try writeSession(io, path_a, root, "aaaaaaaa-0000-0000-0000-000000000001");
    // B: header + a model_change entry on the branch (ids/parentId as the
    // store writes them; parent is the header-less root, i.e. null).
    const line_b = try std.fmt.allocPrint(alloc,
        "{{\"type\":\"session\",\"version\":3,\"id\":\"{s}\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"{s}\"}}\n" ++
            "{{\"type\":\"model_change\",\"id\":\"bbbb0001\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"provider\":\"test\",\"modelId\":\"b-id\"}}\n",
        .{ "bbbbbbbb-0000-0000-0000-000000000002", root });
    defer alloc.free(line_b);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path_b, .data = line_b });

    var model_a = try makeModel(alloc);
    defer freeModel(alloc, &model_a);
    var model_b = try makeModel(alloc);
    defer freeModel(alloc, &model_b);
    alloc.free(model_b.id);
    model_b.id = try alloc.dupe(u8, "b-id");
    alloc.free(model_b.name);
    model_b.name = try alloc.dupe(u8, "model-b");

    const provider = try aiprovider.buildFromModel(alloc, io, &model_a);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    defer registry.deinit();
    var session = try agent.Session.init(alloc, io, &model_a, &registry, provider, "test");
    defer if (session.store) |st| st.deinit();
    defer session.deinit();
    var cfg = config.Config{ .base_dir = @constCast(root), .models = .init(alloc), .special_models = .init(alloc), .permission = config.permissions.Config.init(alloc) };
    try cfg.models.append(model_a);
    try cfg.models.append(model_b);
    defer cfg.models.deinit();
    var rpc = rpcmod.Rpc.init(alloc, io, &session, &cfg, sess_dir, root, std.Io.File.stdout());
    defer rpc.deinit();

    try std.testing.expectEqualStrings("test-id", session.model.id);
    const job = rpcmod.Rpc.Job{ .type = "switch_session", .name = path_b };
    try rpc.cmdSwitchSession(&job);
    try std.testing.expectEqualStrings("b-id", session.model.id);
    try std.testing.expectEqualStrings("test", session.model.provider);
}
