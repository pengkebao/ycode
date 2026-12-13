//! Test root for the MCP client (core/mcp.zig). Lives at the src/ level so
//! it can import core/ and tools/.
const std = @import("std");
const mcp = @import("core/mcp.zig");

test {
    std.testing.refAllDecls(mcp);
}

test "mcp: connectDeadlineMs uses mcp.json timeout, pi default 60 s" {
    try std.testing.expectEqual(@as(u64, 60_000), mcp.connectDeadlineMs(null));
    try std.testing.expectEqual(@as(u64, 5_000), mcp.connectDeadlineMs(5));
    try std.testing.expectEqual(@as(u64, 120_000), mcp.connectDeadlineMs(120));
}

fn entry(alloc: std.mem.Allocator, name: []const u8, json: []const u8) !mcp.ServerConfig {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    return mcp.parseEntry(alloc, name, parsed.value, "user");
}

test "mcp: parseEntry reads timeout (integer, float, absent, invalid)" {
    const alloc = std.testing.allocator;
    // integer seconds
    var cfg = try entry(alloc, "a", "{\"command\":\"node\",\"timeout\":15}");
    try std.testing.expectEqual(@as(?u32, 15), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
    // float seconds
    cfg = try entry(alloc, "b", "{\"command\":\"node\",\"timeout\":2.5}");
    try std.testing.expectEqual(@as(?u32, 2), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
    // absent -> null (pi default 60 applies)
    cfg = try entry(alloc, "c", "{\"command\":\"node\"}");
    try std.testing.expectEqual(@as(?u32, null), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
    // non-positive / non-numeric -> ignored
    cfg = try entry(alloc, "d", "{\"command\":\"node\",\"timeout\":0}");
    try std.testing.expectEqual(@as(?u32, null), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
    cfg = try entry(alloc, "e", "{\"command\":\"node\",\"timeout\":\"60\"}");
    try std.testing.expectEqual(@as(?u32, null), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
}
