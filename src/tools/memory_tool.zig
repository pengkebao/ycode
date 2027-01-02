//! The model-facing `memory` tool (pi-memory's six tools folded into one
//! action-dispatch tool — ycode's schema style, see todo/subagent). Actions:
//!   write  {target: long_term|daily|scratchpad, text}
//!   read   {which: memory|scratchpad|daily|daily_logs}
//!   forget {needle, target?: long_term|scratchpad}  — removed lines returned
//!   done   {index}  — mark the Nth open scratchpad item done
//! Long-term writes return the injection-refresh note (KV-cache semantics).

const std = @import("std");
const tools = @import("registry.zig");
const memory = @import("../core/memory.zig");

const params_json =
    "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"write\",\"read\",\"forget\",\"done\"],\"description\":\"write=append an entry, read=view a file, forget=remove matching lines, done=mark a scratchpad item done\"},\"target\":{\"type\":\"string\",\"enum\":[\"long_term\",\"daily\",\"scratchpad\"],\"description\":\"write/forget destination (write default: long_term)\"},\"text\":{\"type\":\"string\",\"description\":\"write: the entry text (one fact/decision, concise)\"},\"which\":{\"type\":\"string\",\"enum\":[\"memory\",\"scratchpad\",\"daily\",\"daily_logs\"],\"description\":\"read: which file to view\"},\"needle\":{\"type\":\"string\",\"description\":\"forget: remove lines containing this substring\"},\"index\":{\"type\":\"number\",\"description\":\"done: 1-based index of the open scratchpad item\"},\"scope\":{\"type\":\"string\",\"enum\":[\"global\",\"project\"],\"description\":\"write/forget scope (default: project memory when enabled, else global; project facts like build commands or conventions belong in project)\"}},\"required\":[\"action\"]}";

const description_text =
    "Persistent memory across sessions (plain markdown). Two scopes: GLOBAL (~/.ycode/memory/, follows you across projects) and PROJECT (<cwd>/.ycode/memory/, checked into the project's mind — available only in this project; unavailable when the current project has no project scope). " ++
    "Actions: write {target: long_term|daily|scratchpad, text, scope?: global|project} — long_term for durable facts/preferences/decisions (injected into every future session's context), daily for a dated log line, scratchpad for a thing-to-fix checklist item; scope picks the store (default: project when available, else global). " ++
    "read {which: memory|scratchpad|daily|daily_logs}; " ++
    "forget {needle, target?, scope?} — deletes matching lines and returns them (to replace a fact, forget then write the correction); " ++
    "done {index} — mark the Nth open scratchpad item done. Use it when the user says 'remember', states a durable preference, or asks what you remember. " ++
    "Credential-shaped text (tokens/keys/passwords) is refused by default — memory is injected into every future prompt. When the USER explicitly asks to store a credential, prefix the text with \"[allow-secret] \" and it is stored verbatim.";

var g_paths: ?memory.Paths = null;
var g_dirty = std.atomic.Value(bool).init(false);
var g_io: ?std.Io = null;
var g_session: ?*anyopaque = null;
var g_rebuild: ?*const fn (session: *anyopaque, block: []const u8) void = null;
var g_alloc: ?std.mem.Allocator = null;
// Dual-scope state: project paths + the settings snapshot (installed after
// the config/project-settings merge is final — see main.zig).
var g_project: ?memory.Paths = null;
var g_enabled: bool = true;
var g_project_scope: bool = false;
/// Dual-store switches (settings "memory": {"useGlobal","useProject"}).
/// g_use_global=false removes the global store from reads AND makes the
/// default write target the project store; g_use_project=false keeps the
/// pre-project-memory single-store behavior.
var g_use_global: bool = true;
var g_use_project: bool = false;
/// settings "memory": {"allowSecret": bool} — credential exemption. False
/// (default): credential-shaped writes are refused unless "[allow-secret] "-
/// prefixed. True: stored verbatim without the prefix.
var g_allow_secret: bool = false;
/// Guards the file-level read-modify-write mutations (write/forget/done)
/// and the install-time state: the parallel tool executor runs non-first
/// tool calls on worker threads, and one message can carry several memory
/// calls — unlocked appendFile pairs would interleave and drop lines.
var g_mut_mutex: std.Io.Mutex = .init;

/// Called from main.zig once the config (agent dir) is known. `rebuild` is
/// agent.setSystemPromptMemory (a closure over the Session without this
/// module importing agent.zig).
pub fn install(agent_dir: []const u8, alloc: std.mem.Allocator, io: std.Io, session: *anyopaque, rebuild: *const fn (session: *anyopaque, block: []const u8) void) void {
    if (memory.Paths.init(alloc, agent_dir)) |p| {
        memory.ensureDirs(io, &p);
        g_paths = p;
        g_io = io;
        g_session = session;
        g_rebuild = rebuild;
        g_alloc = alloc;
    } else |_| {}
}

/// Rebuild the system prompt's <memory> block now. Public so the agent loop
/// can call it at the turn boundary (agent_end) after a long_term write set
/// the dirty flag — pi-memory's "Option P" KV-cache-stable injection: the
/// system prompt stays byte-stable across the turns of one prompt, so the
/// prefix cache survives; the rebuild lands at the next turn, where the
/// cache is going to be rebuilt anyway. Recent writes stay visible to the
/// model through its own tool-call history in the meantime.
pub fn refresh() void {
    const session = g_session orelse return;
    const rebuild = g_rebuild orelse return;
    const alloc = g_alloc orelse return;
    const io = g_io orelse return;
    const paths = &(g_paths orelse return);
    // Dual scope when project paths are installed AND the global store is
    // still enabled; project-only (useGlobal=false) renders just the
    // project section; single global keeps the original rendering
    // byte-identical.
    const block = if (g_project) |pp| blk: {
        if (!g_use_global) {
            // Project-only: render just the project sections (the dual
            // renderer with the project slot nulled renders headerless
            // project content — same shape as a global-only store).
            const full = memory.DualPaths{ .global = paths.*, .project = pp };
            const dual = full.projectOnly();
            break :blk memory.contextBlockDual(alloc, io, &dual);
        }
        var dual = memory.DualPaths{ .global = paths.*, .project = pp };
        break :blk memory.contextBlockDual(alloc, io, &dual);
    } else memory.contextBlock(alloc, io, paths);
    if (block) |b| {
        defer alloc.free(b);
        rebuild(session, b);
    } else {
        rebuild(session, "");
    }
}

/// True (and clears) when a long_term write/forget happened since the last
/// call. The agent loop checks this at the turn boundary (agent_end) and
/// calls refresh() to rebuild the <memory> block — KV-cache-stable like
/// pi-memory's snapshots: byte-stable system prompt across a prompt's turns.
pub fn consumeDirty() bool {
    return g_dirty.swap(false, .acq_rel);
}

/// Install the settings snapshot + project paths (called from main.zig after
/// the global AND project settings merge is final — the values here must
/// reflect the effective settings, so this runs after loadProjectSettings).
/// `project_dir` is "<cwd>/.ycode" or null (print mode without a cwd, or
/// project scope disabled).
/// The installed project paths (null unless project scope is on AND memory
/// is enabled). Read-only view for the system-prompt injection in main.zig;
/// ownership stays with this module.
pub fn projectPaths() ?memory.Paths {
    return g_project;
}

pub fn installSettings(
    alloc: std.mem.Allocator,
    io: std.Io,
    enabled: bool,
    use_global: bool,
    use_project: bool,
    project_dir: ?[]const u8,
    allow_secret: bool,
) void {
    g_mut_mutex.lockUncancelable(io);
    defer g_mut_mutex.unlock(io);
    g_enabled = enabled;
    g_use_global = use_global;
    g_use_project = use_project and enabled;
    g_allow_secret = allow_secret;
    g_project_scope = g_use_project;
    if (g_project) |*p| {
        p.deinit();
        g_project = null;
    }
    if (g_use_project) {
        if (project_dir) |dir| {
            g_project = memory.Paths.init(alloc, dir) catch null;
            if (g_project) |*pp| memory.ensureDirs(io, pp);
        }
    }
}

pub fn register(registry: *tools.Registry) !void {
    try registry.register(.{
        .name = "memory",
        .description = description_text,
        .parameters_json = params_json,
        .execute = execute,
    });
}

fn execute(t: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    _ = t;
    if (!g_enabled) {
        return errMsg(ctx.alloc, "memory is disabled in settings (settings.json memory.enabled=false); nothing was written or read");
    }
    const paths = &(g_paths orelse
        return errMsg(ctx.alloc, "memory: not installed (no agent dir)"));
    var parsed = tools.parseArgs(args_json, ctx.alloc) orelse
        return errMsg(ctx.alloc, "error: invalid JSON");
    defer parsed.deinit();
    const action = tools.getStr(parsed.value, "action") orelse
        return errMsg(ctx.alloc, "error: missing \"action\"");

    // Scope resolution: explicit arg wins; default = project when project
    // scope is installed, else global (or global-only when use_global is
    // off). Reading merges the ENABLED scopes; writes and forgets go to
    // exactly one. useGlobal=false makes scope=global a hard error (the
    // project asked to drop the global store).
    const io = g_io orelse ctx.io;
    var want_scope: ?[]const u8 = null;
    if (tools.getStr(parsed.value, "scope")) |sv| {
        if (std.ascii.eqlIgnoreCase(sv, "global")) {
            want_scope = "global";
        } else if (std.ascii.eqlIgnoreCase(sv, "project")) {
            want_scope = "project";
        } else {
            return errMsg(ctx.alloc, "error: scope must be global|project");
        }
    }
    if (want_scope != null and std.mem.eql(u8, want_scope.?, "project") and g_project == null) {
        return errMsg(ctx.alloc, "no project memory in this directory (project scope is off in settings, or there is no project settings file; use scope=global)");
    }
    if (want_scope != null and std.mem.eql(u8, want_scope.?, "global") and !g_use_global) {
        return errMsg(ctx.alloc, "global memory is disabled for this project (memory.useGlobal=false); use scope=project");
    }
    const use_project = if (want_scope) |ws|
        std.mem.eql(u8, ws, "project")
    else
        g_project != null;
    const scope_paths: *memory.Paths = if (use_project)
        &(g_project orelse paths.*)
    else
        paths;

    if (std.ascii.eqlIgnoreCase(action, "write")) {
        const raw_text = tools.getStr(parsed.value, "text") orelse
            return errMsg(ctx.alloc, "error: write needs \"text\"");
        g_mut_mutex.lockUncancelable(io);
        defer g_mut_mutex.unlock(io);
        const target_s = tools.getStr(parsed.value, "target") orelse "long_term";
        const target = memory.parseTarget(target_s) orelse
            return errMsg(ctx.alloc, "error: target must be long_term|daily|scratchpad");
        // Credential exemption, two ways in (either suffices):
        //   1. settings memory.allowSecret=true — the user opted in globally
        //      (Web 设置页 / TUI /settings); no prefix needed.
        //   2. the "[allow-secret] " text prefix — an explicit per-write
        //      intent; the marker is stripped and the value lands verbatim.
        // Without either, credential-shaped text is refused with guidance.
        const marker = "[allow-secret]";
        const prefixed = std.mem.startsWith(u8, std.mem.trim(u8, raw_text, " \t\r\n"), marker);
        const text = if (prefixed) std.mem.trim(u8, raw_text[marker.len..], " \t\r\n") else raw_text;
        const allow = prefixed or g_allow_secret;
        memory.writeEntryEx(io, scope_paths, target, text, stamp(io, ctx.alloc), allow) catch |e| {
            if (e == error.LooksLikeSecret) {
                return errMsg(ctx.alloc, "write refused: the text looks like a live credential (token/key/password pattern). Memory is injected into every future prompt — a stored secret is sent to the model vendor on every turn. If the user explicitly asked to store it, retry with the text prefixed by \"[allow-secret] \" (the value is then stored verbatim), or ask them to enable memory.allowSecret in settings; otherwise store the credential's ROLE instead (e.g. \"the deploy token lives in the macOS keychain, added Dec 16\").");
            }
            return fmtErr(ctx.alloc, "write failed", e);
        };
        // Long-term write → mark the system-prompt snapshot dirty; the agent
        // loop rebuilds it at the turn boundary (agent_end), not now — the
        // turn's remaining rounds keep the byte-stable system prompt and the
        // prefix cache. The written text is already in the model's own
        // tool-call history, so nothing is lost mid-turn (pi Option P).
        if (target == .long_term) {
            g_dirty.store(true, .release);
        }
        const note = switch (target) {
            .long_term => if (use_project)
                std.fmt.allocPrint(ctx.alloc, "Saved to PROJECT long-term memory (<cwd>/.ycode/memory/MEMORY.md), injected in this project's future sessions.", .{}) catch "Saved to project long-term memory."
            else
                std.fmt.allocPrint(ctx.alloc, "Saved to global long-term memory (~/.ycode/memory/MEMORY.md), injected into future sessions.", .{}) catch "Saved to long-term memory.",
            .daily => std.fmt.allocPrint(ctx.alloc, "Added to today's global daily log.", .{}) catch "Added to today's daily log.",
            .scratchpad => std.fmt.allocPrint(ctx.alloc, "Added to the {s}scratchpad.", .{if (use_project) "project " else "global "}) catch "Added to the scratchpad.",
        };
        return .{ .content = note, .is_error = false };
    }
    if (std.ascii.eqlIgnoreCase(action, "read")) {
        const which = tools.getStr(parsed.value, "which") orelse "memory";
        // Read merges the enabled scopes when the caller did not pick one:
        // global first, then the project section (later entries are
        // project-local). useGlobal=false reads only the project store.
        if (want_scope == null and g_project != null and g_use_global and
            (std.ascii.eqlIgnoreCase(which, "memory") or std.ascii.eqlIgnoreCase(which, "long_term")))
        {
            const gv = memory.readView(ctx.alloc, io, paths, which) catch "(global memory is empty)";
            const pv = memory.readView(ctx.alloc, io, &(g_project orelse paths.*), which) catch "";
            const out = std.fmt.allocPrint(ctx.alloc, "{s}\n--- project memory (<cwd>/.ycode/memory/) ---\n{s}", .{ gv, pv }) catch gv;
            return .{ .content = out, .is_error = false };
        }
        if (want_scope == null and !g_use_global and g_project != null) {
            // project-only project (B): default reads hit the project store.
            const view = memory.readView(ctx.alloc, io, &(g_project orelse paths.*), which) catch |e| {
                return fmtErr(ctx.alloc, "read failed", e);
            };
            return .{ .content = view, .is_error = false };
        }
        const view = memory.readView(ctx.alloc, io, scope_paths, which) catch |e| {
            return fmtErr(ctx.alloc, "read failed", e);
        };
        return .{ .content = view, .is_error = false };
    }
    if (std.ascii.eqlIgnoreCase(action, "forget")) {
        const needle = tools.getStr(parsed.value, "needle") orelse
            return errMsg(ctx.alloc, "error: forget needs \"needle\"");
        g_mut_mutex.lockUncancelable(io);
        defer g_mut_mutex.unlock(io);
        const target = if (tools.getStr(parsed.value, "target")) |ts|
            (memory.parseTarget(ts) orelse .long_term)
        else
            .long_term;
        const removed = memory.forgetLines(ctx.alloc, io, scope_paths, target, needle) catch |e| {
            return fmtErr(ctx.alloc, "forget failed", e);
        };
        if (target == .long_term) {
            g_dirty.store(true, .release);
        }
        return .{ .content = removed, .is_error = false };
    }
    if (std.ascii.eqlIgnoreCase(action, "done")) {
        const index: usize = if (tools.getFloat(parsed.value, "index")) |f| @intFromFloat(@max(1, f)) else 0;
        g_mut_mutex.lockUncancelable(io);
        defer g_mut_mutex.unlock(io);
        _ = memory.scratchpadDone(io, scope_paths, index) catch |e| {
            return fmtErr(ctx.alloc, "done failed (bad index?)", e);
        };
        return okMsg(ctx.alloc, "Scratchpad item marked done.");
    }
    return errMsg(ctx.alloc, "error: action must be write|read|forget|done");
}

fn stamp(io: std.Io, alloc: std.mem.Allocator) []u8 {
    const day_opt = memory.today(alloc, io) orelse "-";
    if (std.mem.eql(u8, day_opt, "-")) return @constCast("-");
    const day = day_opt;
    defer alloc.free(day);
    const ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    const secs = @divTrunc(ns, std.time.ns_per_s);
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(0, secs)) };
    const d = es.getDaySeconds();
    return std.fmt.allocPrint(alloc, "{s} {d:0>2}:{d:0>2}:{d:0>2}", .{ day, d.getHoursIntoDay(), d.getMinutesIntoHour(), d.getSecondsIntoMinute() }) catch @constCast("-");
}

fn fmtErr(alloc: std.mem.Allocator, prefix: []const u8, e: anyerror) tools.ToolResult {
    const m = std.fmt.allocPrint(alloc, "error: {s} ({s})", .{ prefix, @errorName(e) }) catch "error";
    return .{ .content = m, .is_error = true };
}

/// Heap-copied statics: tool results move their content into a session
/// message whose deinit frees it unconditionally — a static literal here
/// crashed libmalloc ("pointer being freed was not allocated").
fn okMsg(alloc: std.mem.Allocator, text: []const u8) tools.ToolResult {
    return .{ .content = alloc.dupe(u8, text) catch &.{}, .is_error = false };
}

fn errMsg(alloc: std.mem.Allocator, text: []const u8) tools.ToolResult {
    return .{ .content = alloc.dupe(u8, text) catch &.{}, .is_error = true };
}
