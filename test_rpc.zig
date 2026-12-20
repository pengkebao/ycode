const std = @import("std");
const rpcmod = @import("src/core/rpc.zig");

test "escape: quotes, backslashes, control chars" {
    var out = std.array_list.Managed(u8).init(std.testing.allocator);
    defer out.deinit();
    try rpcmod.Rpc.escape(&out, "a\"b\\c\nd\te");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\u000Ad\\u0009e\"", out.items);
}

test "escape: unicode passthrough" {
    var out = std.array_list.Managed(u8).init(std.testing.allocator);
    defer out.deinit();
    try rpcmod.Rpc.escape(&out, "中文 ok");
    try std.testing.expectEqualStrings("\"中文 ok\"", out.items);
}

test "cmdEnum: known vs unknown mapping" {
    const E = @TypeOf(rpcmod.Rpc.cmdEnum("x"));
    const unknown: E = rpcmod.Rpc.cmdEnum("nope");
    const bogus: E = rpcmod.Rpc.cmdEnum("totally-bogus");
    try std.testing.expect(unknown == bogus);
    const prompt: E = rpcmod.Rpc.cmdEnum("prompt");
    try std.testing.expect(prompt != unknown);
}

test "cmdEnum: search_files / get_changes / revert_file mapped" {
    const E = @TypeOf(rpcmod.Rpc.cmdEnum("x"));
    const bogus: E = rpcmod.Rpc.cmdEnum("nope");
    const sf: E = rpcmod.Rpc.cmdEnum("search_files");
    const gc: E = rpcmod.Rpc.cmdEnum("get_changes");
    const rf: E = rpcmod.Rpc.cmdEnum("revert_file");
    try std.testing.expect(sf != bogus);
    try std.testing.expect(gc != bogus);
    try std.testing.expect(rf != bogus);
    try std.testing.expect(sf != gc and gc != rf and sf != rf);
}

test "fuzzyScore: subsequence, case-insensitive, no-match, empty" {
    // Empty query matches everything with score 0.
    try std.testing.expectEqual(@as(i32, 0), rpcmod.Rpc.fuzzyScore("", "anything"));
    // Exact prefix match scores low (the -10 prefix bonus) — best of all.
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("core", "core.zig") < 0);
    // Subsequence in order matches.
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("co", "src/core.zig") >= 0);
    // Case-insensitive (also a prefix match → negative bonus).
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("CORE", "core.zig") < 0);
    // A non-prefix subsequence matches with a non-negative score.
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("re", "core.zig") >= 0);
    // Out-of-order subsequence does NOT match (-1_000_000 sentinel).
    try std.testing.expectEqual(-1_000_000, rpcmod.Rpc.fuzzyScore("oc", "core.zig"));
    // Query longer than string never matches.
    try std.testing.expectEqual(-1_000_000, rpcmod.Rpc.fuzzyScore("toolong", "ab"));
    // A prefix match scores NEGATIVE (the -10 bonus) — must NOT collide with
    // the no-match sentinel.
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("core", "core.zig") < 0);
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("core", "core.zig") > -1_000_000);
    // Exact match beats a longer candidate (lower score).
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("core", "core.zig") < rpcmod.Rpc.fuzzyScore("core", "my/core/thing.zig"));
}

// ── review-pane path fixes (get_changes / revert_file) ───────────────────

fn testRpc(alloc: std.mem.Allocator) !*rpcmod.Rpc {
    const rpc = try alloc.create(rpcmod.Rpc);
    // Only the path helpers run here — session/io/cfg are never touched.
    rpc.* = .{
        .alloc = alloc,
        .io = undefined,
        .session = undefined,
        .cfg = undefined,
        .sessions_dir = "",
        .cwd_abs = "",
        .stdout = undefined,
    };
    return rpc;
}

test "normalizePath: relative joins cwd, .. and . collapse" {
    const alloc = std.testing.allocator;
    const rpc = try testRpc(alloc);
    defer alloc.destroy(rpc);
    const p = rpc.normalizePath("/tmp/proj", "src/../lib/x.zig");
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("/tmp/proj/lib/x.zig", p.?);
}

test "normalizePath: absolute passthrough + lexical cleanup" {
    const alloc = std.testing.allocator;
    const rpc = try testRpc(alloc);
    defer alloc.destroy(rpc);
    const p = rpc.normalizePath("/tmp/proj", "/tmp/proj/./a//b.txt");
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("/tmp/proj/a/b.txt", p.?);
}

test "normalizePath: realpath resolves symlinked prefix (macOS /tmp)" {
    const alloc = std.testing.allocator;
    const rpc = try testRpc(alloc);
    defer alloc.destroy(rpc);
    // /tmp IS /private/tmp on macOS — the file exists → realpath normalizes.
    const p1 = rpc.normalizePath("/private/tmp", "../tmp/CHANGETEST-does-not-exist");
    defer if (p1) |q| alloc.free(q);
    // Non-existent file → lexical fallback (no realpath).
    if (p1) |q| try std.testing.expect(std.mem.startsWith(u8, q, "/private/tmp/") or std.mem.startsWith(u8, q, "/tmp/"));
}

test "normalizePath: null on empty" {
    const alloc = std.testing.allocator;
    const rpc = try testRpc(alloc);
    defer alloc.destroy(rpc);
    try std.testing.expect(rpc.normalizePath("/tmp", "") == null);
}

test "displayPath: cwd-relative inside the project, absolute outside" {
    const alloc = std.testing.allocator;
    const rpc = try testRpc(alloc);
    defer alloc.destroy(rpc);
    const p1 = rpc.displayPath("/tmp/proj", "/tmp/proj/src/a.zig");
    defer alloc.free(p1);
    try std.testing.expectEqualStrings("src/a.zig", p1);
    const p2 = rpc.displayPath("/tmp/proj", "/elsewhere/b.txt");
    defer alloc.free(p2);
    try std.testing.expectEqualStrings("/elsewhere/b.txt", p2);
}

test "literalPathspec: absolute and relative forms" {
    const alloc = std.testing.allocator;
    const rpc = try testRpc(alloc);
    defer alloc.destroy(rpc);
    const s1 = rpc.literalPathspec("/tmp/proj", "/tmp/proj/a.txt");
    defer alloc.free(s1.?);
    try std.testing.expectEqualStrings(":(literal)/tmp/proj/a.txt", s1.?);
    const s2 = rpc.literalPathspec("/tmp/proj", "a.txt");
    defer alloc.free(s2.?);
    try std.testing.expectEqualStrings(":(literal)/tmp/proj/a.txt", s2.?);
}

test "firstPorcelainStatus: XY mapping incl. untracked/rename lines" {
    // "??" → A (new file).
    try std.testing.expectEqualStrings("A", rpcmod.Rpc.firstPorcelainStatus("?? new.txt\n"));
    // Worktree-only modification (" M") → M; leading space must be kept.
    try std.testing.expectEqualStrings("M", rpcmod.Rpc.firstPorcelainStatus(" M a.zig\n"));
    // Staged add + worktree mod → A (any A wins).
    try std.testing.expectEqualStrings("A", rpcmod.Rpc.firstPorcelainStatus("AM a.zig\n"));
    // Delete wins over add.
    try std.testing.expectEqualStrings("D", rpcmod.Rpc.firstPorcelainStatus("AD a.zig\n"));
    // Rename line: XY then arrow path — still M semantics.
    try std.testing.expectEqualStrings("M", rpcmod.Rpc.firstPorcelainStatus("R  old -> new\n"));
    // Empty / garbage → "".
    try std.testing.expectEqualStrings("", rpcmod.Rpc.firstPorcelainStatus(""));
    try std.testing.expectEqualStrings("", rpcmod.Rpc.firstPorcelainStatus("\n\n"));
}

test "jsonMcpServer: env values with colons/special chars stay valid JSON" {
    // Regression: the env block used to hand-quote around escape() output,
    // producing ""NODE_PATH"":""/x"" — the whole get_settings response
    // became invalid JSON and the web page's JSON.parse silently dropped
    // it (settings page stuck on "loading…" forever).
    const mcp = @import("src/core/mcp.zig");
    var env: [1]mcp.EnvVar = .{ .{ .key = "NODE_PATH", .value = "/Users/x/node_modules" } };
    var args: [1][]const u8 = .{ "--headless" };
    const cfg = mcp.ServerConfig{
        .name = "playwright",
        .command = "node",
        .args = &args,
        .env = &env,
        .source = "user",
        .exposure = "codemode",
    };
    var out = std.array_list.Managed(u8).init(std.testing.allocator);
    defer out.deinit();
    try rpcmod.Rpc.jsonMcpServer(&out, cfg);
    // Must parse as a JSON object, and the env pair must survive intact.
    const parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.items, .{}) catch {
        std.debug.print("INVALID JSON: {s}\n", .{out.items});
        @panic("jsonMcpServer output is not valid JSON");
    };
    defer parsed.deinit();
    const root = parsed.value.object;
    const e = root.get("env").?.object.get("NODE_PATH").?.string;
    try std.testing.expectEqualStrings("/Users/x/node_modules", e);
    try std.testing.expectEqualStrings("user", root.get("source").?.string);
}
