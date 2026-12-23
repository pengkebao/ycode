//! Native subagent tool — the model-facing half of core/subagents.zig.
//!
//! Three execution modes (pi-subagents foreground/background subset):
//!   - foreground {agent, task} — one child, run to completion inside the
//!     call; its final text returns as the tool result.
//!   - parallel {tasks: [{agent, task}, ...]} — up to 4 children run on
//!     threads AT THE SAME TIME (independent providers/registries/sessions;
//!     each child builds its own provider — AnyProvider has shared error
//!     state). All results return together, labeled.
//!   - background {agent, task} + bg_wait {job} — fire-and-collect: the
//!     child runs on a detached thread; the tool returns a job id
//!     immediately, and bg_wait parks until the result lands (pi's
//!     bg_wait semantics; jobs live for the process lifetime).
//!
//! Nesting is rejected — a child session's registry has the subagent tool
//! removed. Background jobs count against the same concurrency budget.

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
    out.appendSlice("Delegate work to focused subagents (fresh context, own toolset). Available agents: ") catch return subagent_description_base;
    for (defs, 0..) |d, i| {
        if (i > 0) out.appendSlice("; ") catch {};
        out.appendSlice(d.name) catch {};
        out.appendSlice(" — ") catch {};
        out.appendSlice(d.description) catch {};
    }
    out.appendSlice(". Modes: foreground {agent, task} (default, one child); parallel {tasks: [{agent, task}, …]} runs up to 4 children AT THE SAME TIME and returns all reports labeled; background {mode: \"background\", agent, task} returns a job id immediately (fire-and-collect) and {mode: \"bg_wait\", job} blocks for the report. Use parallel for independent audits/reviews; the reports come back as this tool's result and your own context stays clean.") catch {};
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

/// One completed subagent run.
const RunOutcome = struct {
    label: []const u8,
    text: []const u8,
    is_error: bool,
};

/// Core: run ONE child session to completion (used by all three modes).
/// Returns the last assistant text (dupe'd into `out_alloc`).
fn runChild(
    host: *agent.Session,
    def: *const subagents.AgentDef,
    task: []const u8,
    ctx: *tools.ExecutionContext,
    out_alloc: std.mem.Allocator,
) RunOutcome {
    const cfg = g_config orelse return .{ .label = def.name, .text = @constCast("no config installed"), .is_error = true };
    var model: *const config.Config.Model = host.model;
    if (def.model) |mid| {
        if (cfg.findModel(mid)) |m| model = m;
    }
    // Per-child provider: AnyProvider carries shared error state, so
    // parallel children must NOT share the host's instance.
    const provider = aiprovider.buildFromModel(ctx.alloc, ctx.io, model) catch
        return .{ .label = def.name, .text = @constCast("cannot build provider"), .is_error = true };
    var child_registry = tools.Registry.init(ctx.alloc);
    tools.registerAll(&child_registry) catch
        return .{ .label = def.name, .text = @constCast("cannot build registry"), .is_error = true };
    _ = child_registry.remove("subagent"); // no nesting
    _ = child_registry.remove("todo");
    if (def.tools.len > 0) {
        outer: for (child_registry.tools.items) |*ct| {
            for (def.tools) |allowed| {
                if (std.mem.eql(u8, allowed, ct.name)) continue :outer;
            }
            ct.active = false;
        }
    }
    const system_prompt = std.fmt.allocPrint(ctx.alloc,
        \\You are "{s}", a focused subagent. Complete the given task using your tools, then report your findings as your final message. Be concise and concrete; include evidence (file paths, line references, exact output) for every claim.
        \\
        \\{s}
    , .{ def.name, def.prompt }) catch return .{ .label = def.name, .text = @constCast("out of memory"), .is_error = true };

    var child = agent.Session.init(ctx.alloc, ctx.io, model, &child_registry, provider, system_prompt) catch
        return .{ .label = def.name, .text = @constCast("cannot start child session"), .is_error = true };
    defer child.deinit();
    child.exec_ctx.environ = ctx.environ;
    child.exec_ctx.cwd = ctx.cwd;
    child.quiet = true;
    if (def.thinking) |tl| child.setThinkingLevel(@enumFromInt(@intFromEnum(tl)));

    child.runPrompt(task) catch |e| {
        const m = std.fmt.allocPrint(out_alloc, "subagent failed: {s}", .{@errorName(e)}) catch "subagent failed";
        return .{ .label = def.name, .text = m, .is_error = true };
    };
    var last_text: ?[]const u8 = null;
    for (child.context.messages.items) |*m| {
        if (m.role != .assistant) continue;
        for (m.blocks.items) |b| switch (b) {
            .text => |txt| last_text = txt,
            else => {},
        };
    }
    const text = last_text orelse "finished without a final report";
    const copy = out_alloc.dupe(u8, text) catch text;
    return .{ .label = def.name, .text = copy, .is_error = false };
}

// ---- background jobs --------------------------------------------------------

const BgJob = struct {
    id: []u8,
    label: []u8,
    done: std.atomic.Value(bool) = .init(false),
    text: ?[]const u8 = null, // set once, before done
    is_error: bool = false,
    thread: ?std.Thread = null,
};

var g_jobs: std.ArrayListUnmanaged(*BgJob) = .empty;
var g_jobs_mutex: std.Io.Mutex = .init;
var g_jobs_next: u32 = 0;

fn bgThread(job: *BgJob, host: *agent.Session, def: subagents.AgentDef, task: []u8, environ: std.process.Environ, cwd: []const u8, io: std.Io) void {
    // A synthetic ExecutionContext for the child (no live output wiring).
    var ctx = tools.ExecutionContext{
        .alloc = host.alloc,
        .io = io,
        .cwd = cwd,
        .environ = environ,
        .registry = host.registry,
    };
    const outcome = runChild(host, &def, task, &ctx, host.alloc);
    job.text = outcome.text;
    job.is_error = outcome.is_error;
    job.done.store(true, .release);
    host.alloc.free(task);
}

/// Fire a background job; returns the job id (caller copies).
fn startBackground(host: *agent.Session, def: *const subagents.AgentDef, task: []const u8, ctx: *tools.ExecutionContext) ?[]u8 {
    const job = host.alloc.create(BgJob) catch return null;
    const id = std.fmt.allocPrint(host.alloc, "bg{d}", .{g_jobs_next}) catch {
        host.alloc.destroy(job);
        return null;
    };
    g_jobs_next += 1;
    job.* = .{ .id = id, .label = host.alloc.dupe(u8, def.name) catch id };
    const task_copy = host.alloc.dupe(u8, task) catch {
        host.alloc.free(id);
        host.alloc.destroy(job);
        return null;
    };
    {
        g_jobs_mutex.lock(host.io) catch {};
        defer g_jobs_mutex.unlock(host.io);
        g_jobs.append(host.alloc, job) catch {
            g_jobs_mutex.unlock(host.io);
            host.alloc.free(id);
            host.alloc.free(job.label);
            host.alloc.destroy(job);
            return null;
        };
    }
    if (std.Thread.spawn(.{}, bgThread, .{ job, host, def.*, task_copy, ctx.environ, ctx.cwd, ctx.io })) |th| {
        job.thread = th;
    } else |_| {
        job.done.store(true, .release);
        job.text = @constCast("failed to spawn the background thread");
        job.is_error = true;
    }
    return id;
}

/// Wait cap for bg_wait: a job that never completes (or a typo'd id that
/// matched nothing) must not park the session's job thread forever — the
/// whole session queue sits behind it. 10 minutes is far beyond any real
/// child turn but still finite.
const BG_WAIT_TIMEOUT_MS: i64 = 10 * 60 * 1000;

fn bgStatus(host: *agent.Session, job_id: []const u8, wait: bool) ?*BgJob {
    g_jobs_mutex.lock(host.io) catch return null;
    defer g_jobs_mutex.unlock(host.io);
    for (g_jobs.items) |j| {
        if (std.mem.eql(u8, j.id, job_id)) {
            if (wait) {
                var waited_ms: i64 = 0;
                while (!j.done.load(.acquire) and waited_ms < BG_WAIT_TIMEOUT_MS) {
                    g_jobs_mutex.unlock(host.io);
                    std.Io.sleep(host.io, std.Io.Duration.fromMilliseconds(10), .real) catch {};
                    waited_ms += 10;
                    g_jobs_mutex.lock(host.io) catch return null;
                }
            }
            return j;
        }
    }
    return null;
}

fn execute(t: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    _ = t;
    const host = g_host orelse
        return errResult(ctx.alloc, "subagent: no host session (internal error)");
    const defs = g_defs orelse
        return errResult(ctx.alloc, "subagent: no agent definitions installed");
    if (defs.len == 0)
        return errResult(ctx.alloc, "subagent: no agents defined. Create ~/.ycode/agents/<name>.md with a frontmatter (name, description, tools, model, thinking) and a system prompt body.");

    var parsed = tools.parseArgs(args_json, ctx.alloc) orelse
        return errResult(ctx.alloc, "error: invalid JSON");
    defer parsed.deinit();
    const obj = parsed.value;

    // Find a definition by name (shared by all modes).
    const findDef = struct {
        fn call(dlist: []subagents.AgentDef, name: []const u8) ?*const subagents.AgentDef {
            for (dlist) |*d| {
                if (std.mem.eql(u8, d.name, name)) return d;
            }
            return null;
        }
    }.call;

    // --- background / bg_wait ------------------------------------------------
    const mode_str = tools.getStr(obj, "mode") orelse "";
    if (std.ascii.eqlIgnoreCase(mode_str, "background")) {
        const agent_name = tools.getStr(obj, "agent") orelse
            return errResult(ctx.alloc, "error: missing \"agent\"");
        const task = tools.getStr(obj, "task") orelse
            return errResult(ctx.alloc, "error: missing \"task\"");
        const def = findDef(defs, agent_name) orelse
            return errResult(ctx.alloc, "error: unknown agent (see the description list)");
        // Concurrency budget: one foreground OR up to 2 background jobs.
        if (g_running.swap(true, .acq_rel))
            return errResult(ctx.alloc, "subagent: another subagent is already running; wait for it (or bg_wait its job)");
        // Release the budget when the job STARTS failing to spawn.
        const id = startBackground(host, def, task, ctx) orelse {
            g_running.store(false, .release);
            return errResult(ctx.alloc, "subagent: cannot start the background job");
        };
        defer g_running.store(false, .release);
        const m = std.fmt.allocPrint(ctx.alloc, "Background job {s} started ({s}). Use subagent {{mode:\"bg_wait\", job:\"{s}\"}} to collect its report.", .{ id, def.name, id }) catch "background job started";
        return .{ .content = m, .is_error = false };
    }
    if (std.ascii.eqlIgnoreCase(mode_str, "bg_wait")) {
        const job_id = tools.getStr(obj, "job") orelse
            return errResult(ctx.alloc, "error: bg_wait needs \"job\"");
        const job = bgStatus(host, job_id, true) orelse
            return errResult(ctx.alloc, "error: unknown job (already collected or never started)");
        const header = std.fmt.allocPrint(ctx.alloc, "[{s} {s}]\n", .{ job.label, job.id }) catch "";
        const body_text = job.text orelse (if (job.done.load(.acquire)) "(no report)" else "(timed out waiting; the job is still running — bg_wait again later)");
        const body = std.fmt.allocPrint(ctx.alloc, "{s}{s}", .{ header, body_text }) catch body_text;
        // 16KB tail cap on the parent's context (same as foreground).
        if (body.len > 16 * 1024) {
            const tail = body[body.len - 16 * 1024 ..];
            const m = std.fmt.allocPrint(ctx.alloc, "…[truncated; kept the tail]\n{s}", .{tail}) catch tail;
            return .{ .content = m, .is_error = job.is_error };
        }
        return .{ .content = body, .is_error = job.is_error };
    }

    // --- parallel ------------------------------------------------------------
    if (obj.object.get("tasks")) |tasks_v| {
        if (tasks_v == .array and tasks_v.array.items.len > 0) {
            const n = @min(tasks_v.array.items.len, 4);
            var specs = std.array_list.Managed(struct { def: *const subagents.AgentDef, task: []const u8 }).init(ctx.alloc);
            defer specs.deinit();
            for (tasks_v.array.items[0..n]) |item| {
                if (item != .object) continue;
                const an = tools.getStr(item, "agent") orelse continue;
                const tk = tools.getStr(item, "task") orelse continue;
                const def = findDef(defs, an) orelse continue;
                specs.append(.{ .def = def, .task = tk }) catch {};
            }
            if (specs.items.len == 0)
                return errResult(ctx.alloc, "error: no valid (agent, task) pairs in \"tasks\"");

            if (specs.items.len == 1) {
                const outcome = runChild(host, specs.items[0].def, specs.items[0].task, ctx, ctx.alloc);
                const m = std.fmt.allocPrint(ctx.alloc, "[{s}]\n{s}", .{ outcome.label, outcome.text }) catch outcome.text;
                return .{ .content = m, .is_error = outcome.is_error };
            }
            // Threads + per-thread arena; results land in a shared arena the
            // tool result owns.
            var results = std.array_list.Managed(RunOutcome).init(ctx.alloc);
            const Threads = std.array_list.Managed(std.Thread);
            var threads = Threads.init(ctx.alloc);
            defer threads.deinit();
            const Wrappers = std.array_list.Managed(*ParallelWrap);
            var wrappers = Wrappers.init(ctx.alloc);
            defer {
                wrappers.deinit();
            }
            for (specs.items) |sp| {
                const w = ctx.alloc.create(ParallelWrap) catch continue;
                w.* = .{ .host = host, .def = sp.def, .task = sp.task, .environ = ctx.environ, .cwd = ctx.cwd, .io = ctx.io, .out_alloc = ctx.alloc };
                wrappers.append(w) catch {
                    ctx.alloc.destroy(w);
                    continue;
                };
                const th = std.Thread.spawn(.{}, parallelMain, .{w}) catch {
                    w.outcome = .{ .label = sp.def.name, .text = @constCast("failed to spawn the worker thread"), .is_error = true };
                    w.join.post(w.io);
                    continue;
                };
                threads.append(th) catch {};
            }
            for (threads.items) |th| th.join();
            // Collect in spec order (wrappers keep their index).
            for (wrappers.items) |w| {
                results.append(w.outcome) catch {};
            }
            var out_m = std.array_list.Managed(u8).init(ctx.alloc);
            var any_err = false;
            for (results.items) |r| {
                if (r.is_error) any_err = true;
                out_m.appendSlice("--- ") catch {};
                out_m.appendSlice(r.label) catch {};
                out_m.appendSlice(" ---\n") catch {};
                out_m.appendSlice(r.text) catch {};
                out_m.appendSlice("\n\n") catch {};
            }
            return .{ .content = out_m.toOwnedSlice() catch "parallel results unavailable", .is_error = any_err };
        }
    }

    // --- foreground (default) ------------------------------------------------
    const agent_name = tools.getStr(obj, "agent") orelse
        return errResult(ctx.alloc, "error: missing \"agent\"");
    const task = tools.getStr(obj, "task") orelse
        return errResult(ctx.alloc, "error: missing \"task\"");
    const def = findDef(defs, agent_name) orelse {
        var names = std.array_list.Managed(u8).init(ctx.alloc);
        for (defs, 0..) |x, i| {
            if (i > 0) names.appendSlice(", ") catch {};
            names.appendSlice(x.name) catch {};
        }
        const m = std.fmt.allocPrint(ctx.alloc, "error: unknown agent \"{s}\". Available: {s}", .{ agent_name, names.items }) catch "error: unknown agent";
        return .{ .content = m, .is_error = true };
    };
    const outcome = runChild(host, def, task, ctx, ctx.alloc);
    const m = std.fmt.allocPrint(ctx.alloc, "[{s}]\n{s}", .{ outcome.label, outcome.text }) catch outcome.text;
    // Truncation guard: the parent's context must not blow up on a verbose
    // child (cap 16KB, tail kept).
    if (m.len > 16 * 1024) {
        const tail = m[m.len - 16 * 1024 ..];
        const tm = std.fmt.allocPrint(ctx.alloc, "…[truncated {d}KB of subagent output; kept the tail]\n{s}", .{ (m.len - 16 * 1024) / 1024, tail }) catch tail;
        return .{ .content = tm, .is_error = outcome.is_error };
    }
    return .{ .content = m, .is_error = outcome.is_error };
}

/// One parallel worker: a self-contained child run on its own thread.
const ParallelWrap = struct {
    host: *agent.Session,
    def: *const subagents.AgentDef,
    task: []const u8,
    environ: std.process.Environ,
    cwd: []const u8,
    io: std.Io,
    out_alloc: std.mem.Allocator,
    join: std.Io.Semaphore = .{},
    outcome: RunOutcome = undefined,
};

fn parallelMain(w: *ParallelWrap) void {
    defer w.join.post(w.io);
    var ctx = tools.ExecutionContext{
        .alloc = w.host.alloc,
        .io = w.io,
        .cwd = w.cwd,
        .environ = w.environ,
        .registry = w.host.registry,
    };
    w.outcome = runChild(w.host, w.def, w.task, &ctx, w.out_alloc);
}

fn errResult(alloc: std.mem.Allocator, msg_text: []const u8) tools.ToolResult {
    const m = alloc.dupe(u8, msg_text) catch msg_text;
    return .{ .content = m, .is_error = true };
}

/// Config for model resolution (installed with install()).
pub var g_config: ?*config.Config = null;
