//! K2: --mode rpc — headless operation over a JSONL stdin/stdout protocol
//! (pi modes/rpc/rpc-mode.js).
//!
//! Protocol (one JSON object per line, LF framing — pi jsonl.js semantics:
//! records split on '\n' only, a trailing '\r' is stripped):
//!
//!   stdin  : {"type":"<command>","id":"<corr>", ...}
//!   stdout : {"type":"response","id":...,"command":...,"success":true,"data":...}
//!            {"type":"response",...,"success":false,"error":"..."}
//!            + the K1 json-event stream (agent_start / turn_* / message_* /
//!              tool_* / compaction_* / agent_settled) as it occurs.
//!
//! Commands (pi rpc-mode.js handleCommand): prompt, steer, follow_up, abort,
//! clear_queue, new_session, get_state, set_model, cycle_model,
//! get_available_models, set_thinking_level, cycle_thinking_level,
//! get_available_thinking_levels, set_steering_mode, set_follow_up_mode,
//! compact, set_auto_compaction, bash, get_session_stats, export_html,
//! delete_session,
//! switch_session, clone, get_entries, get_tree, get_last_assistant_text,
//! set_session_name, get_messages, get_commands.
//!
//! Threading: the stdin reader thread parses lines and calls handleCommand,
//! which enqueues a job; the agent thread (run) owns the Session and executes
//! jobs sequentially (prompt runs the whole turn inline, like the TUI's
//! submitText). Responses and events are written under out_mutex. The K1
//! json_out writer (agent thread) is the same file, so every stdout line is
//! serialized either by out_mutex (responses/headers) or by the agent thread
//! itself (events) — no interleaving.

const std = @import("std");
const builtin = @import("builtin");
const agent = @import("agent.zig");
const msg = @import("message.zig");
const ss = @import("session_store.zig");
const config = @import("config.zig");
const aiprovider = @import("../ai/provider.zig");
const sse = @import("../ai/sse.zig");
const shell = @import("../tools/shell.zig");
const sl = @import("session_lock.zig");
const compact = @import("compaction.zig");
const platform = @import("../platform.zig");
const skills = @import("skills.zig");
const sp = @import("system_prompt.zig");
const ui_theme = @import("../ui/theme.zig");
const mcp = @import("mcp.zig");
const memory = @import("memory.zig");
const web = @import("../tools/web.zig");
const trust = @import("trust.zig");
const gui_server = @import("../gui/server.zig");
const command_tools = @import("../tools/command_tools.zig");
const selection = @import("../tools/selection.zig");
const tool_registry = @import("../tools/registry.zig");
const subagents = @import("subagents.zig");
const subagent_tool = @import("../tools/subagent.zig");

/// Resolve a user-supplied RELATIVE path under `root`, refusing everything
/// that could escape the project directory. This is the SINGLE gate for the
/// web file panel (rpc list_files/rename_file) and the HTTP surface
/// (/api/file, /api/upload): every path a browser supplies flows through
/// here.
///
/// Rules:
/// - `rel` must be relative: a leading '/' or Windows drive/UNC prefix is
///   rejected (the panel always sends project-relative paths).
/// - Any `..` path component is rejected outright (no lexical walking —
///   simpler to audit than resolving and re-checking the prefix).
/// - `.` components are skipped; empty components collapse.
/// - The result is `root + "/" + cleaned` — the caller opens/stats it. A
///   SYMLINK inside the project pointing outside is NOT chased here (the
///   panel's threat model is the trusted local user driving their own
///   agent; remote-mode hardening is a separate concern).
/// Returns the joined absolute path (owned).
pub fn resolveUnderRootPub(alloc: std.mem.Allocator, root: []const u8, rel: []const u8) ![]u8 {
    if (rel.len == 0) return alloc.dupe(u8, root);
    if (rel[0] == '/') return error.PathEscape;
    // Windows drive/UNC — rejected on EVERY platform (the panel must send
    // project-relative POSIX paths; a drive prefix is never relative).
    if (rel.len >= 2 and rel[1] == ':' and
        ((rel[0] >= 'a' and rel[0] <= 'z') or (rel[0] >= 'A' and rel[0] <= 'Z'))) return error.PathEscape;
    if (std.mem.startsWith(u8, rel, "\\\\")) return error.PathEscape;
    var parts = std.array_list.Managed([]const u8).init(alloc);
    defer parts.deinit();
    var it = std.mem.splitAny(u8, rel, "/\\");
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        if (std.mem.eql(u8, p, "..")) return error.PathEscape;
        parts.append(p) catch return error.OutOfMemory;
    }
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    out.appendSlice(root) catch return error.OutOfMemory;
    for (parts.items) |p| {
        out.append('/') catch return error.OutOfMemory;
        out.appendSlice(p) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Commands that only READ session/context state. They bypass the job
/// queue so they answer immediately while a prompt is mid-turn (a page
/// reload or a session switch during streaming used to hang until the turn
/// ended). They share `read_mutex` with the running turn.
fn isReadOnlyCommand(t: []const u8) bool {
    return std.mem.eql(u8, t, "get_state") or
        std.mem.eql(u8, t, "get_messages") or
        std.mem.eql(u8, t, "get_entries") or
        std.mem.eql(u8, t, "get_tree") or
        std.mem.eql(u8, t, "get_session_stats") or
        std.mem.eql(u8, t, "get_last_assistant_text") or
        std.mem.eql(u8, t, "get_available_models") or
        std.mem.eql(u8, t, "get_available_thinking_levels") or
        std.mem.eql(u8, t, "get_commands") or
        std.mem.eql(u8, t, "get_changes") or
        std.mem.eql(u8, t, "peek_messages") or
        std.mem.eql(u8, t, "list_sessions") or
        std.mem.eql(u8, t, "list_projects") or
        std.mem.eql(u8, t, "search_files") or
        std.mem.eql(u8, t, "list_files") or
        std.mem.eql(u8, t, "list_themes") or
        std.mem.eql(u8, t, "get_settings") or
        std.mem.eql(u8, t, "list_trash") or
        std.mem.eql(u8, t, "catalog_json");
}

pub const Rpc = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    session: *agent.Session,
    cfg: *config.Config,
    sessions_dir: []const u8,
    cwd_abs: []const u8,
    stdout: std.Io.File,
    /// Where responses (and session headers) go. When null, `stdout` is
    /// written directly — the stdio RPC contract, byte for byte. The GUI
    /// sets a sink that broadcasts to its SSE hub instead.
    out_sink: ?agent.JsonSink = null,

    /// Session lock (spec §5.3): one writer per session. The GUI owns one
    /// per connected process; `prompt` re-checks it before every write.
    lock: ?*sl.Lock = null,
    lock_holder: ?sl.Holder = null,
    lock_frontend: sl.Frontend = .gui,
    /// pid stamped by configureLock; the server reuses it for tab Rpcs.
    boot_pid: i64 = 0,
    lock_pid: i64 = 0,

    /// Skill discovery context for `/skill:name` expansion on `prompt`
    /// (see configureSkills). Borrowed.
    home_dir: ?[]const u8 = null,
    project_trusted: bool = true,
    trust_store: ?*trust.Store = null,
    /// System-prompt flags for the `<model>` section rebuild on model swap
    /// (pi 1.9.1). null = none (the TUI carries them itself; the RPC modes
    /// don't take --append-system-prompt in practice).
    append_system_prompt: ?[]const u8 = null,
    system_prompt_override: ?[]const u8 = null,
    /// Set by main.zig (same flag as the boot prompt build): skips the
    /// AGENTS.md/CLAUDE.md injection on every system-prompt rebuild.
    no_context_files: bool = false,

    out_mutex: std.Io.Mutex = std.Io.Mutex.init,
    jobs: std.ArrayListUnmanaged(Job) = .empty,
    job_mutex: std.Io.Mutex = std.Io.Mutex.init,
    /// Guard for the READ-ONLY bypass path (below): read-only commands are
    /// answered right here on the HTTP thread instead of waiting behind a
    /// whole agent turn, so the page keeps working mid-stream (session
    /// switch / page reload used to hang until the turn finished). The agent
    /// thread holds it while a turn runs; getters share it for their brief
    /// read of session/context state.
    read_mutex: std.Io.Mutex = std.Io.Mutex.init,
    stdin_thread: ?std.Thread = null,
    quit: std.atomic.Value(bool) = .init(false),

    /// One queued command. `text` is owned (freed after execution).
    pub const Job = struct {
        type: []const u8,
        id: ?[]const u8 = null, // owned when non-null
        text: ?[]const u8 = null, // prompt/steer/follow_up/bash command/custom instructions
        name: ?[]const u8 = null, // set_model model id / set_session_name / switch_session path / export path
        provider: ?[]const u8 = null,
        mode: ?[]const u8 = null, // steering/follow-up mode
        level: ?[]const u8 = null, // thinking level
        enabled: ?bool = null, // set_auto_compaction
        index: ?usize = null, // unqueue_one: which queued row
        /// get_messages pagination: `limit` = max messages returned (null =
        /// all, the historical behavior); `before_count` = return the window
        /// ENDING this many messages from the leaf (older page). Counting
        /// from the leaf rather than an opaque cursor keeps the protocol
        /// stateless and the frontend bookkeeping trivial.
        limit: ?usize = null,
        before_count: ?usize = null,
        exclude: bool = false, // bash excludeFromContext
        images: ?[]const msg.ImageBlock = null, // prompt image attachments
        cwd: ?[]const u8 = null, // new_session: which project to start in
        /// set_setting: the value to write, as its JSON text (owned). Stored
        /// as text (not a parsed Value) because a dynamic Value has no public
        /// deinit — re-parsing it in cmdSetSetting into the write arena keeps
        /// ownership simple and the file keeps the exact shape sent.
        json_value: ?[]const u8 = null,
    };

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        session: *agent.Session,
        cfg: *config.Config,
        sessions_dir: []const u8,
        cwd_abs: []const u8,
        stdout: std.Io.File,
    ) Rpc {
        return .{
            .alloc = alloc,
            .io = io,
            .session = session,
            .cfg = cfg,
            .sessions_dir = sessions_dir,
            .cwd_abs = cwd_abs,
            .stdout = stdout,
        };
    }

    /// Wire the agent's context-mutation lock to this Rpc's `read_mutex`.
    /// MUST be called after the Rpc has reached its FINAL address (it is
    /// returned by value from init); the guard stores a pointer into it.
    pub fn installContextGuard(self: *Rpc) void {
        self.session.context_guard = &self.read_mutex;
    }

    /// System-prompt flags for rebuildSystemPrompt (main.zig wires them so a
    /// session switch / new project rebuilds the prompt with the SAME knobs
    /// the boot prompt was built with — the TUI carries these on TUI
    /// itself; the RPC modes take them here).
    pub fn configureSystemPromptFlags(
        self: *Rpc,
        append: ?[]const u8,
        override: ?[]const u8,
        no_context_files: bool,
    ) void {
        self.append_system_prompt = append;
        self.system_prompt_override = override;
        self.no_context_files = no_context_files;
    }

    /// Wire the per-session abort flag. MUST be called after the Rpc has
    /// reached its final address. After this, ■ / abort RPC stops ONLY this
    /// session's turn — other sessions in the same process (future
    /// multi-session) are untouched. TUI/CLI never call this: their
    /// sessions keep the global-broadcast fallback, byte-for-byte old
    /// behaviour.
    pub fn installAbortFlag(self: *Rpc) void {
        self.session.installAbortFlag();
    }

    pub fn deinit(self: *Rpc) void {
        self.releaseLock();
        // Jobs still queued at shutdown (the GUI can be stopped with POSTs
        // in flight) own their strings; free them and the queue itself.
        for (self.jobs.items) |*job| self.freeJob(job);
        self.jobs.deinit(self.alloc);
    }

    fn freeJob(self: *Rpc, job: *const Job) void {
        self.alloc.free(job.type);
        if (job.json_value) |jv| self.alloc.free(jv);
        if (job.id) |i| self.alloc.free(i);
        if (job.text) |t| self.alloc.free(t);
        if (job.name) |n| self.alloc.free(n);
        if (job.cwd) |c| self.alloc.free(c);
        if (job.provider) |p| self.alloc.free(p);
        if (job.mode) |m| self.alloc.free(m);
        if (job.level) |l| self.alloc.free(l);
        if (job.images) |imgs| {
            for (imgs) |img| {
                self.alloc.free(img.data);
                self.alloc.free(img.mime);
            }
            self.alloc.free(imgs);
        }
    }

    /// Identity written into session lock files (spec §5.3). The GUI sets
    /// `.gui`; stdio RPC and the TUI default to their own front-ends.
    pub fn configureLock(self: *Rpc, frontend: sl.Frontend, pid: i64) void {
        self.lock_frontend = frontend;
        self.boot_pid = pid;
        self.lock_pid = pid;
    }

    /// Where `/skill:name` expansion (prompt path) discovers skills. Both
    /// borrowed for the Rpc's lifetime, like cfg/cwd_abs.
    pub fn configureSkills(self: *Rpc, home_dir: ?[]const u8, project_trusted: bool) void {
        self.home_dir = home_dir;
        self.project_trusted = project_trusted;
    }

    /// Trust store for per-project trust resolution. The web settings page
    /// can target a project OTHER than the boot cwd (get_settings/set_*
    /// carry a cwd); projectTrustedFor resolves that target. null (TUI /
    /// stdio) → the boot resolution stands.
    pub fn configureTrust(self: *Rpc, store: ?*trust.Store) void {
        self.trust_store = store;
    }

    /// Trust decision for an arbitrary project dir (same resolution as
    /// main.zig's startup block, minus the interactive ask): saved
    /// decision → no gated resources → defaultProjectTrust. The boot cwd
    /// always answers with the startup decision (already resolved).
    fn projectTrustedFor(self: *Rpc, cwd: []const u8) bool {
        if (std.mem.eql(u8, cwd, self.cwd_abs)) return self.project_trusted;
        const store = self.trust_store orelse return false; // conservative
        if (store.get(cwd)) |d| return d;
        if (!trust.hasTrustRequiringResources(self.alloc, self.io, cwd, self.home_dir)) return true;
        return switch (self.cfg.default_project_trust) {
            .always => true,
            .never => false,
            .ask => false,
        };
    }

    /// Take the lock for the session that is already active at startup
    /// (main creates it before the UI runs). A lock held by another live
    /// process is remembered + emitted as `lock_state:locked` and the UI
    /// goes read-only; the GUI still starts so the user can see the banner
    /// and take over. Returns `.locked` when read-only.
    pub fn acquireInitialLock(self: *Rpc) sl.AcquireResult {
        return self.ensureSessionLock();
    }

    fn releaseLock(self: *Rpc) void {
        if (self.lock) |lk| {
            // deinit() = release() (delete the file, we are the owner) +
            // free(path). The old code called release() directly and
            // destroyed the node, leaking the path on every shutdown.
            lk.deinit();
            self.alloc.destroy(lk);
            self.lock = null;
        }
        self.forgetHolder();
    }

    /// Drop our lock handle WITHOUT deleting the file. Used when we switch
    /// to a different session or are about to be overwritten: the file must
    /// stay so the next writer's takeover advances the generation from the
    /// true value (deleting it would reset the generation and let a rival
    /// process keep a colliding one). Only `releaseLock` (shutdown) deletes.
    fn dropLock(self: *Rpc) void {
        if (self.lock) |lk| {
            lk.held = false; // do not delete the file
            lk.deinit();
            // deinit() only frees the path; the node itself is ours
            // (releaseLock destroys it, this path used to leak 64 B per
            // session switch).
            self.alloc.destroy(lk);
            self.lock = null;
        }
    }

    /// Current session path (the jsonl file), or null when there is none.
    fn currentSessionPath(self: *Rpc) ?[]const u8 {
        return if (self.session.store) |st| st.path else null;
    }

    /// The CURRENT session's working directory (from the session file header),
    /// falling back to the process cwd. Tools and git follow the session's
    /// project so switching to another project's session works correctly.
    fn sessionCwd(self: *Rpc) []const u8 {
        return if (self.session.store) |st| st.cwd else self.cwd_abs;
    }

    /// Run a git command in `cwd` (the CURRENT session's working directory —
    /// the review pane must diff against the project the session belongs to,
    /// not the directory ycode gui was started in).
    fn runGit(self: *Rpc, cwd: []const u8, args: []const []const u8) struct { out: ?[]u8, code: ?i32 } {
        var argv = std.array_list.Managed([]const u8).init(self.alloc);
        defer argv.deinit();
        argv.append("git") catch return .{ .out = null, .code = null };
        // Raw (unescaped) paths in every output we parse or display: git's
        // default core.quotepath=true C-quotes non-ASCII ("\346\226\207...")
        // in status lines AND diff headers — the pane showed 面中文文件名 as
        // octal escapes. A per-invocation -c beats relying on user config.
        argv.append("-c") catch return .{ .out = null, .code = null };
        argv.append("core.quotepath=off") catch return .{ .out = null, .code = null };
        for (args) |a| argv.append(a) catch return .{ .out = null, .code = null };
        var child = std.process.spawn(self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = cwd },
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch return .{ .out = null, .code = null };
        var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
        var mr: std.Io.File.MultiReader = undefined;
        mr.init(self.alloc, self.io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer mr.deinit();
        // Drain both streams to EOF (git commands here are fast). A single
        // `fill` only reads one chunk; `fillRemaining` loops until both end.
        mr.fillRemaining(.{ .duration = .{ .raw = .fromSeconds(10), .clock = .real } }) catch {};
        child.stdout = null;
        child.stderr = null;
        const out_text = mr.reader(0).buffered();
        const out = self.alloc.dupe(u8, out_text) catch return .{ .out = null, .code = null };
        const term = child.wait(self.io) catch return .{ .out = out, .code = null };
        const code: i32 = switch (term) {
            .exited => |c| @intCast(c),
            else => -3,
        };
        return .{ .out = out, .code = code };
    }

    /// Free a runGit output (no-op for null).
    fn freeGitOut(self: *Rpc, out: ?[]u8) void {
        if (out) |o| self.alloc.free(o);
    }

    /// Absolute, lexically-clean form of a project path typed into the GUI's
    /// "new session" box (or passed as new_session.cwd). Platform-aware —
    /// unlike normalizePath (which is review-pane oriented and tokenizes on
    /// '/' only, mangling Windows backslash paths into "/D:\\..."):
    ///   • `~` / `~/...` expands to the home dir (HOME, else USERPROFILE);
    ///   • absolute detection uses the NATIVE rule (POSIX: leading '/';
    ///     Windows: isAbsoluteWindows — drive letters, UNC, rooted);
    ///   • relative paths join `base` with the native separator;
    ///   • `.`/`..` collapse on the native separator (both forms on Windows,
    ///     where users type either).
    /// Owned result; null on empty input or buffer overflow.
    ///
    /// NOTE: the WINDOWS vs POSIX decision is made on the SHAPE OF THE
    /// INPUT and the BASE, not on the compile target — the GUI binary runs
    /// on Windows while the unit tests feed POSIX-style paths, and both
    /// must work. A Windows drive prefix ("C:...") / UNC lead ("\\\\...") in
    /// either argument switches to Windows rules; otherwise POSIX rules
    /// apply (POSIX-relative input on a Windows base still joins with a
    /// Windows separator because the BASE's shape decides the join mode).
    pub fn resolveProjectPath(self: *Rpc, base: []const u8, p: []const u8) ?[]u8 {
        if (p.len == 0) return null;
        // Windows-rule shape: a drive designator ("X:...") or UNC lead
        // ("\\\\srv"). Checked for BOTH arguments: a typed "C:\\x" must
        // parse by Windows rules even under a POSIX test base, and a
        // relative "proj" under a Windows process cwd ("C:\\Users\\u")
        // must JOIN by Windows rules too.
        const winShape = struct {
            fn check(s: []const u8) bool {
                if (s.len >= 2 and s[0] == '\\' and s[1] == '\\') return true; // UNC
                if (s.len >= 2 and s[1] == ':' and
                    ((s[0] >= 'a' and s[0] <= 'z') or (s[0] >= 'A' and s[0] <= 'Z'))) return true; // drive
                return false;
            }
        };
        const windows_mode = winShape.check(p) or winShape.check(base);
        const seps: []const u8 = if (windows_mode) "/\\" else "/";
        const native_sep: u8 = if (windows_mode) '\\' else '/';
        var s: []const u8 = p;
        var s_owned: ?[]u8 = null; // set by the ~ branches below
        defer if (s_owned) |x| self.alloc.free(x);
        // ~ expansion (home dir), both spellings. The expanded path FALLS
        // THROUGH to the main normalize below (instead of returning the
        // join() result) so separators get normalized — on Windows a plain
        // join leaves "~/work/x" as "C:\\Users\\u\\work/x" (mixed), which
        // encodes a DIFFERENT session bucket than the same project typed
        // with backslashes.
        if (s.len == 1 and s[0] == '~') {
            const home = platform.envGet(self.cfg.environ, "HOME") orelse
                platform.envGet(self.cfg.environ, "USERPROFILE") orelse return null;
            s_owned = self.alloc.dupe(u8, std.mem.sliceTo(home, 0)) catch null;
            s = s_owned orelse return null;
        } else if (s.len > 1 and s[0] == '~' and (s[1] == '/' or s[1] == '\\')) {
            const home = platform.envGet(self.cfg.environ, "HOME") orelse
                platform.envGet(self.cfg.environ, "USERPROFILE") orelse return null;
            const h = std.mem.sliceTo(home, 0);
            // Strip trailing separators from home so the join doesn't double.
            var h_end = h.len;
            while (h_end > 0 and (h[h_end - 1] == '/' or h[h_end - 1] == '\\')) h_end -= 1;
            const rest = s[2..];
            s_owned = std.fs.path.join(self.alloc, &.{ h[0..h_end], rest }) catch null;
            s = s_owned orelse return null;
        }
        // Relative paths join `base` (always absolute — cwd_abs), so after
        // the join the result is absolute too. The join itself is done by
        // hand (std.fs.path.join is compile-target aware: on a Windows build
        // it would normalize by WINDOWS rules and break POSIX test paths):
        // base + native_sep + input, with a separator of either kind at the
        // seam collapsed to one.
        var joined: []const u8 = s;
        var joined_owned = false;
        const is_abs_raw = if (windows_mode)
            std.fs.path.isAbsoluteWindows(s)
        else
            std.fs.path.isAbsolutePosix(s);
        if (!is_abs_raw) {
            var jb = std.array_list.Managed(u8).init(self.alloc);
            jb.appendSlice(base) catch return null;
            if (jb.items.len > 0 and
                (jb.items[jb.items.len - 1] == '/' or jb.items[jb.items.len - 1] == '\\'))
            {
                // base already ends with a separator: drop the input's
                // leading one too (avoid a "//" seam).
                if (s.len > 0 and (s[0] == '/' or s[0] == '\\')) s = s[1..];
            } else {
                jb.append(native_sep) catch return null;
            }
            jb.appendSlice(s) catch return null;
            joined = jb.toOwnedSlice() catch return null;
            joined_owned = true;
        }
        defer if (joined_owned) self.alloc.free(@constCast(joined));
        // Absoluteness of the JOINED string under the SAME mode: for
        // windows_mode the native Windows rule (drive/UNC/rooted); for
        // POSIX mode a leading '/'.
        const is_abs = if (windows_mode)
            std.fs.path.isAbsoluteWindows(joined)
        else
            joined.len > 0 and joined[0] == '/';
        // Lexical cleanup of '.'/'..' on the accepted separators. Max depth
        // 128 components — a typed path is never deeper; overflow returns
        // null rather than truncating.
        var parts: [128][]const u8 = undefined;
        var part_end: [128]usize = undefined; // end offset of each part in `joined`
        var n: usize = 0;
        // On Windows both separators are path separators; on POSIX a
        // backslash is an ordinary filename character (a user typing
        // "D:\ycode" on Linux means a file literally named that).
        const joined_ptr = @intFromPtr(joined.ptr);
        var it = std.mem.tokenizeAny(u8, joined, seps);
        while (it.next()) |comp| {
            if (std.mem.eql(u8, comp, ".")) continue;
            if (std.mem.eql(u8, comp, "..")) {
                if (n > 0) n -= 1;
                continue;
            }
            if (n >= parts.len) return null;
            parts[n] = comp;
            part_end[n] = @intFromPtr(comp.ptr) + comp.len - joined_ptr;
            n += 1;
        }
        // Rebuild. Preserve the root when the input had one (POSIX "/", or a
        // Windows drive/UNC root) — tokenizeAny drops the separators but
        // KEEPS the root's interior text as components ("C:\\x" tokenizes to
        // ["C:", "x"], "\\\\s\\sh\\x" to ["s", "sh", "x"]), so the leading
        // components already covered by the root must NOT be appended again
        // (appending them produced C:\C:\Users\... / D:\D:\ycode mangles).
        var out = std.array_list.Managed(u8).init(self.alloc);
        errdefer out.deinit();
        var root_len: usize = 0;
        if (is_abs) {
            if (windows_mode) {
                // A ROOTED path ("\tmp\x", no drive) would land on whatever
                // drive the process happens to run on. Inherit the BASE's
                // drive instead: the typed "\tmp\x" under base "C:\Users\u"
                // means "C:\tmp\x" (parsePathWindows root is just "\" in
                // that case; the base drive is spliced in front).
                var j = joined;
                var j_owned = false;
                const kind = std.fs.path.getWin32PathType(u8, j);
                if (kind == .rooted and base.len >= 2 and base[1] == ':') {
                    const drive = base[0..2];
                    j = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ drive, j }) catch return null;
                    j_owned = true;
                }
                defer if (j_owned) self.alloc.free(@constCast(j));
                const root = std.fs.path.parsePathWindows(u8, j).root;
                root_len = root.len;
                // Copy the root, normalizing '/' separators to native '\'
                // so "C:/Users/x" and "C:\\Users\\x" land in ONE bucket.
                for (root) |ch| out.append(if (ch == '/') '\\' else ch) catch return null;
            } else {
                // POSIX mode: the root is the single leading '/' the joined
                // string starts with.
                root_len = 1;
                out.append('/') catch return null;
            }
        }
        // Skip the leading components that lie entirely inside the root
        // (the drive designator "C:", or a UNC "\\\\server\\share"'s
        // server + share parts).
        var skip: usize = 0;
        while (skip < n and part_end[skip] <= root_len) skip += 1;
        for (parts[skip..n], 0..) |comp, i| {
            out.appendSlice(comp) catch return null;
            if (i + 1 < n - skip) out.append(native_sep) catch return null;
        }
        // A bare root with no components ("/", "D:\", "\\\\s\\sh") — the
        // root append above already produced it; nothing more to do.
        // Trailing separator on a non-root path: harmless, but normalize it
        // away so "proj/" and "proj" land in ONE project bucket. A bare
        // root ("C:\\", "\\\\s\\sh", "/") keeps its separator: no component
        // was appended past it, and stripping it would turn "C:\\" into
        // the drive-relative "C:".
        if (n > skip and out.items.len > 1 and
            (out.items[out.items.len - 1] == '/' or out.items[out.items.len - 1] == '\\'))
        {
            _ = out.pop();
        }
        return out.toOwnedSlice() catch null;
    }

    /// Resolve a write/edit tool-call path against the session cwd and
    /// normalize it to a stable, comparable form: relative paths join the
    /// cwd, `..`/`.` collapse lexically, and an existing file's symlink
    /// chain is resolved via realpath(3) (macOS /tmp → /private/tmp). The
    /// model is free to pass absolute or relative paths — the review pane
    /// must treat both spellings of the same file as ONE entry (matching
    /// against `git status --porcelain` output, which is cwd-relative,
    /// silently dropped absolute-path files before).
    pub fn normalizePath(self: *Rpc, cwd: []const u8, p: []const u8) ?[]u8 {
        if (p.len == 0) return null;
        // 1. Make absolute (lexical).
        var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
        const abs: []const u8 = if (std.fs.path.isAbsolute(p)) p else blk: {
            const joined = std.fmt.bufPrint(&abs_buf, "{s}/{s}", .{ cwd, p }) catch return null;
            break :blk joined;
        };
        // 2. Lexical cleanup of `.`/`..` components (trust.canonicalize-style,
        //    hand-rolled: std.fs.path.resolve trips the SafeAllocator).
        var parts: [128][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, abs, '/');
        while (it.next()) |comp| {
            if (std.mem.eql(u8, comp, ".")) continue;
            if (std.mem.eql(u8, comp, "..")) {
                if (n > 0) n -= 1;
                continue;
            }
            if (n >= parts.len) return null;
            parts[n] = comp;
            n += 1;
        }
        var lex_buf: [std.fs.max_path_bytes]u8 = undefined;
        const lex: []const u8 = blk: {
            var w = std.Io.Writer.fixed(&lex_buf);
            w.writeByte('/') catch return null;
            for (parts[0..n], 0..) |comp, i| {
                w.writeAll(comp) catch return null;
                if (i + 1 < n) w.writeByte('/') catch return null;
            }
            break :blk lex_buf[0..w.end];
        };
        // 3. realpath(3) when the file exists (resolves symlinks so /tmp/x
        //    and /private/tmp/x dedup to one entry). Non-existent → lexical.
        //    POSIX only: std.c requires libc, which the Windows cross build
        //    does not link (Windows lexical paths are already canonical).
        if (builtin.os.tag != .windows) {
            var real_buf: [std.c.PATH_MAX]u8 = undefined;
            const zpath = self.alloc.dupeSentinel(u8, lex, 0) catch return null;
            defer self.alloc.free(zpath);
            if (std.c.realpath(zpath.ptr, &real_buf)) |rp| {
                const len = std.mem.len(rp);
                return self.alloc.dupe(u8, rp[0..len]) catch null;
            }
        }
        return self.alloc.dupe(u8, lex) catch null;
    }

    /// Display form of a normalized absolute path: relative to the session
    /// cwd when inside it (the git porcelain convention), absolute otherwise.
    pub fn displayPath(self: *Rpc, cwd: []const u8, p: []const u8) []u8 {
        if (p.len >= cwd.len and std.mem.startsWith(u8, p, cwd) and p.len > cwd.len and p[cwd.len] == '/') {
            return self.alloc.dupe(u8, p[cwd.len + 1 ..]) catch @constCast(p);
        }
        return self.alloc.dupe(u8, p) catch @constCast(p);
    }

    /// `:(literal)` pathspec for a path: git matches the EXACT path itself
    /// (no glob expansion — `file[1].txt` and `a/b?c` must not become
    /// patterns — and no C-quoted unescaping needed on OUR side; git still
    /// quotes its OUTPUT for non-ASCII, which is why status runs with
    /// `-c core.quotepath=off`). Accepts absolute or cwd-relative input.
    pub fn literalPathspec(self: *Rpc, cwd: []const u8, p: []const u8) ?[]u8 {
        if (std.fs.path.isAbsolute(p)) {
            return std.fmt.allocPrint(self.alloc, ":(literal){s}", .{p}) catch null;
        }
        return std.fmt.allocPrint(self.alloc, ":(literal){s}/{s}", .{ cwd, p }) catch null;
    }

    /// The files this session's write/edit tools touched, in order, each with
    /// its current git status (M/A/D) and unified diff (spec §11). Non-git
    /// dirs still list the touched paths but with no diff/status and `git:false`.
    fn cmdGetChanges(self: *Rpc, job: *const Job) !void {
        const cwd = self.sessionCwd();
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        // 1. Is this a git working tree? (git rev-parse --is-inside-work-tree)
        const rev = self.runGit(cwd, &.{ "rev-parse", "--is-inside-work-tree" });
        const is_git = if (rev.out) |r| rev.code == 0 and std.mem.eql(u8, std.mem.trim(u8, r, " \t\r\n"), "true") else false;
        self.freeGitOut(rev.out);

        // 2. Collect touched paths in order (dedup). Walk the context for
        //    write/edit tool calls; a path may be relative (resolved against
        //    the session cwd) or absolute — both normalize to one comparable
        //    form so `file-a.txt` and `/abs/cwd/file-a.txt` are ONE entry.
        //    Owned dupes: freed after the JSON is built.
        var order = std.array_list.Managed([]u8).init(self.alloc);
        defer {
            for (order.items) |p| self.alloc.free(p);
            order.deinit();
        }
        for (self.session.context.messages.items) |m| {
            for (m.blocks.items) |b| {
                if (b != .tool_call) continue;
                const tc = b.tool_call;
                if (!std.mem.eql(u8, tc.name, "write") and !std.mem.eql(u8, tc.name, "edit")) continue;
                const raw = self.toolCallPath(tc.arguments) orelse continue;
                defer self.alloc.free(raw);
                const p = self.normalizePath(cwd, raw) orelse continue;
                var seen = false;
                for (order.items) |q| {
                    if (std.mem.eql(u8, q, p)) seen = true;
                }
                if (seen) {
                    self.alloc.free(p);
                    continue;
                }
                order.append(p) catch continue;
            }
        }

        try o.appendSlice("{\"git\":");
        try o.appendSlice(if (is_git) "true" else "false");
        try o.appendSlice(",\"changes\":[");
        var emitted = false;
        for (order.items) |norm| {
            // Display path: relative to the session cwd when inside it, else
            // absolute (a write outside the project still shows up). In git
            // mode the display path is ALSO the revert path the frontend
            // sends back — both are cwd-relative, matching porcelain output.
            const disp = self.displayPath(cwd, norm);
            defer if (disp.ptr != norm.ptr) self.alloc.free(disp);
            // Non-git: list every touched path (no status/diff/revert). Git:
            // only the ones still dirty — a reverted (now-clean) file drops
            // out of the list. The `:(literal)` pathspec makes git match the
            // exact file itself (absolute or relative, no glob expansion, no
            // quoting pitfalls); the returned line IS the file, so only its
            // XY status needs parsing.
            var status_char: []const u8 = "";
            if (is_git) {
                const spec = self.literalPathspec(cwd, norm) orelse continue;
                defer self.alloc.free(spec);
                const st = self.runGit(cwd, &.{ "status", "--porcelain", "--", spec });
                status_char = if (st.out) |s| firstPorcelainStatus(s) else "";
                self.freeGitOut(st.out);
                if (status_char.len == 0) continue; // clean → not a current change
            }
            if (emitted) try o.append(',');
            emitted = true;
            try o.appendSlice("{\"path\":");
            try escape(&o, disp);
            try o.appendSlice(",\"status\":");
            try escape(&o, status_char);
            if (!is_git) {
                try o.appendSlice(",\"diff\":\"\"}");
                continue;
            }
            try o.appendSlice(",\"diff\":");
            // Tracked changes: `git diff HEAD` (staged + unstaged). Untracked
            // files have no HEAD version, so diff them against /dev/null with
            // --no-index (whole body shows as +). The cwd-relative display
            // path keeps diff headers readable (a/file-a.txt, not the whole
            // /private/tmp/... spelling an absolute path would produce).
            if (std.mem.eql(u8, status_char, "A")) {
                const df = self.runGit(cwd, &.{ "diff", "--no-index", "/dev/null", disp });
                if (df.out) |d| try escape(&o, d) else try escape(&o, "");
                self.freeGitOut(df.out);
            } else {
                const df = self.runGit(cwd, &.{ "diff", "HEAD", "--", disp });
                if (df.out) |d| try escape(&o, d) else try escape(&o, "");
                self.freeGitOut(df.out);
            }
            try o.appendSlice("}");
        }
        try o.appendSlice("]}");
        self.okData(job.id, "get_changes", o.items) catch {};
    }

    /// Parse the prompt's `images` field: an array of `{data, mime}` where
    /// `data` is base64 image bytes. Returns an owned slice (null if absent /
    /// empty). Each element's `data`/`mime` are owned dupes.
    fn parseImages(self: *Rpc, obj: std.json.Value) !?[]const msg.ImageBlock {
        const field = obj.object.get("images") orelse return null;
        const arr = switch (field) {
            .array => |a| a,
            else => return null,
        };
        if (arr.items.len == 0) return null;
        var list = std.array_list.Managed(msg.ImageBlock).init(self.alloc);
        errdefer list.deinit();
        for (arr.items) |item| {
            const o = switch (item) {
                .object => |o| o,
                else => continue,
            };
            const data = o.get("data") orelse continue;
            const mime = o.get("mime") orelse continue;
            if (data != .string or mime != .string) continue;
            if (data.string.len == 0) continue;
            list.append(.{
                .data = self.alloc.dupe(u8, data.string) catch return error.OutOfMemory,
                .mime = self.alloc.dupe(u8, mime.string) catch return error.OutOfMemory,
            }) catch return error.OutOfMemory;
        }
        if (list.items.len == 0) return null;
        return try list.toOwnedSlice();
    }

    /// Extract the "path" field from a write/edit tool-call's arguments JSON.
    /// Returns an owned dupe (the parsed tree is freed before return).
    fn toolCallPath(self: *Rpc, arguments: []const u8) ?[]u8 {
        const v = std.json.parseFromSlice(std.json.Value, self.alloc, arguments, .{}) catch return null;
        defer v.deinit();
        if (v.value != .object) return null;
        if (v.value.object.get("path")) |pv| {
            if (pv == .string and pv.string.len > 0) return self.alloc.dupe(u8, pv.string) catch null;
        }
        return null;
    }

    /// Map the FIRST line of `git status --porcelain` output to a single
    /// M/A/D char. Callers pass a `:(literal)` pathspec, so any returned
    /// line IS the requested file — no path comparison needed (the old
    /// string-equality against the porcelain path silently dropped files
    /// whose spelling differed: absolute vs relative, C-quoted non-ASCII
    /// under the default core.quotepath=true, `..` segments). Renamed
    /// entries `R  old -> new` resolve to the NEW path's line, which the
    /// literal pathspec selects.
    pub fn firstPorcelainStatus(porcelain: []const u8) []const u8 {
        var it = std.mem.splitScalar(u8, porcelain, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trimEnd(u8, line_raw, " \t\r");
            if (line.len < 2) continue; // need XY at minimum
            const x = line[0];
            const y = line[1];
            // XY: X=index, Y=worktree. "??" is untracked → A (new file).
            if (x == '?' and y == '?') return "A";
            if (y == 'D' or x == 'D') return "D";
            if (x == 'A' or y == 'A') return "A";
            return "M";
        }
        return "";
    }

    /// Revert one file the session touched: tracked → `git checkout HEAD --`
    /// (restores the committed content), untracked → delete it. Emits a
    /// `changes_reverted` event so the pane re-lists and the transcript notes it.
    fn cmdRevertFile(self: *Rpc, job: *const Job) !void {
        const cwd = self.sessionCwd();
        const p = job.name orelse {
            self.fail(job.id, "revert_file", "missing \"name\" (path)") catch {};
            return;
        };
        const rev = self.runGit(cwd, &.{ "rev-parse", "--is-inside-work-tree" });
        const is_git = if (rev.out) |o| rev.code == 0 and std.mem.eql(u8, std.mem.trim(u8, o, " \t\r\n"), "true") else false;
        self.freeGitOut(rev.out);
        if (!is_git) {
            self.fail(job.id, "revert_file", "not a git repository") catch {};
            return;
        }
        // `p` is the pane's display path (cwd-relative or absolute). Normalize
        // it the same way get_changes did, then let a `:(literal)` pathspec
        // pick the exact file — string-comparing the porcelain path dropped
        // absolute/quoted spellings here too.
        const norm = self.normalizePath(cwd, p) orelse {
            self.fail(job.id, "revert_file", "bad path") catch {};
            return;
        };
        defer self.alloc.free(norm);
        const spec = self.literalPathspec(cwd, norm) orelse {
            self.fail(job.id, "revert_file", "bad path") catch {};
            return;
        };
        defer self.alloc.free(spec);
        const st = self.runGit(cwd, &.{ "status", "--porcelain", "--", spec });
        // Untracked = the literal pathspec matched and its XY is "??".
        const untracked = if (st.out) |o| std.mem.startsWith(u8, o, "??") else false;
        self.freeGitOut(st.out);
        var code: i32 = 0;
        if (untracked) {
            // New file: remove it from the working tree.
            const rm = self.runGit(cwd, &.{ "clean", "-f", "--", spec });
            code = rm.code orelse 1;
            self.freeGitOut(rm.out);
        } else {
            // Tracked (M or D): restore the committed version.
            const co = self.runGit(cwd, &.{ "checkout", "HEAD", "--", spec });
            code = co.code orelse 1;
            self.freeGitOut(co.out);
        }
        if (code != 0) {
            self.fail(job.id, "revert_file", "revert failed") catch {};
            return;
        }
        self.emitChangesReverted();
        self.ok(job.id, "revert_file") catch {};
    }

    /// Fuzzy subsequence match: every char of `q` appears in `s` in order
    /// (case-insensitive). Returns the score (lower = better; -1 = no match).
    pub fn fuzzyScore(q: []const u8, s: []const u8) i32 {
        // A large-negative sentinel marks "no match": a prefix match can score
        // as low as -10, so a plain -1 would be ambiguous with a good match.
        const NO_MATCH: i32 = -1_000_000;
        if (q.len == 0) return 0;
        if (q.len > s.len) return NO_MATCH;
        var qi: usize = 0;
        var score: i32 = 0;
        var prev: i32 = -1;
        for (s, 0..) |c, i| {
            if (qi < q.len and std.ascii.toLower(c) == std.ascii.toLower(q[qi])) {
                // Penalise gaps between matched chars.
                if (prev >= 0) score += @as(i32, @intCast(i)) - prev - 1;
                prev = @as(i32, @intCast(i));
                qi += 1;
            }
        }
        if (qi < q.len) return NO_MATCH;
        // Bonus for prefix matches (lowers the score = better).
        var prefix = true;
        for (q, 0..) |qc, i| {
            if (std.ascii.toLower(s[i]) != std.ascii.toLower(qc)) {
                prefix = false;
                break;
            }
        }
        if (prefix) score -= 10;
        return score;
    }

    /// search_files: list tracked (git ls-files) + untracked (git status) files,
    /// fuzzy-subsequence-match against the query, return the top 20 by score.
    fn cmdSearchFiles(self: *Rpc, job: *const Job) !void {
        const cwd = self.sessionCwd();
        const query = job.text orelse "";
        // Collected paths are owned dupes (the git buffers they come from are
        // freed before we score them).
        var all = std.array_list.Managed([]u8).init(self.alloc);
        defer {
            for (all.items) |p| self.alloc.free(p);
            all.deinit();
        }
        // 1. Tracked files.
        const ls = self.runGit(cwd, &.{"ls-files"});
        if (ls.out) |out| {
            var it = std.mem.splitScalar(u8, out, '\n');
            while (it.next()) |line| {
                const p = std.mem.trimEnd(u8, line, " \t\r");
                if (p.len == 0) continue;
                all.append(self.alloc.dupe(u8, p) catch continue) catch continue;
            }
        }
        self.freeGitOut(ls.out);
        // 2. Untracked files (status --porcelain, lines starting with "??").
        const st = self.runGit(cwd, &.{ "status", "--porcelain" });
        if (st.out) |out| {
            var it = std.mem.splitScalar(u8, out, '\n');
            while (it.next()) |line_raw| {
                const line = std.mem.trimEnd(u8, line_raw, " \t\r");
                if (line.len < 4 or line[0] != '?' or line[1] != '?') continue;
                const p = std.mem.trimStart(u8, line[3..], " ");
                if (p.len == 0) continue;
                all.append(self.alloc.dupe(u8, p) catch continue) catch continue;
            }
        }
        self.freeGitOut(st.out);
        // 3. Score + insertion-sort by score (list is small).
        var scored = std.array_list.Managed(struct { path: []const u8, score: i32 }).init(self.alloc);
        defer scored.deinit();
        for (all.items) |p| {
            const sc = fuzzyScore(query, p);
            if (sc == -1_000_000) continue; // no match (sentinel, not a score)
            scored.append(.{ .path = p, .score = sc }) catch continue;
        }
        // Insertion sort by index (the multi-operand `for (items, 1..)` is
        // unreliable for len<=1 in 0.17, so bound explicitly).
        var i: usize = 1;
        while (i < scored.items.len) : (i += 1) {
            var j: usize = i;
            while (j > 0) : (j -= 1) {
                if (scored.items[j - 1].score <= scored.items[j].score) break;
                const tmp = scored.items[j];
                scored.items[j] = scored.items[j - 1];
                scored.items[j - 1] = tmp;
            }
        }
        // 4. Emit top 20.
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"files\":[");
        const n = @min(scored.items.len, @as(usize, 20));
        for (scored.items[0..n], 0..) |item, k| {
            if (k > 0) try o.append(',');
            try escape(&o, item.path); // escape adds the surrounding quotes
        }
        try o.appendSlice("]}");
        self.okData(job.id, "search_files", o.items) catch {};
    }

    /// Resolve a user-supplied RELATIVE path inside the session's project
    /// directory, refusing everything that could escape it: absolute paths,
    /// any `..` component, and empty/`.`-only paths that resolve outside.
    /// Returns the joined absolute path (owned). Shared by the file panel
    /// (list_files / rename_file here) and the HTTP surface (/api/file
    /// /api/upload in server.zig via resolveProjectPathPub).
    fn resolveSessionPath(self: *Rpc, rel: []const u8) ![]u8 {
        const root = self.sessionCwd();
        return resolveUnderRootPub(self.alloc, root, rel);
    }

    /// list_files: one directory level of the session's project, for the
    /// web file panel. Non-recursive (the frontend expands directories
    /// lazily). Noise directories (.git, node_modules, …) are skipped.
    /// `query` carries the relative directory prefix ("" = the root).
    fn cmdListFiles(self: *Rpc, job: *const Job) !void {
        const rel = job.text orelse "";
        const dir_path = self.resolveSessionPath(rel) catch {
            self.fail(job.id, "list_files", "bad path") catch {};
            return;
        };
        defer self.alloc.free(dir_path);
        var dir = std.Io.Dir.openDirAbsolute(self.io, dir_path, .{ .iterate = true }) catch {
            self.fail(job.id, "list_files", "no such directory") catch {};
            return;
        };
        defer dir.close(self.io);
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        o.appendSlice("{\"entries\":[") catch {};
        var first = true;
        // One buffer for name+metadata rows: entries are small, 4 KB is
        // far beyond MAX_NAME_BYTES and keeps us off per-entry allocs.
        var it = dir.iterateAssumeFirstIteration();
        while (true) {
            const e = it.next(self.io) catch break orelse break;
            // Noise: VCS internals / dependency dumps the panel never needs.
            if (std.mem.eql(u8, e.name, ".git") or std.mem.eql(u8, e.name, "node_modules") or
                std.mem.eql(u8, e.name, ".ycode") or std.mem.eql(u8, e.name, ".zig-cache") or
                std.mem.eql(u8, e.name, "__pycache__") or std.mem.eql(u8, e.name, ".venv")) continue;
            const prefix = if (rel.len > 0 and !std.mem.endsWith(u8, rel, "/"))
                try std.fmt.allocPrint(self.alloc, "{s}/", .{rel})
            else
                try self.alloc.dupe(u8, rel);
            defer self.alloc.free(prefix);
            const full = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ prefix, e.name });
            defer self.alloc.free(full);
            if (!first) o.appendSlice(",") catch {};
            first = false;
            o.appendSlice("{\"path\":") catch {};
            try escape(&o, full);
            const is_dir = e.kind == .directory;
            o.appendSlice(",\"dir\":") catch {};
            o.appendSlice(if (is_dir) "true" else "false") catch {};
            if (!is_dir) {
                const st = dir.statFile(self.io, e.name, .{}) catch null;
                if (st) |s| {
                    var nb: [24]u8 = undefined;
                    o.appendSlice(",\"size\":") catch {};
                    o.appendSlice(std.fmt.bufPrint(&nb, "{d}", .{s.size}) catch "0") catch {};
                    o.appendSlice(",\"mtime\":") catch {};
                    o.appendSlice(std.fmt.bufPrint(&nb, "{d}", .{@divTrunc(s.mtime.nanoseconds, std.time.ns_per_ms)}) catch "0") catch {};
                }
            }
            o.appendSlice("}") catch {};
        }
        o.appendSlice("]}") catch {};
        self.okData(job.id, "list_files", o.items) catch {};
    }

    /// rename_file: rename/move INSIDE the session's project. `name` = old
    /// relative path, `mode` = new relative path (reuses the Job slots).
    /// Refuses escapes like resolveProjectPath; refuses overwriting an
    /// existing destination (the frontend offers auto-rename instead).
    fn cmdRenameFile(self: *Rpc, job: *const Job) !void {
        const old_rel = job.name orelse {
            self.fail(job.id, "rename_file", "missing \"name\"") catch {};
            return;
        };
        const new_rel = job.mode orelse {
            self.fail(job.id, "rename_file", "missing \"mode\" (new path)") catch {};
            return;
        };
        const old_abs = self.resolveSessionPath(old_rel) catch {
            self.fail(job.id, "rename_file", "bad source path") catch {};
            return;
        };
        defer self.alloc.free(old_abs);
        const new_abs = self.resolveSessionPath(new_rel) catch {
            self.fail(job.id, "rename_file", "bad target path") catch {};
            return;
        };
        defer self.alloc.free(new_abs);
        if (std.mem.eql(u8, old_abs, new_abs)) {
            self.okData(job.id, "rename_file", "{\"renamed\":\"\"}") catch {};
            return;
        }
        const cwd_dir = std.Io.Dir.cwd();
        const dest_free = if (cwd_dir.access(self.io, new_abs, .{})) |_| false else |_| true;
        if (!dest_free) {
            // Destination exists → refuse; the frontend offers auto-rename.
            self.fail(job.id, "rename_file", "target exists") catch {};
            return;
        }
        std.Io.Dir.renameAbsolute(old_abs, new_abs, self.io) catch {
            self.fail(job.id, "rename_file", "cannot rename") catch {};
            return;
        };
        self.emit("{\"type\":\"files_changed\"}");
        self.okData(job.id, "rename_file", "{\"renamed\":true}") catch {};
    }

    /// Tell connected clients the change set changed (they re-fetch get_changes).
    fn emitChangesReverted(self: *Rpc) void {
        self.emit("{\"type\":\"changes_reverted\"}");
    }

    /// Emit a GUI `lock_state` event (spec §4.2).
    fn emitLockState(self: *Rpc, state: []const u8, holder: ?sl.Holder) void {
        var hbuf: [holder_json_buf_len]u8 = undefined;
        const line = if (holder) |h| std.fmt.allocPrint(
            self.alloc,
            "{{\"type\":\"lock_state\",\"state\":\"{s}\",\"holder\":{s}}}",
            .{ state, writeHolderJson(&hbuf, h) },
        ) catch return else std.fmt.allocPrint(self.alloc, "{{\"type\":\"lock_state\",\"state\":\"{s}\"}}", .{state}) catch return;
        defer self.alloc.free(line);
        self.emit(line);
    }

    /// Remember a holder we do not own (so a later prompt can re-report it).
    fn rememberHolder(self: *Rpc, h: sl.Holder) void {
        if (self.lock_holder) |old| sl.freeHolder(self.alloc, old);
        self.lock_holder = h;
    }

    /// Drop the remembered holder (we now own the lock, so there is nobody
    /// to report). Frees its strings — the three `lock_holder = null` sites
    /// used to leak them (~50 B per locked→acquired transition).
    fn forgetHolder(self: *Rpc) void {
        if (self.lock_holder) |old| sl.freeHolder(self.alloc, old);
        self.lock_holder = null;
    }

    /// Try to hold the lock for the current session. Returns the acquire
    /// result; on `.locked` the holder is remembered + emitted.
    fn ensureSessionLock(self: *Rpc) sl.AcquireResult {
        const path = self.currentSessionPath() orelse return .no_lock_dir;
        // Still holding a lock for a DIFFERENT session: drop it first
        // (without deleting that session's lock file).
        // `Lock.path` is the `<id>.lock` sidecar, not the jsonl — the old
        // comparison against `path` was never equal, so the "already holding
        // this one" shortcut never fired and every prompt dropped and
        // re-acquired the lock (and a re-select of the session we held came
        // back from acquire() as "locked" by our own left-over file on the
        // races where dropLock's delete+recreate interleaved).
        const lock_path = sl.lockPath(self.alloc, path) catch return .no_lock_dir;
        defer self.alloc.free(lock_path);
        if (self.lock) |lk| {
            if (!std.mem.eql(u8, lk.path, lock_path)) {
                self.dropLock();
            } else return .no_lock_dir; // already holding this session's lock
        }
        const res = sl.acquire(self.alloc, self.io, path, self.lock_frontend, "ycode", self.lock_pid);
        switch (res) {
            .acquired => |lkv| {
                const node = self.alloc.create(sl.Lock) catch {
                    var lk = lkv;
                    lk.deinit();
                    return .no_lock_dir;
                };
                node.* = lkv;
                self.lock = node;
                self.forgetHolder();
                self.emitLockState("acquired", null);
            },
            .locked => |h| {
                self.rememberHolder(h);
                self.emitLockState("locked", h);
            },
            else => {},
        }
        return res;
    }

    /// Re-check the lock before a write. Returns true when we still own it
    /// (or never did — the caller then tries to acquire). On loss we drop
    /// our handle and emit `lock_state:lost`.
    fn lockStillOurs(self: *Rpc) bool {
        if (self.lock) |lk| {
            switch (lk.checkOwnGeneration()) {
                .ok => return true,
                .lost, .gone => {
                    // The file is no longer ours (takeover / gone). Do NOT
                    // release() — that would delete the OTHER writer's lock
                    // file. Drop the handle without touching the file.
                    lk.held = false;
                    lk.deinit();
                    self.alloc.destroy(lk);
                    self.lock = null;
                    self.emitLockState("lost", null);
                    return false;
                },
            }
        }
        return true;
    }

    /// Serialize a holder to a compact JSON object (for error data
    /// payloads), written into the caller's buffer. No heap allocation:
    /// the previous version returned an owned string that every call site
    /// let leak (~50 B per locked prompt/switch).
    pub fn writeHolderJson(buf: []u8, h: sl.Holder) []const u8 {
        return std.fmt.bufPrint(buf, "{{\"frontend\":\"{s}\",\"pid\":{d}}}", .{ h.frontend.name(), h.pid }) catch "{}";
    }

    /// Stack buffer large enough for writeHolderJson (longest frontend name
    /// + a full-width i64).
    const holder_json_buf_len = 80;

    /// Response with success:false + error + data (used for locked + holder).
    fn failData(self: *Rpc, id: ?[]const u8, command: []const u8, message: []const u8, data: []const u8) !void {
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"type\":\"response\"");
        if (id) |i| {
            try o.appendSlice(",\"id\":");
            try escape(&o, i);
        }
        try o.appendSlice(",\"command\":");
        try escape(&o, command);
        try o.appendSlice(",\"success\":false,\"error\":");
        try escape(&o, message);
        try o.appendSlice(",\"data\":");
        try o.appendSlice(data);
        try o.append('}');
        self.emit(o.items);
    }

    // ---------------------------------------------------------------- output

    fn emit(self: *Rpc, line: []const u8) void {
        self.out_mutex.lock(self.io) catch return;
        defer self.out_mutex.unlock(self.io);
        if (self.out_sink) |sk| {
            sk.write(sk.ctx, line); // sink adds the newline (JsonSink contract)
            return;
        }
        self.stdout.writeStreamingAll(self.io, line) catch {};
        self.stdout.writeStreamingAll(self.io, "\n") catch {};
    }

    /// Session header line (the store's first line) — same outlet as
    /// responses. Used by new_session / switch_session / clone too.
    fn emitHeader(self: *Rpc, st: *ss.Store) void {
        const line = st.headerLine() catch return;
        defer self.alloc.free(line);
        if (self.out_sink) |sk| {
            sk.write(sk.ctx, line);
            return;
        }
        self.emit(line);
    }

    /// JSON-escape a string into `out`.
    pub fn escape(out: *std.array_list.Managed(u8), s: []const u8) !void {
        try out.append('"');
        // Fast path: scan first — typical text has no escapes at all, and
        // get_messages on a 24k-message session serializes ~26MB through
        // here (the old per-control-char allocPrint made that path
        // O(n) allocations on top of O(n) bytes).
        var start: usize = 0;
        while (start < s.len) {
            const c = s[start];
            if (c < 0x20 or c == '"' or c == '\\') break;
            start += 1;
        }
        if (start == s.len) {
            try out.appendSlice(s);
            try out.append('"');
            return;
        }
        try out.appendSlice(s[0..start]);
        var i = start;
        while (i < s.len) {
            const c = s[i];
            if (c < 0x20) {
                // Control chars (incl. \n \r \t) as \uXXXX — always valid JSON.
                var buf: [6]u8 = undefined;
                const h = std.fmt.bufPrint(&buf, "\\u{X:0>4}", .{c}) catch unreachable;
                try out.appendSlice(h);
            } else if (c == '"' or c == '\\') {
                try out.append('\\');
                try out.append(c);
            } else {
                try out.append(c);
            }
            i += 1;
        }
        try out.append('"');
    }

    fn ok(self: *Rpc, id: ?[]const u8, command: []const u8) !void {
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"type\":\"response\"");
        if (id) |i| {
            try o.appendSlice(",\"id\":");
            try escape(&o, i);
        }
        try o.appendSlice(",\"command\":");
        try escape(&o, command);
        try o.appendSlice(",\"success\":true}");
        self.emit(o.items);
    }

    fn okData(self: *Rpc, id: ?[]const u8, command: []const u8, data: []const u8) !void {
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"type\":\"response\"");
        if (id) |i| {
            try o.appendSlice(",\"id\":");
            try escape(&o, i);
        }
        try o.appendSlice(",\"command\":");
        try escape(&o, command);
        try o.appendSlice(",\"success\":true,\"data\":");
        try o.appendSlice(data);
        try o.append('}');
        self.emit(o.items);
    }

    fn fail(self: *Rpc, id: ?[]const u8, command: []const u8, message: []const u8) !void {
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"type\":\"response\"");
        if (id) |i| {
            try o.appendSlice(",\"id\":");
            try escape(&o, i);
        }
        try o.appendSlice(",\"command\":");
        try escape(&o, command);
        try o.appendSlice(",\"success\":false,\"error\":");
        try escape(&o, message);
        try o.append('}');
        self.emit(o.items);
    }

    // ----------------------------------------------------------------- input

    /// Main entry: emit the session header, serve commands until stdin EOF.
    /// Returns when stdin closes; the caller retires the session.
    pub fn run(self: *Rpc) void {
        if (self.session.store) |st| self.emitHeader(st);
        self.stdin_thread = std.Thread.spawn(.{}, stdinMain, .{self}) catch {
            self.fail(null, "init", "failed to spawn stdin reader") catch {};
            return;
        };
        // Drain until stdin closed (quit) AND no jobs remain: a command
        // queued in the same instant as EOF must still execute.
        while (true) {
            // Only probe under the lock; execJob takes the job itself
            // (double-removal here would drop the head job).
            self.job_mutex.lock(self.io) catch break;
            const have = self.jobs.items.len > 0;
            self.job_mutex.unlock(self.io);
            if (have) {
                self.execJob();
                continue;
            }
            if (self.quit.load(.acquire)) break;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .real) catch {};
        }
        if (self.stdin_thread) |t| t.join();
    }

    /// GUI entry: run the job loop without a stdin reader. Returns when
    /// `quit` is set (the server calls `requestStop` on shutdown).
    pub fn runJobs(self: *Rpc) void {
        if (self.session.store) |st| self.emitHeader(st);
        while (true) {
            self.job_mutex.lock(self.io) catch break;
            const have = self.jobs.items.len > 0;
            self.job_mutex.unlock(self.io);
            if (have) {
                self.execJob();
                continue;
            }
            if (self.quit.load(.acquire)) break;
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .real) catch {};
        }
    }

    /// GUI entry: hand one JSONL command line to the job queue. Same
    /// parser as the stdio path.
    pub fn submit(self: *Rpc, line: []const u8) void {
        self.handleLine(line);
    }

    /// Ask the job loop (and the stdin reader, if any) to stop.
    pub fn requestStop(self: *Rpc) void {
        self.quit.store(true, .release);
    }

    fn stdinMain(rpc: *Rpc) void {
        const stdin = std.Io.File.stdin();
        var line = std.array_list.Managed(u8).init(rpc.alloc);
        defer line.deinit();
        // Byte-by-byte: a 1-byte destination makes readStreaming return on
        // the first available byte, so commands are never batched unread.
        var one: [1]u8 = undefined;
        while (!rpc.quit.load(.acquire)) {
            const n = stdin.readStreaming(rpc.io, &.{&one}) catch {
                break;
            };
            if (n == 0) break;
            const c = one[0];
            if (c == 0x0A) {
                rpc.handleLine(line.items);
                line.clearRetainingCapacity();
            } else if (c != 0x0D) {
                line.append(c) catch break;
            }
        }
        if (line.items.len > 0) rpc.handleLine(line.items);
        rpc.quit.store(true, .release);
    }

    /// Copy a string field out of the parsed command (the parsed tree is
    /// freed before the job executes, so the job owns its own copy).
    fn strField(self: *Rpc, obj: std.json.Value, key: []const u8) ?[]const u8 {
        const o = switch (obj) {
            .object => |o| o,
            else => return null,
        };
        const v = o.get(key) orelse return null;
        const s = v.string;
        if (s.len == 0) return null;
        return self.alloc.dupe(u8, s) catch null;
    }

    /// Parse one JSONL command line and enqueue a job (pi handleInputLine).
    fn handleLine(self: *Rpc, line: []const u8) void {
        const v = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch {
            self.fail(null, "parse", "failed to parse command (invalid JSON)") catch {};
            return;
        };
        defer v.deinit();
        const obj = switch (v.value) {
            .object => |o| o,
            else => {
                self.fail(null, "parse", "command must be a JSON object") catch {};
                return;
            },
        };
        const tv = obj.get("type") orelse {
            self.fail(null, "parse", "command is missing \"type\"") catch {};
            return;
        };
        const type_raw: []const u8 = tv.string;
        const type_s = self.alloc.dupe(u8, type_raw) catch return;
        const idv = obj.get("id");
        const id: ?[]const u8 = if (idv) |iv| self.alloc.dupe(u8, iv.string) catch null else null;
        var job: Job = .{ .type = type_s };
        job.id = id;
        job.text = self.strField(v.value, "message") orelse self.strField(v.value, "command") orelse self.strField(v.value, "customInstructions") orelse self.strField(v.value, "name") orelse self.strField(v.value, "outputPath");
        job.provider = self.strField(v.value, "provider");
        job.name = self.strField(v.value, "modelId") orelse job.name;
        // switch_session takes a path (pi: `sessionPath`); it must not be
        // swallowed into `text` by the generic "name" rule above.
        if (std.mem.eql(u8, type_raw, "switch_session")) {
            job.name = self.strField(v.value, "sessionPath") orelse self.strField(v.value, "name");
            // `name` was duped into text by the generic rule above; release
            // that copy instead of dropping it (it leaked ~80 B per switch).
            if (job.text) |t| self.alloc.free(t);
            job.text = null;
        }
        // peek_messages carries the target session file in `name` too; don't
        // let it leak into `text`.
        if (std.mem.eql(u8, type_raw, "peek_messages")) {
            job.name = self.strField(v.value, "name") orelse job.name;
            if (job.text) |t| self.alloc.free(t);
            job.text = null;
        }
        // revert_file / delete_session / delete_project / list_trash /
        // restore_trash / purge_trash carry a path or id in `name` too; don't
        // let it leak into `text`.
        if (std.mem.eql(u8, type_raw, "revert_file") or std.mem.eql(u8, type_raw, "delete_session") or
            std.mem.eql(u8, type_raw, "delete_project") or std.mem.eql(u8, type_raw, "list_trash") or
            std.mem.eql(u8, type_raw, "restore_trash") or std.mem.eql(u8, type_raw, "purge_trash"))
        {
            job.name = self.strField(v.value, "name");
            if (job.text) |t| self.alloc.free(t);
            job.text = null;
        }
        // prompt carries image attachments as [{data, mime}] (base64).
        if (std.mem.eql(u8, type_raw, "prompt")) {
            job.images = self.parseImages(v.value) catch null;
            // An image-only prompt (message: "") is legal — "look at this".
            // strField treats the empty string as absent (every other
            // command wants that), which rejected the whole prompt with
            // `missing "message"` before the images were even parsed.
            if (job.text == null and job.images != null) {
                job.text = self.alloc.dupe(u8, "") catch null;
            }
        }
        // search_files carries the query in `query`.
        if (std.mem.eql(u8, type_raw, "search_files")) {
            job.text = self.strField(v.value, "query") orelse job.text;
        }
        // list_files: the relative directory prefix in `query` ("" = root);
        // rename_file: old path in `name`. The NEW path rides `mode`, which
        // the generic block below already parses from the "mode" field.
        if (std.mem.eql(u8, type_raw, "list_files")) {
            job.text = self.strField(v.value, "query") orelse job.text;
        }
        if (std.mem.eql(u8, type_raw, "rename_file")) {
            job.name = self.strField(v.value, "name") orelse job.name;
        }
        // set_theme carries the theme NAME in `theme` (pi settings key).
        if (std.mem.eql(u8, type_raw, "set_theme")) {
            job.text = self.strField(v.value, "theme") orelse job.text;
        }
        // set_trust carries the decision KIND in `kind` (the five pi trust
        // prompt options) and the target project in `cwd` (already parsed
        // below into job.cwd — null means the boot project).
        if (std.mem.eql(u8, type_raw, "set_trust")) {
            job.text = self.strField(v.value, "kind") orelse job.text;
        }
        job.mode = self.strField(v.value, "mode");
        job.level = self.strField(v.value, "level");
        job.cwd = self.strField(v.value, "cwd");
        // set_setting carries the key in `key`, the value as raw JSON in
        // `value`, and the scope in `scope` ("global" | "project"). The
        // value is re-serialized to its JSON text so it survives the
        // parsed-tree deinit (a dynamic Value has no public deinit).
        if (std.mem.eql(u8, type_raw, "set_setting")) {
            job.name = self.strField(v.value, "key") orelse job.name;
            if (obj.get("value")) |vv| {
                const ser = std.json.Stringify.valueAlloc(self.alloc, vv, .{ .whitespace = .minified }) catch null;
                if (ser) |st| {
                    job.json_value = st;
                }
            }
            // `scope` maps onto the job's `mode` slot (set_setting is the
            // only command that uses it).
            if (self.strField(v.value, "scope")) |sc| job.mode = sc;
        }
        // set_provider / set_mcp carry their whole payload (action + the
        // provider/server object) as one JSON blob in `json_value`. Re-using
        // the set_setting slot keeps the Job struct unchanged; the handler
        // re-parses it into its own arena (a dynamic Value has no public
        // deinit, so storing the serialized text is the safe pattern).
        // fetch_models: providerId in name; the whole payload (baseUrl /
        // apiKey for not-yet-saved providers) rides in json_value, the same
        // blob pattern as set_provider.
        if (std.mem.eql(u8, type_raw, "fetch_models")) {
            job.name = self.strField(v.value, "providerId");
            const ser = std.json.Stringify.valueAlloc(self.alloc, v.value, .{ .whitespace = .minified }) catch null;
            if (ser) |st| job.json_value = st;
        }
        if (std.mem.eql(u8, type_raw, "set_provider") or std.mem.eql(u8, type_raw, "set_mcp") or std.mem.eql(u8, type_raw, "set_memory") or std.mem.eql(u8, type_raw, "set_agent")) {
            const ser = std.json.Stringify.valueAlloc(self.alloc, v.value, .{ .whitespace = .minified }) catch null;
            if (ser) |st| job.json_value = st;
        }
        if (obj.get("enabled")) |e| job.enabled = switch (e) {
            .bool => |b| b,
            else => false,
        };
        if (obj.get("index")) |ix| job.index = switch (ix) {
            .integer => |n| (if (n >= 0) @as(?usize, @intCast(n)) else null),
            else => null,
        };
        if (obj.get("limit")) |lx| job.limit = switch (lx) {
            .integer => |n| (if (n > 0) @as(?usize, @intCast(n)) else null),
            else => null,
        };
        if (obj.get("before_count")) |bx| job.before_count = switch (bx) {
            .integer => |n| (if (n >= 0) @as(?usize, @intCast(n)) else null),
            else => null,
        };
        if (obj.get("excludeFromContext")) |x| job.exclude = switch (x) {
            .bool => |b| b,
            else => false,
        };
        // Control commands bypass the job queue. The queue is drained by ONE
        // thread, and a prompt holds it for the whole turn — an `abort`
        // queued behind a running prompt only executed after the prompt had
        // already finished, so the GUI's ■ never stopped anything (the TUI
        // calls requestAbort() straight from its keyboard thread). Both of
        // these are a single atomic / mutex-guarded flag and are safe to run
        // right here on the HTTP thread; answer immediately on the stream.
        if (std.mem.eql(u8, type_raw, "abort")) {
            // PER-SESSION stop: only this Rpc's session is stopped. The
            // global broadcast (agent.requestAbort) would also kill any
            // other session running concurrently in the same process.
            self.session.requestAbort();
            if (self.session.queuedPeekLen() > 0) _ = self.session.clearQueue();
            self.ok(job.id, "abort") catch {};
            self.freeJob(&job);
            return;
        }
        // READ-ONLY commands also bypass the queue: while a prompt holds the
        // job thread for its whole turn, get_state / get_messages / list_*
        // used to sit queued until the turn ENDED — mid-stream a session
        // switch or a page reload (whose boot RPCs all queue) showed a
        // broken/stale transcript until the model finished. They run here on
        // the HTTP thread, serialized against the agent thread with
        // read_mutex (the agent holds it for the duration of a turn; the
        // getters only hold it for their brief read of context/state).
        // unqueue must answer while a turn runs (a queued job would run
        // AFTER the turn ends — useless for "give my message back now").
        if (std.mem.eql(u8, type_raw, "unqueue") or std.mem.eql(u8, type_raw, "unqueue_one")) {
            self.execJobType(&job, cmdEnum(job.type));
            self.freeJob(&job);
            return;
        }
        // steer / follow_up too: a job-queued steer would execute only
        // after the running prompt finishes — exactly when steering is
        // meaningless. queueSteering/queueFollowUp take only queue_mutex
        // and never touch the context, so they are safe inline (pi TUI
        // enqueues them from the watcher thread the same way). This is
        // also what makes the web's pending row paint instantly: the ok()
        // response rides the SSE stream right away instead of starving
        // behind the prompt job for the whole turn.
        if (std.mem.eql(u8, type_raw, "steer") or std.mem.eql(u8, type_raw, "follow_up")) {
            self.execJobType(&job, cmdEnum(job.type));
            self.freeJob(&job);
            return;
        }
        // set_model / cycle_model bypass too: a job-queued swap would only
        // apply AFTER the running prompt finished — exactly when the user
        // asked for it to apply on the NEXT round. Session.swapModel takes
        // model_mutex and never touches the context, so it is safe inline
        // (the TUI swaps from its keyboard thread the same way).
        if (std.mem.eql(u8, type_raw, "set_model") or std.mem.eql(u8, type_raw, "cycle_model")) {
            self.cmdSetModelBypass(&job, cmdEnum(job.type));
            self.freeJob(&job);
            return;
        }
        // set_thinking_level / cycle_thinking_level bypass too: the level is
        // captured at each round boundary, so a mid-turn change applies at
        // the next round — queueing it would delay that until the turn ENDS
        // (the GUI's <select> would lie for the rest of the turn).
        if (std.mem.eql(u8, type_raw, "set_thinking_level") or std.mem.eql(u8, type_raw, "cycle_thinking_level")) {
            self.execJobType(&job, cmdEnum(job.type));
            self.freeJob(&job);
            return;
        }
        // set_theme bypass too: it only touches the PROCESS-WIDE config
        // (cfg.theme_name + settings.json) and never the session/context —
        // queueing it made the theme picker hang for the whole turn in any
        // tab that was busy (the job loop is serial behind the prompt).
        // Multiple tabs share one cfg; concurrent set_theme from two tabs
        // is the only race and it is a benign single-user action.
        if (std.mem.eql(u8, type_raw, "set_theme")) {
            self.cmdSetTheme(&job) catch {};
            self.freeJob(&job);
            return;
        }
        // set_trust bypass too: a trust decision is one small settings write
        // plus a bool — queueing it behind a streaming turn just makes the
        // web button spin. Same benign single-user race as set_theme.
        if (std.mem.eql(u8, type_raw, "set_trust")) {
            self.cmdSetTrust(&job) catch {};
            self.freeJob(&job);
            return;
        }
        if (isReadOnlyCommand(type_raw)) {
            self.read_mutex.lock(self.io) catch {
                self.fail(job.id, type_raw, "lock unavailable") catch {};
                self.freeJob(&job);
                return;
            };
            defer self.read_mutex.unlock(self.io);
            self.execJobType(&job, cmdEnum(job.type));
            self.freeJob(&job);
            return;
        }
        self.job_mutex.lock(self.io) catch return;
        defer self.job_mutex.unlock(self.io);
        self.jobs.append(self.alloc, job) catch return;
    }

    // ------------------------------------------------------------------ jobs

    /// Command name → enum (Zig has no string switch).
    pub fn cmdEnum(t: []const u8) enum {
        prompt,
        steer,
        follow_up,
        abort,
        clear_queue,
        unqueue,
        unqueue_one,
        new_session,
        get_state,
        set_model,
        cycle_model,
        get_available_models,
        set_thinking_level,
        cycle_thinking_level,
        get_available_thinking_levels,
        set_steering_mode,
        set_follow_up_mode,
        compact,
        set_auto_compaction,
        bash,
        get_session_stats,
        export_html,
        switch_session,
        clone,
        get_entries,
        get_tree,
        get_last_assistant_text,
        set_session_name,
        get_messages,
        list_sessions,
        list_projects,
        get_commands,
        takeover_session,
        delete_session,
        delete_project,
        list_trash,
        restore_trash,
        purge_trash,
        get_changes,
        revert_file,
        search_files,
        list_files,
        rename_file,
        peek_messages,
        list_themes,
        set_theme,
        set_trust,
        get_settings,
        set_setting,
        set_provider,
        set_mcp,
        set_memory,
        set_agent,
        fetch_models,
        catalog_json,
        unknown,
    } {
        return if (std.mem.eql(u8, t, "prompt")) .prompt else if (std.mem.eql(u8, t, "steer")) .steer else if (std.mem.eql(u8, t, "follow_up")) .follow_up else if (std.mem.eql(u8, t, "abort")) .abort else if (std.mem.eql(u8, t, "clear_queue")) .clear_queue else if (std.mem.eql(u8, t, "unqueue")) .unqueue else if (std.mem.eql(u8, t, "unqueue_one")) .unqueue_one else if (std.mem.eql(u8, t, "new_session")) .new_session else if (std.mem.eql(u8, t, "get_state")) .get_state else if (std.mem.eql(u8, t, "set_model")) .set_model else if (std.mem.eql(u8, t, "cycle_model")) .cycle_model else if (std.mem.eql(u8, t, "get_available_models")) .get_available_models else if (std.mem.eql(u8, t, "set_thinking_level")) .set_thinking_level else if (std.mem.eql(u8, t, "cycle_thinking_level")) .cycle_thinking_level else if (std.mem.eql(u8, t, "get_available_thinking_levels")) .get_available_thinking_levels else if (std.mem.eql(u8, t, "set_steering_mode")) .set_steering_mode else if (std.mem.eql(u8, t, "set_follow_up_mode")) .set_follow_up_mode else if (std.mem.eql(u8, t, "compact")) .compact else if (std.mem.eql(u8, t, "set_auto_compaction")) .set_auto_compaction else if (std.mem.eql(u8, t, "bash")) .bash else if (std.mem.eql(u8, t, "get_session_stats")) .get_session_stats else if (std.mem.eql(u8, t, "export_html")) .export_html else if (std.mem.eql(u8, t, "switch_session")) .switch_session else if (std.mem.eql(u8, t, "clone")) .clone else if (std.mem.eql(u8, t, "get_entries")) .get_entries else if (std.mem.eql(u8, t, "peek_messages")) .peek_messages else if (std.mem.eql(u8, t, "get_tree")) .get_tree else if (std.mem.eql(u8, t, "get_last_assistant_text")) .get_last_assistant_text else if (std.mem.eql(u8, t, "set_session_name")) .set_session_name else if (std.mem.eql(u8, t, "get_messages")) .get_messages else if (std.mem.eql(u8, t, "get_commands")) .get_commands else if (std.mem.eql(u8, t, "delete_session")) .delete_session else if (std.mem.eql(u8, t, "delete_project")) .delete_project else if (std.mem.eql(u8, t, "list_trash")) .list_trash else if (std.mem.eql(u8, t, "restore_trash")) .restore_trash else if (std.mem.eql(u8, t, "purge_trash")) .purge_trash else if (std.mem.eql(u8, t, "list_sessions")) .list_sessions else if (std.mem.eql(u8, t, "list_projects")) .list_projects else if (std.mem.eql(u8, t, "takeover_session")) .takeover_session else if (std.mem.eql(u8, t, "get_changes")) .get_changes else if (std.mem.eql(u8, t, "revert_file")) .revert_file else if (std.mem.eql(u8, t, "search_files")) .search_files else if (std.mem.eql(u8, t, "list_files")) .list_files else if (std.mem.eql(u8, t, "rename_file")) .rename_file else if (std.mem.eql(u8, t, "list_themes")) .list_themes else if (std.mem.eql(u8, t, "set_theme")) .set_theme else if (std.mem.eql(u8, t, "set_trust")) .set_trust else if (std.mem.eql(u8, t, "get_settings")) .get_settings else if (std.mem.eql(u8, t, "set_setting")) .set_setting else if (std.mem.eql(u8, t, "set_provider")) .set_provider else if (std.mem.eql(u8, t, "set_mcp")) .set_mcp else if (std.mem.eql(u8, t, "set_memory")) .set_memory else if (std.mem.eql(u8, t, "set_agent")) .set_agent else if (std.mem.eql(u8, t, "fetch_models")) .fetch_models else if (std.mem.eql(u8, t, "catalog_json")) .catalog_json else .unknown;
    }

    /// The full command dispatch, shared by the queued path (execJob) and the
    /// read-only bypass path (handleLine). Takes the enum (already computed).
    fn execJobType(self: *Rpc, job: *const Job, cmd: @TypeOf(cmdEnum(""))) void {
        const s = self.session;
        switch (cmd) {
            .prompt => {
                // No whole-turn lock: the agent locks context_guard only
                // around individual context mutations, so read-only getters
                // (bypass path) answer mid-turn instead of queueing behind
                // the whole model round.
                self.cmdPrompt(job) catch {};
            },
            .steer => {
                self.cmdQueue(job, true) catch {};
            },
            .follow_up => {
                self.cmdQueue(job, false) catch {};
            },
            .abort => {
                self.session.requestAbort();
                self.ok(job.id, "abort") catch {};
            },
            .clear_queue => {
                const n = s.clearQueue();
                self.okData(job.id, "clear_queue", self.alloc.dupe(u8, std.fmt.allocPrint(self.alloc, "{d}", .{n}) catch "0") catch "0") catch {};
            },
            .unqueue => {
                // pi alt+up / restoreQueuedMessagesToEditor: return every
                // queued message to the caller (the web fills the composer).
                const joined = self.session.restoreQueued();
                defer if (joined) |j| self.alloc.free(j);
                var o2 = std.array_list.Managed(u8).init(self.alloc);
                defer o2.deinit();
                o2.appendSlice("{\"text\":") catch {};
                if (joined) |j| {
                    escape(&o2, j) catch {};
                } else {
                    o2.appendSlice("\"\"") catch {};
                }
                o2.append('}') catch {};
                self.okData(job.id, "unqueue", o2.items) catch {};
            },
            .unqueue_one => {
                // The web pending row's ✕: remove ONE queued message (by its
                // position in the peek order) and hand the text back so the
                // client can put it into the composer for editing. The full
                // remaining queue rides along so the rows re-render without
                // a get_state round-trip.
                const idx = job.index orelse {
                    self.fail(job.id, "unqueue_one", "missing \"index\"") catch {};
                    return;
                };
                const removed = self.session.removeQueuedAt(idx);
                var o3 = std.array_list.Managed(u8).init(self.alloc);
                defer o3.deinit();
                o3.appendSlice("{\"text\":") catch {};
                if (removed) |t| {
                    defer self.alloc.free(t);
                    escape(&o3, t) catch {};
                } else {
                    // Out of range: the queue changed under the click (a
                    // turn consumed it, another client removed first).
                    o3.appendSlice("\"\"") catch {};
                }
                o3.appendSlice(",\"queued\":[") catch {};
                {
                    const q = self.session.queuedPeek();
                    defer {
                        for (q) |qm| self.alloc.free(qm.text);
                        self.alloc.free(q);
                    }
                    for (q, 0..) |qm, i| {
                        if (i > 0) o3.append(',') catch {};
                        o3.appendSlice("{\"mode\":\"") catch {};
                        o3.appendSlice(if (qm.mode == .steer) "steer" else "follow_up") catch {};
                        o3.appendSlice("\",\"text\":") catch {};
                        escape(&o3, qm.text) catch {};
                        o3.append('}') catch {};
                    }
                }
                o3.appendSlice("]}") catch {};
                self.okData(job.id, "unqueue_one", o3.items) catch {};
            },
            .new_session => {
                self.cmdNewSession(job) catch {};
            },
            .get_state => {
                self.cmdGetState(job) catch {};
            },
            .set_model => {
                self.cmdSetModel(job) catch {};
            },
            .cycle_model => {
                self.cmdCycleModel(job) catch {};
            },
            .get_available_models => {
                self.cmdAvailableModels(job) catch {};
            },
            .set_thinking_level => {
                self.cmdSetThinking(job) catch {};
            },
            .cycle_thinking_level => {
                self.cmdCycleThinking(job) catch {};
            },
            .get_available_thinking_levels => {
                self.cmdAvailableThinking(job) catch {};
            },
            .set_steering_mode => {
                self.cmdSetSteeringMode(job) catch {};
            },
            .set_follow_up_mode => {
                self.cmdSetFollowUpMode(job) catch {};
            },
            .compact => {
                self.cmdCompact(job) catch {};
            },
            .set_auto_compaction => {
                self.cmdSetAutoCompaction(job) catch {};
            },
            .bash => {
                self.cmdBash(job) catch {};
            },
            .get_session_stats => {
                self.cmdSessionStats(job) catch {};
            },
            .export_html => {
                self.cmdExportHtml(job) catch {};
            },
            .switch_session => {
                self.cmdSwitchSession(job) catch {};
            },
            .clone => {
                self.cmdClone(job) catch {};
            },
            .get_entries => {
                self.cmdGetEntries(job) catch {};
            },
            .peek_messages => {
                self.cmdPeekMessages(job) catch {};
            },
            .get_tree => {
                self.cmdGetTree(job) catch {};
            },
            .get_last_assistant_text => {
                self.cmdLastAssistantText(job) catch {};
            },
            .set_session_name => {
                self.cmdSetSessionName(job) catch {};
            },
            .get_messages => {
                self.cmdGetMessages(job) catch {};
            },
            .delete_session => {
                self.cmdDeleteSession(job) catch {};
            },
            .delete_project => {
                self.cmdDeleteProject(job) catch {};
            },
            .list_trash => {
                self.cmdListTrash(job) catch {};
            },
            .restore_trash => {
                self.cmdRestoreTrash(job) catch {};
            },
            .purge_trash => {
                self.cmdPurgeTrash(job) catch {};
            },
            .get_commands => {
                self.cmdGetCommands(job) catch {};
            },
            .list_sessions => {
                self.cmdListSessions(job) catch {};
            },
            .list_projects => {
                self.cmdListProjects(job) catch {};
            },
            .takeover_session => {
                self.cmdTakeoverSession(job) catch {};
            },
            .get_changes => {
                self.cmdGetChanges(job) catch {};
            },
            .revert_file => {
                self.cmdRevertFile(job) catch {};
            },
            .search_files => {
                self.cmdSearchFiles(job) catch {};
            },
            .list_files => {
                self.cmdListFiles(job) catch {};
            },
            .rename_file => {
                self.cmdRenameFile(job) catch {};
            },
            .list_themes => {
                self.cmdListThemes(job) catch {};
            },
            .set_theme => {
                self.cmdSetTheme(job) catch {};
            },
            .set_trust => {
                self.cmdSetTrust(job) catch {};
            },
            .get_settings => {
                self.cmdGetSettings(job) catch |err| self.fail(job.id, "get_settings", @errorName(err)) catch {};
            },
            .set_setting => {
                self.cmdSetSetting(job) catch {};
            },
            .set_provider => {
                self.cmdSetProvider(job) catch |err| self.fail(job.id, "set_provider", @errorName(err)) catch {};
            },
            .set_mcp => {
                self.cmdSetMcp(job) catch |err| self.fail(job.id, "set_mcp", @errorName(err)) catch {};
            },
            .set_agent => {
                self.cmdSetAgent(job) catch |err| self.fail(job.id, "set_agent", @errorName(err)) catch {};
            },
            .set_memory => {
                self.cmdSetMemory(job) catch |err| self.fail(job.id, "set_memory", @errorName(err)) catch {};
            },
            .fetch_models => {
                self.cmdFetchModels(job) catch |err| self.fail(job.id, "fetch_models", @errorName(err)) catch {};
            },
            .catalog_json => {
                self.cmdCatalogJson(job) catch |err| self.fail(job.id, "catalog_json", @errorName(err)) catch {};
            },
            .unknown => {
                self.fail(job.id, job.type, "unknown command") catch {};
            },
        }
    }

    /// Queue drain loop entry: pop the head job and dispatch it.
    pub fn execJob(self: *Rpc) void {
        self.job_mutex.lock(self.io) catch return;
        // A control command (abort) can drain inline in submit, leaving the
        // queue empty between the caller's len check and this pop — guard.
        if (self.jobs.items.len == 0) {
            self.job_mutex.unlock(self.io);
            return;
        }
        const job = self.jobs.items[0];
        _ = self.jobs.orderedRemove(0);
        self.job_mutex.unlock(self.io);
        defer self.freeJob(&job);
        self.execJobType(&job, cmdEnum(job.type));
    }

    /// Compact turn-status snapshot for prompt responses: the web client
    /// reconciles its busy state from this (agent_settled is a fire-and-
    /// forget SSE event that a dropped EventSource can lose; without it the
    /// view stuck on 工作中 and every later send became a steer).
    fn promptStatusJson(self: *Rpc) []const u8 {
        var o = std.array_list.Managed(u8).init(self.alloc);
        o.appendSlice("{\"isStreaming\":") catch return "{}";
        o.appendSlice(if (self.session.turn_running.load(.acquire)) "true" else "false") catch return "{}";
        o.appendSlice(",\"turnStartedAt\":") catch return "{}";
        var nbuf: [24]u8 = undefined;
        o.appendSlice(std.fmt.bufPrint(&nbuf, "{d}", .{self.session.turn_started_ms.load(.acquire)}) catch "0") catch return "{}";
        o.appendSlice(",\"queued\":[") catch return "{}";
        const q = self.session.queuedPeek();
        defer {
            for (q) |qm| self.alloc.free(qm.text);
            self.alloc.free(q);
        }
        for (q, 0..) |qm, i| {
            if (i > 0) o.append(',') catch return "{}";
            o.appendSlice("{\"mode\":\"") catch return "{}";
            o.appendSlice(if (qm.mode == .steer) "steer" else "follow_up") catch return "{}";
            o.appendSlice("\",\"text\":") catch return "{}";
            escape(&o, qm.text) catch return "{}";
            o.append('}') catch return "{}";
        }
        o.appendSlice("]}") catch return "{}";
        return o.toOwnedSlice() catch "{}";
    }

    fn cmdPrompt(self: *Rpc, job: *const Job) !void {
        const text_in = job.text orelse {
            self.fail(job.id, "prompt", "missing \"message\"") catch {};
            return;
        };
        // `/plan` (TUI parity): the GUI has no slash layer — the browser
        // posts raw text — so prompt is the only entry point. Toggle the
        // native plan mode (read-only tools + planning directive) and
        // persist it as a session entry exactly like the TUI does, so a
        // resume restores it. Answered inline; never sent to the model.
        {
            const trimmed = std.mem.trim(u8, text_in, " \t\r\n");
            if (std.mem.eql(u8, trimmed, "/plan")) {
                const on = !self.session.plan_mode;
                self.session.setPlanMode(on);
                if (self.session.store) |st| {
                    const d = std.fmt.allocPrint(self.alloc, "{{\"active\":{s}}}", .{if (on) "true" else "false"}) catch null;
                    if (d) |dd| {
                        defer self.alloc.free(dd);
                        st.appendCustomEntry("plan-mode", dd) catch {};
                    }
                }
                const data = if (on)
                    "{\"planMode\":true,\"note\":\"Plan mode enabled - writes blocked\"}"
                else
                    "{\"planMode\":false,\"note\":\"Plan mode disabled - writes enabled\"}";
                self.okData(job.id, "prompt", data) catch {};
                return;
            }
            // /compact [instructions] (TUI parity): the web palette lists it
            // (get_commands) and the toolbar button is gone, so the prompt
            // path is its only entry point. Runs the SAME compaction as the
            // `compact` RPC (shared impl, same response shape — the client
            // dispatches on the command name). Never sent to the model.
            if (std.mem.eql(u8, trimmed, "/compact") or std.mem.startsWith(u8, trimmed, "/compact ")) {
                const c_arg = std.mem.trim(u8, if (trimmed.len > 8) trimmed[8..] else "", " \t");
                const custom = if (c_arg.len > 0) self.alloc.dupe(u8, c_arg) catch null else null;
                defer if (custom) |c| self.alloc.free(c);
                self.compactImpl(job, custom) catch {};
                return;
            }
            // /rewind [n]: list or restore code checkpoints (native).
            if (std.mem.eql(u8, trimmed, "/rewind") or std.mem.startsWith(u8, trimmed, "/rewind ")) {
                const r_arg = std.mem.trim(u8, if (trimmed.len > 7) trimmed[7..] else "", " \t");
                const res = self.session.rewind(r_arg) catch {
                    self.fail(job.id, "prompt", "rewind: out of memory") catch {};
                    return;
                };
                var o = std.array_list.Managed(u8).init(self.alloc);
                defer o.deinit();
                o.appendSlice("{\"note\":") catch {};
                escape(&o, res.note) catch {};
                o.appendSlice("}") catch {};
                self.alloc.free(res.note);
                const data = self.alloc.dupe(u8, o.items) catch "{}";
                defer self.alloc.free(data);
                self.okData(job.id, "prompt", data) catch {};
                return;
            }
            // /goal [condition|clear]: set/show/clear. A set returns the
            // kickoff text as `kickoff` — the client sends it as the next
            // prompt (the goal loop then rides every subsequent prompt's
            // post-turn evaluation on the TUI; GUI drives it in cmdPrompt).
            if (std.mem.startsWith(u8, trimmed, "/goal") and (trimmed.len == 5 or trimmed[5] == ' ' or trimmed[5] == '\t')) {
                const g_arg = std.mem.trim(u8, if (trimmed.len > 5) trimmed[5..] else "", " \t");
                const res = self.session.goalCommand(g_arg) catch {
                    self.fail(job.id, "prompt", "goal: out of memory") catch {};
                    return;
                };
                var o = std.array_list.Managed(u8).init(self.alloc);
                defer o.deinit();
                o.appendSlice("{\"goal\":") catch {};
                if (self.session.goal) |*g| {
                    const gj_opt: ?[]u8 = g.toJson(self.alloc) catch null;
                    if (gj_opt) |gj| {
                        defer self.alloc.free(gj);
                        o.appendSlice(gj) catch {};
                    } else o.appendSlice("null") catch {};
                } else o.appendSlice("null") catch {};
                o.appendSlice(",\"note\":") catch {};
                escape(&o, res.note) catch {};
                o.appendSlice(",\"kickoff\":") catch {};
                if (res.kickoff) |kick| {
                    escape(&o, kick) catch {};
                    self.alloc.free(kick);
                } else o.appendSlice("null") catch {};
                o.appendSlice("}") catch {};
                self.alloc.free(res.note);
                const data = self.alloc.dupe(u8, o.items) catch "{}";
                defer self.alloc.free(data);
                self.okData(job.id, "prompt", data) catch {};
                return;
            }
        }
        // `/skill:name [args]` (pi _expandSkillCommand): force-load a skill by
        // wrapping its SKILL.md body in a <skill> block. The GUI has no slash
        // layer — the browser posts the raw text — so this is the only place
        // the web client can invoke a skill. Unknown skill → error, never
        // send the literal "/skill:..." to the model.
        var skill_text: ?[]u8 = null;
        defer if (skill_text) |st| self.alloc.free(st);
        const text = blk: {
            const r = skills.expandCommand(self.alloc, self.io, text_in, self.cfg.base_dir, self.session.exec_ctx.cwd, self.home_dir, self.project_trusted);
            switch (r) {
                .not_a_skill => break :blk text_in,
                .expanded => |e| {
                    skill_text = e;
                    break :blk e;
                },
                .unknown => |name| {
                    defer self.alloc.free(name);
                    const em = std.fmt.allocPrint(self.alloc, "unknown skill: {s}", .{name}) catch "unknown skill";
                    defer self.alloc.free(em);
                    self.fail(job.id, "prompt", em) catch {};
                    return;
                },
            }
        };
        // One writer per session (spec §5.3): re-check the lock before
        // every write. Lost → read-only; never owned → try to acquire.
        if (!self.lockStillOurs()) {
            const res = self.ensureSessionLock();
            if (res == .locked) {
                const h = self.lock_holder orelse sl.Holder{};
                var hbuf: [holder_json_buf_len]u8 = undefined;
                self.failData(job.id, "prompt", "locked", writeHolderJson(&hbuf, h)) catch {};
                return;
            }
        } else if (self.lock == null and self.currentSessionPath() != null) {
            const res = self.ensureSessionLock();
            if (res == .locked) {
                const h = self.lock_holder orelse sl.Holder{};
                var hbuf: [holder_json_buf_len]u8 = undefined;
                self.failData(job.id, "prompt", "locked", writeHolderJson(&hbuf, h)) catch {};
                return;
            }
        }
        // Run the whole turn inline on the agent thread (TUI submitText
        // equivalent). The K1 event stream carries the round's progress;
        // agent_settled is the completion marker. The response comes AFTER
        // the turn: the caller may immediately issue the next command, and
        // its data (e.g. the last assistant text) must be stable by then.
        // Image attachments (if any) ride on the same user message.
        const res = if (job.images) |imgs|
            self.session.runPromptWithImages(text, imgs)
        else
            self.session.runPrompt(text);
        // The response carries the turn's terminal state so the client can
        // reconcile its busy flag even when the SSE agent_settled was lost.
        const status = self.promptStatusJson();
        defer self.alloc.free(status);
        res catch |e| {
            if (e != error.Aborted) {
                // The provider buffer carries the concrete reason (HTTP
                // status + server body, e.g. a quota-exhausted message) —
                // the TUI shows it via addErrorLine; the web must too, or a
                // 429 reads as a bare "HttpError" and the user has to dig
                // through the terminal log to find out why.
                var eb: [4096]u8 = undefined;
                const detail = std.mem.trim(u8, self.session.provider.lastErrorText(), " \t\r\n");
                const em = if (detail.len > 0)
                    std.fmt.bufPrint(&eb, "prompt failed: {s}: {s}", .{ @errorName(e), detail }) catch "prompt failed"
                else
                    std.fmt.bufPrint(&eb, "prompt failed: {s}", .{@errorName(e)}) catch "prompt failed";
                self.failData(job.id, "prompt", em, status) catch {};
            }
            return;
        };
        self.okData(job.id, "prompt", status) catch {};
    }

    fn cmdQueue(self: *Rpc, job: *const Job, steering: bool) !void {
        const cmd = if (steering) "steer" else "follow_up";
        const text = job.text orelse {
            self.fail(job.id, cmd, "missing \"message\"") catch {};
            return;
        };
        // A queue is only drained by a RUNNING turn. When the server has
        // none live (the client's streaming flag is stale — e.g. it lost
        // the SSE agent_settled), a queued message would sit there forever:
        // the pending row never resolves and the user's message "never
        // goes out". The server is authoritative on turn liveness: start a
        // fresh turn with the message instead. Announce it with the same
        // event the mid-turn injection uses so the client drops its pending
        // row and shows the user block (the response then carries
        // startedTurn so send() does NOT re-push the row).
        if (!self.session.turn_running.load(.acquire)) {
            if (!self.lockStillOurs()) {
                const res = self.ensureSessionLock();
                if (res == .locked) {
                    const h = self.lock_holder orelse sl.Holder{};
                    var hbuf: [holder_json_buf_len]u8 = undefined;
                    self.failData(job.id, cmd, "locked", writeHolderJson(&hbuf, h)) catch {};
                    return;
                }
            }
            var ev = std.array_list.Managed(u8).init(self.alloc);
            ev.appendSlice(if (steering) "{{\"type\":\"steering_injected\",\"text\":" else "{{\"type\":\"follow_up_started\",\"text\":") catch {};
            escape(&ev, text) catch {};
            ev.appendSlice(",\"role\":\"user\"}}") catch {};
            self.session.jsonLine(ev.items);
            // ev is a Managed list: items is a SLICE of the allocated buffer
            // (len <= capacity). free(ev.items) passes the wrong size to
            // rawFree (SafeAllocator checks it) — deinit frees the real
            // allocation. This aborted the steer/follow_up inline path under
            // the testing allocator (found by test_rpc_gui_sequence).
            ev.deinit();
            const res = self.session.runPrompt(text);
            const status = self.promptStatusJson();
            defer self.alloc.free(status);
            res catch |e| {
                if (e != error.Aborted) {
                    var eb: [4096]u8 = undefined;
                    const detail = std.mem.trim(u8, self.session.provider.lastErrorText(), " \t\r\n");
                    const em = if (detail.len > 0)
                        std.fmt.bufPrint(&eb, "{s} failed: {s}: {s}", .{ cmd, @errorName(e), detail }) catch "failed"
                    else
                        std.fmt.bufPrint(&eb, "{s} failed: {s}", .{ cmd, @errorName(e) }) catch "failed";
                    self.failData(job.id, cmd, em, status) catch {};
                }
                return;
            };
            self.okData(job.id, cmd, status) catch {};
            return;
        }
        if (steering) {
            self.session.queueSteering(text);
        } else {
            self.session.queueFollowUp(text);
        }
        self.ok(job.id, cmd) catch {};
    }

    fn cmdNewSession(self: *Rpc, job: *const Job) !void {
        // Start in the requested project (job.cwd) when given, else the
        // process cwd. This is how the GUI's "new chat in <project>" works.
        //
        // A typed path may be relative ("myproj"), ~-prefixed ("~/work/x")
        // or absolute in either separator style. Resolve it against the
        // process cwd FIRST: the session's cwd, its sessions/ bucket name
        // and the project list all key off this string, so a relative path
        // stored verbatim would (a) create the directory under whatever the
        // process cwd happens to be, (b) encode a bucket like
        // "--relative-proj--" that listProjects can never match, and (c)
        // show a project name no better than the raw fragment.
        var cwd_owned: ?[]const u8 = null;
        defer if (cwd_owned) |c| self.alloc.free(c);
        const cwd: []const u8 = if (job.cwd) |jcw| blk: {
            cwd_owned = self.resolveProjectPath(self.cwd_abs, jcw);
            break :blk cwd_owned orelse jcw;
        } else self.cwd_abs;
        // A brand-new project may not exist on disk yet — create it so the
        // agent (git, tools) has a working directory.
        if (job.cwd) |_| std.Io.Dir.cwd().createDirPath(self.io, cwd) catch {};
        const st = ss.Store.create(self.alloc, self.io, self.sessions_dir, cwd, .{}) catch {
            self.fail(job.id, "new_session", "create failed") catch {};
            return;
        };
        const old = self.session.store;
        self.session.adoptStore(st) catch {
            self.fail(job.id, "new_session", "adopt failed") catch {};
            return;
        };
        if (old) |o| o.deinit();
        // The model sees <cwd> + <project_context> from the SYSTEM PROMPT,
        // not from the tool exec dir (adoptStore only fixes the latter) —
        // rebuild the prompt so a new project's AGENTS.md / cwd land on the
        // next turn. Best-effort: a failure leaves the boot prompt.
        self.rebuildSystemPrompt(st.cwd);
        self.emitHeader(st);
        self.ok(job.id, "new_session") catch {};
    }

    /// Resolve the active pi theme to the GUI's CSS-colour JSON (owned), or
    /// null on any failure. The theme NAME is re-read from settings.json on
    /// every call (not the in-memory cfg snapshot) so a theme change made in
    /// the TUI — a different process — is picked up on the GUI's next
    /// get_state. "dark"/"light" are the builtins; anything else is a custom
    /// file in `<base_dir>/themes/`.
    fn themeJson(self: *Rpc, alloc: std.mem.Allocator) ?[]u8 {
        var name_owned: ?[]u8 = null;
        defer if (name_owned) |n| alloc.free(n);
        const name: []const u8 = blk: {
            if (self.settingsThemeName(alloc)) |n| {
                name_owned = n;
                break :blk n;
            }
            break :blk self.cfg.theme_name orelse "dark";
        };
        if (std.mem.eql(u8, name, "dark")) {
            return ui_theme.builtin_dark.guiJson(alloc) catch null;
        }
        if (std.mem.eql(u8, name, "light")) {
            return ui_theme.builtin_light.guiJson(alloc) catch null;
        }
        const themes_dir = std.fmt.allocPrint(alloc, "{s}/themes", .{self.cfg.base_dir}) catch return null;
        defer alloc.free(themes_dir);
        const custom = ui_theme.loadCustomTheme(alloc, self.io, themes_dir, name) orelse return null;
        defer ui_theme.deinit(custom, alloc);
        return custom.guiJson(alloc) catch null;
    }

    /// list_themes: every selectable theme — the two builtins plus each
    /// `*.json` in `<base_dir>/themes/` — with the ACTIVE one flagged, a
    /// coarse dark/light appearance for the GUI's data-theme switch, and an
    /// accent/bg pair for the picker's swatch (the same name resolution as
    /// themeJson: settings.json wins over the CLI default). Read-only, so it
    /// answers mid-turn.
    fn cmdListThemes(self: *Rpc, job: *const Job) !void {
        const active = self.settingsThemeName(self.alloc) orelse (self.cfg.theme_name orelse "dark");
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"themes\":[");
        var first = true;
        const dark_json: []u8 = ui_theme.builtin_dark.guiJson(self.alloc) catch self.alloc.dupe(u8, "{}") catch unreachable;
        defer self.alloc.free(dark_json);
        const light_json: []u8 = ui_theme.builtin_light.guiJson(self.alloc) catch self.alloc.dupe(u8, "{}") catch unreachable;
        defer self.alloc.free(light_json);
        const builtin_list = [_]struct { name: []const u8, json: []u8 }{
            .{ .name = "dark", .json = dark_json },
            .{ .name = "light", .json = light_json },
        };
        for (builtin_list) |b| {
            try self.appendThemeEntry(&o, &first, b.name, b.json, std.mem.eql(u8, b.name, active));
        }
        const themes_dir = std.fmt.allocPrint(self.alloc, "{s}/themes", .{self.cfg.base_dir}) catch return;
        defer self.alloc.free(themes_dir);
        const customs = ui_theme.listCustomThemes(self.alloc, self.io, themes_dir) catch &[_][]u8{};
        defer {
            for (customs) |c| self.alloc.free(c);
            self.alloc.free(customs);
        }
        for (customs) |c| {
            const tj: []u8 = if (ui_theme.loadCustomTheme(self.alloc, self.io, themes_dir, c)) |t| blk: {
                defer ui_theme.deinit(t, self.alloc);
                break :blk t.guiJson(self.alloc) catch self.alloc.dupe(u8, "{}") catch unreachable;
            } else self.alloc.dupe(u8, "{}") catch unreachable;
            defer self.alloc.free(tj);
            try self.appendThemeEntry(&o, &first, c, tj, std.mem.eql(u8, c, active));
        }
        try o.appendSlice("]}");
        self.okData(job.id, "list_themes", o.items) catch {};
    }

    /// One entry of list_themes: copy name/appearance/accent/bg out of the
    /// theme's guiJson (`{"name":...,"appearance":...,"tokens":{...}}`) —
    /// the picker only needs the swatch colours, not the full token set.
    fn appendThemeEntry(self: *Rpc, o: *std.array_list.Managed(u8), first: *bool, name: []const u8, gui_json: []const u8, active: bool) !void {
        _ = self;
        if (!first.*) try o.append(',');
        first.* = false;
        try o.appendSlice("{\"name\":");
        try escape(o, name);
        // Pull appearance + the swatch pair out of the theme JSON. Keys are
        // plain ASCII; the values are already quoted CSS strings.
        const appearance = extractJsonString(gui_json, "appearance") orelse "dark";
        const accent = extractJsonString(gui_json, "accent");
        const bg = extractJsonString(gui_json, "bg");
        try o.appendSlice(",\"appearance\":");
        try escape(o, appearance);
        if (accent) |a| {
            try o.appendSlice(",\"accent\":");
            try escape(o, a);
        }
        if (bg) |b| {
            try o.appendSlice(",\"bg\":");
            try escape(o, b);
        }
        try o.appendSlice(",\"active\":");
        try o.appendSlice(if (active) "true" else "false");
        try o.append('}');
    }

    /// Shallow string scan of one top-level key in a FLAT theme-guiJson
    /// object (values are CSS strings / quoted names, no nesting below the
    /// tokens object we care about). Returns the UNQUOTED value; null when
    /// the key is absent. Good enough for the picker — guiJson is generated,
    /// not user-written.
    fn extractJsonString(obj_json: []const u8, key: []const u8) ?[]const u8 {
        var pat_buf: [64]u8 = undefined;
        const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\":", .{key}) catch return null;
        var start = std.mem.indexOf(u8, obj_json, pat) orelse return null;
        start += pat.len;
        if (start >= obj_json.len or obj_json[start] != '"') return null;
        start += 1;
        const end = std.mem.indexOfScalarPos(u8, obj_json, start, '"') orelse return null;
        return obj_json[start..end];
    }

    /// set_theme: switch the GLOBAL pi theme by name (builtin or custom),
    /// persist it to settings.json (pi /theme semantics — the TUI reads the
    /// same key on its next start) and answer with the resolved colour JSON
    /// so the requesting client can apply it immediately. The theme is a
    /// process-wide setting, not per session.
    fn cmdSetTheme(self: *Rpc, job: *const Job) !void {
        const name = job.text orelse {
            self.fail(job.id, "set_theme", "missing \"theme\"") catch {};
            return;
        };
        // Resolve first: an unknown name must not overwrite settings.json.
        const resolved: ?[]u8 = blk: {
            if (std.mem.eql(u8, name, "dark"))
                break :blk ui_theme.builtin_dark.guiJson(self.alloc) catch null;
            if (std.mem.eql(u8, name, "light"))
                break :blk ui_theme.builtin_light.guiJson(self.alloc) catch null;
            const themes_dir = std.fmt.allocPrint(self.alloc, "{s}/themes", .{self.cfg.base_dir}) catch null;
            if (themes_dir) |td| {
                defer self.alloc.free(td);
                if (ui_theme.loadCustomTheme(self.alloc, self.io, td, name)) |t| {
                    defer ui_theme.deinit(t, self.alloc);
                    break :blk t.guiJson(self.alloc) catch null;
                }
            }
            break :blk null;
        };
        const tj = resolved orelse {
            const em = std.fmt.allocPrint(self.alloc, "unknown theme: {s}", .{name}) catch "unknown theme";
            defer self.alloc.free(em);
            self.fail(job.id, "set_theme", em) catch {};
            return;
        };
        defer self.alloc.free(tj);
        // Persist (pi settings "theme"): update cfg.theme_name, then rewrite
        // settings.json preserving unrelated keys. A TUI started later picks
        // the theme up from the file.
        if (self.cfg.theme_name) |old| self.alloc.free(old);
        self.cfg.theme_name = self.alloc.dupe(u8, name) catch null;
        self.cfg.persistSettings(self.alloc, self.io) catch {};
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"name\":");
        try escape(&o, name);
        try o.appendSlice(",\"theme\":");
        try o.appendSlice(tj);
        try o.append('}');
        self.okData(job.id, "set_theme", o.items) catch {};
    }

    /// set_trust: the web counterpart of the TUI's /trust prompt (pi's
    /// five save options). Persists the decision through the trust store
    /// and updates the live project_trusted flag; `cwd` may target another
    /// project (the store entry only affects sessions started there).
    /// Resource reload is deliberately NOT part of this: project MCP/skills
    /// wiring happens at session build time in main.zig — the response
    /// carries the resulting trusted flag instead of pretending a live
    /// re-scan happened.
    fn cmdSetTrust(self: *Rpc, job: *const Job) !void {
        const kind = job.text orelse {
            self.fail(job.id, "set_trust", "missing \"kind\"") catch {};
            return;
        };
        const target = job.cwd orelse self.cwd_abs;
        var store = trust.Store.init(self.alloc, self.io, self.cfg.base_dir) catch null;
        defer if (store) |*st| st.deinit();
        var trusted = false;
        if (std.mem.eql(u8, kind, "trust")) {
            if (store) |*st| st.set(target, true) catch {};
            trusted = true;
        } else if (std.mem.eql(u8, kind, "trust_parent")) {
            if (store) |*st| st.setParent(target) catch {
                self.fail(job.id, "set_trust", "no parent folder") catch {};
                return;
            };
            trusted = true;
        } else if (std.mem.eql(u8, kind, "trust_session")) {
            trusted = true; // session-only: no store write
        } else if (std.mem.eql(u8, kind, "distrust")) {
            if (store) |*st| st.set(target, false) catch {};
            trusted = false;
        } else if (std.mem.eql(u8, kind, "distrust_session")) {
            trusted = false; // session-only: no store write
        } else {
            const em = std.fmt.allocPrint(self.alloc, "unknown kind: {s}", .{kind}) catch "unknown kind";
            defer self.alloc.free(em);
            self.fail(job.id, "set_trust", em) catch {};
            return;
        }
        // The boot project's live flag: the tab Rpc answers for it, and
        // new tabs/sessions built from the factory read their own.
        if (std.mem.eql(u8, target, self.cwd_abs)) {
            self.project_trusted = trusted;
        }
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"kind\":");
        try escape(&o, kind);
        try o.appendSlice(",\"cwd\":");
        try escape(&o, target);
        try o.print(",\"trusted\":{s}}}", .{if (trusted) "true" else "false"});
        self.okData(job.id, "set_trust", o.items) catch {};
    }

    /// get_settings: one aggregate read for the web settings page (the zcode
    /// settings screen). Everything the page needs in a single round-trip:
    /// the live settings snapshot (global + project overlay), the custom
    /// provider/model store (apiKey MASKED — the full key never leaves the
    /// process), MCP servers, memory files, discovered skills, and version
    /// info. Read-only: it bypasses the job queue (isReadOnlyCommand) so it
    /// answers while a turn is streaming.
    fn cmdGetSettings(self: *Rpc, job: *const Job) !void {
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{");

        // The page may target a project OTHER than the boot cwd (the project
        // switcher follows the active session): `cwd` in the RPC payload
        // wins. The live cfg only carries the boot project's overlay, so for
        // a different target we temporarily re-point it and restore at the
        // end — under read_mutex, the running turn is the only other
        // accessor, and it only reads scalars for a few instructions.
        const target_cwd = job.cwd orelse self.cwd_abs;
        const target_trusted = self.projectTrustedFor(target_cwd);
        var swapped = false;

        // ---- version / paths ------------------------------------------
        try o.appendSlice("\"version\":");
        try escape(&o, gui_server.build_version);
        try o.appendSlice(",\"agentDir\":");
        try escape(&o, self.cfg.base_dir);
        try o.appendSlice(",\"projectCwd\":");
        try escape(&o, target_cwd);
        try o.appendSlice(",\"projectTrusted\":");
        try o.print("{s}", .{if (target_trusted) "true" else "false"});

        // ---- live settings snapshot (global + project overlay) ---------
        if (!std.mem.eql(u8, target_cwd, self.cwd_abs)) {
            self.cfg.reloadSettings(self.alloc, self.io, target_cwd, target_trusted) catch {};
            swapped = true;
        }
        const c = self.cfg;
        try o.appendSlice(",\"settings\":{");
        try o.appendSlice("\"theme\":");
        if (c.theme_name) |t| escape(&o, t) catch try o.appendSlice("null") else try o.appendSlice("null");
        try o.appendSlice(",\"defaultProvider\":");
        if (c.default_provider) |p| escape(&o, p) catch try o.appendSlice("null") else try o.appendSlice("null");
        try o.appendSlice(",\"defaultModel\":");
        if (c.default_model) |m| escape(&o, m) catch try o.appendSlice("null") else try o.appendSlice("null");
        try o.appendSlice(",\"defaultThinkingLevel\":");
        if (c.default_thinking_level) |l| escape(&o, l.name()) catch try o.appendSlice("null") else try o.appendSlice("null");
        try o.print(",\"autoCompaction\":{s},\"compactionReserveTokens\":{d},\"compactionKeepRecentTokens\":{d}", .{
            if (c.compaction.enabled) "true" else "false",
            c.compaction.reserve_tokens,
            c.compaction.keep_recent_tokens,
        });
        try o.print(",\"showImages\":{s},\"contextFiles\":{s},\"memoryEnabled\":{s},\"memoryUseGlobal\":{s},\"memoryUseProject\":{s},\"memoryAllowSecret\":{s}", .{
            if (c.show_images) "true" else "false",
            if (c.context_files_enabled) "true" else "false",
            if (c.memory_enabled) "true" else "false",
            if (c.memory_use_global) "true" else "false",
            if (c.memory_use_project) "true" else "false",
            if (c.memory_allow_secret) "true" else "false",
        });
        try o.print(",\"mcpUseGlobal\":{s},\"permissionMode\":\"{s}\",\"webSearchEnabled\":{s},\"webSearchProvider\":\"{s}\",\"enableSkillCommands\":{s}", .{
            if (c.mcp_use_global) "true" else "false",
            c.permission_mode.name(),
            if (c.web_search_enabled) "true" else "false",
            c.web_search_provider.name(),
            if (c.skill_commands) "true" else "false",
        });
        // webSearchApiKey masked ("••••" + last 4), same convention as
        // provider apiKeys: the full key never crosses the wire.
        try o.appendSlice(",\"webSearchApiKey\":");
        if (c.web_search_api_key) |k| {
            if (k.len <= 4) {
                try o.appendSlice("\"\u{2022}\u{2022}\u{2022}\u{2022}\"");
            } else {
                // escape() adds its own quotes — append the raw tail and
                // close the string manually.
                try o.appendSlice("\"\u{2022}\u{2022}\u{2022}\u{2022}");
                try o.appendSlice(k[k.len - 4 ..]);
                try o.append('"');
            }
        } else {
            try o.appendSlice("\"\"");
        }
        try o.print(",\"steeringModeAll\":{s},\"followUpModeAll\":{s}", .{
            if (c.steering_mode_all) "true" else "false",
            if (c.follow_up_mode_all) "true" else "false",
        });
        // defaultTools: null = unset (all tools on).
        try o.appendSlice(",\"defaultTools\":");
        if (c.default_tools) |tools| {
            try o.append('[');
            for (tools, 0..) |t, i| {
                if (i > 0) try o.append(',');
                try escape(&o, t);
            }
            try o.append(']');
        } else try o.appendSlice("null");
        // defaultToolSet: the RESOLVED default set (what is actually active
        // when no --tools flag) — the tools page diffs it against the
        // registry to derive the +name/-name modifier list.
        try o.appendSlice(",\"defaultToolSet\":[");
        if (c.default_tools) |entries| {
            const resolved = selection.resolveDefaultTools(self.alloc, entries) catch &.{};
            for (resolved, 0..) |t, i| {
                if (i > 0) try o.append(',');
                try escape(&o, t);
            }
            self.alloc.free(resolved);
        } else {
            for (selection.DEFAULT_TOOL_NAMES, 0..) |t, i| {
                if (i > 0) try o.append(',');
                try escape(&o, t);
            }
        }
        try o.append(']');
        // builtinDefaultTools: the built-in default set (selection.DEFAULT_TOOL_NAMES).
        // The tools page diffs the switches against THIS (not defaultToolSet,
        // which already absorbs earlier customizations) so saving one tool
        // never drops another tool's modifier.
        try o.appendSlice(",\"builtinDefaultTools\":[");
        for (selection.DEFAULT_TOOL_NAMES, 0..) |t, i| {
            if (i > 0) try o.append(',');
            try escape(&o, t);
        }
        try o.appendSlice("]");
        // permissionGlobal: the RAW "permission" object from the GLOBAL
        // settings.json only (not the merged live config — the tools page
        // edits that file read-modify-write, and the project's rules must
        // not be folded into the global file).
        try o.appendSlice(",\"permissionGlobal\":");
        if (rawPermissionGlobal(self)) |pj| {
            defer self.alloc.free(pj);
            try o.appendSlice(pj);
        } else try o.appendSlice("null");
        // commandTools: bound shell commands (the tools page edits them).
        try o.appendSlice(",\"commandTools\":[");
        for (c.command_tools, 0..) |ct, i| {
            if (i > 0) try o.append(',');
            try o.append('{');
            try o.appendSlice("\"name\":");
            try escape(&o, ct.name);
            try o.appendSlice(",\"command\":");
            try escape(&o, ct.command);
            try o.appendSlice(",\"description\":");
            try escape(&o, ct.description);
            try o.appendSlice(",\"argsStyle\":\"");
            try o.appendSlice(@tagName(ct.args_style));
            try o.appendSlice("\",\"timeoutSec\":");
            try o.print("{d}", .{ct.timeout_sec});
            try o.appendSlice(",\"maxOutputBytes\":");
            try o.print("{d}", .{ct.max_output_bytes});
            try o.append('}');
        }
        try o.append(']');
        // permission: the native rule engine (tools + bash + default).
        // Emitted in the settings.json shape (pattern -> action OBJECT
        // maps — parseSettings reads objects, not arrays; last declared
        // match wins, * wildcards allowed).
        try o.appendSlice(",\"permission\":{");
        try o.appendSlice("\"tools\":{");
        for (c.permission.tools.rules.items, 0..) |r, i| {
            if (i > 0) try o.append(',');
            try escape(&o, r.pattern);
            try o.append(':');
            try o.appendSlice("\"\"");
            try o.appendSlice(r.action.name());
            try o.appendSlice("\"");
        }
        try o.appendSlice("},\"bash\":{");
        for (c.permission.bash.rules.items, 0..) |r, i| {
            if (i > 0) try o.append(',');
            try escape(&o, r.pattern);
            try o.append(':');
            try o.appendSlice("\"\"");
            try o.appendSlice(r.action.name());
            try o.appendSlice("\"");
        }
        try o.appendSlice("},\"default\":\"");
        try o.appendSlice(c.permission.default.name());
        try o.appendSlice("\"}");
        // registryTools: every registered tool (built-in + MCP) with its
        // live active flag — the tools page renders the switch list from
        // this (active = declared to the model right now).
        try o.appendSlice(",\"registryTools\":[");
        for (self.session.registry.tools.items, 0..) |t, i| {
            if (i > 0) try o.append(',');
            try o.append('{');
            try o.appendSlice("\"name\":");
            try escape(&o, t.name);
            try o.print(",\"active\":{s},\"mcp\":{s}", .{
                if (t.active) "true" else "false",
                if (mcp.isMcpToolName(t.name)) "true" else "false",
            });
            try o.append('}');
        }
        try o.append(']');
        try o.append('}');

        // ---- custom providers (models.json), apiKey masked -------------
        try o.appendSlice(",\"providers\":[");
        if (readAgentFile(self.alloc, self.io, self.cfg.base_dir, "models.json")) |data| {
            const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch null;
            if (parsed) |*p| {
                defer p.deinit();
                if (p.value == .object) {
                    const root = p.value.object;
                    if (root.get("providers")) |pv| {
                        if (pv == .object) {
                            const providers = pv.object;
                            var it = providers.iterator();
                            var first = true;
                            while (it.next()) |e| {
                                const prov = switch (e.value_ptr.*) {
                                    .object => |o2| o2,
                                    else => continue,
                                };
                                const mvb: ?[]std.json.Value = blk: {
                                    if (prov.get("models")) |mvv| {
                                        if (mvv == .array) break :blk mvv.array.items;
                                    }
                                    break :blk null;
                                };
                                // Fallbacks for pi-imported entries whose
                                // provider object carries only api + models
                                // (name / baseUrl live in the catalog or on
                                // each model, the key in auth.json): without
                                // them the settings editor showed an empty
                                // row and saving would have wiped the data.
                                const pid_f = e.key_ptr.*;
                                // Source tracking: .prov = borrowed from the
                                // parsed models.json (alive until p.deinit),
                                // .cat = an owned dupe (freed at iteration end).
                                const Src = enum { prov, cat, none };
                                var name_src: Src = .none;
                                var base_src: Src = .none;
                                var name_cat: ?[]u8 = null;
                                var base_cat: ?[]u8 = null;
                                defer {
                                    if (name_cat) |d| self.alloc.free(d);
                                    if (base_cat) |d| self.alloc.free(d);
                                }
                                if (prov.get("name")) |nv| {
                                    if (nv == .string and nv.string.len > 0) name_src = .prov;
                                }
                                if (prov.get("baseUrl")) |bv| {
                                    if (bv == .string and bv.string.len > 0) base_src = .prov;
                                }
                                if (base_src == .none) {
                                    if (prov.get("models")) |mv| {
                                        if (mv == .array) {
                                            for (mv.array.items) |me| {
                                                if (me == .object) {
                                                    if (me.object.get("baseUrl")) |mb| {
                                                        if (mb == .string and mb.string.len > 0) {
                                                            base_src = .prov; // model-level, same arena
                                                            break;
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                                if (name_src == .none or base_src == .none) {
                                    if (config.listCatalogProviders(self.alloc)) |cats| {
                                        for (cats) |cp| {
                                            if (std.mem.eql(u8, cp.id, pid_f)) {
                                                if (name_src == .none) {
                                                    name_cat = self.alloc.dupe(u8, cp.name) catch null;
                                                    if (name_cat != null) name_src = .cat;
                                                }
                                                if (base_src == .none) {
                                                    base_cat = self.alloc.dupe(u8, cp.base_url) catch null;
                                                    if (base_cat != null) base_src = .cat;
                                                }
                                                break;
                                            }
                                        }
                                        config.freeCatalogProviders(self.alloc, cats);
                                    }
                                }
                                const name_s = blk: {
                                    switch (name_src) {
                                        .prov => break :blk prov.get("name").?.string,
                                        .cat => break :blk name_cat.?,
                                        .none => break :blk pid_f,
                                    }
                                };
                                const base_s = blk: {
                                    switch (base_src) {
                                        .prov => {
                                            // provider-level first, then model-level
                                            if (prov.get("baseUrl")) |bv| {
                                                if (bv == .string and bv.string.len > 0) break :blk bv.string;
                                            }
                                            if (mvb) |items| {
                                                for (items) |me| {
                                                    if (me == .object) {
                                                        if (me.object.get("baseUrl")) |mb| {
                                                            if (mb == .string and mb.string.len > 0) break :blk mb.string;
                                                        }
                                                    }
                                                }
                                            }
                                            break :blk "";
                                        },
                                        .cat => break :blk base_cat.?,
                                        .none => break :blk "",
                                    }
                                };
                                var key_f: ?[]const u8 = null;
                                if (prov.get("apiKey")) |ak| {
                                    if (ak == .string and ak.string.len > 0) key_f = ak.string;
                                }
                                var auth_list: []config.AuthEntry = &.{};
                                defer {
                                    for (auth_list) |a| {
                                        self.alloc.free(a.provider);
                                        self.alloc.free(a.key);
                                        if (a.env) |en| self.alloc.free(en);
                                    }
                                    if (auth_list.len > 0) self.alloc.free(auth_list);
                                }
                                if (key_f == null) {
                                    auth_list = config.loadAuthList(self.alloc, self.io, self.cfg.base_dir) catch &.{};
                                    for (auth_list) |a| {
                                        if (std.mem.eql(u8, a.provider, pid_f)) {
                                            key_f = a.key;
                                            break;
                                        }
                                    }
                                }
                                if (!first) try o.append(',');
                                first = false;
                                try o.append('{');
                                try o.appendSlice("\"id\":");
                                try escape(&o, pid_f);
                                try o.appendSlice(",\"name\":");
                                try escape(&o, name_s);
                                try o.appendSlice(",\"baseUrl\":");
                                try escape(&o, base_s);
                                try o.appendSlice(",\"api\":");
                                jsonStrOrEmpty(&o, prov, "api") catch try o.appendSlice("\"\"");
                                try o.appendSlice(",\"hasApiKey\":");
                                try o.print("{s}", .{if (key_f != null) "true" else "false"});
                                // Full key (the settings page's eye toggle reveals
                                // it). The GUI is loopback + token-authenticated,
                                // the same trust level as the TUI's own settings.
                                if (key_f) |kf| {
                                    try o.appendSlice(",\"apiKey\":");
                                    try escape(&o, kf);
                                }
                                try o.appendSlice(",\"apiKeyTail\":");
                                if (key_f) |kf| {
                                    if (kf.len <= 4) {
                                        try o.appendSlice("\"••••\"");
                                    } else {
                                        try o.appendSlice("\"••••");
                                        try o.appendSlice(kf[kf.len - 4 ..]);
                                        try o.append('"');
                                    }
                                } else {
                                    try o.appendSlice("\"\"");
                                }
                                if (prov.get("authHeader")) |ah| {
                                    try o.appendSlice(",\"authHeader\":");
                                    try o.print("{s}", .{if (ah != .bool or ah.bool) "true" else "false"});
                                }
                                try o.appendSlice(",\"models\":[");
                                if (prov.get("models")) |mv| {
                                    if (mv == .array) {
                                        for (mv.array.items, 0..) |me, mi| {
                                            const m = switch (me) {
                                                .object => |o2| o2,
                                                else => continue,
                                            };
                                            if (mi > 0) try o.append(',');
                                            try o.append('{');
                                            try o.appendSlice("\"id\":");
                                            jsonStrOrEmpty(&o, m, "id") catch try o.appendSlice("\"\"");
                                            try o.appendSlice(",\"name\":");
                                            jsonStrOrEmpty(&o, m, "name") catch try o.appendSlice("\"\"");
                                            try o.appendSlice(",\"contextWindow\":");
                                            jsonIntOr(&o, m, "contextWindow", 0) catch {};
                                            try o.appendSlice(",\"maxTokens\":");
                                            jsonIntOr(&o, m, "maxTokens", 0) catch {};
                                            try o.appendSlice(",\"reasoning\":");
                                            const rz = m.get("reasoning");
                                            try o.print("{s}", .{if (rz != null and rz.?.bool) "true" else "false"});
                                            try o.appendSlice(",\"input\":[");
                                            if (m.get("input")) |iv| {
                                                if (iv == .array) {
                                                    for (iv.array.items, 0..) |ie, ii| {
                                                        if (ie == .string) {
                                                            if (ii > 0) try o.append(',');
                                                            try escape(&o, ie.string);
                                                        }
                                                    }
                                                }
                                            }
                                            try o.appendSlice("]}");
                                        }
                                    }
                                }
                                try o.appendSlice("]}");
                            }
                        }
                    }
                }
            }
        }
        try o.append(']');

        // ---- MCP servers (per source: the settings page renders 全局 /
        // 项目 sections and flags project entries that shadow a same-name
        // global one — the merged view hides that) -----------------------
        const user_mcp = std.fmt.allocPrint(self.alloc, "{s}/mcp.json", .{self.cfg.base_dir}) catch null;
        const proj_mcp = std.fmt.allocPrint(self.alloc, "{s}/.ycode/mcp.json", .{target_cwd}) catch null;
        const split = blk: {
            if (user_mcp) |up| {
                if (proj_mcp) |pp| {
                    break :blk mcp.loadSplit(self.alloc, self.io, up, pp);
                }
            }
            // No mcp.json paths (base_dir missing): owned empty slices.
            break :blk mcp.SplitConfig{
                .user = self.alloc.alloc(mcp.ServerConfig, 0) catch &.{},
                .project = self.alloc.alloc(mcp.ServerConfig, 0) catch &.{},
            };
        };
        defer {
            mcp.freeConfigs(self.alloc, split.user);
            mcp.freeConfigs(self.alloc, split.project);
        }
        try o.appendSlice(",\"mcpUser\":[");
        for (split.user, 0..) |s, i| {
            if (i > 0) try o.append(',');
            jsonMcpServer(&o, s) catch {};
        }
        try o.appendSlice("],\"mcpProject\":[");
        for (split.project, 0..) |s, i| {
            if (i > 0) try o.append(',');
            jsonMcpServer(&o, s) catch {};
        }
        try o.append(']');

        // ---- memory (global + project MEMORY.md, raw text) --------------
        try o.appendSlice(",\"memory\":{");
        const gmem = std.fmt.allocPrint(self.alloc, "{s}/memory/MEMORY.md", .{self.cfg.base_dir}) catch null;
        if (gmem) |gp| {
            defer self.alloc.free(gp);
            const data = std.Io.Dir.cwd().readFileAlloc(self.io, gp, self.alloc, .limited(1 << 16)) catch null;
            if (data) |d| {
                try o.appendSlice("\"global\":");
                escape(&o, d) catch {};
                self.alloc.free(d);
            } else try o.appendSlice("\"global\":\"\"");
        } else try o.appendSlice("\"global\":\"\"");
        const pmem = std.fmt.allocPrint(self.alloc, "{s}/.ycode/memory/MEMORY.md", .{target_cwd}) catch null;
        if (pmem) |mp| {
            defer self.alloc.free(mp);
            const data = std.Io.Dir.cwd().readFileAlloc(self.io, mp, self.alloc, .limited(1 << 16)) catch null;
            if (data) |d| {
                try o.appendSlice(",\"project\":");
                escape(&o, d) catch {};
                self.alloc.free(d);
            } else try o.appendSlice(",\"project\":\"\"");
        } else try o.appendSlice(",\"project\":\"\"");
        try o.append('}');

        // ---- skills (discovered, same gate as the prompt) ---------------
        try o.appendSlice(",\"skills\":[");
        var disc = skills.discover(self.alloc, self.io, self.cfg.base_dir, target_cwd, self.home_dir, target_trusted) catch null;
        if (disc) |*d| {
            defer d.deinit(self.alloc);
            for (d.skills, 0..) |sk, i| {
                if (i > 0) try o.append(',');
                jsonSkill(&o, sk) catch {};
            }
        }
        try o.append(']');

        // ---- subagent definitions (split: user / project, no shadow-merge;
        // the page badges project entries that shadow a same-name global one,
        // same pattern as mcpUser/mcpProject) -------------------------------
        const agent_split = subagents.discoverSplit(self.alloc, self.io, self.cfg.base_dir, target_cwd);
        defer {
            subagents.freeDefs(self.alloc, agent_split.user);
            subagents.freeDefs(self.alloc, agent_split.project);
        }
        try o.appendSlice(",\"agentUser\":[");
        for (agent_split.user, 0..) |a, i| {
            if (i > 0) try o.append(',');
            jsonAgent(&o, a, "user") catch {};
        }
        try o.appendSlice("],\"agentProject\":[");
        for (agent_split.project, 0..) |a, i| {
            if (i > 0) try o.append(',');
            jsonAgent(&o, a, "project") catch {};
        }
        try o.append(']');

        try o.append('}');
        self.okData(job.id, "get_settings", o.items) catch {};
        // Restore the boot project's overlay (see the swap above).
        if (swapped) {
            self.cfg.reloadSettings(self.alloc, self.io, self.cwd_abs, self.project_trusted) catch {};
        }
    }

    /// JSON string field of a provider/model object (or "" when absent).
    fn jsonStrOrEmpty(o: *std.array_list.Managed(u8), obj: std.json.ObjectMap, key: []const u8) !void {
        if (obj.get(key)) |v| {
            if (v == .string) return escape(o, v.string);
        }
        try o.appendSlice("\"\"");
    }

    /// JSON integer field (or a fallback).
    fn jsonIntOr(o: *std.array_list.Managed(u8), obj: std.json.ObjectMap, key: []const u8, fallback: u64) !void {
        if (obj.get(key)) |v| {
            if (v == .integer) return o.print("{d}", .{v.integer});
        }
        try o.print("{d}", .{fallback});
    }

    /// The apiKey field, masked: only "••••" + last 4 (enough to tell two
    /// keys apart, useless to an attacker). The full key never crosses the
    /// wire — the settings page edits it via a typed-in replacement.
    fn jsonApiKeyTail(o: *std.array_list.Managed(u8), prov: std.json.ObjectMap) !void {
        const k = (prov.get("apiKey")) orelse {
            try o.appendSlice("\"\"");
            return;
        };
        const s = k.string;
        if (s.len <= 4) {
            try o.appendSlice("\"••••\"");
        } else {
            try o.appendSlice("\"••••");
            try o.appendSlice(s[s.len - 4 ..]);
            try o.append('"');
        }
    }

    pub fn jsonMcpServer(o: *std.array_list.Managed(u8), s: mcp.ServerConfig) !void {
        try o.append('{');
        try o.appendSlice("\"name\":");
        try escape(o, s.name);
        try o.appendSlice(",\"kind\":\"");
        try o.appendSlice(@tagName(s.kind));
        try o.append('"');
        if (s.command) |cmd| {
            try o.appendSlice(",\"command\":");
            try escape(o, cmd);
        }
        if (s.args.len > 0) {
            try o.appendSlice(",\"args\":[");
            for (s.args, 0..) |a, i| {
                if (i > 0) try o.append(',');
                try escape(o, a);
            }
            try o.append(']');
        }
        if (s.url) |u| {
            try o.appendSlice(",\"url\":");
            try escape(o, u);
        }
        if (s.env.len > 0) {
            try o.appendSlice(",\"env\":{");
            for (s.env, 0..) |e, i| {
                if (i > 0) try o.append(',');
                // escape() emits the value WITH its own quotes — no manual
                // quoting (the same double-quote bug the source field had:
                // "\"NODE_PATH\"\":\"\"/path\"\"" breaks the whole response's
                // JSON and the web page's JSON.parse silently drops it).
                try escape(o, e.key);
                try o.append(':');
                try escape(o, e.value);
            }
            try o.append('}');
        }
        if (s.headers.len > 0) {
            try o.appendSlice(",\"headers\":{");
            for (s.headers, 0..) |e, i| {
                if (i > 0) try o.append(',');
                try escape(o, e.key);
                try o.append(':');
                try escape(o, e.value);
            }
            try o.append('}');
        }
        try o.print(",\"enabled\":{s},\"source\":", .{if (s.enabled) "true" else "false"});
        // escape() emits the value WITH its own quotes.
        try escape(o, s.source);
        try o.appendSlice(",\"exposure\":");
        if (s.exposure) |ex| escape(o, ex) catch try o.appendSlice("null") else try o.appendSlice("null");
        try o.append('}');
    }

    fn jsonSkill(o: *std.array_list.Managed(u8), sk: skills.Skill) !void {
        try o.append('{');
        try o.appendSlice("\"name\":");
        try escape(o, sk.name);
        try o.appendSlice(",\"description\":");
        try escape(o, sk.description);
        try o.appendSlice(",\"path\":");
        try escape(o, sk.file_path);
        try o.append('}');
    }

    /// One subagent definition as JSON: name/description/tools/model/
    /// thinking/prompt + the source scope ("user" | "project"). The page
    /// edits it back via set_agent (name identifies the file).
    fn jsonAgent(o: *std.array_list.Managed(u8), d: subagents.AgentDef, scope: []const u8) !void {
        try o.append('{');
        try o.appendSlice("\"name\":");
        try escape(o, d.name);
        try o.appendSlice(",\"description\":");
        try escape(o, d.description);
        try o.appendSlice(",\"tools\":[");
        for (d.tools, 0..) |t, i| {
            if (i > 0) try o.append(',');
            try escape(o, t);
        }
        try o.appendSlice("],\"model\":");
        if (d.model) |m| try escape(o, m) else try o.appendSlice("null");
        try o.appendSlice(",\"thinking\":");
        if (d.thinking) |t| try escape(o, @tagName(t)) else try o.appendSlice("null");
        try o.appendSlice(",\"prompt\":");
        try escape(o, d.prompt);
        try o.print(",\"scope\":\"{s}\"", .{scope});
        try o.append('}');
    }

    /// set_setting: write ONE settings.json key (global or project scope),
    /// then apply it to the live config. The value arrives as raw JSON
    /// (job.json_value) and is re-serialized verbatim, so nested objects
    /// (webSearch, compaction, …) keep their exact shape and unknown
    /// sub-fields survive. Whitelisted: the web settings page may only touch
    /// keys the backend understands — an unknown key is rejected rather than
    /// silently persisted into a file the loader ignores.
    fn cmdSetSetting(self: *Rpc, job: *const Job) !void {
        const key = job.name orelse {
            self.fail(job.id, "set_setting", "missing \"key\"") catch {};
            return;
        };
        const value = job.json_value orelse {
            self.fail(job.id, "set_setting", "missing \"value\"") catch {};
            return;
        };
        const project = std.mem.eql(u8, job.mode orelse "global", "project");
        if (!settingKeyAllowed(key, project)) {
            var eb: [128]u8 = undefined;
            const em = std.fmt.bufPrint(&eb, "setting not editable from the web: {s}", .{key}) catch "not editable";
            self.fail(job.id, "set_setting", em) catch {};
            return;
        }
        // The page may target a project OTHER than the boot cwd (project
        // switcher). The live cfg only follows the boot project, so the
        // hot-reload below applies only when the target IS the boot project.
        const target_cwd = job.cwd orelse self.cwd_abs;
        // Read-modify-write the target file (persistSettings style: parse the
        // whole object in one arena, put the key, stringify, write back).
        const path = if (project)
            std.fmt.allocPrint(self.alloc, "{s}/.ycode/settings.json", .{target_cwd}) catch return
        else
            std.fmt.allocPrint(self.alloc, "{s}/settings.json", .{self.cfg.base_dir}) catch return;
        defer self.alloc.free(path);

        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const buf = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(1 << 20)) catch null;
        defer if (buf) |b| self.alloc.free(b);
        var root: std.json.Value = if (buf) |b| blk: {
            const parsed = std.json.parseFromSlice(std.json.Value, arena, b, .{}) catch break :blk .{ .object = std.json.ObjectMap.empty };
            break :blk parsed.value;
        } else .{ .object = std.json.ObjectMap.empty };
        if (root != .object) root = .{ .object = std.json.ObjectMap.empty };
        // Parse the incoming JSON text into the arena (string contents are
        // copied in, so it outlives the request allocator).
        const reparsed = std.json.parseFromSlice(std.json.Value, arena, value, .{}) catch {
            self.fail(job.id, "set_setting", "value is not valid JSON") catch {};
            return;
        };
        // Put into the root object (arena-owned map).
        // webSearch: the page saves PARTIAL objects (just `provider`, just
        // `apiKey`, ...) — shallow-merge over the existing object so the
        // other sub-fields (enabled/apiKey) survive. A full object from the
        // TUI still replaces field-by-field the same way.
        if (std.mem.eql(u8, key, "webSearch") and reparsed.value == .object) {
            var merged = std.json.ObjectMap.empty;
            if (root.object.get("webSearch")) |w| {
                if (w == .object) {
                    var wit = w.object.iterator();
                    while (wit.next()) |we| {
                        merged.put(arena, we.key_ptr.*, we.value_ptr.*) catch {
                            self.fail(job.id, "set_setting", "failed to write settings") catch {};
                            return;
                        };
                    }
                }
            }
            var iit = reparsed.value.object.iterator();
            while (iit.next()) |ie| {
                merged.put(arena, ie.key_ptr.*, ie.value_ptr.*) catch {
                    self.fail(job.id, "set_setting", "failed to write settings") catch {};
                    return;
                };
            }
            root.object.put(arena, key, .{ .object = merged }) catch {
                self.fail(job.id, "set_setting", "failed to write settings") catch {};
                return;
            };
        } else if (reparsed.value == .null) {
            // null = "back to the default": REMOVE the key. Writing a JSON
            // null would be parsed by config.load as "absent" for most fields
            // (fine) but defaultTools only handles .array and so kept its
            // previous value — the settings page's "all switches back to
            // default" (defaultTools: null) then changed nothing live.
            _ = root.object.orderedRemove(key);
        } else {
            root.object.put(arena, key, reparsed.value) catch {
                self.fail(job.id, "set_setting", "failed to write settings") catch {};
                return;
            };
        }
        // Stringify + write back (persistProjectSettings style: the .ycode
        // dir is created when missing).
        const out = std.json.Stringify.valueAlloc(arena, root, .{ .whitespace = .indent_2 }) catch {
            self.fail(job.id, "set_setting", "failed to write settings") catch {};
            return;
        };
        defer arena.free(out);
        if (project) {
            const dir_path = std.fmt.allocPrint(self.alloc, "{s}/.ycode", .{target_cwd}) catch return;
            defer self.alloc.free(dir_path);
            std.Io.Dir.cwd().createDirPath(self.io, dir_path) catch {};
        }
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = out }) catch {
            self.fail(job.id, "set_setting", "write failed") catch {};
            return;
        };
        // Apply to the live config so the change takes effect NOW (the TUI's
        // /reload does the same). Global scope re-reads globals + the project
        // overlay; project scope re-applies just the overlay.
        if (project) {
            // Only re-apply the overlay for the project the live cfg carries.
            if (std.mem.eql(u8, target_cwd, self.cwd_abs)) {
                self.cfg.loadProjectSettings(self.alloc, self.io, self.cwd_abs) catch {};
                self.reRegisterCommandTools();
            }
        } else {
            self.cfg.reloadSettings(self.alloc, self.io, self.cwd_abs, self.project_trusted) catch {};
            self.reRegisterCommandTools();
        }
        // permissionMode saved GLOBALLY: a project overlay that also pins
        // "permissionMode" would mask the global value on every reload (the
        // page reads the merged live cfg, so the save looked like it was
        // ignored). Strip the project entry so the global value wins.
        if (!project and (std.mem.eql(u8, key, "permissionMode") or
            std.mem.eql(u8, key, "memory") or std.mem.eql(u8, key, "webSearch")))
        {
            self.stripProjectKey(key);
        }
        // defaultTools: re-resolve against the built-in set and flip the
        // live registry's active flags (same semantics as main.zig's
        // startup selection), then re-render the <tools> system section so
        // the running session sees the change without a restart.
        if (std.mem.eql(u8, key, "defaultTools") and std.mem.eql(u8, job.mode orelse "global", "global")) {
            self.applyDefaultTools();
        }
        // steeringMode / followUpMode are SESSION fields, not cfg fields —
        // the reload above updated cfg, but the agent loop reads
        // session.steering_mode_all / session.follow_up_mode_all. Sync them
        // (the TUI does the same in its settings row) or a web save of
        // "one-at-a-time" would leave the session at the default and the
        // follow-up queue would still drain all at once.
        if (std.mem.eql(u8, key, "steeringMode")) {
            self.session.steering_mode_all = self.cfg.steering_mode_all;
        } else if (std.mem.eql(u8, key, "followUpMode")) {
            self.session.follow_up_mode_all = self.cfg.follow_up_mode_all;
        }
        self.ok(job.id, "set_setting") catch {};
    }

    /// reloadSettings / loadProjectSettings rebuild cfg.command_tools (the
    /// OLD strings are freed); the registry's command-tool rows borrow
    /// those strings, so the rows must be rebuilt before any reader (the
    /// settings page enumerates them live) touches them again. Same
    /// pattern as the startup registration in main.zig.
    /// The raw "permission" JSON object from <base_dir>/settings.json
    /// (null when absent). The tools page edits the global file directly;
    /// the merged live config would also carry project rules, which must
    /// not be written back into the global file.
    fn rawPermissionGlobal(self: *Rpc) ?[]u8 {
        var buf: [1 << 20]u8 = undefined;
        const data = config.readAgentFile(self.alloc, self.io, self.cfg.base_dir, "settings.json", &buf) orelse return null;
        var p = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch return null;
        defer p.deinit();
        const root = switch (p.value) {
            .object => |o| o,
            else => return null,
        };
        const pv = root.get("permission") orelse return null;
        return std.json.Stringify.valueAlloc(self.alloc, pv, .{ .whitespace = .minified }) catch null;
    }

    /// Remove `key` from <project>/.ycode/settings.json (it was masking a
    /// freshly-saved global value: reloadSettings reads global THEN project,
    /// so a project entry shadows the global one and the settings page —
    /// which reads the merged live cfg — shows the save reverting). No-op
    /// when the file or key is absent.
    fn stripProjectKey(self: *Rpc, key: []const u8) void {
        const dir = std.Io.Dir.cwd();
        const ppath = std.fmt.allocPrint(self.alloc, "{s}/.ycode/settings.json", .{self.cwd_abs}) catch return;
        defer self.alloc.free(ppath);
        const buf = dir.readFileAlloc(self.io, ppath, self.alloc, .limited(1 << 20)) catch return;
        defer self.alloc.free(buf);
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var p = std.json.parseFromSlice(std.json.Value, arena, buf, .{}) catch return;
        const rm = struct {
            fn run(k: []const u8, v: *std.json.Value) void {
                if (v.* != .object) return;
                const root = &v.object;
                if (root.get(k) == null) return;
                _ = root.swapRemove(k);
            }
        };
        rm.run(key, &p.value);
        const out = std.json.Stringify.valueAlloc(arena, p.value, .{ .whitespace = .indent_2 }) catch return;
        dir.writeFile(self.io, .{ .sub_path = ppath, .data = out }) catch {};
    }

    /// defaultTools changed: re-resolve it against the built-in set and
    /// flip the live registry's active flags (main.zig's startup selection
    /// semantics), then re-render the <tools> system section.
    fn applyDefaultTools(self: *Rpc) void {
        applyDefaultToolsTo(self.session.registry, self.cfg.default_tools, self.alloc);
        self.patchModelSection();
    }

    /// Flip the registry's active flags to the resolved `default_tools`
    /// (null = built-in default set), then re-activate the tools the
    /// defaultTools switches do NOT govern. Free function so the contract is
    /// testable without a Rpc.
    fn applyDefaultToolsTo(registry: *tool_registry.Registry, default_tools: ?[]const []const u8, alloc: std.mem.Allocator) void {
        if (default_tools) |entries| {
            const resolved = selection.resolveDefaultTools(alloc, entries) catch return;
            defer alloc.free(resolved);
            registry.activateOnly(resolved);
        } else {
            // null = back to the built-in default set.
            registry.activateOnly(&selection.DEFAULT_TOOL_NAMES);
        }
        // activateOnly deactivates EVERYTHING not in the list — that would
        // include MCP tools and commandTools, which main.zig registers AFTER
        // the startup selection and leaves active. Neither is governed by the
        // defaultTools switches (their rows are managed on the same page but
        // saved separately), so flipping one built-in switch must not
        // silently kill them: restore both.
        for (registry.tools.items) |*t| {
            if (mcp.isMcpToolName(t.name)) t.active = true;
            if (t.execute == command_tools.execute) t.active = true;
        }
    }

    fn reRegisterCommandTools(self: *Rpc) void {
        self.session.registry.removeByExecutor(command_tools.execute);
        for (self.cfg.command_tools) |*ct| {
            self.session.registry.register(.{
                .name = ct.name,
                .description = ct.description,
                .parameters_json = ct.schema_json,
                .execute = command_tools.execute,
                .exposure = "direct",
                .active = true,
            }) catch continue;
        }
        command_tools.setGlobal(self.cfg.command_tools);
        command_tools.setEnv(self.alloc, self.io, self.cfg.environ, self.cfg.command_env);
    }

    /// catalog_json: the built-in provider catalog (35 providers / ~1300
    /// models, 4 wire protocols) as its raw JSON text. The web settings
    /// page renders it as the "系统预设" section of the models editor —
    /// one click pre-fills the provider form. Read-only: bypasses the job
    /// queue like list_themes.
    fn cmdCatalogJson(self: *Rpc, job: *const Job) !void {
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"catalog\":");
        try o.appendSlice(config.catalog_json_text);
        try o.appendSlice("}");
        self.okData(job.id, "catalog_json", o.items) catch {};
    }

    /// fetch_models: pull the live model list from a models.json provider's
    /// OpenAI-compatible endpoint (GET {baseUrl}/v1/models, Bearer key).
    /// The settings page offers it as "从厂商获取模型" — the result fills
    /// the editor's model rows (the user still has to save). Non-OpenAI
    /// protocols have no standard list endpoint: they answer an error.
    fn cmdFetchModels(self: *Rpc, job: *const Job) !void {
        const pid = job.name orelse return self.fail(job.id, "fetch_models", "missing providerId") catch {};

        // Provider config: prefer the payload (the settings editor may be
        // fetching for a provider that is not saved yet), fall back to
        // models.json.
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const palloc = arena.allocator();
        var payload: ?std.json.Value = null;
        if (job.json_value) |jv| {
            if (std.json.parseFromSlice(std.json.Value, palloc, jv, .{}) catch null) |parsed| {
                payload = parsed.value;
            }
        }
        const pobj = blk: {
            if (payload) |pv| {
                if (pv == .object) break :blk pv;
            }
            break :blk null;
        };
        var payload_base: ?[]const u8 = null;
        var payload_key: ?[]const u8 = null;
        var payload_api: ?[]const u8 = null;
        const pmap = blk: {
            if (pobj) |po| {
                if (po == .object) break :blk po.object;
            }
            break :blk null;
        };
        if (pmap) |po| {
            if (po.get("baseUrl")) |b| {
                if (b == .string) payload_base = b.string;
            }
            if (po.get("apiKey")) |k| {
                if (k == .string and k.string.len > 0) payload_key = k.string;
            }
            if (po.get("api")) |a| {
                if (a == .string) payload_api = a.string;
            }
        }

        // OpenAI-compatible only: the other three protocols have no standard
        // public "list models" endpoint.
        const api = blk: {
            if (payload_api) |a| break :blk a;
            break :blk "openai-completions";
        };
        if (!std.mem.eql(u8, api, "openai-completions")) {
            return self.fail(job.id, "fetch_models", "仅 OpenAI 兼容协议（openai-completions）支持从厂商拉取模型列表") catch {};
        }

        var base: ?[]const u8 = null;
        if (payload_base) |b| {
            if (b.len > 0) base = b;
        }
        if (base == null) {
            var buf: [1 << 20]u8 = undefined;
            // readAgentFile returns a slice INTO buf (the caller owns the
            // bytes) — do NOT alloc.free it (that is a stack pointer).
            const data = config.readAgentFile(self.alloc, self.io, self.cfg.base_dir, "models.json", &buf) orelse {
                return self.fail(job.id, "fetch_models", "该供应商没有 baseUrl（表单里先填 Base URL）") catch {};
            };
            var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch {
                return self.fail(job.id, "fetch_models", "models.json is not valid JSON") catch {};
            };
            defer parsed.deinit();
            const prov = blk: {
                const root = switch (parsed.value) {
                    .object => |o| o,
                    else => break :blk null,
                };
                const providers = switch (root.get("providers") orelse break :blk null) {
                    .object => |o| o,
                    else => break :blk null,
                };
                const p = switch (providers.get(pid) orelse break :blk null) {
                    .object => |o| o,
                    else => break :blk null,
                };
                break :blk p;
            } orelse return self.fail(job.id, "fetch_models", "该供应商没有 baseUrl（表单里先填 Base URL）") catch {};
            if (prov.get("baseUrl")) |b| {
                if (b == .string) base = b.string;
            }
        }
        const base_u8 = base.?;
        // OpenAI SDK convention: GET {baseUrl}/models. The baseUrl already
        // carries the version path (".../v1", ".../v4") — appending /v1
        // would 404 on every vendor that versions its base.
        var end = base_u8.len;
        while (end > 0 and base_u8[end - 1] == '/') end -= 1;
        const url = std.fmt.allocPrint(self.alloc, "{s}/models", .{base_u8[0..end]}) catch return;
        defer self.alloc.free(url);

        // Key: payload apiKey (unsaved editor form), else models.json apiKey
        // (env-expanded), else auth.json, else the catalog's env var — the
        // same chain reloadModels uses.
        var key: []const u8 = "";
        if (payload_key) |pk| key = pk;
        if (key.len == 0) {
            var mbuf: [1 << 20]u8 = undefined;
            const mdata = config.readAgentFile(self.alloc, self.io, self.cfg.base_dir, "models.json", &mbuf);
            if (mdata) |md| {
                // slice into mbuf (stack) — no free.
                if (std.json.parseFromSlice(std.json.Value, self.alloc, md, .{}) catch null) |mp| {
                    defer mp.deinit();
                    const mk: ?[]const u8 = blk: {
                        const mroot = switch (mp.value) {
                            .object => |o| o,
                            else => break :blk null,
                        };
                        const mprov = switch (mroot.get("providers") orelse break :blk null) {
                            .object => |o| o,
                            else => break :blk null,
                        };
                        const mpid = switch (mprov.get(pid) orelse break :blk null) {
                            .object => |o| o,
                            else => break :blk null,
                        };
                        const mkey = switch (mpid.get("apiKey") orelse break :blk null) {
                            .string => |s| s,
                            else => break :blk null,
                        };
                        break :blk config.resolveValue(self.alloc, self.io, mkey, self.cfg.environ) catch "";
                    };
                    if (mk) |resolved| key = resolved;
                }
            }
        }
        if (key.len == 0) {
            const auth = config.loadAuthList(self.alloc, self.io, self.cfg.base_dir) catch &.{};
            defer {
                for (auth) |a| {
                    self.alloc.free(a.provider);
                    self.alloc.free(a.key);
                    if (a.env) |e| self.alloc.free(e);
                }
                if (auth.len > 0) self.alloc.free(auth);
            }
            for (auth) |a| {
                if (std.mem.eql(u8, a.provider, pid)) {
                    key = a.key;
                    break;
                }
            }
        }
        if (key.len == 0) {
            var cat_holder: ?config.Catalog = config.parseCatalog(self.alloc);
            defer if (cat_holder) |*c| c.parsed.deinit();
            if (cat_holder) |*c| {
                if (c.envVar(pid)) |env_name| {
                    if (platform.envGet(self.cfg.environ, env_name)) |v| {
                        key = std.mem.sliceTo(v, 0);
                    }
                }
            }
        }
        if (key.len == 0) {
            return self.fail(job.id, "fetch_models", "该供应商没有可用的 API Key（models.json / auth.json / 环境变量都没找到）") catch {};
        }

        const res = blk: {
            // "Bearer {key}" — built once, freed after the request.
            const auth = std.fmt.allocPrint(self.alloc, "Bearer {s}", .{key}) catch return;
            defer self.alloc.free(auth);
            break :blk web.httpGet(self.alloc, self.io, self.cfg.environ, url, 4 << 20, null, null, auth);
        } catch |e| {
            const em = std.fmt.allocPrint(self.alloc, "请求失败：{s}（{s}）", .{ @errorName(e), url }) catch "请求失败";
            defer self.alloc.free(em);
            return self.fail(job.id, "fetch_models", em) catch {};
        };
        defer self.alloc.free(res.body);
        if (res.status != 200) {
            var eb: [256]u8 = undefined;
            const em = std.fmt.bufPrint(&eb, "HTTP {d}（{s}）", .{ res.status, url }) catch "请求失败";
            return self.fail(job.id, "fetch_models", em) catch {};
        }

        var m = std.json.parseFromSlice(std.json.Value, self.alloc, res.body, .{}) catch {
            return self.fail(job.id, "fetch_models", "响应不是合法 JSON（该端点可能不是 OpenAI 兼容的 /models）") catch {};
        };
        defer m.deinit();
        const target: std.json.Value = blk: {
            const data = switch (m.value) {
                .object => |o| o.get("data"),
                else => null,
            };
            break :blk data orelse m.value;
        };
        const maybe_arr = switch (target) {
            .array => |a| a,
            else => null,
        };
        if (maybe_arr == null) {
            return self.fail(job.id, "fetch_models", "响应里没有模型列表（data 字段缺失）") catch {};
        }
        const arr = maybe_arr.?;

        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"models\":[");
        var n: usize = 0;
        for (arr.items) |item| {
            const mo = switch (item) {
                .object => |o2| o2,
                else => continue,
            };
            const mid = blk: {
                const v = mo.get("id") orelse break :blk null;
                break :blk if (v == .string) v.string else null;
            } orelse continue;
            // Skip non-chat models: embeddings / moderation / rerank / STT
            // have no place in the chat model list.
            const lmid = self.alloc.alloc(u8, mid.len) catch continue;
            defer self.alloc.free(lmid);
            for (mid, lmid) |c, *d| d.* = std.ascii.toLower(c);
            if (std.mem.indexOf(u8, lmid, "embed") != null or
                std.mem.indexOf(u8, lmid, "moderation") != null or
                std.mem.indexOf(u8, lmid, "rerank") != null or
                std.mem.indexOf(u8, lmid, "whisper") != null) continue;
            if (n >= 300) break; // sane cap
            if (n > 0) try o.append(',');
            n += 1;
            try o.append('{');
            try o.appendSlice("\"id\":");
            try escape(&o, mid);
            try o.appendSlice(",\"name\":");
            if (mo.get("name")) |nv| {
                if (nv == .string) {
                    try escape(&o, nv.string);
                } else try escape(&o, mid);
            } else try escape(&o, mid);
            try o.appendSlice(",\"contextWindow\":0,\"maxTokens\":0,\"reasoning\":false,\"input\":[\"text\"]}");
        }
        try o.appendSlice("]}");
        self.okData(job.id, "fetch_models", o.items) catch {};
    }

    /// set_provider: add / update / remove a custom provider in
    /// ~/.ycode/models.json, then hot-reload the model list so a newly added
    /// provider/model is selectable immediately (pi modelRuntime.refresh).
    /// Payload (job.json_value): {"action":"add|update|remove",
    /// "id":"...", "provider":{...}}. The full apiKey may be sent (it is
    /// persisted to models.json); the response never echoes it back — the
    /// settings page re-reads via get_settings (masked).
    ///
    /// session.model safety: reloadModels frees + rebuilds cfg.models, which
    /// invalidates the session's *const Model pointer. We capture the current
    /// provider/model names BEFORE the reload and re-point the session at the
    /// matching entry AFTER it (swapModel re-resolves the provider). This
    /// command runs on the job queue (not the read-only bypass), so it is
    /// serialized against any running turn.
    fn cmdSetProvider(self: *Rpc, job: *const Job) !void {
        const payload = job.json_value orelse return self.fail(job.id, "set_provider", "missing payload");
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, arena, payload, .{}) catch return self.fail(job.id, "set_provider", "payload is not valid JSON");
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return self.fail(job.id, "set_provider", "payload must be an object"),
        };
        const action = root.get("action") orelse return self.fail(job.id, "set_provider", "missing action");
        const action_s = switch (action) {
            .string => |s| s,
            else => return self.fail(job.id, "set_provider", "action must be a string"),
        };
        // The provider id is carried as "providerId" (NOT "id"): the RPC
        // envelope already has a top-level "id" (the response correlation id),
        // and the dynamic JSON parser rejects duplicate keys (DuplicateField),
        // which would drop the whole command. "id" is accepted as a fallback
        // for hand-written payloads, but the web client always sends providerId.
        const id = root.get("providerId") orelse root.get("id") orelse return self.fail(job.id, "set_provider", "missing providerId");
        const id_s = switch (id) {
            .string => |s| s,
            else => return self.fail(job.id, "set_provider", "id must be a string"),
        };

        // Read-modify-write models.json in the arena.
        const path = std.fmt.allocPrint(self.alloc, "{s}/models.json", .{self.cfg.base_dir}) catch return;
        defer self.alloc.free(path);
        const buf = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(1 << 20)) catch null;
        defer if (buf) |b| self.alloc.free(b);
        var root_obj: std.json.Value = if (buf) |b| blk: {
            const p = std.json.parseFromSlice(std.json.Value, arena, b, .{}) catch break :blk .{ .object = std.json.ObjectMap.empty };
            break :blk p.value;
        } else .{ .object = std.json.ObjectMap.empty };
        if (root_obj != .object) root_obj = .{ .object = std.json.ObjectMap.empty };
        // The dynamic ObjectMap is read-only through .get, so build a FRESH
        // providers map (copying the old entries minus the removed one, plus
        // the new/updated one) and put it back on the top-level object — the
        // only map we mutate in place is root_obj.object (a `var`).
        const old_provs = root_obj.object.get("providers");
        var new_provs = std.json.ObjectMap.empty;
        if (old_provs) |op| {
            if (op == .object) {
                var it = op.object.iterator();
                while (it.next()) |e| {
                    if (std.mem.eql(u8, e.key_ptr.*, id_s) and std.mem.eql(u8, action_s, "remove")) continue;
                    new_provs.put(arena, e.key_ptr.*, e.value_ptr.*) catch return self.fail(job.id, "set_provider", "write failed");
                }
            }
        }
        if (!std.mem.eql(u8, action_s, "remove")) {
            const incoming = root.get("provider");
            const iv: std.json.Value = incoming orelse blk: {
                if (std.mem.eql(u8, action_s, "add")) break :blk .{ .object = std.json.ObjectMap.empty };
                return self.fail(job.id, "set_provider", "missing provider object");
            };
            if (iv != .object) return self.fail(job.id, "set_provider", "provider must be an object");
            // add: use the incoming object as-is. update: shallow-merge the
            // incoming fields ON TOP of the existing entry, so an omitted
            // apiKey keeps the persisted value while the sent fields (name /
            // baseUrl / api / models / …) overwrite. The frontend sends the
            // full model list, so "models" is always replaced wholesale.
            const entry: std.json.Value = if (std.mem.eql(u8, action_s, "add")) iv else blk: {
                const existing = new_provs.get(id_s);
                var merged = std.json.ObjectMap.empty;
                if (existing) |ex| {
                    if (ex == .object) {
                        var eit = ex.object.iterator();
                        while (eit.next()) |ee| {
                            merged.put(arena, ee.key_ptr.*, ee.value_ptr.*) catch return self.fail(job.id, "set_provider", "write failed");
                        }
                    }
                }
                var iit = iv.object.iterator();
                while (iit.next()) |ie| {
                    merged.put(arena, ie.key_ptr.*, ie.value_ptr.*) catch return self.fail(job.id, "set_provider", "write failed");
                }
                break :blk .{ .object = merged };
            };
            new_provs.put(arena, id_s, entry) catch return self.fail(job.id, "set_provider", "write failed");
        }
        root_obj.object.put(arena, "providers", .{ .object = new_provs }) catch return self.fail(job.id, "set_provider", "write failed");
        // Re-stamp the id inside the entry (the provider object has no id of
        // its own — the map key IS the provider id; keep the file canonical).
        const out = std.json.Stringify.valueAlloc(arena, root_obj, .{ .whitespace = .indent_2 }) catch return self.fail(job.id, "set_provider", "write failed");
        defer arena.free(out);
        try writeAgentFile(self.io, self.cfg.base_dir, "models.json", out);

        // Capture the session's current model identity BEFORE the reload
        // (reloadModels frees the Model structs; the names are stable strings
        // we can re-match against the rebuilt list).
        const snap = self.session.modelSnapshot();
        const cur_prov = self.alloc.dupe(u8, snap.model.provider) catch return;
        defer self.alloc.free(cur_prov);
        const cur_model = self.alloc.dupe(u8, snap.model.id) catch return;
        defer self.alloc.free(cur_model);

        // Hot-reload the model list from disk.
        _ = try self.cfg.reloadModels(self.alloc, self.io);

        // Re-point the session at the rebuilt entry for its current model. The
        // reload freed the old Model structs, so session.model is now dangling;
        // swapModel re-resolves the provider from the FRESH Model and re-points
        // session.model at a valid entry. If the remove deleted the active
        // model, fall back to the first available one.
        const ref = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ cur_prov, cur_model }) catch return;
        defer self.alloc.free(ref);
        const rebuilt = self.cfg.findModel(ref) orelse blk: {
            const models = self.cfg.models.items;
            if (models.len == 0) {
                // No models at all: the session's provider still works for the
                // in-memory model, but we can't re-point (nothing to point at).
                // Best-effort: leave it; the next explicit /model fixes it.
                self.ok(job.id, "set_provider") catch {};
                return;
            }
            break :blk &models[0];
        };
        // applyModelSwap emits its own response (provider/modelId), so don't
        // double-respond here.
        _ = self.applyModelSwap(job.id, "set_provider", rebuilt, rebuilt.provider, rebuilt.id);
    }

    /// set_mcp: add / remove an MCP server in mcp.json (global ~/.ycode/mcp.json
    /// or project <cwd>/.ycode/mcp.json). Payload (job.json_value):
    /// {"action":"add|remove", "name":"...", "scope":"global|project",
    /// "server":{...}}. The server object is written verbatim (mcp.addServer
    /// owns the file format). Hot reconnect runs only when an MCP Manager is
    /// live (the TUI); the GUI never connects MCP, so there the write is
    /// purely persistent and get_settings re-reads the new list.
    fn cmdSetMcp(self: *Rpc, job: *const Job) !void {
        const payload = job.json_value orelse return self.fail(job.id, "set_mcp", "missing payload");
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, arena, payload, .{}) catch return self.fail(job.id, "set_mcp", "payload is not valid JSON");
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return self.fail(job.id, "set_mcp", "payload must be an object"),
        };
        const action_s = switch (root.get("action") orelse return self.fail(job.id, "set_mcp", "missing action")) {
            .string => |s| s,
            else => return self.fail(job.id, "set_mcp", "action must be a string"),
        };
        const name_s = switch (root.get("name") orelse return self.fail(job.id, "set_mcp", "missing name")) {
            .string => |s| s,
            else => return self.fail(job.id, "set_mcp", "name must be a string"),
        };
        const project = blk: {
            const sc = root.get("scope");
            if (sc) |s| {
                if (s == .string and std.mem.eql(u8, s.string, "project")) break :blk true;
            }
            break :blk false;
        };
        const target_cwd = job.cwd orelse self.cwd_abs;
        const path = if (project)
            std.fmt.allocPrint(self.alloc, "{s}/.ycode/mcp.json", .{target_cwd}) catch return
        else
            std.fmt.allocPrint(self.alloc, "{s}/mcp.json", .{self.cfg.base_dir}) catch return;
        defer self.alloc.free(path);

        if (std.mem.eql(u8, action_s, "remove")) {
            _ = mcp.removeServer(self.alloc, self.io, path, name_s) catch return self.fail(job.id, "set_mcp", "remove failed");
        } else {
            const server = root.get("server") orelse return self.fail(job.id, "set_mcp", "missing server object");
            if (server != .object) return self.fail(job.id, "set_mcp", "server must be an object");
            const entry_json = std.json.Stringify.valueAlloc(arena, server, .{ .whitespace = .minified }) catch return self.fail(job.id, "set_mcp", "serialize failed");
            defer arena.free(entry_json);
            _ = mcp.addServer(self.alloc, self.io, path, name_s, entry_json) catch return self.fail(job.id, "set_mcp", "add failed");
        }
        // Hot reconnect: only meaningful when an MCP Manager is live (the TUI
        // connects MCP at startup; the GUI does not, so this is a no-op there).
        if (mcp.Manager.getGlobal()) |mgr| {
            const user_mcp = std.fmt.allocPrint(self.alloc, "{s}/mcp.json", .{self.cfg.base_dir}) catch return;
            defer self.alloc.free(user_mcp);
            const proj_mcp = std.fmt.allocPrint(self.alloc, "{s}/.ycode/mcp.json", .{target_cwd}) catch return;
            defer self.alloc.free(proj_mcp);
            const cfgs = mcp.loadConfig(self.alloc, self.io, user_mcp, proj_mcp) catch null;
            if (cfgs) |cs| {
                defer mcp.freeConfigs(self.alloc, cs);
                mgr.rememberConfigs(cs);
                for (cs) |c| {
                    _ = mgr.reconnectServer(c.name);
                    if (c.enabled) {
                        const srv = mgr.findByName(c.name) orelse continue;
                        _ = srv.registerToolsInto(self.session.registry);
                    }
                }
            }
        }
        self.ok(job.id, "set_mcp") catch {};
    }

    /// Web subagent editor: add / remove / update agent definitions — the
    /// SAME <agents>/<name>.md files subagents.discover reads, so a web edit
    /// is immediately visible to the TUI and vice versa. Payload
    /// (job.json_value): {"action":"add|remove","name":…,
    /// "scope":"global|project","description":…,"tools":[…],
    /// "model":…|null,"thinking":…|null,"prompt":…}. add/update serializes
    /// frontmatter + body; remove deletes the file. After a write, re-discover
    /// and re-install so the live subagent tool sees the new list (the model's
    /// tool description lists the available agents).
    fn cmdSetAgent(self: *Rpc, job: *const Job) !void {
        const payload = job.json_value orelse return self.fail(job.id, "set_agent", "missing payload");
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, arena, payload, .{}) catch return self.fail(job.id, "set_agent", "payload is not valid JSON");
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return self.fail(job.id, "set_agent", "payload must be an object"),
        };
        const action_s = switch (root.get("action") orelse return self.fail(job.id, "set_agent", "missing action")) {
            .string => |s| s,
            else => return self.fail(job.id, "set_agent", "action must be a string"),
        };
        const name_s = switch (root.get("name") orelse return self.fail(job.id, "set_agent", "missing name")) {
            .string => |s| s,
            else => return self.fail(job.id, "set_agent", "name must be a string"),
        };
        // Scope: "project" writes <cwd>/.ycode/agents/<name>.md; anything
        // else (default "global") writes <base_dir>/agents/<name>.md.
        const project = blk: {
            if (root.get("scope")) |s| {
                if (s == .string and std.mem.eql(u8, s.string, "project")) break :blk true;
            }
            break :blk false;
        };
        const target_cwd = job.cwd orelse self.cwd_abs;
        const dir = if (project)
            std.fmt.allocPrint(self.alloc, "{s}/.ycode/agents", .{target_cwd}) catch return
        else
            std.fmt.allocPrint(self.alloc, "{s}/agents", .{self.cfg.base_dir}) catch return;
        defer self.alloc.free(dir);
        const path = std.fmt.allocPrint(self.alloc, "{s}/{s}.md", .{ dir, name_s }) catch return;
        defer self.alloc.free(path);

        if (std.mem.eql(u8, action_s, "remove")) {
            std.Io.Dir.cwd().deleteFile(self.io, path) catch |err| switch (err) {
                error.FileNotFound => {}, // idempotent
                else => return self.fail(job.id, "set_agent", @errorName(err)),
            };
        } else if (std.mem.eql(u8, action_s, "add") or std.mem.eql(u8, action_s, "update")) {
            // Build the frontmatter: only non-default / non-empty fields.
            var fm = std.array_list.Managed(u8).init(arena);
            try fm.appendSlice("---\n");
            try fm.appendSlice("name: ");
            try fm.appendSlice(name_s);
            try fm.append('\n');
            if (root.get("description")) |v| {
                if (v == .string and v.string.len > 0) {
                    try fm.appendSlice("description: ");
                    try fm.appendSlice(v.string);
                    try fm.append('\n');
                }
            }
            if (root.get("tools")) |v| {
                if (v == .array and v.array.items.len > 0) {
                    try fm.appendSlice("tools: ");
                    for (v.array.items, 0..) |t, i| {
                        if (i > 0) try fm.appendSlice(", ");
                        if (t == .string) try fm.appendSlice(t.string);
                    }
                    try fm.append('\n');
                }
            }
            if (root.get("model")) |v| {
                if (v == .string and v.string.len > 0) {
                    try fm.appendSlice("model: ");
                    try fm.appendSlice(v.string);
                    try fm.append('\n');
                }
            }
            if (root.get("thinking")) |v| {
                if (v == .string and v.string.len > 0) {
                    try fm.appendSlice("thinking: ");
                    try fm.appendSlice(v.string);
                    try fm.append('\n');
                }
            }
            try fm.appendSlice("---\n\n");
            const prompt_s: []const u8 = if (root.get("prompt")) |v| (if (v == .string) v.string else "") else "";
            const body = try std.fmt.allocPrint(arena, "{s}{s}", .{ fm.items, prompt_s });
            // mkdir -p the agents dir (createDirectory is idempotent-ish;
            // FileAlreadyExists is fine).
            std.Io.Dir.cwd().createDirPath(self.io, dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return self.fail(job.id, "set_agent", @errorName(err)),
            };
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = body }) catch |err| {
                // writeFile wants a path relative to the cwd OR an absolute
                // one — fall back to createFile for absolute paths.
                var f = std.Io.Dir.cwd().createFile(self.io, path, .{}) catch return self.fail(job.id, "set_agent", @errorName(err));
                defer f.close(self.io);
                f.writeStreamingAll(self.io, body) catch return self.fail(job.id, "set_agent", "write failed");
            };
        } else {
            return self.fail(job.id, "set_agent", "action must be add|remove");
        }

        // Re-discover + re-install so the live subagent tool's agent list
        // (and its schema description) reflects the new definition set.
        const defs = subagents.discover(self.alloc, self.io, self.cfg.base_dir, target_cwd);
        subagent_tool.install(self.session, defs, self.cfg);

        self.ok(job.id, "set_agent") catch {};
    }

    /// Web memory editor (batch 3): write / forget / done on MEMORY.md,
    /// SCRATCHPAD.md, or the daily log — the SAME memory.zig paths the TUI
    /// `memory` tool uses, so a web edit is immediately visible to the TUI and
    /// vice versa. Payload (job.json_value): {"action":"write|forget|done",
    /// "scope":"global|project", "target":"long_term|daily|scratchpad",
    /// "text":…|"needle":…|"index":…}. Scope resolution mirrors the tool:
    /// project only when a trusted project dir exists, else global.
    /// Optional string field with a default (the dynamic Value's .get returns
    /// a *const pointer, which cannot be orelse'd against a literal).
    fn memStr(root: std.json.ObjectMap, key: []const u8, def: []const u8) []const u8 {
        if (root.get(key)) |v| {
            if (v == .string) return v.string;
        }
        return def;
    }

    fn cmdSetMemory(self: *Rpc, job: *const Job) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const arena_alloc = arena.allocator();
        const payload = job.json_value orelse return self.fail(job.id, "set_memory", "missing payload") catch {};
        const parsed = std.json.parseFromSlice(std.json.Value, arena_alloc, payload, .{}) catch return self.fail(job.id, "set_memory", "bad payload");
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return self.fail(job.id, "set_memory", "payload must be an object"),
        };
        const action_s = switch (root.get("action") orelse return self.fail(job.id, "set_memory", "missing action")) {
            .string => |s| s,
            else => return self.fail(job.id, "set_memory", "action must be a string"),
        };
        const scope_s = memStr(root, "scope", "global");
        // Resolve the target Paths. Global = <base_dir>/memory. Project =
        // <cwd>/.ycode/memory (only when the project is trusted; Paths.init
        // appends "memory" to the agent-dir-style root it is given).
        var paths: memory.Paths = undefined;
        var project_dir: ?[]u8 = null;
        if (std.ascii.eqlIgnoreCase(scope_s, "project")) {
            const target_cwd = job.cwd orelse self.cwd_abs;
            if (self.projectTrustedFor(target_cwd)) {
                project_dir = try std.fmt.allocPrint(self.alloc, "{s}/.ycode", .{target_cwd});
                defer self.alloc.free(project_dir.?);
                paths = try memory.Paths.init(self.alloc, project_dir.?);
            } else {
                return self.fail(job.id, "set_memory", "project memory unavailable (not trusted)");
            }
        } else {
            paths = try memory.Paths.init(self.alloc, self.cfg.base_dir);
        }
        defer paths.deinit();
        memory.ensureDirs(self.io, &paths);

        if (std.ascii.eqlIgnoreCase(action_s, "write")) {
            const raw_text = switch (root.get("text") orelse return self.fail(job.id, "set_memory", "write needs text")) {
                .string => |s| s,
                else => return self.fail(job.id, "set_memory", "text must be a string"),
            };
            const target_s = memStr(root, "target", "long_term");
            const target = memory.parseTarget(target_s) orelse return self.fail(job.id, "set_memory", "target must be long_term|daily|scratchpad");
            const day = memory.today(self.alloc, self.io) orelse return self.fail(job.id, "set_memory", "no clock");
            defer self.alloc.free(day);
            const ns = std.Io.Timestamp.now(self.io, .real).nanoseconds;
            const secs = @divTrunc(ns, std.time.ns_per_s);
            const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(0, secs)) };
            const d = es.getDaySeconds();
            const stamp = try std.fmt.allocPrint(self.alloc, "{s} {d:0>2}:{d:0>2}:{d:0>2}", .{ day, d.getHoursIntoDay(), d.getMinutesIntoHour(), d.getSecondsIntoMinute() });
            defer self.alloc.free(stamp);
            // Credential exemption, two ways in (either suffices): the
            // settings memory.allowSecret switch (global opt-in) or the
            // "[allow-secret] " text prefix (per-write intent, marker
            // stripped). See memory_tool.zig for the same path.
            const marker = "[allow-secret]";
            const prefixed = std.mem.startsWith(u8, std.mem.trim(u8, raw_text, " \t\r\n"), marker);
            const text = if (prefixed) std.mem.trim(u8, raw_text[marker.len..], " \t\r\n") else raw_text;
            const allow = prefixed or self.cfg.memory_allow_secret;
            memory.writeEntryEx(self.io, &paths, target, text, stamp, allow) catch |e| {
                if (e == error.LooksLikeSecret) {
                    self.fail(job.id, "set_memory", "write refused: the text looks like a live credential (token/key/password pattern). Memory is injected into every future prompt — a stored secret is sent to the model vendor on every turn. If the user explicitly asked to store it, retry with the text prefixed by \"[allow-secret] \" (the value is then stored verbatim), or ask them to enable memory.allowSecret in settings; otherwise store the credential's ROLE instead (e.g. \"the deploy token lives in the macOS keychain\").") catch {};
                    return;
                }
                return self.fail(job.id, "set_memory", @errorName(e)) catch {};
            };
            self.ok(job.id, "set_memory") catch {};
            return;
        }
        if (std.ascii.eqlIgnoreCase(action_s, "forget")) {
            const needle = switch (root.get("needle") orelse return self.fail(job.id, "set_memory", "forget needs needle")) {
                .string => |s| s,
                else => return self.fail(job.id, "set_memory", "needle must be a string"),
            };
            const target_s = memStr(root, "target", "long_term");
            const target = memory.parseTarget(target_s) orelse return self.fail(job.id, "set_memory", "target must be long_term|daily|scratchpad");
            const removed = try memory.forgetLines(self.alloc, self.io, &paths, target, needle);
            defer self.alloc.free(removed);
            self.okData(job.id, "set_memory", try std.fmt.allocPrint(self.alloc, "{{\"removed\":{d}}}", .{std.mem.count(u8, removed, "\n")})) catch {};
            return;
        }
        if (std.ascii.eqlIgnoreCase(action_s, "done")) {
            const index = switch (root.get("index") orelse return self.fail(job.id, "set_memory", "done needs index")) {
                .integer => |n| if (n >= 0) @as(usize, @intCast(n)) else return self.fail(job.id, "set_memory", "index must be >= 0"),
                else => return self.fail(job.id, "set_memory", "index must be an integer"),
            };
            _ = try memory.scratchpadDone(self.io, &paths, index);
            self.ok(job.id, "set_memory") catch {};
            return;
        }
        return self.fail(job.id, "set_memory", "action must be write|forget|done");
    }

    /// Which settings.json keys the web settings page may write. Global scope
    /// is the full loader-known set; project scope is the subset the project
    /// overlay understands (loadProjectSettings).
    fn settingKeyAllowed(key: []const u8, project: bool) bool {
        const global_keys = [_][]const u8{
            "defaultProvider",        "defaultModel",           "defaultThinkingLevel", "theme",
            "compaction",             "retry",                  "steeringMode",         "followUpMode",
            "showImages",             "imageWidthCells",        "contextFiles",         "memory",
            "mcp",                    "permission",             "permissionMode",       "webSearch",
            "defaultTools",           "enabledModels",          "commandTools",         "env",
            "hideThinkingBlock",      "toolOutputsExpanded",    "enableSkillCommands",  "editorPaddingX",
            "outputPad",              "autocompleteMaxVisible", "clearOnShrink",        "showTerminalProgress",
            "quietStartup",           "doubleEscapeAction",     "treeFilterMode",       "httpIdleTimeoutMs",
            "fullscreenCopyOnSelect", "fullscreenExitOutput",   "fullscreenScrollbar",  "fullscreenWheelScrollLines",
            "tuiMode",                "defaultProjectTrust",    "cacheWarming",         "markdown",
            "collapseChangelog",      "images",
        };
        const project_keys = [_][]const u8{
            "memory",       "mcp", "contextFiles",    "permission",   "permissionMode",
            "commandTools", "env", "defaultProvider", "defaultModel",
        };
        const keys: []const []const u8 = if (project) &project_keys else &global_keys;
        for (keys) |k| {
            if (std.mem.eql(u8, k, key)) return true;
        }
        return false;
    }

    /// Write a config file under the agent dir, creating the dir if missing.
    fn writeAgentFile(io: std.Io, base_dir: []const u8, name: []const u8, data: []const u8) !void {
        std.Io.Dir.cwd().createDirPath(io, base_dir) catch {};
        const path = std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ base_dir, name }) catch return error.OutOfMemory;
        defer std.heap.page_allocator.free(path);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch return error.WriteFailed;
    }

    /// Read a small file from the agent dir (models.json etc.). Caller owns
    /// the returned slice.
    fn readAgentFile(alloc: std.mem.Allocator, io: std.Io, base_dir: []const u8, name: []const u8) ?[]const u8 {
        const path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ base_dir, name }) catch return null;
        defer alloc.free(path);
        return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch null;
    }

    /// Read the "theme" key of `~/.ycode/settings.json` (owned dupe), or
    /// null when the file/key is absent or unreadable.
    fn settingsThemeName(self: *Rpc, alloc: std.mem.Allocator) ?[]u8 {
        const path = std.fmt.allocPrint(alloc, "{s}/settings.json", .{self.cfg.base_dir}) catch return null;
        defer alloc.free(path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, alloc, .limited(1 << 20)) catch return null;
        defer alloc.free(bytes);
        var tree = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return null;
        defer tree.deinit();
        const obj = switch (tree.value) {
            .object => |o| o,
            else => return null,
        };
        const v = obj.get("theme") orelse return null;
        const s = switch (v) {
            .string => |s| s,
            else => return null,
        };
        return alloc.dupe(u8, s) catch null;
    }

    fn cmdGetState(self: *Rpc, job: *const Job) !void {
        const s = self.session;
        // Snapshot under the swap mutex: a mid-turn set_model may be
        // installing a new model while we read.
        const snap = s.modelSnapshot();
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"model\":");
        try escape(&o, snap.model.id);
        // Full "provider/id" ref for the web <select>: several providers may
        // expose the same id, and the bare id alone selected the first match.
        // (One string, not provider"/"id — a bare slash between two JSON
        // strings is invalid JSON and the whole get_state died on the client.)
        const ref = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ snap.model.provider, snap.model.id }) catch null;
        if (ref) |r| {
            defer self.alloc.free(r);
            try o.appendSlice(",\"modelRef\":");
            try escape(&o, r);
        }
        try o.appendSlice(",\"thinkingLevel\":\"");
        try o.appendSlice(snap.thinking.name());
        try o.appendSlice(if (s.turn_running.load(.acquire)) "\",\"isStreaming\":true,\"isCompacting\":" else "\",\"isStreaming\":false,\"isCompacting\":");
        try o.appendSlice(if (s.compacting.load(.acquire)) "true" else "false");
        try o.appendSlice(",\"turnStartedAt\":");
        try o.print("{d},\"steeringMode\":\"", .{s.turn_started_ms.load(.acquire)});
        try o.appendSlice(if (s.steering_mode_all) "all" else "one-at-a-time");
        try o.appendSlice("\",\"followUpMode\":\"");
        try o.appendSlice(if (s.follow_up_mode_all) "all" else "one-at-a-time");
        try o.append('"');
        // Native plan mode (TUI footer "· planning" parity): the web client
        // shows a title badge and greys nothing — the write-tool gate lives
        // in the agent itself.
        try o.appendSlice(",\"planMode\":");
        try o.appendSlice(if (s.plan_mode) "true" else "false");
        // Project trust: the chat page can badge an untrusted project and
        // link to the settings page (set_trust) instead of "go use the TUI".
        try o.appendSlice(",\"projectTrusted\":");
        try o.appendSlice(if (self.project_trusted) "true" else "false");
        if (s.store) |st| {
            try o.appendSlice(",\"sessionFile\":");
            try escape(&o, st.path);
            try o.appendSlice(",\"cwd\":");
            try escape(&o, self.sessionCwd());
            try o.appendSlice(",\"sessionId\":");
            try escape(&o, st.id);
            if (st.name) |n| {
                try o.appendSlice(",\"sessionName\":");
                try escape(&o, n);
            }
        }
        // Lock state (spec §5.3): "acquired" (we own it), "locked" (another
        // writer, holder in lockHolder), or "none" (no lock / no session).
        if (self.lock != null) {
            try o.appendSlice(",\"lock\":\"acquired\"");
        } else if (self.lock_holder) |h| {
            try o.appendSlice(",\"lock\":\"locked\",\"lockHolder\":");
            var hbuf: [holder_json_buf_len]u8 = undefined;
            try o.appendSlice(writeHolderJson(&hbuf, h));
        } else {
            try o.appendSlice(",\"lock\":\"none\"");
        }
        try o.appendSlice(",\"autoCompactionEnabled\":");
        try o.appendSlice(if (s.compaction.enabled) "true" else "false");
        const p1 = std.fmt.allocPrint(self.alloc, ",\"messageCount\":{d}", .{s.context.messages.items.len}) catch return;
        defer self.alloc.free(p1);
        try o.appendSlice(p1);
        const p2 = std.fmt.allocPrint(self.alloc, ",\"pendingMessageCount\":{d}", .{s.queuedPeekLen() + s.followUpCount()}) catch return;
        defer self.alloc.free(p2);
        try o.appendSlice(p2);
        // Full queue contents (pi updatePendingMessagesDisplay): the web
        // renders the dim "Steering: / Follow-up:" rows from this, and can
        // restore them to the composer without a dedicated RPC.
        {
            const q = s.queuedPeek();
            defer {
                for (q) |qm| self.alloc.free(qm.text);
                self.alloc.free(q);
            }
            try o.appendSlice(",\"queued\":[");
            for (q, 0..) |qm, i| {
                if (i > 0) try o.append(',');
                try o.appendSlice("{\"mode\":\"");
                try o.appendSlice(if (qm.mode == .steer) "steer" else "follow_up");
                try o.appendSlice("\",\"text\":");
                try escape(&o, qm.text);
                try o.append('}');
            }
            try o.append(']');
        }
        // Usage block for the web footer (pi footer statsLine: ↑in ↓out R
        // cache-read W cache-write CH% $cost ctx%/window (auto)). Numbers
        // come from the session file's accumulated usage; context tokens
        // from the live estimate (same formula the TUI footer uses).
        {
            var input: u64 = 0;
            var output: u64 = 0;
            var cached: u64 = 0;
            var cost: f64 = 0;
            if (s.store) |st| {
                var stats = st.collectStats(self.alloc);
                defer stats.deinit(self.alloc);
                input = stats.tokens_input;
                output = stats.tokens_output;
                cached = stats.tokens_cached;
                cost = stats.cost_total;
            }
            const ctx_tokens = compact.estimateContextTokens(s.context.messages.items);
            const window = s.model.context_window;
            // Right after a compaction the live context is the synthetic
            // summary, whose usage reflects the PRE-compaction size — the
            // estimate would show the old 223% until the next round. pi
            // shows ?/window in that state (context_unknown); mirror it by
            // omitting contextTokens and letting the UI render ?/window.
            const p3 = if (s.context_unknown)
                std.fmt.allocPrint(self.alloc, ",\"usage\":{{\"input\":{d},\"output\":{d},\"cached\":{d},\"cost\":{d:.3},\"contextWindow\":{d},\"autoCompaction\":{}}}", .{
                    input, output, cached, cost, window, s.compaction.enabled,
                }) catch return
            else
                std.fmt.allocPrint(self.alloc, ",\"usage\":{{\"input\":{d},\"output\":{d},\"cached\":{d},\"cost\":{d:.3},\"contextTokens\":{d},\"contextWindow\":{d},\"autoCompaction\":{}}}", .{
                    input, output, cached, cost, ctx_tokens, window, s.compaction.enabled,
                }) catch return;
            defer self.alloc.free(p3);
            try o.appendSlice(p3);
        }
        // Theme for the GUI (US-003): the active pi theme, resolved to CSS
        // colours. Reloaded from disk on every get_state so a theme change in
        // the TUI (or a new pi config) is picked up on the GUI's next
        // get_state. Silently omitted on any load failure — the frontend
        // keeps its built-in dark defaults.
        if (self.themeJson(self.alloc)) |tj| {
            defer self.alloc.free(tj);
            try o.appendSlice(",\"theme\":");
            try o.appendSlice(tj);
        }
        try o.append('}');
        self.okData(job.id, "get_state", o.items) catch {};
    }

    /// Look a model up by id, or by the GUI's `provider/id` reference (the
    /// <select> value is "provider/id"). The old code compared the whole ref
    /// with `m.id`, so every set_model from the web UI failed with "model
    /// not found" — the dropdown showed the new model while requests kept
    /// going to the old one (observed as requests to the wrong provider).
    pub fn findModel(self: *Rpc, provider: ?[]const u8, id_ref: []const u8) ?*const config.Config.Model {
        var id = id_ref;
        var prov = provider;
        if (std.mem.indexOfScalar(u8, id_ref, '/')) |slash| {
            // "provider/id" — only treat the prefix as a provider when such a
            // provider exists (an id itself may contain a slash, "org/model").
            const p = id_ref[0..slash];
            const has_p = for (self.cfg.models.items) |*m| {
                if (std.mem.eql(u8, m.provider, p)) break true;
            } else false;
            if (has_p and (prov == null or std.mem.eql(u8, prov.?, p))) {
                prov = p;
                id = id_ref[slash + 1 ..];
            }
        }
        for (self.cfg.models.items) |*m| {
            if (std.mem.eql(u8, m.id, id) and (prov == null or std.mem.eql(u8, m.provider, prov.?))) return m;
        }
        return null;
    }

    fn cmdSetModel(self: *Rpc, job: *const Job) !void {
        const id = job.name orelse {
            self.fail(job.id, "set_model", "missing \"modelId\"") catch {};
            return;
        };
        const m = self.findModel(job.provider, id) orelse {
            var mb: [128]u8 = undefined;
            const mm = std.fmt.bufPrint(&mb, "model not found: {s}", .{id}) catch "model not found";
            self.fail(job.id, "set_model", mm) catch {};
            return;
        };
        self.applyModelSwap(job.id, "set_model", m, m.provider, m.id);
    }

    fn cmdCycleModel(self: *Rpc, job: *const Job) !void {
        const models = self.cfg.models.items;
        if (models.len == 0) {
            self.ok(job.id, "cycle_model") catch {};
            return;
        }
        var idx: usize = 0;
        const snap = self.session.modelSnapshot();
        for (models, 0..) |m, i| {
            if (std.mem.eql(u8, m.id, snap.model.id) and std.mem.eql(u8, m.provider, snap.model.provider)) {
                idx = i;
                break;
            }
        }
        const m = models[(idx + 1) % models.len];
        self.applyModelSwap(job.id, "cycle_model", &m, m.provider, m.id);
    }

    /// Bypass-path entry (HTTP thread, mid-turn safe): same swap, no job
    /// queue. See the set_model/cycle_model bypass in handleLine.
    fn cmdSetModelBypass(self: *Rpc, job: *const Job, cmd: @TypeOf(cmdEnum(""))) void {
        switch (cmd) {
            .set_model => self.cmdSetModel(job) catch {},
            .cycle_model => self.cmdCycleModel(job) catch {},
            else => self.fail(job.id, "set_model", "unsupported command") catch {},
        }
    }

    /// Shared model-swap core (idle + mid-turn). Session.swapModel stages
    /// the swap when a turn is running (the next round picks up the new
    /// model) and applies it immediately otherwise; the session owns the
    /// provider from here on.
    fn applyModelSwap(self: *Rpc, id: ?[]const u8, op: []const u8, m: *const config.Config.Model, prov: []const u8, mid: []const u8) void {
        const p = aiprovider.buildFromModel(self.alloc, self.io, m) catch {
            self.fail(id, op, "failed to build provider") catch {};
            return;
        };
        _ = self.session.swapModel(m, p, m.thinking_level, prov, mid) catch {
            p.deinit();
            self.fail(id, op, "model swap failed") catch {};
            return;
        };
        if (self.session.store) |st| st.recordModelChange(prov, mid);
        // pi 1.9.1: the <model> section must name the NEW model from the
        // next turn on (rebuild the prompt, patch the system message).
        self.patchModelSection();
        // Respond with the FULL "provider/id" ref: several providers can
        // expose the same model id (zai-coding-cn/glm-5.4 AND GLM/glm-5.4) —
        // a bare id made the web <select> highlight the FIRST match, i.e.
        // the wrong optgroup, after a successful switch. Best-effort (this
        // function is void): fall back to the plain ok on OOM.
        blk: {
            var o = std.array_list.Managed(u8).init(self.alloc);
            defer o.deinit();
            o.appendSlice("{\"type\":\"response\"") catch break :blk;
            if (id) |i| {
                o.appendSlice(",\"id\":") catch break :blk;
                escape(&o, i) catch break :blk;
            }
            o.appendSlice(",\"command\":") catch break :blk;
            escape(&o, op) catch break :blk;
            o.appendSlice(",\"success\":true,\"data\":{\"provider\":") catch break :blk;
            escape(&o, prov) catch break :blk;
            o.appendSlice(",\"modelId\":") catch break :blk;
            escape(&o, mid) catch break :blk;
            o.appendSlice("}}") catch break :blk;
            self.emit(o.items);
            return;
        }
        self.ok(id, op) catch {};
    }

    /// Re-render the whole system prompt for a given cwd and patch the
    /// context's system message in place. Rebuilds from the current tool/
    /// skill state (pi /reload parity), so every section follows the
    /// session: `<model>` after a model swap (pi 1.9.1), `<cwd>` +
    /// `<project_context>` after a session switch / new project — without
    /// this, adoptStore swaps the tool exec dir but the model keeps seeing
    /// the boot cwd and the old project's AGENTS.md files.
    ///
    /// Best-effort: a failure leaves the old prompt (which at worst names
    /// the previous model / cwd); the next turn still runs.
    fn rebuildSystemPrompt(self: *Rpc, cwd: []const u8) void {
        // Model identity: the live snapshot — for cwd-driven rebuilds
        // applyRecordedModel has ALREADY swapped the live model to the one
        // the session recorded, so the snapshot carries the right model
        // either way (after a model swap, the snapshot IS the new model).
        const m = self.session.modelSnapshot().model;
        var skills_result = skills.discover(self.alloc, self.io, self.cfg.base_dir, cwd, self.home_dir, self.projectTrustedFor(cwd)) catch return;
        defer skills_result.deinit(self.alloc);
        const block = skills.formatForPrompt(self.alloc, skills_result.skills) catch return;
        defer {
            if (block) |b| self.alloc.free(b);
        }
        var tool_snippets = std.array_list.Managed(sp.ToolSnippet).init(self.alloc);
        defer tool_snippets.deinit();
        for (self.session.registry.tools.items) |t| {
            if (!t.active) continue;
            tool_snippets.append(.{ .name = t.name, .snippet = t.description }) catch return;
        }
        const model_ref = sp.ModelRef{ .name = m.name, .id = m.id, .provider = m.provider };
        const new_prompt = if (self.no_context_files)
            sp.buildFromSnippetsNoContext(self.alloc, tool_snippets.items, cwd, self.append_system_prompt, self.system_prompt_override, block, model_ref) catch return
        else
            sp.buildFromSnippets(self.alloc, self.io, tool_snippets.items, cwd, self.cfg.base_dir, self.append_system_prompt, self.system_prompt_override, block, model_ref) catch return;
        defer self.alloc.free(new_prompt);
        self.session.setSystemPrompt(new_prompt) catch {};
    }

    /// pi 1.9.1: re-render the `<model>` section after a model switch.
    fn patchModelSection(self: *Rpc) void {
        self.rebuildSystemPrompt(self.sessionCwd());
    }

    fn cmdAvailableModels(self: *Rpc, job: *const Job) !void {
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"models\":[");
        for (self.cfg.models.items, 0..) |m, i| {
            if (i > 0) try o.append(',');
            try o.appendSlice("{\"provider\":");
            try escape(&o, m.provider);
            try o.appendSlice(",\"id\":");
            try escape(&o, m.id);
            try o.appendSlice(",\"name\":");
            try escape(&o, m.name);
            // Vision capability (models.json "input" — absent = permissive
            // true). Lets the chat page tag the model dropdown so a text-only
            // model is recognisable before an image paste errors out.
            try o.appendSlice(",\"supportsImages\":");
            try o.print("{s}", .{if (m.supports_images) "true" else "false"});
            try o.append('}');
        }
        try o.appendSlice("]}");
        self.okData(job.id, "get_available_models", o.items) catch {};
    }

    fn cmdSetThinking(self: *Rpc, job: *const Job) !void {
        const l = job.level orelse {
            self.fail(job.id, "set_thinking_level", "missing \"level\"") catch {};
            return;
        };
        const lvl = config.ThinkingLevel.fromStr(l) orelse {
            var lb: [128]u8 = undefined;
            const lm = std.fmt.bufPrint(&lb, "unknown level: {s}", .{l}) catch "unknown level";
            self.fail(job.id, "set_thinking_level", lm) catch {};
            return;
        };
        self.session.setThinkingLevel(lvl);
        if (self.session.store) |st| st.recordThinkingLevel(lvl.name());
        const d = std.fmt.allocPrint(self.alloc, "{{\"level\":\"{s}\"}}", .{lvl.name()}) catch null;
        if (d) |dd| {
            defer self.alloc.free(dd);
            self.okData(job.id, "set_thinking_level", dd) catch {};
        } else self.ok(job.id, "set_thinking_level") catch {};
    }

    fn cmdCycleThinking(self: *Rpc, job: *const Job) !void {
        const levels = [_]config.ThinkingLevel{ .off, .low, .medium, .high, .xhigh, .max };
        var idx: usize = 0;
        for (levels, 0..) |l, i| {
            if (l == self.session.modelSnapshot().thinking) idx = i;
        }
        const next = levels[(idx + 1) % levels.len];
        self.session.setThinkingLevel(next);
        if (self.session.store) |st| st.recordThinkingLevel(next.name());
        const d2 = std.fmt.allocPrint(self.alloc, "{{\"level\":\"{s}\"}}", .{next.name()}) catch null;
        if (d2) |dd| {
            defer self.alloc.free(dd);
            self.okData(job.id, "cycle_thinking_level", dd) catch {};
        } else self.ok(job.id, "cycle_thinking_level") catch {};
    }

    fn cmdAvailableThinking(self: *Rpc, job: *const Job) !void {
        // Per-model: only reasoning models get the effort ladder. A
        // non-reasoning model has exactly one level — off — so the UI can
        // show (and disable) a single honest option instead of six that
        // would silently do nothing.
        const levels = if (self.session.model.reasoning)
            "{\"levels\":[\"off\",\"low\",\"medium\",\"high\",\"xhigh\",\"max\"]}"
        else
            "{\"levels\":[\"off\"]}";
        self.okData(job.id, "get_available_thinking_levels", levels) catch {};
    }

    fn parseMode(v: []const u8) bool {
        return std.mem.eql(u8, v, "all") or std.mem.eql(u8, v, "one-at-a-time");
    }

    fn cmdSetSteeringMode(self: *Rpc, job: *const Job) !void {
        const m = job.mode orelse {
            self.fail(job.id, "set_steering_mode", "missing \"mode\"") catch {};
            return;
        };
        if (!parseMode(m)) {
            self.fail(job.id, "set_steering_mode", "mode must be all or one-at-a-time") catch {};
            return;
        }
        self.session.steering_mode_all = std.mem.eql(u8, m, "all");
        self.ok(job.id, "set_steering_mode") catch {};
    }

    fn cmdSetFollowUpMode(self: *Rpc, job: *const Job) !void {
        const m = job.mode orelse {
            self.fail(job.id, "set_follow_up_mode", "missing \"mode\"") catch {};
            return;
        };
        if (!parseMode(m)) {
            self.fail(job.id, "set_follow_up_mode", "mode must be all or one-at-a-time") catch {};
            return;
        }
        self.session.follow_up_mode_all = std.mem.eql(u8, m, "all");
        self.ok(job.id, "set_follow_up_mode") catch {};
    }

    fn cmdCompact(self: *Rpc, job: *const Job) !void {
        // Shared with the /compact prompt intercept (cmdPrompt): the web
        // palette is the only entry point now (the toolbar button is gone),
        // so both must answer with the SAME shape — the client dispatches
        // on the command name, not the entry point.
        self.compactImpl(job, job.text) catch {};
    }

    fn compactImpl(self: *Rpc, job: *const Job, custom: ?[]const u8) !void {
        const info = self.session.runCompaction(custom) catch {
            // pi/TUI show the provider's concrete error (HTTP status + body,
            // e.g. a 429 quota message with its reset time); a bare
            // "compaction failed" sent the user to the process's stderr to
            // find out why. runCompactionReasoned already stashed the same
            // text in compaction_error_message.
            var eb: [512]u8 = undefined;
            const detail = sse.formatDetail(
                if (self.session.compaction_error_message) |m| m else self.session.provider.lastErrorText(),
                &eb,
                300,
            );
            var mb: [576]u8 = undefined;
            const emsg = if (detail.len > 0)
                std.fmt.bufPrint(&mb, "压缩失败：{s}", .{detail}) catch "压缩失败"
            else
                "压缩失败";
            self.fail(job.id, "compact", emsg) catch {};
            return;
        };
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        if (info) |i| {
            // Post-compaction usage goes along so the web footer updates the
            // moment compaction lands: the context just shrank, the stale
            // 485M-in estimate would sit there until the next turn
            // otherwise. Same shape as get_state's usage block.
            const s = self.session;
            var input: u64 = 0;
            var output: u64 = 0;
            var cached: u64 = 0;
            var cost: f64 = 0;
            if (s.store) |st| {
                var stats = st.collectStats(self.alloc);
                defer stats.deinit(self.alloc);
                input = stats.tokens_input;
                output = stats.tokens_output;
                cached = stats.tokens_cached;
                cost = stats.cost_total;
            }
            const ctx_tokens = compact.estimateContextTokens(s.context.messages.items);
            const window = s.model.context_window;
            try o.appendSlice("{\"tokensBefore\":");
            try o.print("{d}", .{i.tokens_before});
            // contextTokens omitted right after compaction: the next real
            // context size is unknown until the next assistant round (pi
            // shows ?/window). Reporting the stale pre-compaction estimate
            // made the footer sit at e.g. 223% forever.
            if (!s.context_unknown) {
                try o.print(",\"contextTokens\":{d},\"contextWindow\":{d},\"autoCompaction\":{s}}}", .{
                    ctx_tokens,                                    window,
                    if (s.compaction.enabled) "true" else "false",
                });
            } else {
                try o.print(",\"contextWindow\":{d},\"autoCompaction\":{s}}}", .{
                    window,
                    if (s.compaction.enabled) "true" else "false",
                });
            }
        } else {
            try o.appendSlice("{}");
        }
        self.okData(job.id, "compact", o.items) catch {};
    }

    fn cmdSetAutoCompaction(self: *Rpc, job: *const Job) !void {
        self.session.compaction.enabled = job.enabled orelse true;
        self.ok(job.id, "set_auto_compaction") catch {};
    }

    fn cmdBash(self: *Rpc, job: *const Job) !void {
        const command = job.text orelse {
            self.fail(job.id, "bash", "missing \"command\"") catch {};
            return;
        };
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        const res = shell.exec(self.alloc, self.io, shell.defaultConfig(), command, .{
            .timeout = 30,
            // The session's project dir ("!" commands run where the model's
            // tools run) — not the process cwd, which stays at the directory
            // `ycode gui` was started from.
            .cwd = self.sessionCwd(),
        }, &out) catch {
            self.fail(job.id, "bash", "failed to spawn shell") catch {};
            return;
        };
        const exit_code: ?i32 = if (res.exit_code) |c| @as(i32, c) else null;
        self.session.appendBashExecution(command, out.items, exit_code, job.exclude);
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"exitCode\":");
        if (exit_code) |c| {
            const ec = std.fmt.allocPrint(self.alloc, "{d}", .{c}) catch return;
            defer self.alloc.free(ec);
            try o.appendSlice(ec);
        } else {
            try o.appendSlice("null");
        }
        try o.appendSlice(",\"timedOut\":");
        try o.appendSlice(if (res.timed_out) "true" else "false");
        try o.append('}');
        self.okData(job.id, "bash", o.items) catch {};
    }

    fn cmdSessionStats(self: *Rpc, job: *const Job) !void {
        const st = self.session.store orelse {
            self.okData(job.id, "get_session_stats", "{}") catch {};
            return;
        };
        var stats = st.collectStats(self.alloc);
        defer stats.deinit(self.alloc);
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        var sj = std.array_list.Managed(u8).init(self.alloc);
        defer sj.deinit();
        const n1 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.messages_total}) catch return;
        defer self.alloc.free(n1);
        try sj.appendSlice("{\"messages\":{\"total\":");
        try sj.appendSlice(n1);
        const n2 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.messages_user}) catch return;
        defer self.alloc.free(n2);
        try sj.appendSlice(",\"user\":");
        try sj.appendSlice(n2);
        const n3 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.messages_assistant}) catch return;
        defer self.alloc.free(n3);
        try sj.appendSlice(",\"assistant\":");
        try sj.appendSlice(n3);
        const n4 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.tool_calls}) catch return;
        defer self.alloc.free(n4);
        try sj.appendSlice(",\"toolCalls\":");
        try sj.appendSlice(n4);
        const n5 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.tool_results}) catch return;
        defer self.alloc.free(n5);
        try sj.appendSlice(",\"toolResults\":");
        try sj.appendSlice(n5);
        try sj.appendSlice("},\"tokens\":{\"input\":");
        const n6 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.tokens_input}) catch return;
        defer self.alloc.free(n6);
        try sj.appendSlice(n6);
        const n7 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.tokens_cached}) catch return;
        defer self.alloc.free(n7);
        try sj.appendSlice(",\"cached\":");
        try sj.appendSlice(n7);
        const n8 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.tokens_output}) catch return;
        defer self.alloc.free(n8);
        try sj.appendSlice(",\"output\":");
        try sj.appendSlice(n8);
        const n9 = std.fmt.allocPrint(self.alloc, "{d}", .{stats.tokens_total}) catch return;
        defer self.alloc.free(n9);
        try sj.appendSlice(",\"total\":");
        try sj.appendSlice(n9);
        try sj.appendSlice("},\"cost\":");
        const cs = std.fmt.allocPrint(self.alloc, "{d:.3}", .{stats.cost_total}) catch return;
        defer self.alloc.free(cs);
        try sj.appendSlice(cs);
        try sj.append('}');
        try o.appendSlice(sj.items);
        self.okData(job.id, "get_session_stats", o.items) catch {};
    }

    fn cmdExportHtml(self: *Rpc, job: *const Job) !void {
        const st = self.session.store orelse {
            self.fail(job.id, "export_html", "no session active") catch {};
            return;
        };
        var def: [512]u8 = undefined;
        // outputPath arrives in job.text (handleLine's fallback chain).
        const out_path: []const u8 = job.text orelse std.fmt.bufPrint(&def, "{s}.html", .{st.path}) catch {
            self.fail(job.id, "export_html", "bad path") catch {};
            return;
        };
        st.exportHtml(self.alloc, out_path) catch {
            self.fail(job.id, "export_html", "export failed") catch {};
            return;
        };
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"path\":");
        try escape(&o, out_path);
        try o.append('}');
        self.okData(job.id, "export_html", o.items) catch {};
    }

    /// After adopting a store, apply whatever model / thinking level that
    /// session last used (pi replays model_change / thinking_level_change on
    /// resume). Without this the GUI kept the start-up default after a
    /// switch, so the next prompt went to the wrong model and the <select>
    /// lied. Only an entry that names a model still present in models.json
    /// is applied; anything else leaves the current model alone.
    fn applyRecordedModel(self: *Rpc, st: *ss.Store) !void {
        if (st.latestModelChange(self.alloc)) |mc| {
            defer {
                self.alloc.free(mc.provider);
                self.alloc.free(mc.model_id);
            }
            if (self.findModel(mc.provider, mc.model_id)) |m| {
                const cur = self.session.modelSnapshot().model;
                if (!std.mem.eql(u8, m.id, cur.id) or
                    !std.mem.eql(u8, m.provider, cur.provider))
                {
                    if (aiprovider.buildFromModel(self.alloc, self.io, m)) |p| {
                        // swapModel installs the pair AND the thinking
                        // level (session-owned provider).
                        _ = self.session.swapModel(m, p, m.thinking_level, m.provider, m.id) catch |e| {
                            p.deinit();
                            return e;
                        };
                        // The restored session runs on THIS model — the
                        // <model> section must name it, not the boot model.
                        self.patchModelSection();
                    } else |_| {}
                }
            }
        }
        if (st.latestThinkingLevel(self.alloc)) |lv| {
            defer self.alloc.free(lv);
            if (config.ThinkingLevel.fromStr(lv)) |tl| self.session.thinking_level = tl;
        }
    }

    /// Server-level tab creation needs to drive the same open/switch path;
    /// the pub wrappers keep the internal names untouched.
    pub fn cmdSwitchSessionPub(self: *Rpc, job: *const Job) !void {
        return self.cmdSwitchSession(job);
    }

    pub fn cmdNewSessionPub(self: *Rpc, job: *const Job) !void {
        return self.cmdNewSession(job);
    }

    pub fn cmdSwitchSession(self: *Rpc, job: *const Job) !void {
        const path = job.name orelse {
            self.fail(job.id, "switch_session", "missing \"name\" (session path)") catch {};
            return;
        };
        // Lock first: switching into a session another live process is
        // writing to is refused — the UI goes read-only with a takeover
        // button instead of corrupting the jsonl. Even when locked we still
        // adopt the store so the UI shows that session (read-only) and a
        // later takeover targets the right file.
        var locked_holder: ?sl.Holder = null;
        // acquire() treats our own pid in a left-over lock file as stale
        // (session_lock.acquireWithPid), so re-selecting a session we had
        // open is simply re-acquired — no special case here.
        const res = sl.acquire(self.alloc, self.io, path, self.lock_frontend, "ycode", self.lock_pid);
        switch (res) {
            .locked => |h| {
                // We are LEAVING the previous session regardless of whether
                // the new one is writable: drop the old lock handle (its
                // file stays, see dropLock). Previously this happened only
                // on the acquired path, so a stale handle survived.
                self.dropLock();
                locked_holder = h;
            },
            .acquired => |lkv| {
                self.dropLock(); // keep the old session's lock file
                const node = self.alloc.create(sl.Lock) catch {
                    var lk = lkv;
                    lk.deinit();
                    self.fail(job.id, "switch_session", "out of memory") catch {};
                    return;
                };
                node.* = lkv;
                self.lock = node;
            },
            else => {},
        }
        const new_st = ss.Store.open(self.alloc, self.io, path) catch {
            self.fail(job.id, "switch_session", "cannot open session") catch {};
            return;
        };
        const old = self.session.store;
        self.session.adoptStore(new_st) catch {
            self.fail(job.id, "switch_session", "adopt failed") catch {};
            return;
        };
        if (old) |o| o.deinit();
        self.applyRecordedModel(new_st) catch {};
        // Same as cmdNewSession: <cwd> + <project_context> ride the system
        // prompt, so a switch into another project must re-render them
        // (applyRecordedModel only swaps the live model).
        self.rebuildSystemPrompt(new_st.cwd);
        self.emitHeader(new_st);
        if (locked_holder) |h| {
            // rememberHolder takes ownership of h's strings (they live in
            // self.lock_holder until the next rememberHolder / deinit frees
            // them). Do NOT freeHolder(h) here as well: that was a double
            // free — the very next switch into a locked session, or Rpc
            // teardown, re-freed the dangling host/acquired_at and malloc
            // aborted the whole gui process ("pointer being freed was not
            // allocated").
            self.rememberHolder(h);
            self.emitLockState("locked", h);
            var hbuf: [holder_json_buf_len]u8 = undefined;
            self.failData(job.id, "switch_session", "locked", writeHolderJson(&hbuf, h)) catch {};
        } else {
            self.forgetHolder();
            self.emitLockState("acquired", null);
            self.ok(job.id, "switch_session") catch {};
        }
    }

    fn cmdTakeoverSession(self: *Rpc, job: *const Job) !void {
        const session = self.currentSessionPath() orelse {
            self.fail(job.id, "takeover_session", "no session active") catch {};
            return;
        };
        // takeoverWithPid takes the lock-file path (the <id>.lock sidecar),
        // not the session path — derive it the way acquire() does.
        const path = sl.lockPath(self.alloc, session) catch {
            self.fail(job.id, "takeover_session", "cannot derive lock path") catch {};
            return;
        };
        defer self.alloc.free(path);
        var lk = sl.takeoverWithPid(self.alloc, self.io, path, self.lock_frontend, "ycode", self.lock_pid) catch {
            self.fail(job.id, "takeover_session", "takeover failed") catch {};
            return;
        };
        self.dropLock(); // takeover overwrites the file; don't delete it first
        const node = self.alloc.create(sl.Lock) catch {
            lk.deinit();
            self.fail(job.id, "takeover_session", "out of memory") catch {};
            return;
        };
        node.* = lk;
        self.lock = node;
        self.forgetHolder();
        self.emitLockState("acquired", null);
        self.ok(job.id, "takeover_session") catch {};
    }

    fn cmdClone(self: *Rpc, job: *const Job) !void {
        const st = self.session.store orelse {
            self.fail(job.id, "clone", "no session active") catch {};
            return;
        };
        const cloned = st.fork(self.sessions_dir, self.cwd_abs) catch {
            self.fail(job.id, "clone", "clone failed") catch {};
            return;
        };
        const old = self.session.store;
        self.session.adoptStore(cloned) catch {
            self.fail(job.id, "clone", "adopt failed") catch {};
            return;
        };
        if (old) |o| o.deinit();
        self.applyRecordedModel(cloned) catch {};
        self.emitHeader(cloned);
        self.ok(job.id, "clone") catch {};
    }

    fn cmdGetEntries(self: *Rpc, job: *const Job) !void {
        const st = self.session.store orelse {
            self.okData(job.id, "get_entries", "{\"entries\":[],\"leafId\":null}") catch {};
            return;
        };
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"entries\":[");
        var first = true;
        for (st.entries.items) |e| {
            if (!first) try o.append(',');
            first = false;
            // The raw line already IS one JSON object: embed verbatim.
            try o.appendSlice(e.line);
        }
        try o.appendSlice("],\"leafId\":");
        if (st.leaf_id) |l| {
            try escape(&o, l);
        } else {
            try o.appendSlice("null");
        }
        try o.append('}');
        self.okData(job.id, "get_entries", o.items) catch {};
    }

    fn cmdGetTree(self: *Rpc, job: *const Job) !void {
        const st = self.session.store orelse {
            self.okData(job.id, "get_tree", "{\"tree\":\"\",\"leafId\":null}") catch {};
            return;
        };
        const tree = st.renderTree(self.alloc) catch {
            self.fail(job.id, "get_tree", "render failed") catch {};
            return;
        };
        defer self.alloc.free(tree);
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"tree\":");
        try escape(&o, tree);
        try o.appendSlice(",\"leafId\":");
        if (st.leaf_id) |l| {
            try escape(&o, l);
        } else {
            try o.appendSlice("null");
        }
        try o.append('}');
        self.okData(job.id, "get_tree", o.items) catch {};
    }

    fn cmdLastAssistantText(self: *Rpc, job: *const Job) !void {
        // Owned copy: a pointer into a per-iteration buffer would dangle
        // once the loop frees it.
        var last: ?[]u8 = null;
        defer {
            if (last) |l| self.alloc.free(l);
        }
        for (self.session.context.messages.items) |m| {
            if (m.role != .assistant) continue;
            var parts = std.array_list.Managed(u8).init(self.alloc);
            defer parts.deinit();
            for (m.blocks.items) |b| switch (b) {
                .text => |t| parts.appendSlice(t) catch {},
                else => {},
            };
            if (parts.items.len > 0) {
                if (last) |l| self.alloc.free(l);
                last = parts.toOwnedSlice() catch null;
            }
        }
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"text\":");
        if (last) |t| {
            try escape(&o, t);
        } else {
            try o.appendSlice("null");
        }
        try o.append('}');
        self.okData(job.id, "get_last_assistant_text", o.items) catch {};
    }

    fn cmdSetSessionName(self: *Rpc, job: *const Job) !void {
        const name = job.text orelse {
            self.fail(job.id, "set_session_name", "missing \"name\"") catch {};
            return;
        };
        if (name.len == 0) {
            self.fail(job.id, "set_session_name", "session name cannot be empty") catch {};
            return;
        }
        const st = self.session.store orelse {
            self.fail(job.id, "set_session_name", "no session active") catch {};
            return;
        };
        st.setName(name);
        self.ok(job.id, "set_session_name") catch {};
    }

    /// Sessions for this cwd, newest first (pi --list-sessions shape plus
    /// the fields the GUI's sidebar needs: id, path, name/first message,
    /// timestamp, message count).
    fn cmdListSessions(self: *Rpc, job: *const Job) !void {
        const list = ss.listForCwd(self.alloc, self.io, self.sessions_dir, self.cwd_abs) catch {
            self.fail(job.id, "list_sessions", "cannot list sessions") catch {};
            return;
        };
        defer ss.freeSessionInfos(self.alloc, list);
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"sessions\":[");
        for (list, 0..) |info, i| {
            if (i > 0) try o.append(',');
            try o.appendSlice("{\"id\":");
            try escape(&o, info.id);
            try o.appendSlice(",\"path\":");
            try escape(&o, info.path);
            try o.appendSlice(",\"timestamp\":");
            try escape(&o, info.timestamp);
            try o.print(",\"messageCount\":{d}", .{info.msg_count});
            if (info.name) |n| {
                try o.appendSlice(",\"name\":");
                try escape(&o, n);
            } else if (info.first_message) |fm| {
                try o.appendSlice(",\"firstMessage\":");
                try escape(&o, fm);
            }
            try o.appendSlice("}");
        }
        try o.appendSlice("]}");
        self.okData(job.id, "list_sessions", o.items) catch {};
    }

    /// list_projects: ALL projects (working directories) with their sessions,
    /// newest project first. The GUI sidebar renders the two-level
    /// project → session tree from this (pi/Codex-style grouping).
    fn cmdListProjects(self: *Rpc, job: *const Job) !void {
        const projects = ss.listProjects(self.alloc, self.io, self.sessions_dir) catch {
            self.fail(job.id, "list_projects", "cannot list projects") catch {};
            return;
        };
        defer ss.freeProjects(self.alloc, projects);
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"projects\":[");
        for (projects, 0..) |p, i| {
            if (i > 0) try o.append(',');
            try o.appendSlice("{\"cwd\":");
            try escape(&o, p.cwd);
            if (p.name) |n| {
                try o.appendSlice(",\"name\":");
                try escape(&o, n);
            }
            try o.appendSlice(",\"sessions\":[");
            for (p.sessions, 0..) |info, j| {
                if (j > 0) try o.append(',');
                try o.appendSlice("{\"id\":");
                try escape(&o, info.id);
                try o.appendSlice(",\"path\":");
                try escape(&o, info.path);
                try o.appendSlice(",\"timestamp\":");
                try escape(&o, info.timestamp);
                try o.print(",\"messageCount\":{d}", .{info.msg_count});
                if (info.name) |n| {
                    try o.appendSlice(",\"name\":");
                    try escape(&o, n);
                } else if (info.first_message) |fm| {
                    try o.appendSlice(",\"firstMessage\":");
                    try escape(&o, fm);
                }
                try o.appendSlice("}");
            }
            try o.appendSlice("]}");
        }
        try o.appendSlice("]}");
        self.okData(job.id, "list_projects", o.items) catch {};
    }

    fn cmdGetMessages(self: *Rpc, job: *const Job) !void {
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        // Full leaf-path transcript (pi UI replay semantics): the transcript
        // keeps every message; compaction only shapes the LLM CONTEXT via
        // branchMessages. The old code served context.messages here, so the
        // web history lost everything before the first compaction boundary
        // the moment a compaction landed.
        //
        // Pagination: with limit/before_count we parse ONLY the requested
        // window (branchWindow) — a 24k-message session then switches in
        // ~50ms instead of ~850ms of JSON parsing. The no-limit path keeps
        // the historical full parse (TUI -c replay etc.).
        var full: ?[]msg.Message = null;
        var win: ?ss.Store.BranchWindow = null;
        const total: usize = if (job.limit) |lim| blk: {
            win = if (self.session.store) |st|
                st.branchWindow(self.alloc, lim, job.before_count orelse 0) catch null
            else
                null;
            if (win) |w| break :blk w.total;
            // Store absent or window failed: fall through to the full parse.
            full = if (self.session.store) |st|
                st.branchAllMessages(self.alloc) catch null
            else
                null;
            break :blk if (full) |f| f.len else self.session.context.messages.items.len;
        } else blk: {
            full = if (self.session.store) |st|
                st.branchAllMessages(self.alloc) catch null
            else
                null;
            break :blk if (full) |f| f.len else self.session.context.messages.items.len;
        };
        defer if (full) |f| {
            for (f) |*m| m.deinit();
            self.alloc.free(f);
        };
        defer if (win) |w| {
            for (w.messages) |*m| m.deinit();
            self.alloc.free(w.messages);
        };
        var list: []const msg.Message = undefined;
        var window_start: usize = 0;
        if (win) |w| {
            list = w.messages;
            window_start = w.window_start;
        } else if (full) |f| {
            list = f;
        } else {
            list = self.session.context.messages.items;
        }
        // TUI parity: "Session compacted N times" needs the count so the
        // web transcript can show the same dim note.
        const n_compactions: usize = if (self.session.store) |st| st.compactionCount(self.alloc) else 0;
        try o.appendSlice("{");
        try o.appendSlice("\"total_count\":");
        try o.print("{d},", .{total});
        try o.appendSlice("\"window_start\":");
        try o.print("{d},", .{window_start});
        try o.appendSlice("\"compactions\":");
        try o.print("{d}", .{n_compactions});
        try o.appendSlice(",\"messages\":[");
        for (list, 0..) |m, i| {
            if (i > 0) try o.append(',');
            try o.appendSlice("{\"role\":\"");
            try o.appendSlice(@tagName(m.role));
            try o.appendSlice("\",\"blocks\":[");
            for (m.blocks.items, 0..) |b, j| {
                if (j > 0) try o.append(',');
                switch (b) {
                    .text => |t| {
                        try o.appendSlice("{\"type\":\"text\",\"text\":");
                        try escape(&o, t);
                        try o.append('}');
                    },
                    .thinking => |t| {
                        try o.appendSlice("{\"type\":\"thinking\",\"text\":");
                        try escape(&o, t);
                        try o.append('}');
                    },
                    .tool_call => |tc| {
                        try o.appendSlice("{\"type\":\"toolCall\",\"id\":");
                        try escape(&o, tc.id);
                        try o.appendSlice(",\"name\":");
                        try escape(&o, tc.name);
                        try o.appendSlice(",\"arguments\":");
                        // arguments is a JSON object string: emit it verbatim
                        // so the client receives an object, not a string. If
                        // it is not valid JSON (a streaming prefix slipped
                        // in), fall back to a JSON string so the line stays
                        // parseable. (The old code parsed and then wrote
                        // NOTHING on success — `"arguments":}` broke every
                        // get_messages response that carried a tool call.)
                        // Validate only — the Parsed tree must be released
                        // (the old code discarded it with `|_|`, leaking the
                        // whole parse per tool-call message on every
                        // get_messages, i.e. on every session switch).
                        if (std.json.parseFromSlice(std.json.Value, self.alloc, tc.arguments, .{})) |parsed| {
                            var p = parsed;
                            p.deinit();
                            try o.appendSlice(tc.arguments);
                        } else |_| {
                            try escape(&o, tc.arguments);
                        }
                        try o.append('}');
                    },
                    .tool_result => |tr| {
                        try o.appendSlice("{\"type\":\"toolResult\",\"toolCallId\":");
                        try escape(&o, tr.tool_call_id);
                        try o.appendSlice(",\"content\":");
                        try escape(&o, tr.content);
                        try o.appendSlice(",\"isError\":");
                        try o.appendSlice(if (tr.is_error) "true" else "false");
                        if (tr.duration_ms) |ms| {
                            try o.appendSlice(",\"durationMs\":");
                            try o.print("{d}", .{ms});
                        }
                        try o.append('}');
                    },
                    .image => |img| {
                        // data included: the frontend renders thumbnails from
                        // it (and the model needs it on the next request).
                        try o.appendSlice("{\"type\":\"image\",\"mime\":");
                        try escape(&o, img.mime);
                        try o.appendSlice(",\"data\":");
                        try escape(&o, img.data);
                        try o.append('}');
                    },
                }
            }
            try o.appendSlice("]}");
        }
        try o.appendSlice("]}");
        self.okData(job.id, "get_messages", o.items) catch {};
    }

    /// READ-ONLY look at ANOTHER session's messages: opens the file, reads
    /// the active branch, returns the same shape as get_messages plus a
    /// `streaming` flag (is a live process mid-turn in that file). The web
    /// UI uses this to PREVIEW any session without switching — switching
    /// aborts a running turn; preview keeps it running in the background.
    fn cmdPeekMessages(self: *Rpc, job: *const Job) !void {
        const path = job.name orelse {
            self.fail(job.id, "peek_messages", "missing \"name\" (session path)") catch {};
            return;
        };
        const st = ss.Store.open(self.alloc, self.io, path) catch {
            self.fail(job.id, "peek_messages", "cannot open session") catch {};
            return;
        };
        defer st.deinit();
        // Full leaf path (no compaction filtering): the preview must show
        // the same complete transcript get_messages serves, not the
        // post-compaction LLM window.
        const branch = st.branchAllMessages(self.alloc) catch {
            self.fail(job.id, "peek_messages", "branch failed") catch {};
            return;
        };
        defer {
            for (branch) |*m| m.deinit();
            self.alloc.free(branch);
        }

        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"messages\":[");
        for (branch, 0..) |*m, i| {
            if (i > 0) try o.append(',');
            try o.appendSlice("{\"role\":\"");
            try o.appendSlice(@tagName(m.role));
            try o.appendSlice("\",\"blocks\":[");
            for (m.blocks.items, 0..) |b, j| {
                if (j > 0) try o.append(',');
                switch (b) {
                    .text => |t| {
                        try o.appendSlice("{\"type\":\"text\",\"text\":");
                        try escape(&o, t);
                        try o.append('}');
                    },
                    .thinking => |t| {
                        try o.appendSlice("{\"type\":\"thinking\",\"text\":");
                        try escape(&o, t);
                        try o.append('}');
                    },
                    .tool_call => |tc| {
                        try o.appendSlice("{\"type\":\"toolCall\",\"id\":");
                        try escape(&o, tc.id);
                        try o.appendSlice(",\"name\":");
                        try escape(&o, tc.name);
                        try o.appendSlice(",\"arguments\":");
                        if (std.json.parseFromSlice(std.json.Value, self.alloc, tc.arguments, .{})) |parsed| {
                            var pr = parsed;
                            pr.deinit();
                            try o.appendSlice(tc.arguments);
                        } else |_| {
                            try escape(&o, tc.arguments);
                        }
                        try o.append('}');
                    },
                    .tool_result => |tr| {
                        try o.appendSlice("{\"type\":\"toolResult\",\"toolCallId\":");
                        try escape(&o, tr.tool_call_id);
                        try o.appendSlice(",\"content\":");
                        try escape(&o, tr.content);
                        try o.appendSlice(",\"isError\":");
                        try o.appendSlice(if (tr.is_error) "true" else "false");
                        if (tr.duration_ms) |ms| {
                            try o.appendSlice(",\"durationMs\":");
                            try o.print("{d}", .{ms});
                        }
                        try o.append('}');
                    },
                    .image => |img| {
                        // data included: the frontend renders thumbnails from
                        // it (and the model needs it on the next request).
                        try o.appendSlice("{\"type\":\"image\",\"mime\":");
                        try escape(&o, img.mime);
                        try o.appendSlice(",\"data\":");
                        try escape(&o, img.data);
                        try o.append('}');
                    },
                }
            }
            try o.appendSlice("]}");
        }
        try o.print("],\"compactions\":{d},\"streaming\":", .{st.compactionCount(self.alloc)});
        try o.appendSlice("");
        // Live turn in the peeked session? A lock held by ANOTHER process
        // (not ours) whose pid is still alive means that session is open in
        // a live GUI/TUI. Streaming state is unknown from the file alone, so
        // report the lock holder's aliveness: the UI shows it as 在进行 and
        // can offer a live re-attach via switch_session.
        try o.appendSlice("false,\"active\":");
        if (sl.readHolderPub(self.alloc, self.io, path)) |holder| {
            defer sl.freeHolder(self.alloc, holder);
            const alive = platform.pidAlive(holder.pid);
            try o.appendSlice(if (alive) "true" else "false");
        } else |_| {
            try o.appendSlice("false");
        }
        try o.appendSlice("}");
        self.okData(job.id, "peek_messages", o.items) catch {};
    }

    /// Delete a session file (GUI sidebar "删除"). pi has no RPC for this;
    /// the TUI's /resume picker does it with Ctrl+D. Rules:
    ///   - `name` = the session path (same field as switch_session)
    ///   - the CURRENT session cannot be deleted while it is the active one
    ///     (the store is in use): switch away first. The GUI does that for
    ///     the user by starting a fresh session when they delete the open one.
    ///   - a session another live process holds is refused (its .lock names
    ///     a live pid): deleting under a writer corrupts what it is writing.
    ///   - the `.lock` sidecar and the `.html` export go with it.
    fn cmdDeleteSession(self: *Rpc, job: *const Job) !void {
        const path = job.name orelse {
            self.fail(job.id, "delete_session", "missing \"name\" (session path)") catch {};
            return;
        };
        // Only files inside the sessions dir, and only .jsonl: never let a
        // crafted request delete arbitrary files.
        const abs = if (std.fs.path.isAbsolute(path)) path else blk: {
            const p2 = std.fs.path.join(self.alloc, &.{ self.cwd_abs, path }) catch {
                self.fail(job.id, "delete_session", "bad path") catch {};
                return;
            };
            break :blk p2;
        };
        defer if (!std.mem.eql(u8, abs, path)) self.alloc.free(@constCast(abs));
        if (!std.mem.startsWith(u8, abs, self.sessions_dir) or !std.mem.endsWith(u8, abs, ".jsonl")) {
            self.fail(job.id, "delete_session", "not a session file") catch {};
            return;
        }
        if (self.currentSessionPath()) |cur| {
            if (std.mem.eql(u8, cur, abs)) {
                self.fail(job.id, "delete_session", "session is active") catch {};
                return;
            }
        }
        // Another live writer? (Our own left-over lock file is fine: a
        // process can't contend with itself, and we are not using it.)
        const lp = sl.lockPath(self.alloc, abs) catch {
            self.fail(job.id, "delete_session", "cannot derive lock path") catch {};
            return;
        };
        defer self.alloc.free(lp);
        if (sl.readHolderPub(self.alloc, self.io, lp)) |h| {
            defer sl.freeHolder(self.alloc, h);
            if (h.pid != self.lock_pid and sl.processAlive(h.pid)) {
                var hbuf: [holder_json_buf_len]u8 = undefined;
                self.failData(job.id, "delete_session", "locked", writeHolderJson(&hbuf, h)) catch {};
                return;
            }
        } else |_| {}
        const cwd_dir = std.Io.Dir.cwd();
        const before = cwd_dir.access(self.io, abs, .{}) catch {
            self.fail(job.id, "delete_session", "no such session") catch {};
            return;
        };
        _ = before;
        cwd_dir.deleteFile(self.io, abs) catch {
            self.fail(job.id, "delete_session", "cannot delete") catch {};
            return;
        };
        cwd_dir.deleteFile(self.io, lp) catch {};
        // `<id>.jsonl.html` (export_html) — best effort.
        const html = std.fmt.allocPrint(self.alloc, "{s}.html", .{abs}) catch null;
        if (html) |h| {
            defer self.alloc.free(h);
            cwd_dir.deleteFile(self.io, h) catch {};
        }
        self.ok(job.id, "delete_session") catch {};
    }

    /// delete_project: move a project's SESSION BUCKET into the TRASH —
    /// `sessions/--<encodeCwd(cwd)>--/` is renamed to
    /// `<base_dir>/trash/<unix-ms>--<encodeCwd(cwd)>` (a sibling of sessions/,
    /// NOT inside it, so listProjects never sees it).
    ///
    /// Two-level deletion (user request):
    ///   1. Sidebar × / this command  → bucket moves to the trash (recoverable
    ///      from the settings page's 回收站 section, or by hand: rename the
    ///      directory back under sessions/).
    ///   2. Settings → 回收站 → 彻底删除 → purge_trash (deleteTree, permanent).
    ///
    /// The project's own directory on disk is NEVER touched. Session files
    /// are the only data; a user who also wants the project files gone
    /// deletes them themselves.
    ///
    /// Guards (mirror cmdDeleteSession): the ACTIVE session and sessions
    /// another live process holds are refused — the whole move fails, nothing
    /// is renamed. The UI moves the open session elsewhere first (newChatHere).
    ///
    /// `name` = the project cwd (the same string list_projects reported).
    /// The bucket is re-derived with encodeCwd, never taken from the request,
    /// so a crafted path cannot escape sessions_dir.
    fn cmdDeleteProject(self: *Rpc, job: *const Job) !void {
        const cwd = job.name orelse {
            self.fail(job.id, "delete_project", "missing \"name\" (project cwd)") catch {};
            return;
        };
        if (cwd.len == 0) {
            self.fail(job.id, "delete_project", "empty project cwd") catch {};
            return;
        }
        const enc = ss.Store.encodeCwd(self.alloc, cwd) catch {
            self.fail(job.id, "delete_project", "cannot encode cwd") catch {};
            return;
        };
        defer self.alloc.free(enc);
        const bucket = std.fmt.allocPrint(self.alloc, "{s}/--{s}--", .{ self.sessions_dir, enc }) catch {
            self.fail(job.id, "delete_project", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(bucket);

        // The bucket must exist and be a directory inside sessions_dir.
        var bdir = std.Io.Dir.openDirAbsolute(self.io, bucket, .{ .iterate = true }) catch {
            self.fail(job.id, "delete_project", "no such project") catch {};
            return;
        };
        defer bdir.close(self.io);

        // Guard pass: refuse when the active session or a live foreign lock
        // lives in this bucket. Nothing moves on refusal.
        var it = bdir.iterateAssumeFirstIteration();
        while (true) {
            const e = it.next(self.io) catch break orelse break;
            if (e.kind != .file) continue;
            if (!std.mem.endsWith(u8, e.name, ".jsonl")) continue;
            const spath = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ bucket, e.name }) catch continue;
            defer self.alloc.free(spath);
            if (self.currentSessionPath()) |cur| {
                if (std.mem.eql(u8, cur, spath)) {
                    self.fail(job.id, "delete_project", "session is active") catch {};
                    return;
                }
            }
            const lp = sl.lockPath(self.alloc, spath) catch continue;
            defer self.alloc.free(lp);
            if (sl.readHolderPub(self.alloc, self.io, lp)) |h| {
                defer sl.freeHolder(self.alloc, h);
                if (h.pid != self.lock_pid and sl.processAlive(h.pid)) {
                    var hbuf: [holder_json_buf_len]u8 = undefined;
                    self.failData(job.id, "delete_project", "locked", writeHolderJson(&hbuf, h)) catch {};
                    return;
                }
            } else |_| {}
        }

        // Move: <base_dir>/trash/<unix-ms>--<enc>. The trash dir is created
        // on demand. A same-ms collision (two deletes in the same millisecond)
        // appends a counter so the second rename does not clobber the first.
        const trash_dir = std.fmt.allocPrint(self.alloc, "{s}/trash", .{self.cfg.base_dir}) catch {
            self.fail(job.id, "delete_project", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(trash_dir);
        std.Io.Dir.cwd().createDirPath(self.io, trash_dir) catch {
            self.fail(job.id, "delete_project", "cannot create trash dir") catch {};
            return;
        };
        const ms = ss.nowMs(self.io);
        var target = std.fmt.allocPrint(self.alloc, "{s}/{d}--{s}", .{ trash_dir, ms, enc }) catch {
            self.fail(job.id, "delete_project", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(target);
        var tries: usize = 0;
        while (tries < 64) : (tries += 1) {
            std.Io.Dir.renameAbsolute(bucket, target, self.io) catch |err| {
                // Already exists (same-ms collision): suffix and retry.
                if (err == error.PathAlreadyExists or err == error.AccessDenied) {
                    const alt = std.fmt.allocPrint(self.alloc, "{s}/{d}--{s}-{d}", .{ trash_dir, ms, enc, tries + 1 }) catch continue;
                    self.alloc.free(target);
                    target = alt;
                    continue;
                }
                self.fail(job.id, "delete_project", "cannot move to trash") catch {};
                return;
            };
            break;
        } else {
            self.fail(job.id, "delete_project", "cannot move to trash") catch {};
            return;
        }

        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.print("{{\"trash\":\"{s}\"}}", .{target});
        self.okData(job.id, "delete_project", o.items) catch {};
    }

    /// list_trash: enumerate `<base_dir>/trash/*` — one row per trashed
    /// project bucket. `name` = the trash dir's basename (`<ms>--<enc>`);
    /// `cwd`/`project` are decoded best-effort from the session files'
    /// headers inside (the dir name's enc is lossy for '/' and '\\' — the
    /// headers carry the real cwd). `sessions` = the jsonl files inside.
    fn cmdListTrash(self: *Rpc, job: *const Job) !void {
        const trash_dir = std.fmt.allocPrint(self.alloc, "{s}/trash", .{self.cfg.base_dir}) catch {
            self.fail(job.id, "delete_project", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(trash_dir);
        var tdir = std.Io.Dir.openDirAbsolute(self.io, trash_dir, .{ .iterate = true }) catch {
            // No trash yet: an empty list, not an error.
            self.okData(job.id, "list_trash", "{\"items\":[]}") catch {};
            return;
        };
        defer tdir.close(self.io);

        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"items\":[");
        var first = true;
        var it = tdir.iterateAssumeFirstIteration();
        while (true) {
            const e = it.next(self.io) catch break orelse break;
            if (e.kind != .directory) continue;
            // Only our own buckets: `<ms>--<enc>` (a leading digit run, then
            // "--"). Foreign dirs in trash/ are skipped.
            const dash2 = std.mem.indexOf(u8, e.name, "--") orelse continue;
            if (dash2 == 0) continue;
            const ms_part = e.name[0..dash2];
            {
                var all_digit = ms_part.len > 0;
                for (ms_part) |ch| if (!std.ascii.isDigit(ch)) {
                    all_digit = false;
                    break;
                };
                if (!all_digit) continue;
            }
            const ms = std.fmt.parseInt(i64, ms_part, 10) catch continue;

            const sub = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ trash_dir, e.name }) catch continue;
            defer self.alloc.free(sub);
            // Decode the real cwd from the first session file's header.
            var cwd_dec: ?[]u8 = null;
            var n_sessions: usize = 0;
            var sdir = std.Io.Dir.openDirAbsolute(self.io, sub, .{ .iterate = true }) catch continue;
            var sit = sdir.iterateAssumeFirstIteration();
            while (true) {
                const se = sit.next(self.io) catch break orelse break;
                if (se.kind != .file) continue;
                if (!std.mem.endsWith(u8, se.name, ".jsonl")) continue;
                n_sessions += 1;
                if (cwd_dec == null) {
                    const spath = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ sub, se.name }) catch continue;
                    defer self.alloc.free(spath);
                    cwd_dec = ss.headerCwd(self.alloc, self.io, spath);
                }
            }
            sdir.close(self.io);

            if (!first) try o.append(',');
            first = false;
            try o.appendSlice("{\"name\":");
            try escape(&o, e.name);
            try o.appendSlice(",\"deletedAt\":");
            try o.print("{d}", .{ms});
            try o.appendSlice(",\"sessions\":");
            try o.print("{d}", .{n_sessions});
            if (cwd_dec) |c| {
                try o.appendSlice(",\"cwd\":");
                try escape(&o, c);
                self.alloc.free(c);
            }
            try o.appendSlice("}");
        }
        try o.appendSlice("]}");
        self.okData(job.id, "list_trash", o.items) catch {};
    }

    /// restore_trash: move a trashed bucket back under sessions/ as
    /// `--<enc>--`. `name` = the trash dir basename (from list_trash).
    /// Refuses when the target bucket already exists (the project was
    /// re-created meanwhile — merging two buckets is ambiguous).
    fn cmdRestoreTrash(self: *Rpc, job: *const Job) !void {
        const name = job.name orelse {
            self.fail(job.id, "restore_trash", "missing \"name\" (trash dir)") catch {};
            return;
        };
        const trash_dir = std.fmt.allocPrint(self.alloc, "{s}/trash", .{self.cfg.base_dir}) catch {
            self.fail(job.id, "restore_trash", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(trash_dir);
        const src = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ trash_dir, name }) catch {
            self.fail(job.id, "restore_trash", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(src);
        // The bucket name is `<ms>--<enc>`; rebuild `--<enc>--`.
        const dash2 = std.mem.indexOf(u8, name, "--") orelse {
            self.fail(job.id, "restore_trash", "bad trash name") catch {};
            return;
        };
        const enc = name[dash2 + 2 ..];
        const bucket = std.fmt.allocPrint(self.alloc, "{s}/--{s}--", .{ self.sessions_dir, enc }) catch {
            self.fail(job.id, "restore_trash", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(bucket);
        // Target must not exist.
        if (std.Io.Dir.openDirAbsolute(self.io, bucket, .{}) catch null != null) {
            self.fail(job.id, "restore_trash", "project already exists") catch {};
            return;
        }
        std.Io.Dir.renameAbsolute(src, bucket, self.io) catch {
            self.fail(job.id, "restore_trash", "cannot restore") catch {};
            return;
        };
        self.ok(job.id, "restore_trash") catch {};
    }

    /// purge_trash: PERMANENTLY delete one trashed bucket (deleteTree).
    /// `name` = the trash dir basename. This is the "real delete" — the
    /// session files are gone for good.
    fn cmdPurgeTrash(self: *Rpc, job: *const Job) !void {
        const name = job.name orelse {
            self.fail(job.id, "purge_trash", "missing \"name\" (trash dir)") catch {};
            return;
        };
        const trash_dir = std.fmt.allocPrint(self.alloc, "{s}/trash", .{self.cfg.base_dir}) catch {
            self.fail(job.id, "purge_trash", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(trash_dir);
        const target = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ trash_dir, name }) catch {
            self.fail(job.id, "purge_trash", "out of memory") catch {};
            return;
        };
        defer self.alloc.free(target);
        // Must be inside trash/ and a real directory (no path traversal).
        if (std.mem.indexOf(u8, name, "/") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
            self.fail(job.id, "purge_trash", "bad trash name") catch {};
            return;
        }
        _ = std.Io.Dir.openDirAbsolute(self.io, target, .{}) catch {
            self.fail(job.id, "purge_trash", "no such trash entry") catch {};
            return;
        };
        std.Io.Dir.cwd().deleteTree(self.io, target) catch {
            self.fail(job.id, "purge_trash", "cannot delete") catch {};
            return;
        };
        self.ok(job.id, "purge_trash") catch {};
    }

    fn cmdGetCommands(self: *Rpc, job: *const Job) !void {
        // pi lists extension commands + prompt templates + skills. ycode's
        // equivalent for the WEB client: only the commands cmdPrompt actually
        // intercepts. The old list carried 21 TUI builtins (/model, /thinking,
        // /settings, /session, …) that the web backend never handles — typing
        // one sent the literal text to the model. Those live in the toolbar /
        // settings page now, so they are gone from the palette.
        var o = std.array_list.Managed(u8).init(self.alloc);
        defer o.deinit();
        try o.appendSlice("{\"commands\":[");
        try o.appendSlice("{\"name\":\"/plan\",\"desc\":\"Toggle plan mode (read-only exploration)\",\"takesArg\":true}");
        try o.appendSlice(",{\"name\":\"/goal\",\"desc\":\"Set a goal the session keeps working toward (/goal clear to stop)\",\"takesArg\":true}");
        try o.appendSlice(",{\"name\":\"/rewind\",\"desc\":\"List code checkpoints, or /rewind <n> to restore (newest = 1)\",\"takesArg\":true}");
        try o.appendSlice(",{\"name\":\"/compact\",\"desc\":\"Summarize the conversation into a shorter context (optional instruction after)\",\"takesArg\":true}");
        // Discovered skills as `/skill:<name>` (pi lists skills among the
        // slash commands). The GUI has no slash layer, so this is how the web
        // client learns which skills exist — `prompt` expands `/skill:name`.
        var disc = skills.discover(self.alloc, self.io, self.cfg.base_dir, self.cwd_abs, self.home_dir, self.project_trusted) catch null;
        defer if (disc) |*d| d.deinit(self.alloc);
        if (disc) |*d| {
            for (d.skills) |sk| {
                try o.appendSlice(",{\"name\":");
                var nb: [80]u8 = undefined;
                try escape(&o, std.fmt.bufPrint(&nb, "/skill:{s}", .{sk.name}) catch sk.name);
                try o.appendSlice(",\"desc\":");
                try escape(&o, sk.description);
                try o.append('}');
            }
        }
        try o.appendSlice("]}");
        self.okData(job.id, "get_commands", o.items) catch {};
    }
};

test "applyDefaultToolsTo: flipping a built-in switch leaves MCP and command tools active" {
    const alloc = std.testing.allocator;
    var registry = tool_registry.Registry.init(alloc);
    defer registry.deinit();
    try tool_registry.registerAll(&registry);
    // A command tool and an MCP tool, as main.zig / reRegisterCommandTools
    // register them (active by default, outside the defaultTools switches).
    try registry.register(.{ .name = "deploy", .description = "d", .parameters_json = "{}", .execute = command_tools.execute, .exposure = "direct", .active = true });
    try registry.register(.{ .name = "mcp__srv__tool", .description = "d", .parameters_json = "{}", .execute = command_tools.execute, .exposure = "direct", .active = true });

    // "bash off" — the default set minus bash.
    var sel: [selection.DEFAULT_TOOL_NAMES.len][]const u8 = undefined;
    var n: usize = 0;
    for (selection.DEFAULT_TOOL_NAMES) |nm| {
        if (std.mem.eql(u8, nm, "bash")) continue;
        sel[n] = nm;
        n += 1;
    }
    Rpc.applyDefaultToolsTo(&registry, sel[0..n], alloc);
    try std.testing.expect(registry.find("bash").?.active == false);
    try std.testing.expect(registry.find("read").?.active);
    // Before the fix these two were silently switched off by the same flip.
    try std.testing.expect(registry.find("deploy").?.active);
    try std.testing.expect(registry.find("mcp__srv__tool").?.active);

    // null = back to the built-in default set: bash is on again.
    Rpc.applyDefaultToolsTo(&registry, null, alloc);
    try std.testing.expect(registry.find("bash").?.active);
    try std.testing.expect(registry.find("deploy").?.active);
}
