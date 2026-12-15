//! The model-facing `memory` tool (pi-memory's six tools folded into one
//! action-dispatch tool — zpi's schema style, see todo/subagent). Actions:
//!   write  {target: long_term|daily|scratchpad, text}
//!   read   {which: memory|scratchpad|daily|daily_logs}
//!   forget {needle, target?: long_term|scratchpad}  — removed lines returned
//!   done   {index}  — mark the Nth open scratchpad item done
//! Long-term writes return the injection-refresh note (KV-cache semantics).

const std = @import("std");
const tools = @import("registry.zig");
const memory = @import("../core/memory.zig");

const params_json =
    "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"write\",\"read\",\"forget\",\"done\"],\"description\":\"write=append an entry, read=view a file, forget=remove matching lines, done=mark a scratchpad item done\"},\"target\":{\"type\":\"string\",\"enum\":[\"long_term\",\"daily\",\"scratchpad\"],\"description\":\"write/forget destination (write default: long_term)\"},\"text\":{\"type\":\"string\",\"description\":\"write: the entry text (one fact/decision, concise)\"},\"which\":{\"type\":\"string\",\"enum\":[\"memory\",\"scratchpad\",\"daily\",\"daily_logs\"],\"description\":\"read: which file to view\"},\"needle\":{\"type\":\"string\",\"description\":\"forget: remove lines containing this substring\"},\"index\":{\"type\":\"number\",\"description\":\"done: 1-based index of the open scratchpad item\"}},\"required\":[\"action\"]}";

const description_text =
    "Persistent memory across sessions (plain markdown in ~/.pi/agent/memory/). " ++
    "Actions: write {target: long_term|daily|scratchpad, text} — long_term for durable facts/preferences/decisions (injected into every future session's context), daily for a dated log line, scratchpad for a thing-to-fix checklist item; " ++
    "read {which: memory|scratchpad|daily|daily_logs}; " ++
    "forget {needle, target?} — deletes matching lines and returns them (to replace a fact, forget then write the correction); " ++
    "done {index} — mark the Nth open scratchpad item done. Use it when the user says 'remember', states a durable preference, or asks what you remember.";

var g_paths: ?memory.Paths = null;
var g_dirty = std.atomic.Value(bool).init(false);
var g_io: ?std.Io = null;
var g_session: ?*anyopaque = null;
var g_rebuild: ?*const fn (session: *anyopaque, block: []const u8) void = null;
var g_alloc: ?std.mem.Allocator = null;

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

/// Rebuild the system prompt's <memory> block now (long_term write/forget).
fn refreshSystemPrompt() void {
    const session = g_session orelse return;
    const rebuild = g_rebuild orelse return;
    const alloc = g_alloc orelse return;
    const io = g_io orelse return;
    const paths = &(g_paths orelse return);
    if (memory.contextBlock(alloc, io, paths)) |block| {
        defer alloc.free(block);
        rebuild(session, block);
    } else {
        rebuild(session, "");
    }
}

/// Long-term writes dirty the system-prompt snapshot (the caller rebuilds
/// it before the next turn — KV-cache-stable like pi-memory's snapshots).
pub fn consumeDirty() bool {
    return g_dirty.swap(false, .acq_rel);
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
    const paths = &(g_paths orelse
        return errMsg(ctx.alloc, "memory: not installed (no agent dir)"));
    var parsed = tools.parseArgs(args_json, ctx.alloc) orelse
        return errMsg(ctx.alloc, "error: invalid JSON");
    defer parsed.deinit();
    const action = tools.getStr(parsed.value, "action") orelse
        return errMsg(ctx.alloc, "error: missing \"action\"");

    const io = g_io orelse ctx.io;
    if (std.ascii.eqlIgnoreCase(action, "write")) {
        const text = tools.getStr(parsed.value, "text") orelse
            return errMsg(ctx.alloc, "error: write needs \"text\"");
        const target_s = tools.getStr(parsed.value, "target") orelse "long_term";
        const target = memory.parseTarget(target_s) orelse
            return errMsg(ctx.alloc, "error: target must be long_term|daily|scratchpad");
        memory.writeEntry(io, paths, target, text, stamp(io, ctx.alloc)) catch |e| {
            return fmtErr(ctx.alloc, "write failed", e);
        };
        // Long-term write → refresh the system prompt's <memory> block now
        // (KV-cache boundary is this one rebuild; pi snapshot dirty parity).
        if (target == .long_term) {
            g_dirty.store(true, .release);
            refreshSystemPrompt();
        }
        const note: []const u8 = switch (target) {
            .long_term => "Saved to long-term memory. It will be injected into future sessions.",
            .daily => "Added to today's daily log.",
            .scratchpad => "Added to the scratchpad.",
        };
        return okMsg(ctx.alloc, note);
    }
    if (std.ascii.eqlIgnoreCase(action, "read")) {
        const which = tools.getStr(parsed.value, "which") orelse "memory";
        const view = memory.readView(ctx.alloc, io, paths, which) catch |e| {
            return fmtErr(ctx.alloc, "read failed", e);
        };
        return .{ .content = view, .is_error = false };
    }
    if (std.ascii.eqlIgnoreCase(action, "forget")) {
        const needle = tools.getStr(parsed.value, "needle") orelse
            return errMsg(ctx.alloc, "error: forget needs \"needle\"");
        const target = if (tools.getStr(parsed.value, "target")) |ts|
            (memory.parseTarget(ts) orelse .long_term)
        else
            .long_term;
        const removed = memory.forgetLines(ctx.alloc, io, paths, target, needle) catch |e| {
            return fmtErr(ctx.alloc, "forget failed", e);
        };
        if (target == .long_term) {
            g_dirty.store(true, .release);
            refreshSystemPrompt();
        }
        return .{ .content = removed, .is_error = false };
    }
    if (std.ascii.eqlIgnoreCase(action, "done")) {
        const index: usize = if (tools.getFloat(parsed.value, "index")) |f| @intFromFloat(@max(1, f)) else 0;
        _ = memory.scratchpadDone(io, paths, index) catch |e| {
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
