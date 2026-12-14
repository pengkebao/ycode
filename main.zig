//! rpi-zig — A coding agent CLI written in Zig.
//! Mirrors the architecture of pi-rust (Rust port of pi coding agent).

const std = @import("std");
const builtin = @import("builtin");
/// version / commit / build_date, injected by build.zig (-Dversion=…).
pub const build_info = @import("build_info");
const platform = @import("src/platform.zig");
const config = @import("src/core/config.zig");
const agent = @import("src/core/agent.zig");
const ai = @import("src/ai/openai.zig");
const aiprovider = @import("src/ai/provider.zig");
const llama = @import("src/ai/llama.zig");
const stream_guard = @import("src/ai/stream_guard.zig");
const tools = @import("src/tools/registry.zig");
const selfinstall = @import("src/tools/selfinstall.zig");
const trust = @import("src/core/trust.zig");
const events = @import("src/core/events.zig");
const hooks = @import("src/core/hooks.zig");
const command_tools = @import("src/tools/command_tools.zig");
const selection = @import("src/tools/selection.zig");
const tui = @import("src/ui/tui.zig");
const rpcmod = @import("src/core/rpc.zig");
const terminal_probe = @import("src/ui/terminal_probe.zig");
const gui_server = @import("src/gui/server.zig");
const gui_approval = @import("src/gui/approval.zig");
const gui_browser = @import("src/gui/browser.zig");
const terminal = @import("src/ui/terminal.zig");
const ss = @import("src/core/session_store.zig");
const sp = @import("src/core/system_prompt.zig");
const msgmod = @import("src/core/message.zig");
const ptmod = @import("src/core/prompt_template.zig");
const skills = @import("src/core/skills.zig");
const mcp = @import("src/core/mcp.zig");
const tool_search = @import("src/tools/tool_search.zig");
const ext = @import("src/js/extension.zig");

fn getCwdAlloc(alloc: std.mem.Allocator) ![]u8 {
    return platform.getCwdAlloc(alloc);
}

/// Split a comma-separated list into trimmed, non-empty substrings.
/// Substrings point into `s`; the returned outer slice is owned.
/// Append `,"key":"val"` (or `"key":"val"` if first) to a JSON object being
/// built in `entry`.
fn putJsonStr(alloc: std.mem.Allocator, entry: *std.array_list.Managed(u8), first: *bool, key: []const u8, val: []const u8) !void {
    if (!first.*) entry.append(',') catch return error.OutOfMemory;
    const k = try jstr(alloc, key);
    defer alloc.free(k);
    const v = try jstr(alloc, val);
    defer alloc.free(v);
    entry.appendSlice(k) catch return error.OutOfMemory;
    entry.append(':') catch return error.OutOfMemory;
    entry.appendSlice(v) catch return error.OutOfMemory;
    first.* = false;
}

/// `"escaped"` — a JSON string literal (owned).
fn jstr(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    out.append('"') catch return error.OutOfMemory;
    for (s) |c| {
        switch (c) {
            '"' => out.appendSlice("\\\"") catch return error.OutOfMemory,
            '\\' => out.appendSlice("\\\\") catch return error.OutOfMemory,
            '\n' => out.appendSlice("\\n") catch return error.OutOfMemory,
            '\r' => out.appendSlice("\\r") catch return error.OutOfMemory,
            '\t' => out.appendSlice("\\t") catch return error.OutOfMemory,
            else => out.append(c) catch return error.OutOfMemory,
        }
    }
    out.append('"') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `zpi mcp add <name> [options] (-- <command> [args...] | --url <url>)`.
fn mcpAdd(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, argv: []const []const u8) !void {
    const base = try config.baseDir(alloc, environ);
    defer alloc.free(base);
    const cwd = getCwdAlloc(alloc) catch "";
    defer if (cwd.len > 0) alloc.free(cwd);

    var i: usize = 3; // after "mcp add"
    var local = false;
    var url: ?[]const u8 = null;
    var cwd_opt: ?[]const u8 = null;
    var desc: ?[]const u8 = null;
    var exposure: ?[]const u8 = null;
    var envs = std.array_list.Managed([]const u8).init(alloc);
    defer envs.deinit();
    var name: ?[]const u8 = null;
    var cmd_args = std.array_list.Managed([]const u8).init(alloc);
    defer cmd_args.deinit();
    var seen_ddash = false;

    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (seen_ddash) {
            cmd_args.append(a) catch return error.OutOfMemory;
            continue;
        }
        if (name == null and !isMcpAddOpt(a)) {
            name = a;
            continue;
        }
        if (std.mem.eql(u8, a, "--")) { seen_ddash = true; continue; }
        if (std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "--local")) { local = true; continue; }
        if (i + 1 >= argv.len) return error.MissingValue;
        if (std.mem.eql(u8, a, "--url")) { url = argv[i + 1]; i += 1; continue; }
        if (std.mem.eql(u8, a, "--env")) { try envs.append(argv[i + 1]); i += 1; continue; }
        if (std.mem.eql(u8, a, "--cwd")) { cwd_opt = argv[i + 1]; i += 1; continue; }
        if (std.mem.eql(u8, a, "--description")) { desc = argv[i + 1]; i += 1; continue; }
        if (std.mem.eql(u8, a, "--exposure")) { exposure = argv[i + 1]; i += 1; continue; }
        return error.UnknownOption;
    }

    if (name == null) return error.MissingName;
    const n = name.?;
    if ((url != null) == (cmd_args.items.len > 0)) return error.NeedUrlOrCommand;

    // Build the entry JSON object.
    var entry = std.array_list.Managed(u8).init(alloc);
    defer entry.deinit();
    entry.append('{') catch return error.OutOfMemory;
    var first = true;
    if (url) |u| {
        try putJsonStr(alloc, &entry, &first, "url", u);
    } else {
        try putJsonStr(alloc, &entry, &first, "command", cmd_args.items[0]);
        if (cmd_args.items.len > 1) {
            if (!first) entry.append(',') catch return error.OutOfMemory;
            entry.appendSlice("\"args\":[") catch return error.OutOfMemory;
            var af = true;
            for (cmd_args.items[1..]) |arg| {
                if (!af) entry.append(',') catch return error.OutOfMemory;
                const s = try jstr(alloc, arg);
                defer alloc.free(s);
                entry.appendSlice(s) catch return error.OutOfMemory;
                af = false;
            }
            entry.appendSlice("]") catch return error.OutOfMemory;
            first = false;
        }
    }
    if (envs.items.len > 0) {
        if (!first) entry.append(',') catch return error.OutOfMemory;
        entry.appendSlice("\"env\":{") catch return error.OutOfMemory;
        var ef = true;
        for (envs.items) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.BadEnv;
            const k = pair[0..eq];
            const v = pair[eq + 1 ..];
            if (!ef) entry.append(',') catch return error.OutOfMemory;
            const kj = try jstr(alloc, k);
            defer alloc.free(kj);
            const vj = try jstr(alloc, v);
            defer alloc.free(vj);
            entry.appendSlice(kj) catch return error.OutOfMemory;
            entry.append(':') catch return error.OutOfMemory;
            entry.appendSlice(vj) catch return error.OutOfMemory;
            ef = false;
        }
        entry.appendSlice("}") catch return error.OutOfMemory;
        first = false;
    }
    if (cwd_opt) |c| try putJsonStr(alloc, &entry, &first, "cwd", c);
    if (desc) |d| try putJsonStr(alloc, &entry, &first, "description", d);
    if (exposure) |e| try putJsonStr(alloc, &entry, &first, "exposure", e);
    entry.append('}') catch return error.OutOfMemory;
    const entry_json = entry.toOwnedSlice() catch return error.OutOfMemory;
    defer alloc.free(entry_json);

    const path = if (local)
        try std.fmt.allocPrint(alloc, "{s}/.pi/mcp.json", .{cwd})
    else
        try std.fmt.allocPrint(alloc, "{s}/mcp.json", .{base});
    defer alloc.free(path);
    if (local) {
        _ = std.Io.Dir.cwd().createDirPath(io, ".pi") catch {};
    }
    const replaced = try mcp.addServer(alloc, io, path, n, entry_json);
    const scope = if (local) "project" else "global";
    std.debug.print("{s} {s} MCP server \"{s}\" in {s}.\n", .{ if (replaced) "Replaced" else "Added", scope, n, path });
    std.debug.print("Check it with: zpi mcp list\n", .{});
}

/// `zpi mcp login <server>` — store a bearer token (pure-std approximation of
/// pi's browser OAuth flow: the user pastes the token).
fn mcpLogin(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, argv: []const []const u8) !void {
    const base = try config.baseDir(alloc, environ);
    defer alloc.free(base);
    const auth_path = try std.fmt.allocPrint(alloc, "{s}/mcp-auth.json", .{base});
    defer alloc.free(auth_path);
    var i: usize = 3;
    var name: ?[]const u8 = null;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "--local")) continue;
        if (name == null) { name = a; continue; }
        return error.ExtraArgs;
    }
    if (name == null) return error.MissingName;
    std.debug.print("Paste the bearer token for MCP server \"{s}\" (empty to cancel): ", .{name.?});
    const stdin = std.Io.File.stdin();
    var line = std.array_list.Managed(u8).init(alloc);
    defer line.deinit();
    var b: [1]u8 = undefined;
    while (true) {
        const n = stdin.readStreaming(io, &.{&b}) catch break;
        if (n == 0) break;
        if (b[0] == '\n') break;
        line.append(b[0]) catch return error.OutOfMemory;
    }
    const token = std.mem.trim(u8, line.items, " \r\n\t");
    if (token.len == 0) {
        std.debug.print("\ncancelled\n", .{});
        return;
    }
    const token_owned = alloc.dupe(u8, token) catch return error.OutOfMemory;
    defer alloc.free(token_owned);
    const replaced = try mcp.storeAuthToken(alloc, io, auth_path, name.?, token_owned);
    std.debug.print("{s} token for MCP server \"{s}\".\n", .{ if (replaced) "Replaced" else "Stored", name.? });
}

/// `zpi mcp logout <server>` — remove a stored bearer token.
fn mcpLogout(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, argv: []const []const u8) !void {
    const base = try config.baseDir(alloc, environ);
    defer alloc.free(base);
    const auth_path = try std.fmt.allocPrint(alloc, "{s}/mcp-auth.json", .{base});
    defer alloc.free(auth_path);
    var i: usize = 3;
    var name: ?[]const u8 = null;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "--local")) continue;
        if (name == null) { name = a; continue; }
        return error.ExtraArgs;
    }
    if (name == null) return error.MissingName;
    const removed = try mcp.removeAuthToken(alloc, io, auth_path, name.?);
    if (removed) {
        std.debug.print("Removed token for MCP server \"{s}\".\n", .{name.?});
    } else {
        std.debug.print("No stored token for MCP server \"{s}\".\n", .{name.?});
    }
}

/// `zpi mcp remove <name> [-l]`.
fn mcpRemove(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, argv: []const []const u8) !void {
    const base = try config.baseDir(alloc, environ);
    defer alloc.free(base);
    const cwd = getCwdAlloc(alloc) catch "";
    defer if (cwd.len > 0) alloc.free(cwd);
    var i: usize = 3;
    var local = false;
    var name: ?[]const u8 = null;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "--local")) { local = true; continue; }
        if (name == null) { name = a; continue; }
        return error.ExtraArgs;
    }
    if (name == null) return error.MissingName;
    const path = if (local)
        try std.fmt.allocPrint(alloc, "{s}/.pi/mcp.json", .{cwd})
    else
        try std.fmt.allocPrint(alloc, "{s}/mcp.json", .{base});
    defer alloc.free(path);
    const removed = try mcp.removeServer(alloc, io, path, name.?);
    const scope = if (local) "project" else "global";
    if (removed) {
        std.debug.print("Removed {s} MCP server \"{s}\" from {s}.\n", .{ scope, name.?, path });
    } else {
        std.debug.print("No {s} MCP server named \"{s}\" in {s}.\n", .{ scope, name.?, path });
    }
}

fn isMcpAddOpt(a: []const u8) bool {
    return std.mem.eql(u8, a, "-l") or std.mem.eql(u8, a, "--local") or
        std.mem.eql(u8, a, "--url") or std.mem.eql(u8, a, "--env") or
        std.mem.eql(u8, a, "--cwd") or std.mem.eql(u8, a, "--description") or
        std.mem.eql(u8, a, "--exposure") or std.mem.eql(u8, a, "--");
}

fn splitComma(alloc: std.mem.Allocator, s: []const u8) ![]const []const u8 {
    var list = std.array_list.Managed([]const u8).init(alloc);
    errdefer list.deinit();
    var iter = std.mem.splitScalar(u8, s, ',');
    while (iter.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len > 0) try list.append(trimmed);
    }
    return list.toOwnedSlice();
}

/// Detect a supported image MIME type from magic bytes (png/jpeg/gif/webp).
fn detectImageMime(data: []const u8) ?[]const u8 {
    if (data.len >= 8 and data[0] == 0x89 and std.mem.eql(u8, data[1..4], "PNG")) return "image/png";
    if (data.len >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF) return "image/jpeg";
    if (data.len >= 6 and (std.mem.eql(u8, data[0..6], "GIF87a") or std.mem.eql(u8, data[0..6], "GIF89a"))) return "image/gif";
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "WEBP")) return "image/webp";
    return null;
}

/// SIGINT/SIGTERM: request a graceful agent abort instead of dying.
/// Set by the signal handler when the GUI server is running: Ctrl+C in the
/// terminal means "shut the server down", not "abort this turn".
var gui_shutdown = std.atomic.Value(bool).init(false);

var gui_running = std.atomic.Value(bool).init(false);

fn handleSignal(sig: std.c.SIG) callconv(.c) void {
    _ = sig;
    if (gui_running.load(.acquire)) {
        gui_shutdown.store(true, .release);
        return;
    }
    agent.requestAbort();
}

/// Startup phase timer: with ZPI_DEBUG=1, print how long each phase took
/// (to stderr, so it never pollutes TUI output). Used to diagnose slow
/// starts (Windows: MCP connect, DNS, AV scans, trust scan).
const StartupTimer = struct {
    enabled: bool = false,
    io: std.Io,

    fn init(io: std.Io, environ: std.process.Environ) StartupTimer {
        return .{ .enabled = platform.envContains(environ, "ZPI_DEBUG"), .io = io };
    }

    fn nowMs(self: *StartupTimer) i64 {
        const ns = std.Io.Timestamp.now(self.io, .real).nanoseconds;
        return @intCast(std.math.divTrunc(i96, ns, 1_000_000) catch 0);
    }

    fn mark(self: *StartupTimer, start: *i64, label: []const u8) void {
        if (!self.enabled) return;
        const now = self.nowMs();
        const dt = now - start.*;
        start.* = now;
        std.debug.print("[startup] {s}: {d} ms\n", .{ label, dt });
    }
};

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows) return; // Phase K: Win32 console handler
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
}


/// Re-apply the tool-selection filters to MCP tools. Shared by the startup
/// background-connect completion, the trust reload, and print-mode join —
/// the selection state lives in main, so filtering happens here, not in the
/// manager.
fn applyMcpToolFilters(registry: *tools.Registry, exclude_list: ?[]const []const u8, mcp_allowlist: ?[]const []const u8) void {
    if (exclude_list) |ex| {
        registry.removeMatchingOn(ex, struct {
            fn pred(patterns: []const []const u8, name: []const u8) bool {
                return mcp.isMcpToolName(name) and selection.matchesAny(name, patterns);
            }
        }.pred);
    }
    if (mcp_allowlist) |allow| {
        // Not registered: pi drops MCP tools the `mcp__` allowlist does
        // not match (they cannot even be searched).
        registry.removeMatchingOn(allow, struct {
            fn pred(patterns: []const []const u8, name: []const u8) bool {
                return mcp.isMcpToolName(name) and !selection.matchesAny(name, patterns);
            }
        }.pred);
    }
}

/// Background MCP connect: the handshake thread owns `cfgs` (frees it on
/// exit) and flips `done`; the TUI tick hook registers the tools the moment
/// it finishes (print mode / shutdown join first). Blocking the first frame
/// on a Node/Python server's spawn + initialize + tools/list was the main
/// "slow startup" cost — the TUI now appears immediately and the MCP tools
/// land within a loop iteration of the handshake completing. Tool schemas
/// are rebuilt per LLM request, so late registration needs no prompt update.
const McpConnect = struct {
    /// Global handshake cap: a normal Node/Python MCP server answers
    /// initialize in well under 5 s. Each pending server is actually bounded by
    /// ITS mcp.json `timeout` (see mcp.Server.connectDeadlineMs, pi default 60 s);
    /// this cap only bounds the watchdog's own loop so it always exits.
    const CONNECT_TIMEOUT_MS: u64 = 60_000;

    mgr: *mcp.Manager,
    cfgs: []mcp.ServerConfig, // ownership moves to the thread
    alloc: std.mem.Allocator,
    io: std.Io,
    registry: *tools.Registry,
    exclude_list: ?[]const []const u8,
    mcp_allowlist: ?[]const []const u8,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    registered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Watchdog: a server that never answers `initialize` must not wedge
    /// shutdown forever. Each pending server is killed once its OWN deadline
    /// (mcp.json `timeout`, pi default 60 s) passes — the blocked handshake
    /// reads hit EOF and the connect pass finishes. Exits promptly once `done`
    /// is set (the run thread joins us).
    fn watchdog(self: *McpConnect) void {
        var waited_ms: u64 = 0;
        while (waited_ms < CONNECT_TIMEOUT_MS) : (waited_ms += 1000) {
            if (self.done.load(.acquire)) return;
            for (self.mgr.servers.items) |s| {
                if (s.connected) continue;
                if (waited_ms >= mcp.connectDeadlineMs(s.timeout_s)) {
                    if (s.child) |*c| c.kill(self.io);
                }
            }
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(1000), .real) catch return;
        }
        self.mgr.killPendingChildren();
    }

    fn run(self: *McpConnect) void {
        const wd = std.Thread.spawn(.{}, McpConnect.watchdog, .{self}) catch null;
        self.mgr.connectAll(self.cfgs);
        self.done.store(true, .release);
        if (wd) |t| t.join();
        mcp.freeConfigs(self.alloc, self.cfgs);
    }

    /// Register the connected servers' tools + apply the selection filters
    /// (idempotent). Assumes the thread has finished.
    fn registerOnce(self: *McpConnect) void {
        if (self.registered.swap(true, .acq_rel)) return;
        _ = self.mgr.registerTools(self.registry);
        applyMcpToolFilters(self.registry, self.exclude_list, self.mcp_allowlist);
        // tool_search auto-activation: the MCP tools are only visible NOW
        // (the startup pass ran before they registered).
        if (self.registry.find("tool_search") != null) {
            var want = false;
            for (self.registry.tools.items) |*tl| {
                if (!tl.active and tool_search.isSearchable(tl.exposure)) {
                    want = true;
                    break;
                }
            }
            _ = self.registry.setActive("tool_search", want);
        }
    }

    /// TUI tick hook (main thread, once per loop iteration): register once
    /// the handshake finished. Non-blocking while the thread runs.
    fn tick(self: *McpConnect, t: *tui.TUI) void {
        if (!self.done.load(.acquire)) return;
        if (self.registered.load(.acquire)) return;
        if (self.thread) |th| th.join();
        self.thread = null;
        self.registerOnce();
        t.mcp_connect_pending = false;
        reportProblems(self.mgr, self.registry, t);
        // A problem note landed in the scrollback from a tick (no keypress):
        // make the loop's idle redraw pick it up now instead of on next key.
        t.force_full_repaint = true;
    }

    /// Blocking variant: print mode and shutdown wait for the thread, then
    /// register (idempotent with tick).
    fn finish(self: *McpConnect) void {
        if (self.thread) |th| {
            th.join();
            self.thread = null;
        }
        self.registerOnce();
    }
};

/// TUI tick_fn shim (the TUI stores an opaque ctx).
fn mcpTickHook(ctx_ptr: *anyopaque, t: *tui.TUI) void {
    const mc: *McpConnect = @ptrCast(@alignCast(ctx_ptr));
    mc.tick(t);
}

/// pi `reportProblems`: a successful handshake is silent; only servers that
/// need the user are announced, with a pointer to /mcp — a server that
/// failed to connect, or tools that are registered but unreachable because
/// `tool_search` (their only access path) is not active.
fn reportProblems(mgr: *mcp.Manager, registry: *tools.Registry, t: *tui.TUI) void {
    for (mgr.servers.items) |srv| {
        if (srv.connected or !srv.enabled) continue;
        if (srv.error_msg) |e| {
            t.note("MCP server \"{s}\" failed: {s} — /mcp to fix", .{ srv.name, e });
        }
    }
    // Tools whose only access path is tool_search, while tool_search itself
    // is missing (--exclude-tools, an mcp__ allowlist without it) or inactive:
    // they can never be loaded.
    const search = registry.find("tool_search");
    const search_active = if (search) |s| s.active else false;
    if (!search_active) {
        var names_buf = std.array_list.Managed(u8).init(t.alloc);
        defer names_buf.deinit();
        for (registry.tools.items) |*tl| {
            if (tl.active or !tool_search.isSearchable(tl.exposure)) continue;
            if (names_buf.items.len > 0) names_buf.appendSlice(", ") catch break;
            names_buf.appendSlice(tl.name) catch break;
            if (names_buf.items.len > 200) {
                names_buf.appendSlice("…") catch {};
                break;
            }
        }
        if (names_buf.items.len > 0) {
            t.note("MCP tools unreachable (tool_search is not active): {s}", .{names_buf.items});
        }
    }
}

/// State the trust reload hook needs: everything main used to wire MCP up,
/// kept alive on main's stack for the whole session.
const TrustReloadCtx = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: *config.Config,
    cwd_abs: []const u8,
    user_mcp: []const u8,
    proj_mcp: []const u8,
    registry: *tools.Registry,
    mcp_mgr: *?*mcp.Manager,
    /// The startup background-connect state: its thread must be joined
    /// before the manager it connects is torn down (use-after-free).
    mcp_connect: *?McpConnect,
    exclude_list: ?[]const []const u8,
    mcp_allowlist: ?[]const []const u8,
    hooks_cfg: *hooks.HooksConfig,
    bus: *events.Bus,
};

/// /reload extension hot-reload hook (Q3C). The TUI calls this during
/// reloadResources; it swaps the global extension state and returns the new
/// tool count (or -1 when there is no extension state to reload).
fn extReloadCb(ctx_ptr: *anyopaque, t: *tui.TUI) i64 {
    _ = ctx_ptr;
    _ = t;
    return reloadExtensions();
}

/// Session-store handle for extension callbacks (set once in the TUI path
/// before the extension callbacks are wired; read at call time).
var ext_store_ptr: ?*ss.Store = null;
/// Q3G: the live session for pi.setActiveTools / pi.getAllTools (set right
/// after the session exists, like ext_store_ptr).
var ext_session_ptr: ?*agent.Session = null;

/// pi.setActiveTools(names|null): payload is a JSON array of names, or the
/// literal "null" to reset to "all tools".
fn extSetActiveToolsCb(udata: ?*anyopaque, json: [*:0]const u8) callconv(.c) void {
    _ = udata;
    const session = ext_session_ptr orelse return;
    const slice = std.mem.span(json);
    const alloc = std.heap.c_allocator;
    if (std.mem.eql(u8, slice, "null")) {
        session.setActiveToolOverride(null);
        return;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, slice, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .array) return;
    var names = std.array_list.Managed([]const u8).init(alloc);
    defer names.deinit();
    for (parsed.value.array.items) |it| {
        if (it == .string) names.append(it.string) catch return;
    }
    session.setActiveToolOverride(names.items);
}

/// pi.getAllTools(): the session registry as [{name, description}] (C-allocated).
fn extGetAllToolsCb(udata: ?*anyopaque, req: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    _ = udata; _ = req;
    const session = ext_session_ptr orelse return null;
    return session.allToolsJsonC();
}

/// pi.appendUsage(record) C callback (Q3C). `json` is the serialized
/// UsageRecord: { kind, provider, model, usage, note? }. Writes a
/// type:"usage" session entry (pi session-manager.appendUsage).
fn extAppendUsageCb(udata: ?*anyopaque, json: [*:0]const u8) callconv(.c) void {
    _ = udata;
    const st = ext_store_ptr orelse return;
    const slice = std.mem.span(json);
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, slice, .{}) catch return;
    defer parsed.deinit();
    const o = switch (parsed.value) {
        .object => |x| x,
        else => return,
    };
    const kind = extJsonStrField(o, "kind");
    const prov = extJsonStrField(o, "provider");
    const mid = extJsonStrField(o, "model");
    const note = extJsonStrField(o, "note");
    const usage = switch (o.get("usage") orelse return) {
        .object => |u| u,
        else => return,
    };
    // Re-serialize the usage object (c_allocator-backed parse keeps it alive
    // until deinit, which runs after this call).
    var ub = std.ArrayListUnmanaged(u8).empty;
    defer ub.deinit(std.heap.c_allocator);
    appendJsonValue(&ub, std.heap.c_allocator, .{ .object = usage }) catch return;
    st.recordUsage(kind orelse "extension", prov orelse "", mid orelse "", ub.items, note);
}

/// ctx.ui.notify(text) C callback (Q3C): renders a dim one-line note in the
/// TUI scrollback (pi renders these as transient status text).
fn extUiNotifyCb(udata: ?*anyopaque, text: [*:0]const u8) callconv(.c) void {
    const t: *tui.TUI = @ptrCast(@alignCast(udata orelse return));
    const slice = std.mem.span(text);
    t.addMessage(slice);
}

// Q3D: interactive extension UI (ctx.ui.select/confirm/input/editor). Runs a
// nested blocking modal on the calling thread (main or the turn watcher) and
// returns a c-allocator JSON value (null|true|false|"string"); C frees it.
fn extUiRequestCb(udata: ?*anyopaque, req_json: [*:0]const u8) callconv(.c) [*c]u8 {
    const t: *tui.TUI = @ptrCast(@alignCast(udata orelse return null));
    const r = t.uiRequest(std.mem.span(req_json)) orelse return null;
    return @ptrCast(r);
}

// Q3E: non-blocking extension UI state setters (ctx.ui.setStatus/...).
// The C trampoline hands a `{"op":..., ...}` JSON string; the TUI applies it
// under the render mutex and redraws. Runs on the calling thread (main or
// the turn watcher) — never blocks.
fn extUiStateCb(udata: ?*anyopaque, json: [*:0]const u8) callconv(.c) void {
    const t: *tui.TUI = @ptrCast(@alignCast(udata orelse return));
    t.applyExtUiState(std.mem.span(json));
}

fn extJsonStrField(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (o.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn appendJsonValue(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, v: std.json.Value) !void {
    switch (v) {
        .object => |o| {
            try out.append(alloc, '{');
            var first = true;
            for (o.keys()) |k| {
                if (!first) try out.append(alloc, ',');
                first = false;
                try writeJsonStrTo(out, alloc, k);
                try out.append(alloc, ':');
                try appendJsonValue(out, alloc, o.get(k).?);
            }
            try out.append(alloc, '}');
        },
        .array => |a| {
            try out.append(alloc, '[');
            for (a.items, 0..) |e, i| {
                if (i > 0) try out.append(alloc, ',');
                try appendJsonValue(out, alloc, e);
            }
            try out.append(alloc, ']');
        },
        .string => |s| try writeJsonStrTo(out, alloc, s),
        .integer => |n| {
            const s = std.fmt.allocPrint(alloc, "{d}", .{n}) catch return error.OutOfMemory;
            defer alloc.free(s);
            try out.appendSlice(alloc, s);
        },
        .float => |n| {
            if (std.math.isNan(n) or std.math.isInf(n)) {
                try out.appendSlice(alloc, "null");
            } else {
                const s = std.fmt.allocPrint(alloc, "{d}", .{n}) catch return error.OutOfMemory;
                defer alloc.free(s);
                try out.appendSlice(alloc, s);
            }
        },
        .number_string => |n| try out.appendSlice(alloc, n),
        .bool => |b| try out.appendSlice(alloc, if (b) "true" else "false"),
        .null => try out.appendSlice(alloc, "null"),
    }
}

fn writeJsonStrTo(out: *std.ArrayListUnmanaged(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try out.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            0x5C => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            0x08 => try out.appendSlice(alloc, "\\b"),
            0x0c => try out.appendSlice(alloc, "\\f"),
            else => {
                if (c < 0x20) {
                    const hex = "0123456789abcdef";
                    try out.appendSlice(alloc, "\\u00");
                    try out.append(alloc, hex[c / 16]);
                    try out.append(alloc, hex[c % 16]);
                } else {
                    try out.append(alloc, c);
                }
            },
        }
    }
    try out.append(alloc, '"');
}

fn trustReloadCb(ctx_ptr: *anyopaque, t: *tui.TUI, trusted: bool) void {
    const ctx: *TrustReloadCtx = @ptrCast(@alignCast(ctx_ptr));
    const alloc = ctx.alloc;
    if (!trusted) {
        t.note("Project resources are not loaded (untrusted)", .{});
        return;
    }
    // Rebuild the MCP manager with the project file included (pi loads
    // project mcp.json only for trusted projects).
    // Drop previously registered MCP tools FIRST (their name/desc slices
    // live inside the manager; it must not be freed while we still match
    // against them), then tear the manager down.
    const PrefixMatch = struct {
        fn pred(patterns: []const []const u8, name: []const u8) bool {
            return std.mem.startsWith(u8, name, patterns[0]);
        }
    };
    const ResourceMatch = struct {
        fn pred(patterns: []const []const u8, name: []const u8) bool {
            _ = patterns;
            return mcp.isMcpToolName(name) and !std.mem.startsWith(u8, name, "mcp__");
        }
    };
    // The startup background handshake may still be running against the old
    // manager: join it (finish() is idempotent) BEFORE the tool sweep — a
    // late registration must not survive it — and before deinit.
    if (ctx.mcp_connect.*) |*mc| mc.finish();
    const mcp_prefix: []const u8 = "mcp__";
    ctx.registry.removeMatchingOn(&.{mcp_prefix}, PrefixMatch.pred);
    ctx.registry.removeMatchingOn(&.{"resource"}, ResourceMatch.pred);
    if (ctx.mcp_mgr.*) |old| {
        mcp.Manager.setGlobal(null);
        old.deinit();
        alloc.destroy(old);
        ctx.mcp_mgr.* = null;
    }
    blk: {
        const mgr = alloc.create(mcp.Manager) catch break :blk;
        mgr.* = mcp.Manager.init(alloc, ctx.io);
        mgr.auth_path = std.fmt.allocPrint(alloc, "{s}/mcp-auth.json", .{ctx.cfg.base_dir}) catch break :blk;
        mcp.Manager.setGlobal(mgr);
        const cfgs = mcp.loadConfig(alloc, ctx.io, ctx.user_mcp, ctx.proj_mcp) catch break :blk;
        defer mcp.freeConfigs(alloc, cfgs); // rememberConfigs keeps its own dupe
        mgr.rememberConfigs(cfgs);
        mgr.connectAll(cfgs);
        _ = mgr.registerTools(ctx.registry);
        _ = mcp.registerResourceTools(mgr, ctx.registry);
        ctx.mcp_mgr.* = mgr;
        reportProblems(mgr, ctx.registry, t);
    }
    // Replay the tool-selection filters over the fresh MCP tools.
    if (ctx.exclude_list) |ex| {
        ctx.registry.removeMatchingOn(ex, struct {
            fn pred(patterns: []const []const u8, name: []const u8) bool {
                return mcp.isMcpToolName(name) and selection.matchesAny(name, patterns);
            }
        }.pred);
    }
    if (ctx.mcp_allowlist) |allow| {
        ctx.registry.removeMatchingOn(allow, struct {
            fn pred(patterns: []const []const u8, name: []const u8) bool {
                return mcp.isMcpToolName(name) and !selection.matchesAny(name, patterns);
            }
        }.pred);
    }
    // Project MCP tools may be searchable — keep tool_search available.
    _ = ctx.registry.setActive("tool_search", true);

    // Reload hooks (project hooks.json now included) and re-register the
    // command tools (project settings may add more).
    hooks.freeConfig(alloc, ctx.hooks_cfg);
    ctx.hooks_cfg.* = hooks.loadConfig(alloc, ctx.io, ctx.cfg.base_dir, ctx.cwd_abs, true) catch ctx.hooks_cfg.*;
    for (ctx.cfg.command_tools) |*ct| {
        ctx.registry.register(.{
            .name = ct.name,
            .description = ct.description,
            .parameters_json = ct.schema_json,
            .execute = command_tools.execute,
            .exposure = "direct",
            .active = true,
        }) catch continue;
    }
    command_tools.setGlobal(ctx.cfg.command_tools);
}

/// Events -> hooks.json scripts (Phase I2 bridge). Synchronous; runs on the
/// caller's thread (tool worker threads for tool events — safe, hooks are
/// short-lived subprocesses).
const HooksListener = struct {
    cfg: *hooks.HooksConfig,
    io: std.Io,
    cwd: []const u8,

    fn onEvent(ctx: *anyopaque, event: events.Event, bus_alloc: std.mem.Allocator) ?[]const u8 {
        const self: *HooksListener = @ptrCast(@alignCast(ctx));
        switch (event) {
            .pre_tool_call => |p| {
                return hooks.preToolCall(self.cfg, bus_alloc, self.io, p.name, p.args_json, self.cwd);
            },
            .post_tool_call => |p| {
                hooks.postToolCall(self.cfg, bus_alloc, self.io, p.name, p.args_json, p.result, self.cwd);
                return null;
            },
            .input => |text| {
                return hooks.runPayloadSection(self.cfg.input, bus_alloc, self.io, "input", text, self.cwd);
            },
            else => return null,
        }
    }
};

/// Events -> JS extension runtime (Q3 bridge). Maps the internal bus events
/// to pi extension event names and dispatches them to the loaded extension
/// handlers. `pre_tool_call` is a gate: a handler returning `{block:true}`
/// blocks the call (its `reason` is fed back to the model), mirroring
/// hooks.json's blocking flow.
const ExtListener = struct {
    cwd: []const u8,

    fn onEvent(ctx: *anyopaque, event: events.Event, bus_alloc: std.mem.Allocator) ?[]const u8 {
        _ = ctx;
        const rt = ext.getGlobal() orelse return null;
        switch (event) {
            .pre_tool_call => |p| {
                const name = jsonStr(bus_alloc, p.name) catch return null;
                defer bus_alloc.free(name);
                const ej = std.fmt.allocPrint(bus_alloc,
                    "{{\"toolName\":{s},\"toolCallId\":\"\",\"input\":{s}}}",
                    .{ name, p.args_json }) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("tool_call", ej)) |ret| {
                    defer bus_alloc.free(ret);
                    // A returned object that blocks: {block:true, reason}.
                    const parsed = tools.parseArgs(ret, bus_alloc) orelse return null;
                    defer parsed.deinit();
                    if (tools.getBool(parsed.value, "block") orelse false) {
                        const reason = tools.getStr(parsed.value, "reason");
                        return bus_alloc.dupe(u8, reason orelse "blocked by extension") catch null;
                    }
                }
                return null;
            },
            .post_tool_call => |p| {
                const name = jsonStr(bus_alloc, p.name) catch return null;
                defer bus_alloc.free(name);
                const result = jsonStr(bus_alloc, p.result) catch return null;
                defer bus_alloc.free(result);
                const is_err = if (p.is_error) "true" else "false";
                const ej = std.fmt.allocPrint(bus_alloc,
                    "{{\"toolName\":{s},\"toolCallId\":\"\",\"input\":{s},\"result\":{s},\"isError\":{s},\"durationMs\":{d}}}",
                    .{ name, p.args_json, result, is_err, p.duration_ms }) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("tool_result", ej)) |ret| bus_alloc.free(ret);
                return null;
            },
            .input => |text| {
                const t = jsonStr(bus_alloc, text) catch return null;
                defer bus_alloc.free(t);
                const ej = std.fmt.allocPrint(bus_alloc, "{{\"text\":{s}}}", .{t}) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("input", ej)) |ret| bus_alloc.free(ret);
                return null;
            },
            .session_start => {
                if (rt.emit("session_start", "{\"reason\":\"startup\"}")) |ret| bus_alloc.free(ret);
                return null;
            },
            .compaction => {
                if (rt.emit("session_compact", "{}")) |ret| bus_alloc.free(ret);
                return null;
            },
            // ---- Q3F: pi lifecycle events ----
            .turn_start => |p| {
                const ej = std.fmt.allocPrint(bus_alloc, "{{\"type\":\"turn_start\",\"turnIndex\":{d}}}", .{p.index}) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("turn_start", ej)) |ret| bus_alloc.free(ret);
                return null;
            },
            .turn_end => |p| {
                const ej = std.fmt.allocPrint(bus_alloc, "{{\"type\":\"turn_end\",\"turnIndex\":{d},\"outcome\":\"{s}\"}}", .{ p.index, p.outcome }) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("turn_end", ej)) |ret| bus_alloc.free(ret);
                return null;
            },
            .agent_start => {
                if (rt.emit("agent_start", "{}")) |ret| bus_alloc.free(ret);
                return null;
            },
            .agent_end => |p| {
                const ej = std.fmt.allocPrint(bus_alloc, "{{\"type\":\"agent_end\",\"outcome\":\"{s}\"}}", .{p.outcome}) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("agent_end", ej)) |ret| bus_alloc.free(ret);
                return null;
            },
            .message_start => |p| {
                const ej = std.fmt.allocPrint(bus_alloc, "{{\"type\":\"message_start\",\"message\":{{\"role\":\"{s}\"}}}}", .{p.role}) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("message_start", ej)) |ret| bus_alloc.free(ret);
                return null;
            },
            .message_end => |p| {
                const ej = std.fmt.allocPrint(bus_alloc, "{{\"type\":\"message_end\",\"message\":{{\"role\":\"{s}\"}}}}", .{p.role}) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("message_end", ej)) |ret| bus_alloc.free(ret);
                return null;
            },
            .before_agent_start => |p| {
                // pi before_agent_start: handlers may return
                // {"systemPrompt":"..."} which replaces the turn's system
                // prompt (first handler wins — emitBlocking short-circuits).
                const pr = jsonStr(bus_alloc, p.prompt) catch return null;
                defer bus_alloc.free(pr);
                const ej = std.fmt.allocPrint(bus_alloc,
                    "{{\"type\":\"before_agent_start\",\"messageType\":\"user\",\"prompt\":{s}}}",
                    .{pr}) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("before_agent_start", ej)) |ret| {
                    // A non-null non-empty return is the override JSON.
                    if (ret.len > 0) return ret; // caller frees (bus_alloc)
                    bus_alloc.free(ret);
                }
                return null;
            },
            .user_bash => |p| {
                // pi user_bash: a {"block":true,"reason"} (or plain-text)
                // return prevents the local execution.
                const cmd = jsonStr(bus_alloc, p.command) catch return null;
                defer bus_alloc.free(cmd);
                const cwdj = jsonStr(bus_alloc, p.cwd) catch return null;
                defer bus_alloc.free(cwdj);
                const exc = if (p.exclude_from_context) "true" else "false";
                const ej = std.fmt.allocPrint(bus_alloc,
                    "{{\"type\":\"user_bash\",\"command\":{s},\"excludeFromContext\":{s},\"cwd\":{s}}}",
                    .{ cmd, exc, cwdj }) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("user_bash", ej)) |ret| {
                    defer bus_alloc.free(ret);
                    // JSON {block:true,reason} → reason; plain text → itself.
                    if (tools.parseArgs(ret, bus_alloc)) |parsed| {
                        var pd = parsed;
                        defer pd.deinit();
                        if (tools.getBool(pd.value, "block") orelse false) {
                            const reason = tools.getStr(pd.value, "reason") orelse "blocked by extension";
                            return bus_alloc.dupe(u8, reason) catch null;
                        }
                        return null;
                    }
                    // Not JSON: treat the whole text as the block reason when
                    // non-empty (mirrors hooks exit-2 stderr semantics).
                    if (ret.len > 0) return bus_alloc.dupe(u8, ret) catch null;
                }
                return null;
            },
            .before_compact => |p| {
                // pi session_before_compact: {"cancel":true} cancels.
                const ej = std.fmt.allocPrint(bus_alloc, "{{\"type\":\"session_before_compact\",\"reason\":\"{s}\"}}", .{p.reason}) catch return null;
                defer bus_alloc.free(ej);
                if (rt.emit("session_before_compact", ej)) |ret| {
                    defer bus_alloc.free(ret);
                    if (tools.parseArgs(ret, bus_alloc)) |parsed| {
                        var pd = parsed;
                        defer pd.deinit();
                        if (tools.getBool(pd.value, "cancel") orelse false) {
                            const reason = tools.getStr(pd.value, "reason") orelse "cancelled by extension";
                            return bus_alloc.dupe(u8, reason) catch null;
                        }
                    }
                }
                return null;
            },
        }
    }
};

/// Quote + escape `s` as a JSON string literal, allocating from `alloc`.
/// Returns an owned slice (free with `alloc`); the caller frees it after the
/// format call that consumes it.
fn jsonStr(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    try out.append('"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice("\\\""),
            '\\' => try out.appendSlice("\\\\"),
            '\n' => try out.appendSlice("\\n"),
            '\r' => try out.appendSlice("\\r"),
            '\t' => try out.appendSlice("\\t"),
            else => {
                if (c < 0x20) continue;
                try out.append(c);
            },
        }
    }
    try out.append('"');
    return try out.toOwnedSlice();
}

/// Discover and load JS extensions (pi alignment, Q3). Scans
/// `$PI_CODING_AGENT_DIR/extensions/` (global) and `.pi/extensions/`
/// (project-local, only when the project is trusted) for `.js` files, plus
/// any explicit `-e`/`--extension` paths (which load even under
/// `--no-extensions`), loads each into a single QuickJS runtime, registers
/// their `registerTool` tools into `registry`, and adds an event listener
/// that dispatches bus events to `pi.on` handlers.
/// Non-fatal: a broken extension is reported and skipped.
/// Returns the loaded runtime (owned by the caller, must `deinit` +
/// `ext.setGlobal(null)`), or null if none loaded.
fn loadExtensions(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, registry: *tools.Registry, bus: *events.Bus, config_dir: []const u8, explicit_paths: []const []const u8, no_extensions: bool, project_trusted: bool) !?*ExtState {
    // Candidate directories: global then project (project-local entries load
    // only after the project is trusted, pi docs/extensions.md).
    const global_dir = std.fmt.allocPrint(alloc, "{s}/extensions", .{config_dir}) catch return null;
    errdefer alloc.free(global_dir);
    const proj_dir = std.fmt.allocPrint(alloc, "{s}/.pi/extensions", .{cwd}) catch return null;
    errdefer alloc.free(proj_dir);

    // Collect .js files: explicit -e paths first (always honored), then the
    // discovered dirs (skipped entirely under --no-extensions).
    var files = std.array_list.Managed([]const u8).init(alloc);
    errdefer files.deinit();
    for (explicit_paths) |p| {
        const path = std.fs.path.join(alloc, &.{ p }) catch continue;
        errdefer alloc.free(path);
        try files.append(path);
    }
    if (!no_extensions) {
        var seen_names = std.array_list.Managed([]const u8).init(alloc);
        errdefer seen_names.deinit();
        var dirs = std.array_list.Managed([]const u8).init(alloc);
        errdefer dirs.deinit();
        try dirs.append(global_dir);
        if (project_trusted) try dirs.append(proj_dir);
        for (dirs.items) |dir| {
        var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var it = d.iterateAssumeFirstIteration();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file) continue;
            if (!std.mem.endsWith(u8, e.name, ".js")) continue;
            // Skip if a file with the same basename was already added (global
            // is scanned first; project second, so project wins by being added
            // first into `seen` — we check seen before adding).
            const dup = for (seen_names.items) |n| {
                if (std.mem.eql(u8, n, e.name)) break true;
            } else false;
            if (dup) continue;
            try seen_names.append(e.name);
            const path = std.fs.path.join(alloc, &.{ dir, e.name }) catch continue;
            errdefer alloc.free(path);
            try files.append(path);
        }
    }}
    if (files.items.len == 0) return null;

    const rt_ptr = try alloc.create(ext.Runtime);
    errdefer alloc.destroy(rt_ptr);
    rt_ptr.* = ext.Runtime.init(alloc) catch {
        alloc.destroy(rt_ptr);
        return null;
    };
    const rt = rt_ptr;
    errdefer rt.deinit();
    const st = try alloc.create(ExtState);
    errdefer alloc.destroy(st);
    st.* = .{
        .alloc = alloc,
        .io = io,
        .rt = rt,
        .listener = undefined,
        .registry = registry,
        .cwd = cwd,
        .config_dir = config_dir,
        .explicit_paths = explicit_paths,
        .no_extensions = no_extensions,
        .project_trusted = project_trusted,
    };
    for (files.items) |path| {
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch {
            std.debug.print("[ext] cannot read {s}\n", .{path});
            continue;
        };
        rt.loadModule(data, path);
        alloc.free(data);
    }
    for (rt.load_errors.items) |e| std.debug.print("[ext] {s}\n", .{e});

    // Register extension tools into the registry.
    var added: usize = 0;
    for (rt.tools.items) |t| {
        const tool = tools.Tool{ .name = t.name, .description = t.description, .parameters_json = t.parameters_json, .execute = executeExtTool };
        registry.register(tool) catch continue;
        added += 1;
    }
    if (added > 0) std.debug.print("[ext] loaded {d} tool(s) from {d} file(s)\n", .{ added, files.items.len });

    // Dispatch bus events to extension handlers. The listener is heap-allocated
    // so it outlives this function (the bus holds its pointer for the process);
    // the caller must `alloc.destroy` it.
    const ext_listener = alloc.create(ExtListener) catch {
        rt.deinit();
        alloc.destroy(rt);
        alloc.destroy(st);
        return null;
    };
    ext_listener.* = .{ .cwd = cwd };
    st.listener = ext_listener;
    bus.add(events.Listener{ .ctx = ext_listener, .onEvent = ExtListener.onEvent }) catch {
        alloc.destroy(ext_listener);
        rt.deinit();
        alloc.destroy(rt);
        alloc.destroy(st);
        return null;
    };

    ext.setGlobal(rt);
    return st;
}

/// Global extension state (single-process; mirrors mcp.Manager.setGlobal).
/// `extStateGlobal` is the heap-allocated state or null; /reload swaps it.
pub const ExtState = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    rt: *ext.Runtime,
    listener: *ExtListener,
    registry: *tools.Registry,
    cwd: []const u8,
    config_dir: []const u8,
    explicit_paths: []const []const u8,
    no_extensions: bool,
    project_trusted: bool,

    pub fn deinit(self: *ExtState) void {
        ext.setGlobal(null);
        self.rt.deinit();
        self.alloc.destroy(self.rt);
        self.alloc.destroy(self.listener);
    }
};

var extStateGlobal: ?*ExtState = null;

pub fn extState() ?*ExtState {
    return extStateGlobal;
}

/// /reload hot-reload (Q3C): drop the current runtime's tools + bus listener,
/// re-scan the extension dirs, and re-register. Returns the number of tools
/// now registered, or -1 if the reload failed (old state kept).
fn reloadExtensions() i64 {
    const st = extStateGlobal orelse return -1;
    // Unload the old runtime: remove extension tools (identified by their
    // executor fn) and the bus listener, then deinit.
    for (st.registry.tools.items) |*t| {
        if (t.execute == executeExtTool) _ = st.registry.remove(t.name);
    }
    if (events.getGlobal()) |bus| _ = bus.remove(@ptrCast(st.listener));
    const trusted = st.project_trusted;
    st.deinit();
    const fresh = loadExtensions(st.alloc, st.io, st.cwd, st.registry, events.getGlobal() orelse return -1, st.config_dir, st.explicit_paths, st.no_extensions, trusted) catch return -1;
    if (fresh) |f| {
        extStateGlobal = f;
        var n: i64 = 0;
        for (f.registry.tools.items) |*t| {
            if (t.execute == executeExtTool) n += 1;
        }
        return n;
    }
    return 0;
}

/// Registry Tool executor for extension tools (Q3). Looks up the global
/// runtime, finds the tool by name, and runs it. The JS return value is JSON;
/// if it is an object with a `content` array of text blocks (pi's shape) the
/// texts are joined, otherwise the raw string is used.
fn executeExtTool(tool: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    const alloc = ctx.alloc;
    const rt = ext.getGlobal() orelse
        return .{ .content = alloc.dupe(u8, "error: extension runtime unavailable") catch "", .is_error = true };
    var index: ?c_int = null;
    for (rt.tools.items) |t| {
        if (std.mem.eql(u8, t.name, tool.name)) {
            index = t.index;
            break;
        }
    }
    const idx = index orelse
        return .{ .content = alloc.dupe(u8, "error: unknown extension tool") catch "", .is_error = true };
    const out = rt.runTool(idx, args_json) orelse
        return .{ .content = alloc.dupe(u8, "error: extension tool failed") catch "", .is_error = true };
    defer alloc.free(out);
    // Unwrap pi's { content: [{type:"text",text}], isError } shape if present.
    const trimmed = std.mem.trim(u8, out, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        const parsed = tools.parseArgs(out, alloc) orelse return .{ .content = out, .is_error = false };
        defer parsed.deinit();
        const obj = parsed.value;
        var is_error = false;
        if (tools.getBool(obj, "isError") orelse false) is_error = true;
        const text: []const u8 = out;
        if (tools.getStr(obj, "content") != null) {
            const o = switch (obj) {
                .object => |o| o,
                else => return .{ .content = out, .is_error = false },
            };
            const cv = o.get("content");
            if (cv) |v| switch (v) {
                .array => |a| {
                    var joined = std.array_list.Managed(u8).init(alloc);
                    errdefer joined.deinit();
                    var first = true;
                    for (a.items) |item| {
                        if (item == .object) {
                            const io = item.object.get("text");
                            if (io) |tv| {
                                if (tv == .string) {
                                    if (!first) joined.append('\n') catch {};
                                    joined.appendSlice(tv.string) catch {};
                                    first = false;
                                }
                            }
                        }
                    }
                    if (joined.items.len > 0) {
                        const j = joined.toOwnedSlice() catch out;
                        return .{ .content = j, .is_error = is_error };
                    }
                },
                else => {},
            };
        }
        return .{ .content = text, .is_error = is_error };
    }
    return .{ .content = out, .is_error = false };
}

/// `zpi --help` / `-h`. Mirrors pi's flag set; printed before any config
/// load so it works on an unconfigured machine.
/// "zpi v0.1.0 (abc1234, 2026-12-04)". Dev builds say (dev).
pub fn printVersion() void {
    const bi = build_info;
    if (bi.build_date.len > 0 and !std.mem.eql(u8, bi.commit, "dev")) {
        std.debug.print("zpi v{s} ({s}, {s})\n", .{ bi.version, bi.commit, bi.build_date });
    } else if (!std.mem.eql(u8, bi.commit, "dev")) {
        std.debug.print("zpi v{s} ({s})\n", .{ bi.version, bi.commit });
    } else {
        std.debug.print("zpi v{s} (dev)\n", .{bi.version});
    }
}

/// `zpi gui`: serve the embedded UI on loopback, bridge browser ↔ Rpc,
/// open the browser, block until Ctrl+C. Everything the TUI/RPC modes use
/// (model, provider, MCP, tools, session) is already set up on `session`.
fn runGui(
    alloc: std.mem.Allocator,
    io: std.Io,
    session: *agent.Session,
    cfg: *config.Config,
    sessions_dir: []const u8,
    cwd_abs: []const u8,
    opts: gui_server.Options,
    no_browser: bool,
    init_environ: std.process.Environ,
    home_dir: ?[]const u8,
    project_trusted: bool,
) void {
    // Version identity for the TUI header / /bug / /changelog (see also
    // gui_server.build_version below).
    tui.version_str = @import("build_info").version;
    gui_server.build_version = @import("build_info").version;
    gui_server.build_commit = @import("build_info").commit;
    // Structured events go to the hub (both the agent's jsonEvent stream and
    // Rpc's responses), never to stdout — the terminal only shows the URL.
    const rpc = alloc.create(rpcmod.Rpc) catch {
        std.debug.print("zpi gui: out of memory\n", .{});
        std.process.exit(1);
    };
    rpc.* = rpcmod.Rpc.init(alloc, io, session, cfg, sessions_dir, cwd_abs, std.Io.File.stdout());
    rpc.installContextGuard();
    rpc.installAbortFlag();
    // One writer per session (spec §5.3): the GUI takes the session lock on
    // new/switch and re-checks it before every prompt; takeover rewrites it.
    rpc.configureLock(@import("src/core/session_lock.zig").Frontend.gui, @as(i64, platform.pid()));
    // `/skill:name` on the prompt path discovers skills with the same
    // trust/home context the TUI uses.
    rpc.configureSkills(home_dir, project_trusted);
    var server = gui_server.GuiServer.init(alloc, io, opts, rpc);
    // Multi-session tabs: the server can build additional Session/Rpc pairs
    // (open_tab) sharing the config/registry — each tab is an independent
    // turn engine with its own job thread and per-session abort flag.
    server.boot_pid = @as(i64, platform.pid());
    server.tab_factory = .{
        .alloc = alloc,
        .io = io,
        .cfg = cfg,
        .registry = session.registry,
        .sessions_dir = sessions_dir,
        .cwd_abs = cwd_abs,
        .home_dir = home_dir,
        .project_trusted = project_trusted,
    };
    // ZPI_GUI_TOKEN pins the token for long-running services (docs/remote.md).
    // Malformed values are ignored with a warning — never a weaker token.
    if (platform.envGet(init_environ, "ZPI_GUI_TOKEN")) |fixed| {
        if (!server.setFixedToken(std.mem.sliceTo(fixed, 0))) {
            std.debug.print("zpi gui: ZPI_GUI_TOKEN must be 32 lowercase hex chars; using a random token\n", .{});
        }
    }
    session.quiet = true;
    // Tag 0: the boot tab's events carry {"tag":0,...} like every other
    // tab, so the frontend can filter per-tab streams. (Unwrapped events
    // would bypass the tab filter and bleed into whichever tab is active.)
    server.boot_sink.server = &server;
    server.boot_sink.tag = 0;
    session.json_sink = server.boot_sink.sink();
    rpc.out_sink = server.boot_sink.sink();
    // Claim the session lock now (the store exists). If another live
    // process holds it, the browser boots into read-only with a banner +
    // takeover; otherwise the GUI is the writer for this session.
    _ = rpc.acquireInitialLock();

    // Approval mode: a blocking pre_tool_call listener on the shared event
    // bus (hooks.json is the other listener). Off by default; the browser
    // turns it on with set_approval. Pending calls pause the tool's worker
    // thread until /api/approve decides.
    const gate = alloc.create(gui_approval.Gate) catch {
        std.debug.print("zpi gui: out of memory\n", .{});
        std.process.exit(1);
    };
    gate.* = gui_approval.Gate.init(alloc, io);
    gate.notify = gui_server.notifyViaHub;
    gate.notify_ctx = &server;
    if (events.getGlobal()) |bus| bus.add(gate.listener()) catch {};
    server.approval = gate;

    server.listen() catch |e| {
        if (opts.port != 0) {
            std.debug.print("zpi gui: cannot listen on {s}:{d} ({s}); try --port 0\n", .{ opts.host, opts.port, @errorName(e) });
        } else {
            std.debug.print("zpi gui: cannot find a free port ({s})\n", .{@errorName(e)});
        }
        std.process.exit(1);
    };
    server.start() catch {
        std.debug.print("zpi gui: cannot start accept loop\n", .{});
        std.process.exit(1);
    };

    // `0.0.0.0` / `::` mean "every interface": fine to bind, useless to
    // open. Show (and open) the loopback form and hint at the LAN address.
    const display_host = if (std.mem.eql(u8, opts.host, "0.0.0.0") or std.mem.eql(u8, opts.host, "::") or std.mem.eql(u8, opts.host, "::0"))
        "127.0.0.1"
    else
        opts.host;
    var url_buf: [256]u8 = undefined;
    var base_buf: [128]u8 = undefined;
    const url = server.urlWith(display_host, &url_buf); // carries ?token= once; the server trades it for a cookie
    const base = server.baseUrlWith(display_host, &base_buf);
    std.debug.print("zpi gui · {s}\n", .{base});
    if (!std.mem.eql(u8, display_host, opts.host)) {
        std.debug.print("  (bound to {s}; from another device use this machine's LAN IP with port {d})\n", .{ opts.host, server.bound_port });
    }
    std.debug.print("  token {s}\n", .{server.token});
    const remote = !std.mem.eql(u8, opts.host, "127.0.0.1") and !std.mem.eql(u8, opts.host, "localhost") and !std.mem.eql(u8, opts.host, "::1");
    if (remote) {
        // Fixed-width lines so the box lines up in any font.
        std.debug.print(
            "\n"
            ++ "  ┌─ WARNING ────────────────────────────────────────────────────────────┐\n"
            ++ "  │ Listening on {s: <55} │\n"
            ++ "  │ Without a TLS reverse proxy in front, EVERYTHING travels in          │\n"
            ++ "  │ cleartext: the token, your prompts, the model's output, tool         │\n"
            ++ "  │ results. Use only on a network you trust. See docs/remote.md.        │\n"
            ++ "  └──────────────────────────────────────────────────────────────────────┘\n\n",
            .{opts.host},
        );
    }

    if (!no_browser) {
        // Give /api/health a moment so the browser never shows a connection
        // error, then hand it the URL. Not fatal if nothing opens.
        var waited: usize = 0;
        while (waited < 20) : (waited += 1) {
            if (gui_server.probeHealth(io, base)) break;
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
        }
        if (!gui_browser.open(io, url)) {
            std.debug.print("  (could not open a browser — open this in any browser:\n   {s})\n", .{url});
        }
    } else {
        std.debug.print("  open in a browser: {s}\n", .{url});
    }

    // Agent thread: the Rpc job loop (prompt runs the whole turn inline).
    const agent_thread = std.Thread.spawn(.{}, rpcThread, .{rpc}) catch {
        std.debug.print("zpi gui: cannot start agent thread\n", .{});
        std.process.exit(1);
    };
    // Main thread: wait for Ctrl+C. The signal handler only flips a flag
    // (async-signal-safe); we poll it, then shut everything down in order.
    gui_shutdown.store(false, .release);
    gui_running.store(true, .release);
    while (!gui_shutdown.load(.acquire)) {
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(100), .awake) catch {};
    }
    std.debug.print("\nzpi gui: shutting down\n", .{});
    server.stop(); // wakes SSE waiters, sets rpc.quit, closes listener
    agent_thread.join();
    server.deinit();
}

fn rpcThread(rpc: *rpcmod.Rpc) void {
    rpc.runJobs();
}

/// Console facts for the terminal probe. On Windows these come from the
/// kernel32 calls `terminal.enableVirtualTerminal()` already makes; on
/// POSIX every pty does VT + UTF-8 so the defaults hold.
fn consoleSetupNow(io: std.Io) terminal_probe.ConsoleSetup {
    _ = io;
    if (builtin.os.tag != .windows) return .{};
    // Runs the same calls the TUI would; the result is cached in terminal.zig
    // (vt_state) and the code-page outcome is reflected by the return.
    terminal.enableVirtualTerminal();
    return .{
        .utf8_out = terminal.console_utf8,
        .utf8_in = terminal.console_utf8,
        .vt = terminal.vtAvailable(),
        .cjk_calibrated = terminal.vt_state == .calibrated,
    };
}

/// Windows pre-1903 conhost: the console refused VT processing, so every
/// escape sequence would print literally — no cursor addressing, no alt
/// screen, no colours. No full-screen TUI can run there (vim and pi are in
/// the same boat); say so once and point at the browser UI instead of
/// dumping garbage. Returns true when the caller must not start the TUI.
fn consoleVtUnavailable() bool {
    if (builtin.os.tag != .windows) return false;
    if (terminal.vtAvailable()) return false;
    std.debug.print(
        \\zpi: this console does not support VT sequences (Windows 10 before
        \\1903, or a legacy host). The terminal UI cannot run here.
        \\
        \\  zpi doctor     terminal capability report
        \\  zpi gui        the full interface in a browser
        \\
    , .{});
    return true;
}

/// Human-readable terminal report. Always exit 0: a diagnosis is not an
/// error, even when every degradation is active.
fn printDoctor(io: std.Io, r: *const terminal_probe.Report, tui_mode_name: []const u8) void {
    _ = io;
    std.debug.print(
        \\zpi doctor — terminal capability report
        \\
        \\  terminal      : {s}
        \\  color         : {s}
        \\  utf-8         : {s}
        \\  vt sequences  : {s}
        \\  alt screen    : {s}
        \\  cjk width     : {s}
        \\
    , .{
        r.terminal.displayName(),
        switch (r.color) {
            .truecolor => "truecolor (24-bit)",
            .@"256" => "256",
            .@"16" => "16",
        },
        if (r.utf8) "yes" else "NO",
        if (r.vt) "yes" else "NO",
        if (r.alt_screen) "yes" else "no (inline mode)",
        if (r.cjk_width_calibrated) "calibrated" else "default (unmeasured)",
    });
    // A settings.json that pins fullscreen keeps auto from helping on a
    // terminal that cannot drive the alt screen. Say so.
    if (!r.degraded() and r.terminal == .conhost and std.mem.eql(u8, tui_mode_name, "fullscreen")) {
        std.debug.print(
            \\
            \\  settings.json has tuiMode=fullscreen but this is classic conhost:
            \\  the transcript cannot be scrolled back after exit. Remove the key
            \\  (auto will pick inline mode here) or set ZPI_ALT_SCREEN=0.
            \\
        , .{});
    }
    if (r.degraded()) {
        std.debug.print("  degradations : ", .{});
        for (r.degradations(), 0..) |d, i| {
            if (i > 0) std.debug.print(", ", .{});
            std.debug.print("{s}", .{d.name()});
        }
        std.debug.print("\n", .{});
        if (r.inline_forced) {
            // The user asked for inline; it is not a limitation.
            std.debug.print("  note          : ZPI_ALT_SCREEN=0 — inline mode requested, transcript stays in the scrollback\n", .{});
        } else if (!r.alt_screen) {
            std.debug.print(
                \\
                \\  This terminal cannot drive the full-screen TUI reliably, so zpi
                \\  will use inline mode (transcript stays in the scrollback).
                \\  For the full experience run `zpi gui` in any browser.
                \\
            , .{});
        } else if (r.degradations().len > 0) {
            std.debug.print("  note          : reduced fidelity (see above); `zpi gui` renders in a browser and is unaffected\n", .{});
        }
    } else {
        std.debug.print("  degradations : none\n", .{});
    }
}

fn printUsage() void {
    std.debug.print(
        \\zpi — pi coding agent, in Zig (https://pi.dev)
        \\
        \\Usage: zpi [options] [prompt] [@file...]
        \\
        \\Modes
        \\  (default)              interactive TUI (starts even with no model configured)
        \\  -p, --print             one prompt, print the answer, exit
        \\  --mode text|json|rpc    text (default with -p) / JSONL events / JSONL rpc on stdin
        \\  --no-tui                (accepted for pi compatibility)
        \\
        \\Model
        \\  -m, --model <ref>       provider/id, id, or fuzzy name; ":level" suffix sets thinking
        \\  --model-id <id>         exact model id
        \\  --provider <name>       restrict --model to one provider
        \\  --api-key <key>         override the provider API key
        \\  --thinking <level>      off | low | medium | high | xhigh | max
        \\  --models <a,b>          restrict the model list (supports provider/* globs)
        \\  --list-models           print the available models and exit
        \\
        \\Session
        \\  -c, --continue          continue the most recent session in this directory
        \\  -r, --resume <id>       resume a session by id
        \\  --session <id>          continue a session by id (pi: --session)
        \\  --session-id <uuid>     use this id for a new session
        \\  --session-dir <dir>     session storage directory
        \\  --fork                  fork instead of resuming in place
        \\  --name <name>           name the new session
        \\  --no-session            do not persist this session
        \\  --list-sessions         list sessions and exit
        \\
        \\Tools / context
        \\  -t, --tools <list>      only these tools
        \\  -xt, --exclude-tools <list>
        \\  -nt, --no-tools         disable all tools
        \\  -nbt, --no-builtin-tools
        \\  -a, --approve           auto-approve tool calls (pi: yolo)
        \\  -na, --no-approve       never auto-approve
        \\  --append-system-prompt <text>
        \\  --system-prompt <text>  replace the system prompt
        \\  --no-context-files      skip AGENTS.md / CLAUDE.md injection
        \\  --no-mcp                skip MCP servers
        \\  -e, --extension <path>  load a JS extension file (repeatable)
        \\  -ne, --no-extensions    disable extension discovery (pi)
        \\                          (-e paths still load)
        \\  --cwd <dir>             working directory
        \\
        \\Other
        \\  --install               install THIS binary to ~/.local/bin, then exit
        \\                          (offline; for manually-downloaded builds)
        \\  --update [version]      fetch the latest (or given) release over the
        \\                          network and install it, then exit
        \\  mcp list|add|remove|login|logout   manage MCP servers
        \\  --quiet                 suppress match notes
        \\  --verbose               transport / retry diagnostics on stderr
        \\  gui [--port N] [--host ADDR] [--no-browser]
        \\                          browser UI on a local server (see docs)
        \\  doctor [--json]         report terminal capabilities and exit
        \\  --version               print version and exit
        \\  -h, --help              this text
        \\
        \\Config lives in $PI_CODING_AGENT_DIR (default ~/.pi/agent), shared with pi:
        \\  models.json   custom providers     auth.json     keys saved by /login
        \\  settings.json defaults and switches  sessions/     transcripts
        \\
    , .{});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const alloc = init.gpa;

    // TUI header / /bug / /changelog show the same version as --version.
    tui.version_str = build_info.version;

    installSignalHandlers();

    // `zpi --install` / `zpi --update [version]` — self-install & self-update
    // (--install is purely local; --update hits the network). Both run before
    // any config load; they need no model, session, or config.
    {
        var probe_it = try init.minimal.args.iterateAllocator(alloc);
        defer probe_it.deinit();
        _ = probe_it.next(); // program name
        if (probe_it.next()) |second_arg| {
            const is_install = std.mem.eql(u8, second_arg, "--install");
            const is_update = std.mem.eql(u8, second_arg, "--update");
            if (is_install or is_update) {
                var mode_it = try init.minimal.args.iterateAllocator(alloc);
                defer mode_it.deinit();
                _ = mode_it.next();
                _ = mode_it.next();
                const next_arg: ?[]const u8 = mode_it.next();
                if (is_install and next_arg != null) {
                    std.debug.print("error: --install takes no arguments (it installs this binary) — did you mean --update {s}?\n", .{next_arg.?});
                    std.process.exit(1);
                }
                const code = if (is_install)
                    selfinstall.runInstall(alloc, io, init.minimal.environ, build_info.version)
                else
                    selfinstall.runUpdate(alloc, io, init.minimal.environ, build_info.version, next_arg);
                std.process.exit(code);
            }
        }
    }

    // ZPI_DEBUG=1 → phase-by-phase startup timing on stderr (diagnoses slow
    // starts: config, MCP connect, TUI init, first frame).
    var startup = StartupTimer.init(io, init.minimal.environ);
    var st_t0: i64 = startup.nowMs();


    var argv = std.array_list.Managed([]const u8).init(alloc);
    var prompt_from_argv: ?usize = null; // positional prompt owns this slot
    // `zpi gui` may rewrite argv (see below); the original list is then
    // freed through `gui_original` and the new list owns dup'd copies.
    var gui_original: ?std.array_list.Managed([]const u8) = null;
    defer {
        for (argv.items, 0..) |arg, slot| {
            if (prompt_from_argv == slot) continue; // ownership moved to `prompt`
            alloc.free(arg);
        }
        argv.deinit();
        if (gui_original) |*g| {
            for (g.items) |arg| alloc.free(arg);
            g.deinit();
        }
    }
    var arg_it = try init.minimal.args.iterateAllocator(alloc);
    while (arg_it.next()) |arg| {
        try argv.append(alloc.dupe(u8, arg) catch break);
    }

    // Parse args
    var print_mode = false;
    var prompt: ?[]const u8 = null;
    var file_args = std.array_list.Managed([]const u8).init(alloc);
    defer file_args.deinit();
    var image_attachments = std.array_list.Managed(msgmod.ImageBlock).init(alloc);
    defer {
        for (image_attachments.items) |img| {
            alloc.free(img.data);
            alloc.free(img.mime);
        }
        image_attachments.deinit();
    }
    var model_name: ?[]const u8 = null;
    var cli_thinking: ?config.ThinkingLevel = null;
    var model_id: ?[]const u8 = null;
    var cli_provider: ?[]const u8 = null;
    var cli_api_key: ?[]const u8 = null;
    var cli_models_scope: ?[]const u8 = null;
    var mode_json = false; // --mode json (K1: JSONL event stream on stdout)
    var mode_rpc = false; // --mode rpc (K2, not yet implemented)
    var cwd: ?[]const u8 = null;
    var no_tui = false;
    var list_models = false;
    // Session persistence (B)
    var no_session = false;
    var continue_last = false;
    var resume_mode = false;
    var session_path: ?[]const u8 = null;
    var session_id: ?[]const u8 = null;
    var fork_from: ?[]const u8 = null; // path or id of session to fork
    var session_name: ?[]const u8 = null;
    var session_dir: ?[]const u8 = null;
    var list_sessions = false;
    // Tool selection (Phase E7)
    var tools_arg: ?[]const u8 = null;
    // Project-trust override (--approve/-a trusts, --no-approve/-na distrusts;
    // pi projectTrustOverride). null = resolve from the store / interactively.
    var trust_override: ?bool = null;
    var exclude_tools_arg: ?[]const u8 = null;
    var no_tools = false;
    var no_builtin_tools = false;
    // pi CLI flags: --no-mcp / --no-context-files / --quiet / --verbose /
    // --version.
    var no_mcp = false;
    var no_context_files = false;
    var quiet_flag = false;
    var verbose_flag = false;
    // pi resource flags: -e/--extension <path> (repeatable),
    // -ne/--no-extensions (disables discovered extensions; explicit -e paths
    // still load).
    var extension_paths = std.array_list.Managed([]const u8).init(alloc);
    defer extension_paths.deinit();
    var no_extensions = false;
    // System prompt (Phase D5)
    var append_system_prompt: ?[]const u8 = null;
    var system_prompt_override: ?[]const u8 = null;

    var i: usize = 1;
    while (i < argv.items.len) : (i += 1) {
        const arg = argv.items[i];
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--print")) {
            // pi: -p takes no value; the message text is a positional arg.
            print_mode = true;
        } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--model")) {
            if (i + 1 < argv.items.len) model_name = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--thinking")) {
            if (i + 1 < argv.items.len) {
                const lv = argv.items[i + 1];
                if (config.ThinkingLevel.fromStr(lv)) |tl| {
                    cli_thinking = tl;
                } else {
                    std.debug.print("warning: invalid thinking level \"{s}\" (valid: off, low, medium, high, xhigh, max)\n", .{lv});
                }
            }
            i += 1;
        } else if (std.mem.eql(u8, arg, "--model-id")) {
            if (i + 1 < argv.items.len) model_id = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--provider")) {
            if (i + 1 < argv.items.len) cli_provider = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--api-key")) {
            if (i + 1 < argv.items.len) cli_api_key = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--models")) {
            if (i + 1 < argv.items.len) cli_models_scope = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--mode")) {
            if (i + 1 < argv.items.len) {
                const m = argv.items[i + 1];
                if (std.mem.eql(u8, m, "json")) {
                    mode_json = true;
                    print_mode = true;
                } else if (std.mem.eql(u8, m, "rpc")) {
                    mode_rpc = true;
                    print_mode = true;
                } else if (!std.mem.eql(u8, m, "text")) {
                    std.debug.print("error: unknown --mode '{s}' (text|json|rpc)\n", .{m});
                    return error.BadUsage;
                }
            }
            i += 1;
        } else if (std.mem.eql(u8, arg, "--cwd")) {
            if (i + 1 < argv.items.len) cwd = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--no-tui")) {
            no_tui = true;
        } else if (std.mem.eql(u8, arg, "--list-models")) {
            list_models = true;
        } else if (std.mem.eql(u8, arg, "--approve") or std.mem.eql(u8, arg, "-a")) {
            trust_override = true;
        } else if (std.mem.eql(u8, arg, "--no-approve") or std.mem.eql(u8, arg, "-na")) {
            trust_override = false;
        } else if (std.mem.eql(u8, arg, "--no-session")) {
            no_session = true;
        } else if (std.mem.eql(u8, arg, "--continue") or std.mem.eql(u8, arg, "-c")) {
            continue_last = true;
        } else if (std.mem.eql(u8, arg, "--resume") or std.mem.eql(u8, arg, "-r")) {
            resume_mode = true;
        } else if (std.mem.eql(u8, arg, "--session")) {
            if (i + 1 < argv.items.len) session_path = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--session-id")) {
            if (i + 1 < argv.items.len) session_id = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--fork")) {
            if (i + 1 < argv.items.len) fork_from = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--name")) {
            if (i + 1 < argv.items.len) session_name = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--session-dir")) {
            if (i + 1 < argv.items.len) session_dir = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--list-sessions")) {
            list_sessions = true;
        } else if (std.mem.eql(u8, arg, "--tools") or std.mem.eql(u8, arg, "-t")) {
            if (i + 1 < argv.items.len) tools_arg = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--exclude-tools") or std.mem.eql(u8, arg, "-xt")) {
            if (i + 1 < argv.items.len) exclude_tools_arg = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--no-tools") or std.mem.eql(u8, arg, "-nt")) {
            no_tools = true;
        } else if (std.mem.eql(u8, arg, "--no-builtin-tools") or std.mem.eql(u8, arg, "-nbt")) {
            no_builtin_tools = true;
        } else if (std.mem.eql(u8, arg, "--no-mcp")) {
            no_mcp = true;
        } else if (std.mem.eql(u8, arg, "-ne") or std.mem.eql(u8, arg, "--no-extensions")) {
            no_extensions = true;
        } else if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--extension")) {
            if (i + 1 < argv.items.len) extension_paths.append(argv.items[i + 1]) catch {};
            i += 1;
        } else if (std.mem.eql(u8, arg, "--no-context-files")) {
            no_context_files = true;
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            quiet_flag = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            verbose_flag = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            printVersion();
            return;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "--append-system-prompt")) {
            if (i + 1 < argv.items.len) append_system_prompt = argv.items[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--system-prompt")) {
            if (i + 1 < argv.items.len) system_prompt_override = argv.items[i + 1];
            i += 1;
        } else {
            // pi positional args: @files and message text.
            if (arg.len > 1 and arg[0] == '@') {
                file_args.append(arg[1..]) catch {};
            } else if (prompt == null) {
                // Ownership of this argv slot moves to `prompt` (freed at
                // the end of main). Record the slot index `i` — NOT
                // argv.items.len - 1: the prompt is often followed by other
                // flags ("-p 'say ok' -m model"), and the old len-1 marked
                // the LAST argument instead, so the prompt was freed here
                // AND by `alloc.free(prompt)` (double free → SIGTRAP on
                // exit) while the real last arg leaked.
                prompt = arg;
                prompt_from_argv = i;
            }
        }
    }

    // `zpi mcp <subcommand>` (pi `pi mcp …`). Handled before config load —
    // it only needs the base dir, not a model.
    // `zpi gui [--port N] [--host ADDR] [--no-browser]`: the browser UI
    // (issue #7). Shares everything below (config, model, provider, MCP,
    // tools, session); only the front-end differs. The flags are consumed
    // here and argv is reduced to the program name so the main parser does
    // not mistake them for a prompt.
    var mode_gui = false;
    var gui_opts = gui_server.Options{};
    var gui_no_browser = false;
    var gui_allow_origins = std.array_list.Managed([]const u8).init(alloc);
    defer gui_allow_origins.deinit();
    var gui_allow_hosts = std.array_list.Managed([]const u8).init(alloc);
    defer gui_allow_hosts.deinit();
    if (argv.items.len >= 2 and std.mem.eql(u8, argv.items[1], "gui")) {
        mode_gui = true;
        // Consume only the GUI's own flags; everything else (-m, --provider,
        // --thinking, --no-mcp, …) stays in argv for the main parser, so
        // `zpi gui -m GLM/x --thinking off` works exactly like the TUI.
        var rest = std.array_list.Managed([]const u8).init(alloc);
        try rest.append(alloc.dupe(u8, argv.items[0]) catch argv.items[0]);
        var gi: usize = 2;
        while (gi < argv.items.len) : (gi += 1) {
            const a = argv.items[gi];
            if (std.mem.eql(u8, a, "--port") and gi + 1 < argv.items.len) {
                gi += 1;
                gui_opts.port = std.fmt.parseInt(u16, argv.items[gi], 10) catch {
                    std.debug.print("zpi gui: --port wants a number, got \"{s}\"\n", .{argv.items[gi]});
                    std.process.exit(2);
                };
            } else if (std.mem.eql(u8, a, "--host") and gi + 1 < argv.items.len) {
                gi += 1;
                gui_opts.host = argv.items[gi];
            } else if (std.mem.eql(u8, a, "--no-browser")) {
                gui_no_browser = true;
            } else if (std.mem.eql(u8, a, "--allow-hosts") and gi + 1 < argv.items.len) {
                // Comma-separated host:port names to accept behind a proxy.
                gi += 1;
                var it = std.mem.splitScalar(u8, argv.items[gi], ',');
                while (it.next()) |h| {
                    const trimmed = std.mem.trim(u8, h, " ");
                    if (trimmed.len == 0) continue;
                    try gui_allow_hosts.append(trimmed);
                }
            } else if (std.mem.eql(u8, a, "--allow-origin") and gi + 1 < argv.items.len) {
                // Comma-separated list; split into borrowed slices (they
                // point into argv memory, which outlives the server).
                gi += 1;
                var it = std.mem.splitScalar(u8, argv.items[gi], ',');
                while (it.next()) |o| {
                    const trimmed = std.mem.trim(u8, o, " ");
                    if (trimmed.len == 0) continue;
                    try gui_allow_origins.append(trimmed);
                }
            } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                printUsage();
                return;
            } else if (std.mem.eql(u8, a, "gui")) {
                // `zpi gui gui` is just a doubled subcommand; ignore.
            } else {
                try rest.append(alloc.dupe(u8, a) catch a);
            }
        }
        // Swap: argv now holds [prog, …rest] with its own copies; the
        // original list (including the consumed --port/--host values) is
        // freed by the defer.
        gui_opts.allow_origins = gui_allow_origins.items;
        gui_opts.allow_hosts = gui_allow_hosts.items;
        gui_original = argv;
        argv = rest;
    }
    // `zpi doctor [--json]`: terminal capability report (issue #1). Runs
    // before any config/model work so it is useful on a broken setup.
    if (argv.items.len >= 2 and std.mem.eql(u8, argv.items[1], "doctor")) {
        var json = false;
        for (argv.items[2..]) |a| {
            if (std.mem.eql(u8, a, "--json")) json = true;
        }
        const report = terminal_probe.probe(init.minimal.environ, platform.envGet, consoleSetupNow(io));
        // What settings.json says (without loading the whole config): the
        // only thing doctor needs beyond the probe is whether tuiMode is
        // pinned to fullscreen.
        var doctor_tui_mode_name: []const u8 = "auto";
        {
            const base = config.baseDir(alloc, init.minimal.environ) catch null;
            if (base) |b| {
                defer alloc.free(b);
                const path = std.fmt.allocPrint(alloc, "{s}/settings.json", .{b}) catch null;
                if (path) |pp| {
                    defer alloc.free(pp);
                    if (std.Io.Dir.cwd().readFileAlloc(io, pp, alloc, .limited(1 << 20)) catch null) |data| {
                        defer alloc.free(data);
                        if (std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch null) |parsed| {
                            defer parsed.deinit();
                            if (parsed.value == .object) {
                                if (parsed.value.object.get("tuiMode")) |v| {
                                    if (v == .string) doctor_tui_mode_name = alloc.dupe(u8, v.string) catch "auto";
                                }
                            }
                        }
                    }
                }
            }
        }
        if (json) {
            const out = try report.toJson(alloc);
            defer alloc.free(out);
            std.debug.print("{s}\n", .{out});
        } else {
            printDoctor(io, &report, doctor_tui_mode_name);
        }
        return;
    }
    if (argv.items.len >= 2 and std.mem.eql(u8, argv.items[1], "mcp")) {
        const sub = if (argv.items.len >= 3) argv.items[2] else "";
        if (std.mem.eql(u8, sub, "list")) {
            const base = try config.baseDir(alloc, init.minimal.environ);
            defer alloc.free(base);
            const user_mcp = try std.fmt.allocPrint(alloc, "{s}/mcp.json", .{base});
            defer alloc.free(user_mcp);
            const proj_cwd: []const u8 = getCwdAlloc(alloc) catch "";
            defer {
                if (proj_cwd.len > 0) alloc.free(proj_cwd);
            }
            const proj_mcp = try std.fmt.allocPrint(alloc, "{s}/.pi/mcp.json", .{proj_cwd});
            defer alloc.free(proj_mcp);
            // Trust-gated (pi): without a saved decision this listing shows
            // the user-level file only when the project is not yet trusted.
            var early_store = trust.Store.init(alloc, io, base) catch null;
            defer if (early_store) |*st| st.deinit();
            const early_trusted = if (early_store) |*st| (st.get(proj_cwd) orelse false) else false;
            const cfgs = mcp.loadConfig(alloc, io, user_mcp, if (early_trusted) proj_mcp else "/nonexistent/.pi/mcp.json") catch &[_]mcp.ServerConfig{};
            defer mcp.freeConfigs(alloc, cfgs);
            if (cfgs.len == 0) {
                std.debug.print("no MCP servers configured\n", .{});
            } else {
                std.debug.print("MCP servers:\n", .{});
                for (cfgs) |c| {
                    const kind = switch (c.kind) {
                        .stdio => "stdio",
                        .http => "http",
                    };
                    const en = if (c.enabled) "" else " (disabled)";
                    std.debug.print("  {s} [{s}]{s}\n", .{ c.name, kind, en });
                    if (c.description) |d| std.debug.print("    {s}\n", .{d});
                }
            }
            return;
        }
        if (std.mem.eql(u8, sub, "add")) {
            return mcpAdd(alloc, io, init.minimal.environ, argv.items) catch |e| {
                std.debug.print("error: {s}\n", .{@errorName(e)});
                return error.McpCli;
            };
        }
        if (std.mem.eql(u8, sub, "remove")) {
            return mcpRemove(alloc, io, init.minimal.environ, argv.items) catch |e| {
                std.debug.print("error: {s}\n", .{@errorName(e)});
                return error.McpCli;
            };
        }
        if (std.mem.eql(u8, sub, "login")) {
            return mcpLogin(alloc, io, init.minimal.environ, argv.items) catch |e| {
                std.debug.print("error: {s}\n", .{@errorName(e)});
                return error.McpCli;
            };
        }
        if (std.mem.eql(u8, sub, "logout")) {
            return mcpLogout(alloc, io, init.minimal.environ, argv.items) catch |e| {
                std.debug.print("error: {s}\n", .{@errorName(e)});
                return error.McpCli;
            };
        }
        std.debug.print("usage: zpi mcp <list|add|remove|login|logout>\n", .{});
        return;
    }

    // Load config
    var cfg = try config.load(io, alloc, init.minimal.environ);
    startup.mark(&st_t0, "argparse+config");
    // First launch: create ~/.pi/agent so settings.json / auth.json /
    // sessions/ can be written (pi does the same on its first run).
    config.ensureAgentDir(io, cfg.base_dir);

    // ---- Project trust (H4, pi project-trust.js) ----
    // Non-interactive resolution happens here (CLI override -> saved
    // decision -> no gated resources -> defaultProjectTrust setting); the
    // interactive ask runs in the TUI right before the main loop.
    var trust_store_var: ?trust.Store = null;
    trust_store_var = trust.Store.init(alloc, io, cfg.base_dir) catch null;
    defer if (trust_store_var) |*ts| ts.deinit();
    var project_trusted: bool = true;
    var trust_needs_prompt = false;
    var trust_saved_decision: ?bool = null;
    // Home dir (user-level skill discovery ~/.agents/skills + trust checks).
    const home_borrow = platform.envGet(init.minimal.environ, "HOME") orelse
        platform.envGet(init.minimal.environ, "USERPROFILE");
    const home_dir_early = if (home_borrow) |h| alloc.dupe(u8, h) catch null else null;
    if (platform.envGet(init.minimal.environ, "ZPI_DEBUG_BODY")) |p| {
        ai.debug_body_path = p;
    }
    // SSE idle timeout (pi httpIdleTimeoutMs, default 300s): no bytes for this
    // long fails the stream and the provider retry loop retries. "0" disables.
    if (platform.envGet(init.minimal.environ, "ZPI_HTTP_IDLE_TIMEOUT_MS")) |raw| {
        if (std.fmt.parseInt(i64, raw, 10)) |ms| {
            if (ms >= 0) stream_guard.idle_timeout_ms = ms;
        } else |_| {}
    }
    // SSE data-line timeout (default 300s): no `data:` line for this long fails
    // the stream — keep-alive heartbeats (blank lines/comments) do NOT reset
    // it, so a proxy that stalls upstream while heartbeating cannot hide the
    // stall from the byte-level window. "0" disables.
    if (platform.envGet(init.minimal.environ, "ZPI_HTTP_DATA_TIMEOUT_MS")) |raw| {
        if (std.fmt.parseInt(i64, raw, 10)) |ms| {
            if (ms >= 0) stream_guard.data_timeout_ms = ms;
        } else |_| {}
    }
    defer cfg.deinit(alloc);

    // Resolve cwd EARLY: the trust decision gates project settings (which
    // feed defaultTools) and project resource loading.
    var cwd_alloc: ?[]u8 = null;
    defer if (cwd_alloc) |c| alloc.free(c);
    const cwd_abs = blk2: {
        if (cwd) |c| {
            break :blk2 c;
        }
        cwd_alloc = try getCwdAlloc(alloc);
        break :blk2 cwd_alloc.?;
    };

    // chdir so tools (read/bash/edit) resolve relative paths against --cwd.
    if (std.mem.indexOfScalar(u8, cwd_abs, 0) == null) {
        platform.setCwd(cwd_abs);
    }

    // pi resolveProjectTrusted, non-interactive part: CLI override wins;
    // without gated resources everything is trusted by default; otherwise a
    // saved decision (nearest ancestor) applies; defaultProjectTrust
    // always/never short-circuits; "ask" (the default) defers to the TUI
    // prompt (untrusted until confirmed; print mode stays untrusted).
    const trust_store: ?*trust.Store = if (trust_store_var) |*ts| ts else null;
    project_trusted = blk2: {
        if (trust_override) |t| break :blk2 t;
        if (trust_store) |ts| {
            if (ts.getEntry(cwd_abs) catch null) |entry| {
                defer alloc.free(entry.path);
                trust_saved_decision = entry.decision;
            }
        }
        const gated = trust.hasTrustRequiringResources(alloc, io, cwd_abs, home_dir_early);
        if (!gated) {
            // pi: trustStore.get(cwd) ?? true — no gated resources at all.
            if (trust_saved_decision == null) break :blk2 true;
        }
        if (trust_saved_decision) |d| break :blk2 d;
        switch (cfg.default_project_trust) {
            .always => break :blk2 true,
            .never => break :blk2 false,
            .ask => {},
        }
        trust_needs_prompt = true;
        break :blk2 false; // conservative until the prompt confirms
    };

    // Trusted projects may override settings via .pi/settings.json (pi
    // settings-manager project scope): merged here so defaultTools and the
    // default model resolution below see the effective values.
    if (project_trusted) {
        cfg.loadProjectSettings(alloc, io, cwd_abs) catch {};
    }
    // Settings "HTTP idle timeout" (pi httpIdleTimeoutMs) feeds the SSE
    // watchdog; the $ZPI_HTTP_* env vars above still win when set (they
    // were applied first, so re-apply them after the setting).
    {
        const env = init.minimal.environ;
        stream_guard.idle_timeout_ms = @intCast(cfg.http_idle_timeout_ms);
        stream_guard.data_timeout_ms = @intCast(cfg.http_idle_timeout_ms);
        // settings.retry.provider: provider-layer attempts + server-delay cap.
        ai.sse_settings.provider_max_retries = cfg.retry.provider_max_retries;
        ai.sse_settings.max_server_retry_ms = @intCast(cfg.retry.provider_max_retry_delay_ms);
        if (platform.envGet(env, "ZPI_HTTP_IDLE_TIMEOUT_MS")) |raw| {
            if (std.fmt.parseInt(i64, raw, 10)) |ms| {
                if (ms >= 0) stream_guard.idle_timeout_ms = ms;
            } else |_| {}
        }
        if (platform.envGet(env, "ZPI_HTTP_DATA_TIMEOUT_MS")) |raw| {
            if (std.fmt.parseInt(i64, raw, 10)) |ms| {
                if (ms >= 0) stream_guard.data_timeout_ms = ms;
            } else |_| {}
        }
        // Settings "Auto-resize images" / "Block images" (pi images.*).
        tools.image_policy = .{ .auto_resize = cfg.auto_resize_images, .block_images = cfg.block_images };
    }

    const home_dir = home_dir_early;

    // ---- llama.cpp router models (C3, pi extensions/llama/index.js) ----
    // When a llama.cpp server is configured (auth.json env.LLAMA_BASE_URL or
    // the LLAMA_BASE_URL env var), fetch its catalog in the background and
    // inject the selectable chat models into cfg.models so /model lists them
    // alongside the built-in catalog. The models are added once the catalog
    // arrives (pi syncCatalog); a dead server is a no-op (pi keeps the
    // built-in catalog and /llama reports the connection error).
    if (config.llamaAuth(alloc, io, cfg.base_dir, init.minimal.environ) catch null) |la| {
        const su = alloc.dupe(u8, la.server_url) catch null;
        if (su) |s| {
            var client = llama.Client.init(alloc, io, s, la.api_key) catch null;
            if (client) |*c| {
                defer c.deinit();
                defer alloc.free(s);
                s:
                {
                    const catalog = c.list() catch break :s;
                    defer llama.freeCatalog(catalog, alloc);
                    const autoload = blk: {
                        const p = c.props(null) catch break :blk false;
                        break :blk p.models_autoload == true;
                    };
                    const sel = llama.selectableEntries(alloc, catalog, autoload) catch break :s;
                    defer alloc.free(sel);
                    const inf = llama.inferenceUrl(alloc, s) catch break :s;
                    defer alloc.free(inf);
                    for (sel) |e| {
                        if (!llama.isChatModel(e.model)) continue;
                        const m = llama.toConfigModel(alloc, e.model, inf, null) catch continue;
                        cfg.models.append(m) catch {};
                    }
                }
            }
        }
    }

    if (list_models) {
        std.debug.print("models ({s}):\n", .{cfg.base_dir});
        for (cfg.models.items) |*m| {
            const default = cfg.findDefaultModel();
            const mark = if (default == m) " *" else "";
            const ci = m.cost_input orelse -1;
            const co = m.cost_output orelse -1;
            if (ci >= 0 and co >= 0) {
                std.debug.print("  {s}/{s}  {s}  ctx={d} maxTokens={d} ${d:.2}/${d:.2} per M{s}\n", .{ m.provider, m.id, m.name, m.context_window, m.max_tokens, ci, co, mark });
            } else {
                std.debug.print("  {s}/{s}  {s}  ctx={d} maxTokens={d}{s}\n", .{
                    m.provider, m.id, m.name, m.context_window, m.max_tokens, mark,
                });
            }
        }
        return;
    }

    // --models scope: restrict/reorder cfg.models to the matching patterns
    // (pi resolveModelScope; comma-separated patterns, "provider/*" globs
    // match by prefix segments, ":level" suffix sets a per-model thinking).
    if (cli_models_scope) |scope| {
        var scoped = std.array_list.Managed(config.Config.Model).init(alloc);
        var it = std.mem.splitScalar(u8, scope, ',');
        while (it.next()) |raw_pat| {
            const pat = std.mem.trim(u8, raw_pat, " \t");
            if (pat.len == 0) continue;
            var base = pat;
            var pat_thinking: ?config.ThinkingLevel = null;
            if (config.splitThinkingSuffix(pat)) |suf| {
                base = suf.base;
                pat_thinking = suf.level;
            }
            var matched_any = false;
            for (cfg.models.items) |m| {
                const full = std.fmt.allocPrint(alloc, "{s}/{s}", .{ m.provider, m.id }) catch continue;
                defer alloc.free(full);
                const hit = if (std.mem.endsWith(u8, base, "*"))
                    (std.mem.startsWith(u8, full, base[0 .. base.len - 1]) or
                        std.mem.startsWith(u8, m.id, base[0 .. base.len - 1]))
                else
                    (std.mem.eql(u8, full, base) or std.mem.eql(u8, m.id, base) or
                        std.mem.eql(u8, m.name, base));
                if (hit) {
                    var mm = m;
                    if (pat_thinking) |tl| mm.thinking_level = tl;
                    scoped.append(mm) catch {};
                    matched_any = true;
                }
            }
            if (!matched_any) {
                std.debug.print("warning: no models match pattern \"{s}\"\n", .{pat});
            }
        }
        if (scoped.items.len > 0) {
            cfg.models.deinit();
            cfg.models = scoped;
        } else {
            for (scoped.items) |_| {}
            scoped.deinit();
            std.debug.print("warning: --models matched nothing; keeping full catalog\n", .{});
        }
    }

    // Zero models (fresh machine, no models.json / auth.json / env key):
    // interactive mode still starts so /login and /model are reachable (pi
    // does the same); every non-interactive mode needs a model up front and
    // prints the guidance instead of crashing on models.items[0].
    if (cfg.models.items.len == 0 and print_mode and !list_models) {
        std.debug.print(
            "No models available. Log in to a provider with `zpi` then /login <provider>,\n" ++
                "or add a provider to {s}/models.json. See https://pi.dev/providers\n",
            .{cfg.base_dir},
        );
        // Guidance already printed — exit 1 without a second "error:" line.
        std.process.exit(1);
    }

    // Select model: -m/--model-id > settings.json default > first
    // (pi resolveCliModel: provider/id > id (ambiguity-checked) > fuzzy
    // substring with alias-over-dated tie-break; custom-id fallback for an
    // unknown id on a known provider.)
    var model: config.Config.Model = blk: {
        if (cfg.models.items.len == 0) {
            // Interactive, unconfigured: a placeholder the TUI replaces on
            // /login or /model. api_key is empty so any prompt attempt
            // fails with the auth guidance rather than a request.
            // Empty id/provider is the "no model" marker: Session.runPrompt
            // checks it, the footer renders `unknown` like pi.
            break :blk config.Config.Model{
                .provider = try alloc.dupe(u8, ""),
                .id = try alloc.dupe(u8, ""),
                .name = try alloc.dupe(u8, "No model"),
                .base_url = try alloc.dupe(u8, ""),
                .api_key = try alloc.dupe(u8, ""),
                .api = try alloc.dupe(u8, "openai-completions"),
            };
        }
        if (model_name) |name| {
            var pattern = name;
            var suffix_level: ?config.ThinkingLevel = null;
            if (config.splitThinkingSuffix(name)) |suffix| {
                pattern = suffix.base;
                suffix_level = suffix.level;
            }
            switch (cfg.resolveModelPattern(pattern, cli_provider, alloc)) {
                .resolved => |m| {
                    var mm = m.*;
                    if (cli_api_key) |k| {
                        alloc.free(mm.api_key);
                        mm.api_key = try alloc.dupe(u8, k);
                    }
                    mm.thinking_level = cli_thinking orelse suffix_level orelse mm.thinking_level;
                    break :blk mm;
                },
                .ambiguous_id => {
                    std.debug.print("error: model '{s}' is ambiguous across providers. Use provider/id.\n", .{pattern});
                    return error.UnknownModel;
                },
                .fuzzy => |f| {
                    var mm = f.model.*;
                    if (cli_api_key) |k| {
                        alloc.free(mm.api_key);
                        mm.api_key = try alloc.dupe(u8, k);
                    }
                    mm.thinking_level = cli_thinking orelse suffix_level orelse mm.thinking_level;
                    if (!quiet_flag) {
                        std.debug.print("note: '{s}' matched {s}/{s}", .{ pattern, mm.provider, mm.id });
                        if (f.others.len > 0) {
                            std.debug.print(" ({d} other candidates)", .{f.others.len});
                        }
                        std.debug.print("\n", .{});
                    }
                    break :blk mm;
                },
                .not_found => {
                    // pi fallback: custom model id on the requested (or
                    // scoped) provider, reusing its default model's settings.
                    if (cli_provider != null or cli_api_key != null) {
                        for (cfg.models.items) |m| {
                            if (cli_provider) |pf| {
                                if (!std.ascii.eqlIgnoreCase(m.provider, pf)) continue;
                            }
                            var mm = m;
                            mm.id = try alloc.dupe(u8, pattern);
                            mm.name = mm.id;
                            if (cli_api_key) |k| {
                                alloc.free(mm.api_key);
                                mm.api_key = try alloc.dupe(u8, k);
                            }
                            mm.thinking_level = cli_thinking orelse suffix_level orelse mm.thinking_level;
                            std.debug.print("warning: model '{s}' not found for provider '{s}'. Using custom model id.\n", .{ pattern, mm.provider });
                            break :blk mm;
                        }
                    }
                    std.debug.print("error: unknown model '{s}' (use --list-models)\n", .{pattern});
                    return error.UnknownModel;
                },
            }
        }
        if (model_id) |id| {
            if (cfg.findModel(id)) |m| {
                var mm = m.*;
                if (cli_thinking) |tl| mm.thinking_level = tl;
                break :blk mm;
            }
            std.debug.print("error: unknown model id '{s}' (use --list-models)\n", .{id});
            return error.UnknownModel;
        }
        if (cfg.findDefaultModel()) |m| {
            var mm = m.*;
            if (cli_thinking) |tl| mm.thinking_level = tl;
            break :blk mm;
        }
        var mm = cfg.models.items[0];
        if (cli_thinking) |tl| mm.thinking_level = tl;
        break :blk mm;
    };

    // Init provider (wire protocol selected by the model's api field)
    // The session owns the provider from Session.init on (it releases it,
    // plus any provider a later model swap replaces, in Session.deinit).
    const provider = try aiprovider.buildFromModel(alloc, io, &model);

    // Init tools
    var registry = tools.Registry.init(alloc);
    defer {
        tool_search.setGlobal(null);
        registry.deinit();
    }
    try tools.registerAll(&registry);

    // ---- Tool selection (Phase E7) ----
    // Resolve --tools / --exclude-tools / --no-tools against the default set
    // (settings defaultTools if set, else the built-in default).
    var cli_tools_list: ?[]const []const u8 = null;
    var exclude_list: ?[]const []const u8 = null;
    // MCP-tool allowlist (null = MCP tools bypass the tool filter). See the
    // selection block below for how it is derived.
    var mcp_allowlist: ?[]const []const u8 = null;
    // Whether the tool_search tool registers at all (resolved with the
    // selection, applied after MCP registration).
    var register_tool_search = true;
    if (tools_arg) |t| cli_tools_list = try splitComma(alloc, t);
    if (exclude_tools_arg) |e| exclude_list = try splitComma(alloc, e);
    defer if (cli_tools_list) |l| alloc.free(l);
    defer if (exclude_list) |l| alloc.free(l);

    // Validate --tools (plain vs modifier, no wildcards in modifiers).
    if (cli_tools_list) |list| {
        const tool_err = try selection.getToolListError(alloc, list);
        if (tool_err) |msg| {
            std.debug.print("error: --tools: {s}\n", .{msg});
            alloc.free(msg);
            return error.BadTools;
        }
    }

    // Base set: --no-tools / --no-builtin-tools -> empty; else defaultTools
    // (resolved) or built-in (pi: noTools="all" and noTools="builtin" both
    // empty the default set; they differ in how MCP tools are filtered).
    var base_owned: ?[]const []const u8 = null;
    const base: []const []const u8 = if (no_tools or no_builtin_tools) blk: {
        break :blk &[_][]const u8{};
    } else if (cfg.default_tools) |dt| blk: {
        base_owned = try selection.resolveDefaultTools(alloc, dt);
        break :blk base_owned.?;
    } else blk: {
        break :blk &selection.DEFAULT_TOOL_NAMES;
    };
    defer if (base_owned) |b| alloc.free(b);

    const selected = try selection.select(alloc, base, cli_tools_list, exclude_list orelse &[_][]const u8{});
    defer alloc.free(selected);
    // Inactive tools stay registered (tool_search can load them later); they
    // are just not declared to the model.
    registry.activateOnly(selected);

    // MCP filtering (pi sdk.js):
    //   - `--exclude-tools` reaches MCP tools: they are never registered.
    //   - A plain `--tools` list filters MCP tools only when one of its
    //     entries starts with `mcp__` (exact names or `*` globs); unmatched
    //     MCP tools are not registered either.
    //   - `--no-tools` ("all") registers no MCP tools at all;
    //     `--no-builtin-tools` leaves MCP tools untouched.
    //   - A modifiers-only `--tools` list does not filter MCP tools.
    mcp_allowlist = if (no_tools)
        try alloc.alloc([]const u8, 0)
    else blk: {
        const list = cli_tools_list orelse break :blk null;
        var has_mcp = false;
        for (list) |e| {
            if (std.mem.startsWith(u8, e, "mcp__")) has_mcp = true;
        }
        break :blk if (has_mcp) list else null;
    };

    // ---- MCP (PLAN 10): load mcp.json, connect stdio servers, register tools ----
    // The manager is heap-allocated so the shared MCP tool executor (which only
    // sees its own Tool name) can reach it via the global. It outlives the
    // session (servers are long-lived) and is retired at the end of main.
    var mcp_mgr: ?*mcp.Manager = null;
    var mcp_connect: ?McpConnect = null;
    blk: {
        if (no_mcp) break :blk; // pi --no-mcp: skip MCP server loading entirely
        const user_mcp = std.fmt.allocPrint(alloc, "{s}/mcp.json", .{cfg.base_dir}) catch break :blk;
        defer alloc.free(user_mcp);
        const proj_mcp = std.fmt.allocPrint(alloc, "{s}/.pi/mcp.json", .{cwd_abs}) catch break :blk;
        defer alloc.free(proj_mcp);
        // Untrusted projects keep only the user-level file (pi gates
        // .pi/mcp.json behind project trust); a sentinel empty path reads
        // as an absent file.
        const effective_proj: []const u8 = if (project_trusted) proj_mcp else "/nonexistent/.pi/mcp.json";
        const cfgs = mcp.loadConfig(alloc, io, user_mcp, effective_proj) catch break :blk;
        const mgr = alloc.create(mcp.Manager) catch break :blk;
        mgr.* = mcp.Manager.init(alloc, io);
        const auth_path = std.fmt.allocPrint(alloc, "{s}/mcp-auth.json", .{cfg.base_dir}) catch break :blk;
        // Owned by the manager (freed in Manager.deinit); freeing here would
        // leave a dangling path behind HTTP 401 reconnects.
        mgr.auth_path = auth_path;
        mcp.Manager.setGlobal(mgr);
        mgr.rememberConfigs(cfgs);
        // Resource tools only need the manager (they query connected servers
        // at call time), so they register up front.
        _ = mcp.registerResourceTools(mgr, &registry);
        mcp_mgr = mgr;
        // Connect in the BACKGROUND: the stdio handshake (spawn + initialize
        // + tools/list) can take seconds for a Node/Python server, and
        // blocking the first frame on it was the main "slow startup" cost.
        // The thread owns `cfgs` (frees it on exit); the TUI tick hook
        // registers the tools + selection filters the moment it finishes
        // (print mode joins first). Tool schemas are rebuilt per LLM
        // request, so late registration needs no prompt update.
        mcp_connect = .{
            .mgr = mgr,
            .cfgs = cfgs,
            .alloc = alloc,
            .io = io,
            .registry = &registry,
            .exclude_list = exclude_list,
            .mcp_allowlist = mcp_allowlist,
        };
        const mc: *McpConnect = &mcp_connect.?;
        mc.thread = std.Thread.spawn(.{}, McpConnect.run, .{mc}) catch {
            // Spawn failed: fall back to the synchronous path.
            mc.run();
            break :blk;
        };
    }
    // `tool_search` (pi parity): registered INACTIVE; activated when the
    // selection includes it (`--tools tool_search`, `--tools +tool_search`,
    // the defaultTools setting) or automatically when a server with
    // codemode/deferred exposure connected (pi activates the codemode script
    // runner for codemode servers; zpi has no codemode yet, so tool_search is
    // the access path for those tools). Registration follows the selection:
    // excluded tools never register, and a `mcp__`-prefixed plain allowlist
    // that does not list tool_search drops it (pi _isAllowedTool).
    register_tool_search = blk: {
        if (exclude_list) |ex| {
            if (selection.matchesAny("tool_search", ex)) break :blk false;
        }
        if (mcp_allowlist) |allow| {
            var listed = false;
            for (allow) |a| {
                if (std.mem.eql(u8, a, "tool_search")) listed = true;
            }
            if (!listed) break :blk false;
        }
        break :blk true;
    };
    if (register_tool_search) {
        tool_search.registerToolSearch(&registry) catch {};
    }
    if (registry.find("tool_search") != null) {
        var want_active = false;
        for (selected) |n| {
            if (std.mem.eql(u8, n, "tool_search")) want_active = true;
        }
        if (!want_active) {
            // Auto-activate when searchable (codemode/deferred) tools are
            // registered but not declared — tool_search is their access path
            // (pi activates codemode/tool_search per server exposure).
            for (registry.tools.items) |*t| {
                if (!t.active and tool_search.isSearchable(t.exposure)) {
                    want_active = true;
                    break;
                }
            }
        }
        _ = registry.setActive("tool_search", want_active);
        tool_search.setGlobal(&registry);
    }
    defer if (mcp_mgr) |m| {
        // Join the handshake thread BEFORE deinit (it touches the manager's
        // servers); finish() is idempotent with the tick-hook registration.
        if (mcp_connect) |*mc| mc.finish();
        mcp.Manager.setGlobal(null);
        m.deinit();
        alloc.destroy(m);
    };

    // ---- Phase I: event bus + hooks.json + command tools ----
    var ev_bus = events.Bus.init(alloc);
    defer ev_bus.deinit();
    var hooks_cfg = hooks.loadConfig(
        alloc,
        io,
        cfg.base_dir,
        cwd_abs,
        project_trusted,
    ) catch hooks.HooksConfig{};
    defer hooks.freeConfig(alloc, &hooks_cfg);
    var hooks_listener = HooksListener{ .cfg = &hooks_cfg, .io = io, .cwd = cwd_abs };
    ev_bus.add(.{ .ctx = &hooks_listener, .onEvent = HooksListener.onEvent }) catch {};
    events.setGlobal(&ev_bus);

    // ---- Q3: JS extensions (pi alignment) ----
    // Load .js extensions from $PI_CODING_AGENT_DIR/extensions/ and
    // .pi/extensions/ (trusted projects only) plus any -e paths, register
    // their tools, and dispatch bus events to their handlers. Non-fatal.
    // -ne/--no-extensions disables discovery (explicit -e paths still load).
    extStateGlobal = loadExtensions(alloc, io, cwd_abs, &registry, &ev_bus, cfg.base_dir, extension_paths.items, no_extensions, project_trusted) catch null;
    defer if (extStateGlobal) |st| {
        st.deinit();
        extStateGlobal = null;
    };

    // Command tools (Phase I1): register each declared shell command.
    for (cfg.command_tools) |*ct| {
        registry.register(.{
            .name = ct.name,
            .description = ct.description,
            .parameters_json = ct.schema_json,
            .execute = command_tools.execute,
            .exposure = "direct",
            .active = true,
        }) catch continue;
    }
    command_tools.setGlobal(cfg.command_tools);

    ev_bus.emit(.session_start);

    // Trust reload hook state (kept on main's stack; the TUI prompt calls it
    // when the user trusts a project at startup or via /trust).
    var trust_reload = TrustReloadCtx{
        .alloc = alloc,
        .io = io,
        .cfg = &cfg,
        .cwd_abs = cwd_abs,
        .user_mcp = std.fmt.allocPrint(alloc, "{s}/mcp.json", .{cfg.base_dir}) catch "",
        .proj_mcp = std.fmt.allocPrint(alloc, "{s}/.pi/mcp.json", .{cwd_abs}) catch "",
        .registry = &registry,
        .mcp_mgr = &mcp_mgr,
        .mcp_connect = &mcp_connect,
        .exclude_list = exclude_list,
        .mcp_allowlist = mcp_allowlist,
        .hooks_cfg = &hooks_cfg,
        .bus = &ev_bus,
    };

    // ---- Initial prompt assembly (pi buildInitialMessage) ----
    // piped stdin (non-TTY); stdin presence downgrades interactive → print.
    var stdin_content: ?[]u8 = null;
    {
        const stdin_file = std.Io.File.stdin();
        // Unconfigured + piped stdin would flip into print mode against the
        // placeholder model; print the guidance instead of a request to nowhere.
        if (cfg.models.items.len == 0 and !(stdin_file.isTty(io) catch true) and !mode_rpc and !mode_gui) {
            std.debug.print(
                "No models available. Log in to a provider with `zpi` then /login <provider>,\n" ++
                    "or add a provider to {s}/models.json. See https://pi.dev/providers\n",
                .{cfg.base_dir},
            );
            std.process.exit(1);
        }
        const is_tty = stdin_file.isTty(io) catch false;
        // RPC mode owns stdin (the JSONL command stream); never pre-read it.
        // GUI mode does not read stdin either (the browser is the front-end).
        if (!is_tty and !mode_rpc and !mode_gui) {
            var buf = std.array_list.Managed(u8).init(alloc);
            var rbuf: [4096]u8 = undefined;
            var fr = stdin_file.reader(io, &rbuf);
            while (true) {
                const n = fr.interface.readSliceShort(&rbuf) catch break;
                if (n == 0) break;
                buf.appendSlice(rbuf[0..n]) catch break;
            }
            const trimmed = std.mem.trim(u8, buf.items, " \t\r\n");
            if (trimmed.len > 0) {
                stdin_content = alloc.dupe(u8, trimmed) catch null;
            }
            buf.deinit();
            if (stdin_content != null and !print_mode) print_mode = true;
        }
    }

    // @file arguments → <file name> text wrap + image attachments
    var file_text: ?[]u8 = null;
    if (file_args.items.len > 0) {
        var fbuf = std.array_list.Managed(u8).init(alloc);
        for (file_args.items) |fa| {
            const abs = if (std.mem.startsWith(u8, fa, "/")) try alloc.dupe(u8, fa) else try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cwd_abs, fa });
            defer alloc.free(abs);
            const raw = std.Io.Dir.cwd().readFileAlloc(io, abs, alloc, .limited(64 * 1024 * 1024)) catch {
                std.debug.print("error: file not found: {s}\n", .{abs});
                return error.FileNotFound;
            };
            defer alloc.free(raw);
            if (raw.len == 0) continue;
            if (detectImageMime(raw)) |mime| {
                const enc = std.base64.standard.Encoder;
                const b64 = try alloc.alloc(u8, enc.calcSize(raw.len));
                defer alloc.free(b64);
                _ = enc.encode(b64, raw);
                image_attachments.append(.{
                    .data = try alloc.dupe(u8, b64),
                    .mime = try alloc.dupe(u8, mime),
                }) catch {};
                try fbuf.appendSlice("<file name=\"");
                try fbuf.appendSlice(abs);
                try fbuf.appendSlice("\"></file>\n");
            } else {
                try fbuf.appendSlice("<file name=\"");
                try fbuf.appendSlice(abs);
                try fbuf.appendSlice("\">\n");
                const content = std.mem.trimStart(u8, raw, "\xef\xbb\xbf");
                try fbuf.appendSlice(content);
                try fbuf.appendSlice("\n</file>\n");
            }
        }
        if (fbuf.items.len > 0) file_text = try fbuf.toOwnedSlice() else fbuf.deinit();
    }

    // Combine [stdin, @file text, prompt] (pi order), then expand templates.
    {
        const templates = ptmod.discover(alloc, io, cfg.base_dir, cwd_abs, project_trusted);
        defer ptmod.freeAll(alloc, templates);
        var combined = std.array_list.Managed(u8).init(alloc);
        defer combined.deinit();
        if (stdin_content) |sc| {
            combined.appendSlice(sc) catch {};
            combined.append('\n') catch {};
        }
        if (file_text) |ft| {
            combined.appendSlice(ft) catch {};
        }
        if (prompt) |pp| {
            combined.appendSlice(pp) catch {};
        }
        if (combined.items.len > 0) {
            // expand always returns a fresh allocation (or propagates OOM);
            // the original positional prompt is absorbed — free it.
            if (prompt) |pp| alloc.free(pp);
            prompt = try ptmod.expand(alloc, combined.items, templates);
        } else if (prompt) |pp| {
            alloc.free(pp);
            prompt = null;
        }
    }



    // Build the sectioned system prompt (Phase D) + advertise skills (Phase H1).
    var skills_result = try skills.discover(alloc, io, cfg.base_dir, cwd_abs, home_dir, project_trusted);
    defer skills_result.deinit(alloc);
    const skills_list = skills_result.skills;
    var skills_block: ?[]u8 = null;
    defer {
        if (skills_block) |b| alloc.free(b);
    }
    skills_block = try skills.formatForPrompt(alloc, skills_list);
    var tool_snippets = std.array_list.Managed(sp.ToolSnippet).init(alloc);
    defer tool_snippets.deinit();
    for (registry.tools.items) |t| {
        // Only active tools are declared to the model (pi).
        if (!t.active) continue;
        try tool_snippets.append(.{ .name = t.name, .snippet = t.description });
    }
    const model_ref = sp.ModelRef{ .name = model.name, .id = model.id, .provider = model.provider };
    var codemode_block: ?[]u8 = null;
    defer {
        if (codemode_block) |b| alloc.free(b);
    }
    codemode_block = try sp.buildCodemodeBlock(alloc, tool_snippets.items, cfg.special_models.items.len > 0);
    const system_prompt = try if (no_context_files)
        sp.buildFromSnippetsNoContext(alloc, tool_snippets.items, cwd_abs, append_system_prompt, system_prompt_override, skills_block, model_ref, codemode_block)
    else
        sp.buildFromSnippets(alloc, io, tool_snippets.items, cwd_abs, cfg.base_dir, append_system_prompt, system_prompt_override, skills_block, model_ref, codemode_block);

    // Create session
    const model_ptr = &model;
    agent.verbose = verbose_flag;
    var session = try agent.Session.init(alloc, io, model_ptr, &registry, provider, system_prompt);
    defer session.deinit();
    // Wire the codemode store closures (read session.store at call time, so
    // they track adoptStore() swaps and the no-store case alike).
    session.wireCodemodeStore();
    // Web tools read provider keys from the environment (Q: web_search).
    session.exec_ctx.environ = init.minimal.environ;
    session.wireModelsProvider(cfg.models.items, cfg.special_models.items);
    session.setCodemodeMode(cfg.codemode_mode);
    // Cache warming (M4, pi cache-warmer): mode from settings.json
    // "cacheWarming" (off/streaming/idle, default idle).
    session.setCacheWarmMode(agent.cacheWarmFromConfig(cfg));
    // K1/K2 stdout event sink (JsonSink); released after every mode block.
    var stdout_sink: ?agent.JsonSink = null;
    alloc.free(system_prompt);
    session.compaction = cfg.compaction;
    session.retry_cfg = cfg.retry;

    // Session store (B)
    var sessions_dir_alloc: ?[]u8 = null;
    const sessions_dir = blk: {
        if (session_dir) |d| break :blk d;
        sessions_dir_alloc = try std.fmt.allocPrint(alloc, "{s}/sessions", .{cfg.base_dir});
        break :blk sessions_dir_alloc.?;
    };

    // One-time migration of legacy (lossy '-') session subdirectories to the
    // lossless percent-encoding. Non-fatal: failures are reported as skipped
    // dirs and never block startup.
    const mig = ss.migrateLegacyDirs(alloc, io, sessions_dir) catch .{ .migrated = 0, .skipped = 0 };
    if (mig.migrated > 0 or mig.skipped > 0) {
        std.debug.print("zpi: migrated {d} session dir(s) to lossless encoding ({d} skipped)\n", .{ mig.migrated, mig.skipped });
    }

    if (list_sessions) {
        const list = try ss.listForCwd(alloc, io, sessions_dir, cwd_abs);
        defer ss.freeSessionInfos(alloc, list);
        std.debug.print("sessions for {s} ({d}):\n", .{ cwd_abs, list.len });
        for (list) |info| {
            const label = info.name orelse "(unnamed)";
            std.debug.print("  {s}  {d} msgs  {s}\n", .{ label, info.msg_count, info.path });
        }
        if (cwd_alloc) |c| alloc.free(c);
        if (sessions_dir_alloc) |d| alloc.free(d);
        return;
    }

    var store: ?*ss.Store = null;
    if (!no_session) {
        store = blk: {
            if (session_id) |sid| {
                const found = ss.findById(alloc, io, sessions_dir, sid);
                if (found) |f| {
                    const st = ss.Store.open(alloc, io, f) catch {
                        std.debug.print("[session: cannot open {s}]\n", .{f});
                        alloc.free(f);
                        break :blk null;
                    };
                    alloc.free(f);
                    break :blk st;
                }
                std.debug.print("[session: no session matching id '{s}']\n", .{sid});
            }
            if (session_path) |sp_arg| {
                // pi: --session accepts a file path or a full/partial id
                var spath_owned = false;
                const spath = blk2: {
                    std.Io.Dir.cwd().access(io, sp_arg, .{}) catch {
                        const found = ss.findById(alloc, io, sessions_dir, sp_arg);
                        if (found) |f| {
                            spath_owned = true;
                            break :blk2 f;
                        }
                        std.debug.print("[session: cannot find '{s}'\n", .{sp_arg});
                        break :blk null;
                    };
                    break :blk2 sp_arg;
                };
                const st = ss.Store.open(alloc, io, spath) catch {
                    std.debug.print("[session: cannot open {s}]\n", .{spath});
                    if (spath_owned) alloc.free(spath);
                    break :blk null;
                };
                if (spath_owned) alloc.free(spath);
                break :blk st;
            }
            if (fork_from) |fref| {
                const fpath = fpblk: {
                    if (std.fs.path.isAbsolute(fref)) {
                        const fpath = fref;
                        break :fpblk fpath;
                    }
                    const found = ss.findById(alloc, io, sessions_dir, fref);
                    if (found) |f| break :fpblk f;
                    std.debug.print("[session: no session matching '{s}']\n", .{fref});
                    break :fpblk null;
                };
                if (fpath) |fp| {
                    const src = ss.Store.open(alloc, io, fp) catch {
                        std.debug.print("[session: cannot open {s}]\n", .{fp});
                        break :blk null;
                    };
                    defer if (!std.mem.eql(u8, fp, fref)) alloc.free(fp);
                    const st = src.fork(sessions_dir, cwd_abs) catch {
                        std.debug.print("[session: fork failed]\n", .{});
                        src.deinit();
                        break :blk null;
                    };
                    src.deinit();
                    break :blk st;
                }
            }
            // pi: -c continues the most recent session; -r in print mode
            // (and piped stdin) keeps the old continue-most-recent behavior
            // (a selector cannot run without a TTY). Interactive -r does NOT
            // come through here: the TUI picker swaps the store in after the
            // user picks (cli/session-picker.js).
            if (continue_last or (resume_mode and print_mode)) {
                const list = ss.listForCwd(alloc, io, sessions_dir, cwd_abs) catch &.{};
                defer {
                    for (list) |info| {
                        alloc.free(info.path);
                        alloc.free(info.id);
                        if (info.name) |n| alloc.free(n);
                        if (info.first_message) |fm| alloc.free(fm);
                        alloc.free(info.timestamp);
                    }
                    alloc.free(list);
                }
                if (list.len > 0) {
                    const st = ss.Store.open(alloc, io, list[0].path) catch {
                        std.debug.print("[session: cannot open {s}]\n", .{list[0].path});
                        break :blk null;
                    };
                    std.debug.print("[session: {s} ({s})]\n", .{
                        if (st.name) |n| n else "unnamed", st.id,
                    });
                    break :blk st;
                }
                std.debug.print("[session: no previous session for {s}]\n", .{cwd_abs});
            }
            // pi: interactive --resume opens the TUI session picker
            // (cli/session-picker.js) — nothing is created before the user
            // picks, so -r skips the placeholder store entirely (a leaked
            // empty session would pollute the picker and the directory).
            if (resume_mode and !print_mode) {
                break :blk null;
            }
            const st = ss.Store.create(alloc, io, sessions_dir, cwd_abs, .{
                .name = session_name,
            }) catch {
                std.debug.print("[session: create failed]\n", .{});
                break :blk null;
            };
            if (resume_mode) {
                // replayed context is empty; messages will follow
            }
            break :blk st;
        };
        if (store) |st| {
            session.store = st;
            // B3: replay the active branch into context
            const branch = st.branchMessages(alloc) catch ss.Store.BranchContext{ .messages = &.{}, .ids = &.{} };
            defer branch.deinit(alloc);
            for (branch.messages) |m| session.context.append(m) catch {};
            // Seed the footer's running totals from the replayed messages
            // (totals only accumulates live streams; without this a -c/
            // resume session starts at 0 tokens/$0 even though the store
            // holds the prior consumption).
            for (branch.messages) |m| {
                if (m.role != .assistant) continue;
                if (m.usage) |u| session.totals.add(u);
            }
            if (session_name) |n| st.recordSessionInfo(n);
            // pi: restore the session's model and thinking level (last
            // model_change / thinking_level_change on the leaf path), unless
            // the CLI pinned one. Struct copies share cfg-owned strings, so
            // swapping is pointer-free.
            if (model_name == null and model_id == null) {
                if (st.latestModelChange(alloc)) |mc| {
                    defer {
                        alloc.free(mc.provider);
                        alloc.free(mc.model_id);
                    }
                    const full = std.fmt.allocPrint(alloc, "{s}/{s}", .{ mc.provider, mc.model_id }) catch null;
                    if (full) |f| {
                        defer alloc.free(f);
                        if (cfg.findModel(f)) |m| {
                            // The provider was built from the DEFAULT model
                            // above; a restored session model on another
                            // provider must rebind it, or requests carry the
                            // restored model id to the default provider's
                            // gateway ("model not found").
                            if (!std.mem.eql(u8, m.id, model.id) or
                                !std.mem.eql(u8, m.provider, model.provider))
                            {
                                const p2 = try aiprovider.buildFromModel(alloc, io, m);
                                _ = session.swapModel(m, p2, model.thinking_level, m.provider, m.id) catch |e| {
                                    p2.deinit();
                                    return e;
                                };
                                model = m.*;
                            }
                        }
                    }
                }
                if (st.latestThinkingLevel(alloc)) |tl| {
                    defer alloc.free(tl);
                    if (config.ThinkingLevel.fromStr(tl)) |lvl| {
                        model.thinking_level = lvl;
                        session.thinking_level = lvl;
                    }
                }
            }
        }
    }

    // Run
    if (mode_gui) {
        // The GUI is non-interactive on this terminal and needs the MCP
        // handshake finished before the first prompt (same as print mode).
        if (mcp_connect) |*mc| mc.finish();
        runGui(alloc, io, &session, &cfg, sessions_dir, cwd_abs, gui_opts, gui_no_browser, init.minimal.environ, home_dir, project_trusted);
        return;
    }
    if (print_mode) {
        // Print mode is non-interactive: wait for the background MCP
        // handshake so the prompt (and the JSONL event stream) see the MCP
        // tools. The TUI path registers them via the tick hook instead.
        if (mcp_connect) |*mc| mc.finish();
        const stdout = std.Io.File.stdout();
        // K1/K2 structured events go to stdout through a JsonSink (the
        // agent no longer knows the transport; the GUI plugs an SSE hub here).
        if (mode_rpc or mode_json) stdout_sink = agent.JsonSink.toFile(alloc, io, stdout) catch null;
        if (mode_rpc) {
            // K2: JSONL command stream on stdin, events + responses on stdout.
            // The K1 event stream is the same stdout, so both share the
            // session's json sink.
            session.quiet = true;
            session.json_sink = stdout_sink;
            var rpc = rpcmod.Rpc.init(alloc, io, &session, &cfg, sessions_dir, cwd_abs, stdout);
            defer {
                session.context_guard = null; // rpc (the guard target) dies with this scope
                rpc.deinit();
            }
            rpc.installContextGuard();
            rpc.installAbortFlag();
            rpc.run();
            session.json_sink = null;
        } else {
            // Both modes suppress the streamed echo (print-mode semantics);
            // json mode's output is the event stream itself.
            session.quiet = true;
            if (mode_json) {
                // K1: JSONL event stream (pi json-event shape). Session header
                // first (the store file's first line), then live events.
                if (session.store) |st| {
                    st.emitHeader(stdout, io) catch {};
                }
                session.json_sink = stdout_sink;
            }
        }

        if (mode_rpc) {
            // rpc.run() returned on stdin EOF; skip the one-shot prompt path
            // and fall through to shared cleanup.
        } else {
        var run_failed = false;
        if (prompt) |p| {
            session.runPromptWithImages(p, image_attachments.items) catch |e| {
                run_failed = (e != error.Aborted);
                if (run_failed) {
                    std.debug.print("[error: {s}]\n", .{@errorName(e)});
                }
            };
        }
        if (mode_json) {
            session.json_sink = null;
        } else {
            // Final text from the last assistant message (pi print-mode).
            var last_text: ?[]u8 = null;
            for (session.context.messages.items) |m| {
                if (m.role == .assistant) {
                    for (m.blocks.items) |b| switch (b) {
                        .text => |t| last_text = @constCast(t),
                        else => {},
                    };
                }
            }
            if (last_text) |t| {
                stdout.writeStreamingAll(io, t) catch {};
                stdout.writeStreamingAll(io, "\n") catch {};
            }
            if (session.last_error_message) |em| {
                std.debug.print("{s}\n", .{em});
                run_failed = true;
            }
        }
        if (run_failed) {
            // pi print-mode: console.error + exit 1 (no error-return trace).
            std.process.exit(1);
        }
        }
    } else {
        // TUI mode. Refuse early on a console without VT rather than paint
        // escape sequences literally (Windows before 10 1903).
        terminal.enableVirtualTerminal();
        if (consoleVtUnavailable()) std.process.exit(1);
        tui.TUI.applyColorDepth(init.minimal.environ);
        var t = tui.TUI.init(io, alloc, &session, model.name, sessions_dir, cwd_abs, home_dir, &cfg, init.minimal.environ, append_system_prompt, system_prompt_override);
        // Gate project discovery BEFORE the first dynamic-slash refresh.
        t.project_trusted = project_trusted;
        t.initLate();
        startup.mark(&st_t0, "session+TUI init");
        // Load the persisted theme (settings "theme"); default dark when unset.
        t.applyThemeFromSettings();
        defer t.deinit();
        // Background MCP connect: register the tools the moment the
        // handshake thread finishes (see McpConnect). Runs on the main
        // thread once per input-loop iteration.
        if (mcp_connect) |*mc| {
            t.tick_ctx = @ptrCast(mc);
            t.tick_fn = &mcpTickHook;
            // Poll until the handshake thread finishes so the completion tick
            // (and any problem report) is not delayed until the next keypress.
            t.mcp_connect_pending = mc.thread != null;
        }
        // Project trust ask (H4): pi TrustSelectorComponent runs before any
        // other interaction; choosing Trust hot-loads project resources via
        // the reload hook below.
        if (trust_needs_prompt) {
            t.trust_reload_ctx = @ptrCast(&trust_reload);
            t.trust_reload_fn = &trustReloadCb;
            t.beginTrustPrompt(cwd_abs, trust_saved_decision, false);
        }
        // Q3C: /reload re-runs the extension loader (pi /reload semantics).
        t.ext_reload_ctx = null;
        t.ext_reload_fn = &extReloadCb;
        // Q3C: extension callbacks into the session store + TUI. The C
        // strings are valid for the duration of the call; addMessage copies.
        ext_store_ptr = session.store;
        ext.setAppendUsageCallback(&extAppendUsageCb, null);
        ext.setUiNotifyCallback(&extUiNotifyCb, @ptrCast(&t));
        ext.setUiRequestCallback(&extUiRequestCb, @ptrCast(&t));
        ext.setUiStateCallback(&extUiStateCb, @ptrCast(&t));
        ext_session_ptr = &session;
        ext.setActiveToolsCallback(&extSetActiveToolsCb, null);
        ext.setGetAllToolsCallback(&extGetAllToolsCb, null);
        // Persisted history → visible transcript (pi: renderInitialMessages
        // runs whenever the session has messages — continue/resume/--session).
        t.replaySession();
        t.showAutoDegradeNotice();
        startup.mark(&st_t0, "replay session");
        // pi --resume (cli/session-picker.js): interactive mode presents the
        // session picker after the trust gate; the store swaps in on Enter
        // (Esc exits 0). main deliberately left session.store unset above.
        if (resume_mode and !print_mode) {
            t.beginStartupResume();
        }
        startup.mark(&st_t0, "first frame + enter loop");
        t.run() catch |e| {
            std.debug.print("[TUI error: {s}]\n", .{@errorName(e)});
        };
    }

    // The stdout sink outlives every mode block above (rpc.run / the one-shot
    // prompt both emit through it) — release it only here, with the session.
    if (stdout_sink) |sk| sk.deinit(alloc);
    if (prompt) |pp| alloc.free(pp);
    // The session may have swapped stores (/clone, /fork, /resume, /import):
    // retire whatever store is current (the initial one moved into
    // session.store at startup and swap paths retire the ones they replace).
    if (session.store) |st| st.deinit();
    // cwd_alloc freed by the defer at its declaration site (no double free).
    if (sessions_dir_alloc) |d| alloc.free(d);
    if (stdin_content) |sc| alloc.free(sc);
    if (file_text) |ft| alloc.free(ft);
    // TrustReloadCtx path strings (allocated at ctx construction).
    if (trust_reload.user_mcp.len > 0) alloc.free(trust_reload.user_mcp);
    if (trust_reload.proj_mcp.len > 0) alloc.free(trust_reload.proj_mcp);
}
