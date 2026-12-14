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
    const marker = "zpi  v";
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
        // std.c (ioctl/poll/termios) needs libc on POSIX; the Windows
        // console API has no libc.
        .link_libc = !is_windows,
        .strip = strip,
    });
    root.addOptions("build_info", opts);
    // Q1 (Scheme A, PLAN.md): the ONLY vendored C — QuickJS (MIT) for
    // codemode/extensions. Single runtime, no Node/Python at runtime.
    root.addCSourceFiles(.{
        .files = &.{
            "src/js/vendor/quickjs/quickjs.c",
            "src/js/vendor/quickjs/cutils.c",
            "src/js/vendor/quickjs/libregexp.c",
            "src/js/vendor/quickjs/libunicode.c",
            "src/js/vendor/quickjs/dtoa.c",
            "src/js/vendor/quickjs/zpi_shim.c",
            "src/js/vendor/quickjs/zpi_codemode.c",
            "src/js/vendor/quickjs/zpi_extension.c",
        },
        .flags = &.{ "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2026-06-04\"" },
    });
    root.addIncludePath(b.path("src/js/vendor/quickjs"));
    if (!is_windows and target.result.os.tag != .macos) {
        // glibc/musl keep libm separate; QuickJS uses sqrt/pow/etc.
        root.linkSystemLibrary("m", .{});
    }
    if (is_windows) {
        // Console API import library (kernel32). Zig auto-adds libs for
        // `extern "kernel32"`, but the screen-buffer / VT-processing functions
        // are pulled in late, so link kernel32 explicitly for the cross target.
        root.linkSystemLibrary("kernel32", .{});
        // ShellExecuteW (zpi gui → open the browser).
        root.linkSystemLibrary("shell32", .{});
    }
    const exe = b.addExecutable(.{
        .name = "zpi",
        .root_module = root,
    });

    b.installArtifact(exe);

    // QuickJS wrapper tests (Q1). `zig test src/js/quickjs.zig` alone cannot
    // link the vendored C, so the tests run through a module that carries the
    // same C sources + include path as the app.
    const js_test_mod = b.createModule(.{
        .root_source_file = b.path("src/js/quickjs.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = !is_windows,
    });
    js_test_mod.addCSourceFiles(.{
        .files = &.{
            "src/js/vendor/quickjs/quickjs.c",
            "src/js/vendor/quickjs/cutils.c",
            "src/js/vendor/quickjs/libregexp.c",
            "src/js/vendor/quickjs/libunicode.c",
            "src/js/vendor/quickjs/dtoa.c",
            "src/js/vendor/quickjs/zpi_shim.c",
        },
        .flags = &.{ "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2026-06-04\"" },
    });
    js_test_mod.addIncludePath(b.path("src/js/vendor/quickjs"));
    if (!is_windows and target.result.os.tag != .macos) {
        js_test_mod.linkSystemLibrary("m", .{});
    }
    const js_tests = b.addTest(.{
        .name = "js",
        .root_module = js_test_mod,
    });
    const run_js_tests = b.addRunArtifact(js_tests);
    const test_js_step = b.step("test:js", "Run the QuickJS wrapper tests");
    test_js_step.dependOn(&run_js_tests.step);

    // Codemode (Q2) runner tests: root is src/js/codemode.zig, linked against
    // the same vendored C (plus zpi_codemode.c).
    const cm_test_mod = b.createModule(.{
        .root_source_file = b.path("src/js/codemode.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = !is_windows,
    });
    cm_test_mod.addCSourceFiles(.{
        .files = &.{
            "src/js/vendor/quickjs/quickjs.c",
            "src/js/vendor/quickjs/cutils.c",
            "src/js/vendor/quickjs/libregexp.c",
            "src/js/vendor/quickjs/libunicode.c",
            "src/js/vendor/quickjs/dtoa.c",
            "src/js/vendor/quickjs/zpi_shim.c",
            "src/js/vendor/quickjs/zpi_codemode.c",
        },
        .flags = &.{ "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2026-06-04\"" },
    });
    cm_test_mod.addIncludePath(b.path("src/js/vendor/quickjs"));
    if (!is_windows and target.result.os.tag != .macos) {
        cm_test_mod.linkSystemLibrary("m", .{});
    }
    const cm_tests = b.addTest(.{
        .name = "codemode",
        .root_module = cm_test_mod,
    });
    const run_cm_tests = b.addRunArtifact(cm_tests);
    const test_cm_step = b.step("test:codemode", "Run the codemode runner tests");
    test_cm_step.dependOn(&run_cm_tests.step);

    // Codemode tool tests (src/tools/codemode.zig): root is the tool; it imports
    // ../js/codemode.zig so it links the same vendored C.
    const cmt_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_codemode_tool.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = !is_windows,
    });
    cmt_test_mod.addCSourceFiles(.{
        .files = &.{
            "src/js/vendor/quickjs/quickjs.c",
            "src/js/vendor/quickjs/cutils.c",
            "src/js/vendor/quickjs/libregexp.c",
            "src/js/vendor/quickjs/libunicode.c",
            "src/js/vendor/quickjs/dtoa.c",
            "src/js/vendor/quickjs/zpi_shim.c",
            "src/js/vendor/quickjs/zpi_codemode.c",
        },
        .flags = &.{ "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2026-06-04\"" },
    });
    cmt_test_mod.addIncludePath(b.path("src/js/vendor/quickjs"));
    if (!is_windows and target.result.os.tag != .macos) {
        cmt_test_mod.linkSystemLibrary("m", .{});
    }
    const cmt_tests = b.addTest(.{
        .name = "codemode_tool",
        .root_module = cmt_test_mod,
    });
    const run_cmt_tests = b.addRunArtifact(cmt_tests);
    const test_cmt_step = b.step("test:codemode-tool", "Run the codemode tool tests");
    test_cmt_step.dependOn(&run_cmt_tests.step);

    // Extension runtime (Q3) tests: root is src/js/extension.zig, linked
    // against the vendored C plus zpi_extension.c.
    const ext_test_mod = b.createModule(.{
        .root_source_file = b.path("src/js/extension.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = !is_windows,
    });
    ext_test_mod.addCSourceFiles(.{
        .files = &.{
            "src/js/vendor/quickjs/quickjs.c",
            "src/js/vendor/quickjs/cutils.c",
            "src/js/vendor/quickjs/libregexp.c",
            "src/js/vendor/quickjs/libunicode.c",
            "src/js/vendor/quickjs/dtoa.c",
            "src/js/vendor/quickjs/zpi_shim.c",
            "src/js/vendor/quickjs/zpi_extension.c",
        },
        .flags = &.{ "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2026-06-04\"" },
    });
    ext_test_mod.addIncludePath(b.path("src/js/vendor/quickjs"));
    if (!is_windows and target.result.os.tag != .macos) {
        ext_test_mod.linkSystemLibrary("m", .{});
    }
    const ext_tests = b.addTest(.{
        .name = "extension",
        .root_module = ext_test_mod,
    });
    const run_ext_tests = b.addRunArtifact(ext_tests);
    const test_ext_step = b.step("test:extension", "Run the extension runtime tests");
    test_ext_step.dependOn(&run_ext_tests.step);

    // Keybindings load/error tests (C5): pure Zig, no vendored C.
    const kb_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_keybindings_load.zig"),
        .target = target,
        .optimize = .ReleaseFast,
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
    // vendored QuickJS set (same as the exe).
    const cwr_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_cache_warmer.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = !is_windows,
    });
    cwr_test_mod.addCSourceFiles(.{
        .files = &.{
            "src/js/vendor/quickjs/quickjs.c",
            "src/js/vendor/quickjs/cutils.c",
            "src/js/vendor/quickjs/libregexp.c",
            "src/js/vendor/quickjs/libunicode.c",
            "src/js/vendor/quickjs/dtoa.c",
            "src/js/vendor/quickjs/zpi_shim.c",
            "src/js/vendor/quickjs/zpi_codemode.c",
            "src/js/vendor/quickjs/zpi_extension.c",
        },
        .flags = &.{ "-D_GNU_SOURCE", "-DCONFIG_VERSION=\"2026-06-04\"" },
    });
    cwr_test_mod.addIncludePath(b.path("src/js/vendor/quickjs"));
    if (!is_windows and target.result.os.tag != .macos) {
        cwr_test_mod.linkSystemLibrary("m", .{});
    }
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
        .root_module = b.createModule(.{ .root_source_file = b.path("src/ai/retry_policy.zig"), .target = target }),
    });
    const test_retry_step = b.step("test:retry-policy", "Run the provider retry classification tests");
    test_retry_step.dependOn(&b.addRunArtifact(retry_tests).step);

    const sse_tests = b.addTest(.{
        .name = "sse",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/ai/sse.zig"), .target = target }),
    });
    const test_sse_step = b.step("test:sse", "Run the SSE transport + retry-after tests");
    test_sse_step.dependOn(&b.addRunArtifact(sse_tests).step);

    // Web tools (P1): pure parts (SSRF guard, HTML-to-text, search providers'
    // result parsing) as a src/-rooted test module (codemode.zig's ../ imports
    // rule out a tools/-rooted zig test).
    const web_tests = b.addTest(.{
        .name = "web",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/test_web.zig"), .target = target }),
    });
    const test_web_step = b.step("test:web", "Run the web tools tests");
    test_web_step.dependOn(&b.addRunArtifact(web_tests).step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);
}
