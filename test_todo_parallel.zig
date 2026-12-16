//! Regression: one assistant message can carry SEVERAL todo calls, and the
//! parallel tool executor runs every non-first call on a worker thread.
//! todo's process-wide list had NO lock — two concurrent add() calls raced
//! the same ArrayList (realloc while the other thread rendered/freed the
//! old buffer), corrupted the heap and crashed the app (spinner malloc
//! hitting a smashed freelist; symptom: "0. [ ]" empty rows in the render).
//! The list is now mutated under one process-wide mutex; this test drives
//! the real executeTodo from multiple threads and requires every add to
//! land with intact text and no "0. [ ]" ghost rows.
const std = @import("std");
const tools = @import("src/tools/registry.zig");
const todo = @import("src/tools/todo.zig");

const Worker = struct {
    id: usize,
    count: usize,
    errs: usize = 0,
};

fn workerMain(w: *Worker, io: std.Io, alloc: std.mem.Allocator, cwd: []const u8) void {
    var args_buf: [128]u8 = undefined;
    var marker_buf: [64]u8 = undefined;
    for (0..w.count) |i| {
        const args = std.fmt.bufPrint(&args_buf, "{{\"action\":\"add\",\"text\":\"w{d}-item-{d}\"}}", .{ w.id, i }) catch return;
        var ctx = tools.ExecutionContext{
            .alloc = alloc,
            .io = io,
            .cwd = cwd,
        };
        _ = &ctx;
        const res = todo.executeTodo(undefined, args, &ctx);
        defer alloc.free(@constCast(res.content));
        const marker = std.fmt.bufPrint(&marker_buf, "w{d}-item-{d}", .{ w.id, i }) catch return;
        if (std.mem.indexOf(u8, res.content, marker) == null) w.errs += 1;
    }
}

fn runAction(alloc: std.mem.Allocator, io: std.Io, action: []const u8) []const u8 {
    var args_buf: [64]u8 = undefined;
    const args = std.fmt.bufPrint(&args_buf, "{{\"action\":\"{s}\"}}", .{action}) catch return "";
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = io, .cwd = "/" };
    _ = &ctx;
    const res = todo.executeTodo(undefined, args, &ctx);
    return res.content;
}

test "parallel todo adds all land with unique ids and intact text" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    const c1 = runAction(alloc, io, "clear");
    alloc.free(@constCast(c1));

    var w1 = Worker{ .id = 1, .count = 100 };
    var w2 = Worker{ .id = 2, .count = 100 };
    var w3 = Worker{ .id = 3, .count = 100 };
    const t1 = try std.Thread.spawn(.{}, workerMain, .{ &w1, io, alloc, "/" });
    const t2 = try std.Thread.spawn(.{}, workerMain, .{ &w2, io, alloc, "/" });
    const t3 = try std.Thread.spawn(.{}, workerMain, .{ &w3, io, alloc, "/" });
    t1.join();
    t2.join();
    t3.join();

    try std.testing.expectEqual(@as(usize, 0), w1.errs);
    try std.testing.expectEqual(@as(usize, 0), w2.errs);
    try std.testing.expectEqual(@as(usize, 0), w3.errs);

    // Every add landed: exactly 300 items, and no ghost "0. [ ]" rows
    // (the racy build produced id=0 empty-text rows).
    const list = runAction(alloc, io, "list");
    defer alloc.free(@constCast(list));
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |l| {
        if (std.mem.indexOfScalar(u8, l, '[') != null) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 300), count);
    // Ghost rows are "0. [ ]" AT LINE START (the racy build rendered
    // zero-id empty-text entries); "280. [ ]" contains the substring, so
    // anchor to line starts.
    var ghost = false;
    var glines = std.mem.splitScalar(u8, list, '\n');
    while (glines.next()) |gl| {
        if (std.mem.startsWith(u8, gl, "0. [ ]")) ghost = true;
    }
    try std.testing.expect(!ghost);

    const c2 = runAction(alloc, io, "clear");
    alloc.free(@constCast(c2));
}
