//! Native subagent tool — the model-facing half of core/subagents.zig.
//!
//! Runs a child Session to completion inside the tool call (foreground,
//! pi-subagents subset): the child gets the agent definition's system
//! prompt + tool allowlist + optional model/thinking override, an empty
//! context, and the caller's task as the first user message. Its final
//! assistant text comes back as the tool result.
//!
//! NOT re-entrant by design: one subagent at a time (the mutex serializes;
//! a second concurrent call returns a busy error). Nesting is rejected —
//! a child session's registry has the subagent tool removed.

const std = @import("std");
const tools = @import("registry.zig");
const agent = @import("../core/agent.zig");
const config = @import("../core/config.zig");
const subagents = @import("../core/subagents.zig");
const aiprovider = @import("../ai/provider.zig");

const params_json =
    "{\"type\":\"object\",\"properties\":{\"agent\":{\"type\":\"string\",\"description\":\"Agent name to run (see description list)\"},\"task\":{\"type\":\"string\",\"description\":\"The task for the subagent — be specific about what to inspect and what to report\"}},\"required\":[\"agent\",\"task\"]}";

/// The parent session, installed by main.zig (weak pointer; the tool runs
/// on the session's own worker thread so no extra locking is needed for
/// the pointer itself).
pub var g_host: ?*agent.Session = null;
pub var g_defs: ?[]subagents.AgentDef = null;

/// Set when a child is running; rejects concurrent subagent calls.
var g_running = std.atomic.Value(bool).init(false);

pub fn install(host: *agent.Session, defs: []subagents.AgentDef, cfg: *config.Config) void {
    g_host = host;
    g_defs = defs;
    g_config = cfg;
    // Refresh the schema description with the discovered agent names so
    // the model sees "Available agents: ..." without a second round-trip.
    for (host.registry.tools.items) |*t| {
        if (std.mem.eql(u8, t.name, "subagent")) t.description = description(host.alloc);
    }
}

/// The tool description is built with the discovered agent names so the
/// model knows what it can call (pi-subagents lists agents in the schema).
pub fn description(alloc: std.mem.Allocator) []const u8 {
    const defs = g_defs orelse return subagent_description_base;
    if (defs.len == 0) return subagent_description_base;
    var out = std.array_list.Managed(u8).init(alloc);
    out.appendSlice("Delegate a task to a focused subagent (fresh context, own toolset). Available agents: ") catch return subagent_description_base;
    for (defs, 0..) |d, i| {
        if (i > 0) out.appendSlice("; ") catch {};
        out.appendSlice(d.name) catch {};
        out.appendSlice(" — ") catch {};
        out.appendSlice(d.description) catch {};
    }
    out.appendSlice(". The subagent's final report comes back as this tool's result; your own context stays clean.") catch {};
    return out.toOwnedSlice() catch subagent_description_base;
}

const subagent_description_base = "Delegate a task to a focused subagent with a fresh context window and its own toolset; its final report comes back as this tool's result.";

pub fn tool() tools.Tool {
    return .{
        .name = "subagent",
        .description = subagent_description_base,
        .parameters_json = params_json,
        .execute = execute,
    };
}

/// registry.registerAll entry: appends the tool. The description is
/// refreshed with the discovered agent names by install() (called after
/// tools.registerAll in main.zig — the Registry entry's description field
/// is updated in place).
pub fn register(registry: *tools.Registry) !void {
    try registry.register(tool());
}

fn execute(t: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    _ = t;
    const host = g_host orelse
        return errResult(ctx.alloc, "subagent: no host session (internal error)");
    const defs = g_defs orelse
        return errResult(ctx.alloc, "subagent: no agent definitions installed");
    if (defs.len == 0)
        return errResult(ctx.alloc, "subagent: no agents defined. Create ~/.pi/agent/agents/<name>.md with a frontmatter (name, description, tools, model, thinking) and a system prompt body.");

    if (g_running.swap(true, .acq_rel))
        return errResult(ctx.alloc, "subagent: another subagent is already running; wait for it to finish");
    defer g_running.store(false, .release);

    // Parse args.
    var parsed = tools.parseArgs(args_json, ctx.alloc) orelse
        return errResult(ctx.alloc, "error: invalid JSON");
    defer parsed.deinit();
    const agent_name = tools.getStr(parsed.value, "agent") orelse
        return errResult(ctx.alloc, "error: missing \"agent\"");
    const task = tools.getStr(parsed.value, "task") orelse
        return errResult(ctx.alloc, "error: missing \"task\"");

    // Find the definition.
    var dd: ?*const subagents.AgentDef = null;
    for (defs) |*d| {
        if (std.mem.eql(u8, d.name, agent_name)) dd = d;
    }
    const def_final = dd orelse {
        var names = std.array_list.Managed(u8).init(ctx.alloc);
        for (defs, 0..) |x, i| {
            if (i > 0) names.appendSlice(", ") catch {};
            names.appendSlice(x.name) catch {};
        }
        const m = std.fmt.allocPrint(ctx.alloc, "error: unknown agent \"{s}\". Available: {s}", .{ agent_name, names.items }) catch "error: unknown agent";
        return .{ .content = m, .is_error = true };
    };

    // Model: the definition may override (resolve by id in the parent's
    // config catalog; fall back to the parent's model when unknown).
    const cfg = g_config orelse return errResult(ctx.alloc, "subagent: no config installed");
    var model: *const config.Config.Model = host.model;
    if (def_final.model) |mid| {
        if (cfg.findModel(mid)) |m| model = m;
    }
    const provider = aiprovider.buildFromModel(ctx.alloc, ctx.io, model) catch
        return errResult(ctx.alloc, "subagent: cannot build provider for the agent's model");

    // Child registry: parent's tools minus subagent itself (no nesting),
    // minus tools the definition excludes. Registry entries are flat —
    // build a fresh Registry and re-register, then flip `active` per the
    // allowlist (inactive tools are neither declared nor executable).
    var child_registry = tools.Registry.init(ctx.alloc);
    tools.registerAll(&child_registry) catch
        return errResult(ctx.alloc, "subagent: cannot build the child tool registry");
    // Drop the subagent tool (no nesting) and command tools (they need
    // host wiring the child does not have).
    _ = child_registry.remove("subagent");
    _ = child_registry.remove("todo");
    if (def_final.tools.len > 0) {
        // Allowlist mode: everything not listed goes inactive.
        outer: for (child_registry.tools.items) |*ct| {
            for (def_final.tools) |allowed| {
                if (std.mem.eql(u8, allowed, ct.name)) continue :outer;
            }
            ct.active = false;
        }
    }

    // System prompt: the definition's body + a minimal shared preamble
    // (the child is a focused worker, not a general assistant).
    const system_prompt = std.fmt.allocPrint(ctx.alloc,
        \\You are "{s}", a focused subagent. Complete the given task using your tools, then report your findings as your final message. Be concise and concrete; include evidence (file paths, line references, exact output) for every claim.
        \\
        \\{s}
    , .{ def_final.name, def_final.prompt }) catch return errResult(ctx.alloc, "out of memory");

    var child = agent.Session.init(ctx.alloc, ctx.io, model, &child_registry, provider, system_prompt) catch
        return errResult(ctx.alloc, "subagent: cannot start the child session");
    defer child.deinit();
    child.exec_ctx.environ = ctx.environ;
    child.exec_ctx.cwd = ctx.cwd;
    child.quiet = true; // no streamed echo; the result rides the tool result
    if (def_final.thinking) |tl| child.setThinkingLevel(@enumFromInt(@intFromEnum(tl)));

    // Live progress: one line when the child starts producing tool calls
    // (the parent's transcript shows the subagent tool block; output events
    // stream into it via on_output — the default LiveToolCtx wiring in
    // execTool handles that already, so nothing extra here).

    child.runPrompt(task) catch |e| {
        const m = std.fmt.allocPrint(ctx.alloc, "subagent failed: {s}", .{@errorName(e)}) catch "subagent failed";
        return .{ .content = m, .is_error = true };
    };

    // Extract the last assistant text.
    var last_text: ?[]const u8 = null;
    for (child.context.messages.items) |*m| {
        if (m.role != .assistant) continue;
        for (m.blocks.items) |b| switch (b) {
            .text => |txt| last_text = txt,
            else => {},
        };
    }
    const text = last_text orelse
        return errResult(ctx.alloc, "subagent finished without a final report");

    const prefix = std.fmt.allocPrint(ctx.alloc, "[{s}]\n", .{def_final.name}) catch "[subagent]\n";
    const body_copy = ctx.alloc.dupe(u8, text) catch text;
    const out = std.fmt.allocPrint(ctx.alloc, "{s}{s}", .{ prefix, body_copy }) catch body_copy;
    // Truncation guard: the parent's context must not blow up on a verbose
    // child (cap 16KB, tail kept — same shape as other tool results).
    if (out.len > 16 * 1024) {
        const tail = out[out.len - 16 * 1024 ..];
        const m = std.fmt.allocPrint(ctx.alloc, "…[truncated {d}KB of subagent output; kept the tail]\n{s}", .{ (out.len - 16 * 1024) / 1024, tail }) catch tail;
        return .{ .content = m, .is_error = false };
    }
    return .{ .content = out, .is_error = false };
}

fn errResult(alloc: std.mem.Allocator, msg_text: []const u8) tools.ToolResult {
    const m = alloc.dupe(u8, msg_text) catch msg_text;
    return .{ .content = m, .is_error = true };
}

/// Config for model resolution (installed with install()).
pub var g_config: ?*config.Config = null;
