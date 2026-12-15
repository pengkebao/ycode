//! `tuiMode` settings: auto (default) | regular | fullscreen — parsing and
//! round-trip (issue #2). The auto→regular/fullscreen decision itself lives
//! in terminal_probe (see src/ui/terminal_probe.zig tests).
const std = @import("std");
const config = @import("src/core/config.zig");

fn writeSettings(io: std.Io, body: []const u8) !std.testing.TmpDir {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".ycode");
    try tmp.dir.writeFile(io, .{ .sub_path = ".ycode/settings.json", .data = body });
    return tmp;
}

fn loadFrom(io: std.Io, tmp: *std.testing.TmpDir, alloc: std.mem.Allocator) !config.TuiMode {
    var cfg = config.Config{ .base_dir = "", .models = .init(alloc), .special_models = .init(alloc), .permission = config.permissions.Config.init(alloc) };
    defer cfg.deinit(alloc);
    const cwd = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer alloc.free(cwd);
    try cfg.loadProjectSettings(alloc, io, cwd);
    return cfg.tui_mode;
}

test "tuiMode: default is auto" {
    try std.testing.expectEqual(config.TuiMode.auto, (config.Config{ .base_dir = "", .models = .init(std.testing.allocator), .special_models = .init(std.testing.allocator), .permission = config.permissions.Config.init(std.testing.allocator) }).tui_mode);
}

test "tuiMode: settings.json accepts auto / regular / fullscreen" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    {
        var tmp = try writeSettings(io, "{\"tuiMode\":\"auto\"}");
        defer tmp.cleanup();
        try std.testing.expectEqual(config.TuiMode.auto, try loadFrom(io, &tmp, a));
    }
    {
        var tmp = try writeSettings(io, "{\"tuiMode\":\"regular\"}");
        defer tmp.cleanup();
        try std.testing.expectEqual(config.TuiMode.regular, try loadFrom(io, &tmp, a));
    }
    {
        var tmp = try writeSettings(io, "{\"tuiMode\":\"fullscreen\"}");
        defer tmp.cleanup();
        try std.testing.expectEqual(config.TuiMode.fullscreen, try loadFrom(io, &tmp, a));
    }
}

test "tuiMode: an unknown value leaves the default (auto) in place" {
    const io = std.testing.io;
    var tmp = try writeSettings(io, "{\"tuiMode\":\"sideways\"}");
    defer tmp.cleanup();
    try std.testing.expectEqual(config.TuiMode.auto, try loadFrom(io, &tmp, std.testing.allocator));
}

test "tuiMode: a file without the key leaves auto" {
    const io = std.testing.io;
    var tmp = try writeSettings(io, "{\"quietStartup\":true}");
    defer tmp.cleanup();
    try std.testing.expectEqual(config.TuiMode.auto, try loadFrom(io, &tmp, std.testing.allocator));
}
