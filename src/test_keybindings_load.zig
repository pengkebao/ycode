const std = @import("std");
const testing = std.testing;
const keybindings = @import("ui/keybindings.zig");

test "load: invalid JSON -> defaults + load_error" {
    const io = testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const path = try std.fs.path.join(testing.allocator, &.{ root, "keybindings.json" });
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{ not valid json" });
    const lr = keybindings.Bindings.load(testing.allocator, io, root);
    if (lr.load_error == null) return error.ExpectedError;
    defer testing.allocator.free(lr.load_error.?);
    try testing.expect(lr.bindings.matches(.enter, .submit));
}

test "load: valid object -> no error, override applied" {
    const io = testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const path = try std.fs.path.join(testing.allocator, &.{ root, "keybindings.json" });
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{ \"submit\": \"ctrl+s\" }" });
    const lr = keybindings.Bindings.load(testing.allocator, io, root);
    try testing.expect(lr.load_error == null);
    try testing.expect(lr.bindings.matches(.{ .char = .{ .c = 's', .ctrl = true, .alt = false } }, .submit));
}

test "load: missing file -> defaults, no error" {
    const io = testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const lr = keybindings.Bindings.load(testing.allocator, io, root);
    try testing.expect(lr.load_error == null);
    try testing.expect(lr.bindings.matches(.enter, .submit));
}

test "load: non-object top level -> load_error" {
    const io = testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const path = try std.fs.path.join(testing.allocator, &.{ root, "keybindings.json" });
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "[1,2,3]" });
    const lr = keybindings.Bindings.load(testing.allocator, io, root);
    if (lr.load_error == null) return error.ExpectedError;
    defer testing.allocator.free(lr.load_error.?);
}

test "default: paste_clipboard is bound to ctrl+v (and alt+v on Windows)" {
    const b = keybindings.Bindings.default();
    const ctrl_v = keybindings.Key{ .char = .{ .c = 'v', .ctrl = true, .alt = false } };
    try testing.expect(b.matches(ctrl_v, .paste_clipboard));
    if (@import("builtin").os.tag == .windows) {
        // The Windows console reader turns Ctrl+V into byte 0x16, which
        // keys.zig parses back into ctrl+v — both bindings must be live.
        const alt_v = keybindings.Key{ .char = .{ .c = 'v', .ctrl = false, .alt = true } };
        try testing.expect(b.matches(alt_v, .paste_clipboard));
    }
}
