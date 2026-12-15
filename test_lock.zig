//! SessionLock: one writer per session across TUI / RPC / GUI (issue #5).
const std = @import("std");
const lock = @import("src/core/session_lock.zig");
const platform = @import("src/platform.zig");

fn myPid() i64 {
    return @intCast(platform.pid());
}

test "lockPath: strips .jsonl and sits beside the session" {
    const p = try lock.lockPath(std.testing.allocator, "/home/u/.ycode/sessions/--proj--/2026-12-04T10-00_abcd.jsonl");
    defer std.testing.allocator.free(p);
    try std.testing.expectEqualStrings("/home/u/.ycode/sessions/--proj--/2026-12-04T10-00_abcd.lock", p);
}

test "acquire: fresh → acquired; file has pid/frontend/generation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/s.lock", .{tmp.sub_path});
    defer std.testing.allocator.free(path);

    const r = lock.acquireWithPid(std.testing.allocator, io, path, .gui, "mac", 4242);
    const l = r.acquired;
    var lk: lock.Lock = l;
    defer lk.deinit();
    try std.testing.expectEqual(@as(u64, 1), lk.generation);

    const body = try std.Io.Dir.cwd().readFileAlloc(io, path, std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"pid\":4242") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"frontend\":\"gui\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"takeover_generation\":1") != null);
}

test "acquire: held by a live FOREIGN pid → locked with the holder's identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/s.lock", .{tmp.sub_path});
    defer std.testing.allocator.free(path);

    // pid 1 (launchd/init) is always alive and never us — the real "another
    // process has this session" case. (Our OWN pid is special-cased as a
    // stale leftover, see the next test.)
    const foreign: i64 = 1;
    var first = lock.acquireWithPid(std.testing.allocator, io, path, .tui, "mac", foreign).acquired;
    const second = lock.acquireWithPid(std.testing.allocator, io, path, .gui, "mac", myPid());
    try std.testing.expect(second == .locked);
    const h = second.locked;
    try std.testing.expectEqual(foreign, h.pid);
    try std.testing.expectEqual(lock.Frontend.tui, h.frontend);
    lock.freeHolder(std.testing.allocator, h);
    first.deinit();
}

test "acquire: our OWN pid in the lock file → stale, re-acquired (not locked)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/s.lock", .{tmp.sub_path});
    defer std.testing.allocator.free(path);

    // Rpc.dropLock keeps the file (generation protection) after dropping
    // the handle. Re-selecting that session must re-acquire it: a process
    // cannot contend with itself. Before the own-pid rule this came back
    // .locked and the GUI showed the user's own session as read-only.
    var first = lock.acquireWithPid(std.testing.allocator, io, path, .gui, "zpi", myPid()).acquired;
    first.held = false; // dropLock semantics: release the handle, keep the file
    first.deinit();
    const again = lock.acquireWithPid(std.testing.allocator, io, path, .gui, "zpi", myPid());
    try std.testing.expect(again == .acquired);
    var second = again.acquired;
    defer second.deinit();
    try std.testing.expectEqual(@as(u64, 1), second.generation);
}

test "acquire: held by a dead pid → stale lock reclaimed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/s.lock", .{tmp.sub_path});
    defer std.testing.allocator.free(path);

    // pid 2_000_000_000 does not exist.
    var first = lock.acquireWithPid(std.testing.allocator, io, path, .tui, "mac", 2_000_000_000).acquired;
    // Release the handle but leave the file: simulate a crashed owner.
    first.held = false;
    first.deinit();
    // File still exists with the dead pid.
    const r = lock.acquireWithPid(std.testing.allocator, io, path, .gui, "mac", myPid());
    try std.testing.expect(r == .acquired);
    var lk = r.acquired;
    defer lk.deinit();
}

test "takeover: bumps generation; the old owner sees .lost" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/s.lock", .{tmp.sub_path});
    defer std.testing.allocator.free(path);

    var a = lock.acquireWithPid(std.testing.allocator, io, path, .tui, "mac", myPid()).acquired;
    defer a.deinit();
    try std.testing.expectEqual(lock.OwnState.ok, a.checkOwnGeneration());

    var b = try lock.takeoverWithPid(std.testing.allocator, io, path, .gui, "mac", myPid());
    defer b.deinit();
    try std.testing.expectEqual(@as(u64, 2), b.generation);
    // The old owner now detects the takeover.
    try std.testing.expectEqual(lock.OwnState.lost, a.checkOwnGeneration());
    try std.testing.expectEqual(lock.OwnState.ok, b.checkOwnGeneration());
    a.held = false; // a must not delete b's file on deinit
}

test "release deletes the file; checkOwnGeneration then reports .gone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/s.lock", .{tmp.sub_path});
    defer std.testing.allocator.free(path);
    var a = lock.acquireWithPid(std.testing.allocator, io, path, .gui, "mac", myPid()).acquired;
    a.release();
    try std.testing.expectEqual(lock.OwnState.gone, a.checkOwnGeneration());
    a.deinit();
}

test "acquire in a missing directory → no_lock_dir (never blocks zpi)" {
    const io = std.testing.io;
    const r = lock.acquireWithPid(std.testing.allocator, io, "/nonexistent/zpi/locktest/s.lock", .gui, "mac", 1);
    try std.testing.expect(r == .no_lock_dir);
}

test "garbage lock file is treated as stale and replaced" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/s.lock", .{tmp.sub_path});
    defer std.testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "not json at all" });
    const r = lock.acquireWithPid(std.testing.allocator, io, path, .gui, "mac", myPid());
    try std.testing.expect(r == .acquired);
    var lk = r.acquired;
    defer lk.deinit();
}

test "formatIso renders a UTC timestamp" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", lock.formatIso(0, &buf));
    try std.testing.expectEqualStrings("2026-12-04T08:00:00.500Z", lock.formatIso(1796371200500, &buf));
}
