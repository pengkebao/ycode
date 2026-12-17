//! Temporary diagnostics: YCODE_TTY_LOG=<path> appends every tty read/write
//! with a monotonic timestamp. Delete once the CPR-leak hunt is done.

const std = @import("std");

var enabled: bool = false;
var path_buf: [512]u8 = undefined;
var path_len: usize = 0;
var start_ms: i64 = 0;
var mutex: std.Io.Mutex = .init;

pub fn configure(path: ?[]const u8) void {
    if (path) |p| {
        if (p.len == 0 or p.len > path_buf.len) return;
        @memcpy(path_buf[0..p.len], p);
        path_len = p.len;
        enabled = true;
    }
}

pub fn log(io: std.Io, kind: []const u8, data: []const u8) void {
    if (!enabled) return;
    mutex.lock(io) catch {};
    defer mutex.unlock(io);
    const t = std.Io.Clock.real.now(io);
    // Append at the file end (0.17 File has no seek; use positional write).
    var f = std.Io.Dir.cwd().createFile(io, path_buf[0..path_len], .{ .truncate = false }) catch return;
    defer f.close(io);
    const st = f.stat(io) catch return;
    var line_buf: [1024]u8 = undefined;
    var fw: std.Io.Writer = .fixed(&line_buf);
    const rel_ms = if (start_ms == 0) blk: {
        start_ms = @intCast(@divTrunc(t.nanoseconds, std.time.ns_per_ms));
        break :blk 0;
    } else @divTrunc(t.nanoseconds, std.time.ns_per_ms) - start_ms;
    fw.print("{d:>6}ms {s} len={d} ", .{ rel_ms, kind, data.len }) catch return;
    for (data, 0..) |b, i| {
        if (i > 64) {
            fw.print("…", .{}) catch return;
            break;
        }
        if (b >= 0x20 and b < 0x7f) fw.print("{c}", .{b}) catch return
        else fw.print("\\x{x:0>2}", .{b}) catch return;
    }
    fw.print("\n", .{}) catch return;
    f.writePositionalAll(io, fw.buffered(), st.size) catch return;
}
