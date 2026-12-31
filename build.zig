const std = @import("std");

/// `git describe --tags --dirty` → "v0.1.1-42-gabc1234-dirty"; no tags →
/// "0.2.0-dev-gabc1234" (the version the tree is heading to, read from
/// the site banner); not a git checkout → "dev".
fn gitDescribe(b: *std.Build) []const u8 {
    const sha = gitShortSha(b);
    const dirty = gitOutput(b, &.{ "git", "status", "--porcelain" }) catch "";
    const tag = gitOutput(b, &.{ "git", "describe", "--tags", "--abbrev=0" }) catch "";
    const suffix = if (dirty.len > 0) "-dirty" else "";
    // The version this tree is heading to (site banner), e.g. "0.2.0".
    const next = nextVersion(b);
    const bare = if (tag.len > 0 and tag[0] == 'v') tag[1..] else tag;
    // Exactly on a release tag with a clean tree → the release itself
    // ("0.1.1"); anything else is a dev build of the NEXT version, so the
    // number only ever goes up: "0.2.0-dev.15+0ec3973" (15 commits since
    // the last tag), "+dirty" when there are uncommitted changes.
    const ahead = gitOutput(b, &.{ "git", "describe", "--tags", "--long" }) catch "";
    var it = std.mem.splitScalar(u8, ahead, '-');
    _ = it.next(); // tag
    const n = it.next() orelse "0";
    if (tag.len > 0 and std.mem.eql(u8, n, "0") and suffix.len == 0 and std.mem.eql(u8, bare, next)) {
        return next;
    }
    if (tag.len > 0 and std.mem.eql(u8, n, "0")) {
        // Tagged, but the tree is dirty: still a dev build of that version.
        return std.fmt.allocPrint(b.allocator, "{s}-dev.0+{s}{s}", .{ next, sha, suffix }) catch "dev";
    }
    return std.fmt.allocPrint(b.allocator, "{s}-dev.{s}+{s}{s}", .{ next, n, sha, suffix }) catch "dev";
}

/// The version under development: the first "<major>.<minor>.<patch>" in
/// site/index.html's <noscript> banner ("zpi  v0.2.0"), else "0.0.0".
fn nextVersion(b: *std.Build) []const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const src = std.Io.Dir.cwd().readFileAlloc(io, "site/index.html", b.allocator, .limited(1 << 20)) catch return "0.0.0";
    // Banner reads "YCODE  v…" (all-caps brand). Accept either case so a
    // future brand-case edit can't silently break version derivation
    // (it did: "ycode  v" missed "YCODE  v" → 0.0.0-dev builds).
    const marker_ci = if (std.mem.indexOf(u8, src, "YCODE  v") != null) "YCODE  v" else "ycode  v";
    const marker = marker_ci;
    const i = std.mem.indexOf(u8, src, marker) orelse return "0.0.0";
    const rest = src[i + marker.len ..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) end += 1;
    if (end == 0) return "0.0.0";
    return src[i + marker.len .. i + marker.len + end];
}

fn gitShortSha(b: *std.Build) []const u8 {
    return gitOutput(b, &.{ "git", "rev-parse", "--short=7", "HEAD" }) catch "dev";
}

fn today(b: *std.Build) []const u8 {
    return gitOutput(b, &.{ "date", "+%Y-%m-%d" }) catch "";
}

fn gitOutput(b: *std.Build, argv: []const []const u8) ![]const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(argv, &code, .ignore) catch return error.GitFailed;
    return std.mem.trim(u8, out, " \t\r\n");
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Ship builds stay ReleaseFast regardless of the standard option dance
    // (0.17's configurer rejects -Doptimize here); dev builds override via
    // -Doptimize=true semantics below.
    _ = optimize;
    // std.c (ioctl/poll/termios) needs libc on POSIX; the Windows console
    // API is linked automatically (kernel32) and has no libc.
    const is_windows = target.result.os.tag == .windows;
    // Version identity baked into the binary: `--version` prints it and the
    // TUI header / GUI footer show it. release.sh passes -Dversion=<tag>
    // and the commit/date explicitly. A plain `zig build` derives them from
    // git so a dev binary never masquerades as an older release again
    // (zig-out said "0.1.0" while it held 0.2.0 work, and the installed
    // 0.1.1 release looked NEWER than it).
    const version = b.option([]const u8, "version", "Release version string") orelse gitDescribe(b);
    const commit = b.option([]const u8, "commit", "Git short sha") orelse gitShortSha(b);
    const build_date = b.option([]const u8, "build-date", "Build date (YYYY-MM-DD)") orelse today(b);
    // -Dstrip=true drops debug info from the binary (Linux builds carry
    // ~20MB of it; release.sh sets this). Default off so dev builds keep
    // symbols for debugging.
    const strip = b.option(bool, "strip", "Strip debug info") orelse false;
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", version);
    opts.addOption([]const u8, "commit", commit);
    opts.addOption([]const u8, "build_date", build_date);
    const root = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        // std.c (ioctl/poll/termios) needs libc on POSIX. Windows links
        // mingw-w64 ucrt (zig ships the stubs): the cache warmer and the
        // clipboard helpers use std.heap.c_allocator, which is a
        // compile error without libc.
        .link_libc = true,
        .strip = strip,
    });
    root.addOptions("build_info", opts);
    if (is_windows) {
        // Console API import library (kernel32). Zig auto-adds libs for
        // `extern "kernel32"`, but the screen-buffer / VT-processing functions
        // are pulled in late, so link kernel32 explicitly for the cross target.
        root.linkSystemLibrary("kernel32", .{});
        // ShellExecuteW (ycode gui → open the browser).
        root.linkSystemLibrary("shell32", .{});
        // advapi32 (registry: --install adds the bin dir to the user PATH) and
        // user32 (SendMessageTimeoutW to broadcast WM_SETTINGCHANGE after).
        root.linkSystemLibrary("advapi32", .{});
        root.linkSystemLibrary("user32", .{});
        // iphlpapi: GetAdaptersAddresses (platform.lanIPv4s — the gui
        // banner's LAN URL list). Zig does NOT auto-link this one; the
        // symbol is in iphlpapi.dll, NOT ws2_32.
        root.linkSystemLibrary("iphlpapi", .{});
    }
    const exe = b.addExecutable(.{
        .name = "ycode",
        .root_module = root,
    });

    b.installArtifact(exe);

    // Keybindings load/error tests (C5): pure Zig, no vendored C.
    const kb_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_keybindings_load.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    const kb_tests = b.addTest(.{
        .name = "keybindings",
        .root_module = kb_test_mod,
    });
    const run_kb_tests = b.addRunArtifact(kb_tests);
    const test_kb_step = b.step("test:keybindings", "Run the keybindings load tests");
    test_kb_step.dependOn(&run_kb_tests.step);

    // llama.cpp router catalog/mapping tests (C3): pure Zig, no vendored C.
    const llama_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_llama.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    const llama_tests = b.addTest(.{
        .name = "llama",
        .root_module = llama_test_mod,
    });
    const run_llama_tests = b.addRunArtifact(llama_tests);
    const test_llama_step = b.step("test:llama", "Run the llama.cpp router catalog tests");
    test_llama_step.dependOn(&run_llama_tests.step);

    // models.* registry + classifier/image wire tests (Q2 tail): pure Zig.
    const models_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_models.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        // models_api pulls libc symbols (curl glue): linux targets need this
        // explicit — macOS resolves it implicitly and the gap only surfaced
        // when CI's test job moved from macos to ubuntu runners.
        .link_libc = true,
    });
    const models_tests = b.addTest(.{
        .name = "models",
        .root_module = models_test_mod,
    });
    const run_models_tests = b.addRunArtifact(models_tests);
    const test_models_step = b.step("test:models", "Run the models.* registry/wire tests");
    test_models_step.dependOn(&run_models_tests.step);

    // MCP client tests (per-server timeout / connect deadline): pure Zig.
    const mcp_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_mcp.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    const mcp_tests = b.addTest(.{
        .name = "mcp",
        .root_module = mcp_test_mod,
    });
    const run_mcp_tests = b.addRunArtifact(mcp_tests);
    const test_mcp_step = b.step("test:mcp", "Run the MCP client tests");
    test_mcp_step.dependOn(&run_mcp_tests.step);

    // Shell abstraction tests (E6 powershell wrapping + exec): native only.
    const shell_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_shell.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    const shell_tests = b.addTest(.{
        .name = "shell",
        .root_module = shell_test_mod,
    });
    const run_shell_tests = b.addRunArtifact(shell_tests);
    const test_shell_step = b.step("test:shell", "Run the shell abstraction tests");
    test_shell_step.dependOn(&run_shell_tests.step);

    // Cache-warming economics (M4): pure policy module.
    const cw_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_cache_warming.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    const cw_tests = b.addTest(.{
        .name = "cache_warming",
        .root_module = cw_test_mod,
    });
    const run_cw_tests = b.addRunArtifact(cw_tests);
    const test_cw_step = b.step("test:cache-warming", "Run the cache-warming economics tests");
    test_cw_step.dependOn(&run_cw_tests.step);

    // Cache-warmer scheduler (M4): the agent's background warmer no-op paths.
    // agent.zig transitively imports codemode + extension, so link the full
    const cwr_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_cache_warmer.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    const cwr_tests = b.addTest(.{
        .name = "cache_warmer",
        .root_module = cwr_test_mod,
    });
    const run_cwr_tests = b.addRunArtifact(cwr_tests);
    const test_cwr_step = b.step("test:cache-warmer", "Run the cache-warmer scheduler tests");
    test_cwr_step.dependOn(&run_cwr_tests.step);

    // Pure provider-layer modules (no QuickJS, no libc beyond std): the
    // retry-policy tables and the SSE transport helpers.
    const retry_tests = b.addTest(.{
        .name = "retry_policy",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/ai/retry_policy.zig"), .target = target, .link_libc = true }),
    });
    const test_retry_step = b.step("test:retry-policy", "Run the provider retry classification tests");
    test_retry_step.dependOn(&b.addRunArtifact(retry_tests).step);

    // permission engine: settings.permission rules (tools/bash allow/ask/deny).
    const perm_tests = b.addTest(.{
        .name = "permissions",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/core/permissions.zig"), .target = target, .link_libc = true }),
    });
    const test_perm_step = b.step("test:permissions", "Run the permission engine tests");
    test_perm_step.dependOn(&b.addRunArtifact(perm_tests).step);

    // subagent definitions: agents/*.md frontmatter parser.
    const subagent_tests = b.addTest(.{
        .name = "subagents",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/core/subagents.zig"), .target = target, .link_libc = true }),
    });
    const test_subagent_step = b.step("test:subagents", "Run the subagent definition tests");
    test_subagent_step.dependOn(&b.addRunArtifact(subagent_tests).step);

    // goal loop: /goal condition, evaluator prompts, verdict parsing.
    const goal_tests = b.addTest(.{
        .name = "goal",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/core/goal.zig"), .target = target, .link_libc = true }),
    });
    const test_goal_step = b.step("test:goal", "Run the goal loop tests");
    test_goal_step.dependOn(&b.addRunArtifact(goal_tests).step);

    // todo concurrency: parallel executeTodo vs the process-wide list.
    const todo_par_tests = b.addTest(.{
        .name = "todo-parallel",
        .root_module = b.createModule(.{ .root_source_file = b.path("test_todo_parallel.zig"), .target = target, .link_libc = true }),
    });
    const test_todo_par_step = b.step("test:todo-parallel", "Run the todo concurrency tests");
    test_todo_par_step.dependOn(&b.addRunArtifact(todo_par_tests).step);

    // system prompt: sections + context files + SYSTEM.md/APPEND_SYSTEM.md
    // discovery (project-first, trust-gated, global fallback).
    const prompt_tests = b.addTest(.{
        .name = "prompt",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/core/system_prompt.zig"), .target = target, .link_libc = true }),
    });
    const test_prompt_step = b.step("test:prompt", "Run the system prompt tests");
    test_prompt_step.dependOn(&b.addRunArtifact(prompt_tests).step);

    // tool on/off switch: a switched-off tool is gone from the API tools
    // array (the model is never told about it).
    const tool_switch_tests = b.addTest(.{
        .name = "tool-switch",
        .root_module = b.createModule(.{ .root_source_file = b.path("test_tool_switch.zig"), .target = target, .link_libc = true }),
    });
    const test_tool_switch_step = b.step("test:tool-switch", "Run the tool on/off switch tests");
    test_tool_switch_step.dependOn(&b.addRunArtifact(tool_switch_tests).step);

    // tool_search: BM25 discovery + the constant wire tools array
    // (toolSchemasJsonAll declares inactive tools too, so a load never
    // changes the prompt-cache prefix).
    const tool_search_tests = b.addTest(.{
        .name = "tool-search",
        .root_module = b.createModule(.{ .root_source_file = b.path("test_tool_search.zig"), .target = target, .link_libc = true }),
    });
    const test_tool_search_step = b.step("test:tool-search", "Run the tool_search discovery + wire-array tests");
    test_tool_search_step.dependOn(&b.addRunArtifact(tool_search_tests).step);

    // memory: MEMORY.md/scratchpad/daily + context block.
    const memory_tests = b.addTest(.{
        .name = "memory",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/core/memory.zig"), .target = target, .link_libc = true }),
    });
    const test_memory_step = b.step("test:memory", "Run the memory tests");
    test_memory_step.dependOn(&b.addRunArtifact(memory_tests).step);

    // checkpoints: shadow-repo commit/restore behind /rewind.
    const cp_tests = b.addTest(.{
        .name = "checkpoints",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/test_checkpoints.zig"), .target = target, .link_libc = true }),
    });
    const test_cp_step = b.step("test:checkpoints", "Run the checkpoint tests");
    test_cp_step.dependOn(&b.addRunArtifact(cp_tests).step);

    const sse_tests = b.addTest(.{
        .name = "sse",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/ai/sse.zig"), .target = target, .link_libc = true }),
    });
    const test_sse_step = b.step("test:sse", "Run the SSE transport + retry-after tests");
    test_sse_step.dependOn(&b.addRunArtifact(sse_tests).step);

    const mermaid_tests = b.addTest(.{
        .name = "mermaid",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/ui/mermaid.zig"), .target = target, .link_libc = true }),
    });
    const test_mermaid_step = b.step("test:mermaid", "Run the mermaid rendering tests");
    test_mermaid_step.dependOn(&b.addRunArtifact(mermaid_tests).step);

    // Web tools (P1): pure parts (SSRF guard, HTML-to-text, search providers'
    // result parsing) as a src/-rooted test module (codemode.zig's ../ imports
    // rule out a tools/-rooted zig test).
    const web_tests = b.addTest(.{
        .name = "web",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/test_web.zig"), .target = target, .link_libc = true }),
    });
    const test_web_step = b.step("test:web", "Run the web tools tests");
    test_web_step.dependOn(&b.addRunArtifact(web_tests).step);

    // connect_guard: abort/budget interrupts a black-holed request() connect.
    const connect_tests = b.addTest(.{
        .name = "connect",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/test_connect.zig"), .target = target, .link_libc = true }),
    });
    const test_connect_step = b.step("test:connect", "Run the connect-phase abort tests");
    test_connect_step.dependOn(&b.addRunArtifact(connect_tests).step);

    // markdown rendering (ANSI rows, wrapping, SGR hygiene): pure Zig.
    const markdown_tests = b.addTest(.{
        .name = "markdown",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/ui/markdown.zig"), .target = target, .link_libc = true }),
    });
    const test_markdown_step = b.step("test:markdown", "Run the markdown rendering tests");
    test_markdown_step.dependOn(&b.addRunArtifact(markdown_tests).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);
}
