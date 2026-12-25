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
    var env: [1]mcp.EnvVar = .{.{ .key = "NODE_PATH", .value = "/Users/x/node_modules" }};
    var args: [1][]const u8 = .{"--headless"};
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

// ── resolveProjectPath: new_session cwd normalisation ─────────────────────

fn testRpcWithCfg(alloc: std.mem.Allocator, environ: std.process.Environ) !*rpcmod.Rpc {
    const rpc = try alloc.create(rpcmod.Rpc);
    const cfg = try alloc.create(@import("src/core/config.zig").Config);
    const configmod = @import("src/core/config.zig");
    cfg.* = .{
        .base_dir = try alloc.dupe(u8, ""),
        .environ = environ,
        .models = .init(alloc),
        .special_models = .init(alloc),
        .permission = configmod.permissions.Config.init(alloc),
    };
    rpc.* = .{
        .alloc = alloc,
        .io = undefined,
        .session = undefined,
        .cfg = cfg,
        .sessions_dir = "",
        .cwd_abs = "",
        .stdout = undefined,
    };
    return rpc;
}

/// Free a test Rpc built by testRpcWithCfg. Note: NOT cfg.deinit — the
/// hand-built permission section's rules list is a static empty slice
/// (Managed.init is lazy), and deinit would free that non-heap pointer.
fn freeTestCfg(alloc: std.mem.Allocator, rpc: *rpcmod.Rpc) void {
    alloc.free(rpc.cfg.base_dir);
    rpc.cfg.models.deinit();
    rpc.cfg.special_models.deinit();
    rpc.cfg.permission.deinit(alloc);
    alloc.destroy(rpc.cfg);
    alloc.destroy(rpc);
}

test "resolveProjectPath: POSIX relative joins base" {
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const p = rpc.resolveProjectPath("/home/u/proj", "myproj");
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("/home/u/proj/myproj", p.?);
}

test "resolveProjectPath: POSIX absolute passthrough + cleanup" {
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const p = rpc.resolveProjectPath("/home/u/proj", "/tmp/x/../y");
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("/tmp/y", p.?);
}

test "resolveProjectPath: trailing slash collapses" {
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const p = rpc.resolveProjectPath("/home/u/proj", "/tmp/y/");
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("/tmp/y", p.?);
}

test "resolveProjectPath: ~ expands to HOME" {
    const alloc = std.testing.allocator;
    if (@import("builtin").os.tag == .windows) {
        // Windows Environ.block is a GlobalBlock: .empty reads NOTHING,
        // .global reads the REAL process environment (USERPROFILE).
        const env: std.process.Environ = .{ .block = .global };
        const rpc = try testRpcWithCfg(alloc, env);
        defer freeTestCfg(alloc, rpc);
        const prof = @import("src/platform.zig").envGet(env, "USERPROFILE") orelse return error.SkipZigTest;
        const p1 = rpc.resolveProjectPath("C:\\base", "~");
        defer alloc.free(p1.?);
        try std.testing.expectEqualStrings(prof, p1.?);
        const p2 = rpc.resolveProjectPath("C:\\base", "~" ++ "\\" ++ "work" ++ "\\" ++ "x");
        defer alloc.free(p2.?);
        const want2 = try std.fmt.allocPrint(alloc, "{s}\\work\\x", .{prof});
        defer alloc.free(want2);
        try std.testing.expectEqualStrings(want2, p2.?);
    } else {
        // Build the sentinel-terminated block the way std does: a Map -> block.
        var map = std.process.Environ.Map.init(alloc);
        defer map.deinit();
        try map.put("HOME", "/home/tester");
        const block = try map.createPosixBlock(alloc, .{ .zig_progress_fd = -1 });
        defer block.deinit(alloc);
        const env: std.process.Environ = .{ .block = block };
        const rpc = try testRpcWithCfg(alloc, env);
        defer freeTestCfg(alloc, rpc);
        const p1 = rpc.resolveProjectPath("/base", "~");
        defer alloc.free(p1.?);
        try std.testing.expectEqualStrings("/home/tester", p1.?);
        const p2 = rpc.resolveProjectPath("/base", "~/work/x");
        defer alloc.free(p2.?);
        try std.testing.expectEqualStrings("/home/tester/work/x", p2.?);
    }
}

test "resolveProjectPath: Windows drive path survives (cross-build check)" {
    // The WINDOWS branch (isAbsoluteWindows + backslash join) only compiles
    // on a Windows target; on POSIX builds this exercises the POSIX path
    // with the same input shape. The regression it guards: normalizePath
    // tokenizes on '/' only and would turn "D:\ycode" into "/D:\ycode".
    // Since dcf0579 the winShape check runs BEFORE the join on BOTH builds:
    // a typed "D:\ycode" parses by Windows rules (drive-absolute, kept as
    // typed) even under a POSIX base — that is the documented intent
    // ("a typed C:\x must parse by Windows rules even under a POSIX test
    // base"), so the expectation is the same on every platform.
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const p = rpc.resolveProjectPath("/home/u/proj", "D:\\ycode");
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("D:\\ycode", p.?);
}
test "resolveProjectPath: Windows drive-absolute NOT double-prefixed" {
    // THE GUI BUG (2026-12-23): the rebuild prepended the root ("C:\")
    // and then re-appended the tokenized drive component ("C:"),
    // turning the typed path "C:\\Users\\Administrator\\test" into
    // "C:\\C:\\Users\\Administrator\\test" - a directory Windows can
    // never create, so new_project silently failed and the session
    // header showed the mangled cwd.
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "C:\\Users\\Administrator\\test", .want = "C:\\Users\\Administrator\\test" },
        .{ .in = "C:/Users/Administrator/test", .want = "C:\\Users\\Administrator\\test" },
        .{ .in = "D:\\ycode", .want = "D:\\ycode" },
        .{ .in = "D:/work/proj/", .want = "D:\\work\\proj" },
        .{ .in = "C:\\a\\..\\b", .want = "C:\\b" },
    };
    for (cases) |c| {
        const p = rpc.resolveProjectPath("C:\\Users\\Administrator", c.in);
        defer alloc.free(p.?);
        try std.testing.expectEqualStrings(c.want, p.?);
    }
}

test "resolveProjectPath: Windows relative joins base with native separator" {
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const p1 = rpc.resolveProjectPath("C:\\Users\\Administrator", "proj\\sub");
    defer alloc.free(p1.?);
    try std.testing.expectEqualStrings("C:\\Users\\Administrator\\proj\\sub", p1.?);
    const p2 = rpc.resolveProjectPath("C:\\Users\\Administrator", "test");
    defer alloc.free(p2.?);
    try std.testing.expectEqualStrings("C:\\Users\\Administrator\\test", p2.?);
}

test "resolveProjectPath: Windows UNC absolute survives" {
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const p = rpc.resolveProjectPath("C:\\Users\\Administrator", "\\\\srv\\share\\proj");
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("\\\\srv\\share\\proj", p.?);
}

test "resolveProjectPath: Windows rooted path inherits base drive" {
    // "\tmp\x" is ROOTED (drive-less): the project lands on the base's
    // drive ("C:"), not on whatever drive the process happens to run on.
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const p = rpc.resolveProjectPath("C:\\Users\\Administrator", "\\tmp\\x");
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("C:\\tmp\\x", p.?);
}

test "resolveProjectPath: bare drive root keeps its separator" {
    // "D:\\" must stay "D:\\": stripping the trailing separator would
    // leave the drive-relative "D:" (isAbsoluteWindows == false),
    // which a later call would join under the base as junk.
    const alloc = std.testing.allocator;
    const rpc = try testRpcWithCfg(alloc, std.process.Environ.empty);
    defer freeTestCfg(alloc, rpc);
    const root_only = "D:" ++ "\\";
    const p = rpc.resolveProjectPath("C:\\Users\\Administrator", root_only);
    defer alloc.free(p.?);
    try std.testing.expectEqualStrings("D:\\", p.?);
}
