//! The `codemode` tool (Q2, Scheme A): lets the model run a short JavaScript
//! script that can call other tools via `tools.<name>(args)`.
//!
//! Each call spins up a fresh QuickJS sandbox (cm.Sandbox), exposes every active
//! tool in the session registry as a synchronous host function, runs the script,
//! and returns what the script `return`s / `text()`s. Nested tool results never
//! enter the LLM context directly — only the script's output.
//!
//! Per-run state (the set of callable tools) is allocated for the duration of
//! the call, so two concurrent codemode calls see disjoint state. The sandbox's
//! tool-executor (dispatchTool) resolves the target tool by name in that state.

const std = @import("std");
const tools = @import("registry.zig");
const cm = @import("../js/codemode.zig");
const testing = std.testing;

const DEFAULT_TIMEOUT_MS: u64 = 60_000;
const MAX_TIMEOUT_MS: u64 = 600_000;

pub const params = "{\"type\":\"object\",\"properties\":{\"code\":{\"type\":\"string\",\"description\":\"JavaScript script body. You may call other tools as tools.<name>(args) and get their result back. Use return or text() to produce output.\"},\"timeout\":{\"type\":\"number\",\"description\":\"Wall-clock timeout in milliseconds (default 60000, max 600000)\"}},\"required\":[\"code\"]}";

pub const description = "Execute a JavaScript script that can call other tools. Inside the script, tools.<name>(args) invokes a tool and returns its result. Available globals: tools (object of tool functions), text(value) (append to output), exit() (stop), store(k,v)/load(k) (per-session scratch), console.log, and api(...names) (tool discovery: api() lists every tool with its description, api(\"name\") shows one, names match case/punctuation-insensitively). Return a value or call text() to produce output. Use for multi-tool orchestration, data transformation, and batch operations.";

/// Per-run state: the tools a script may call and the context each runs in.
/// Allocated per codemode call and freed at the end; each cm.Tool's `user`
/// points here.
const RunState = struct {
    reg: *tools.Registry,
    ctx: *tools.ExecutionContext,
    /// Index into reg.tools.items for each exposed tool (parallel to `names`).
    idxs: []const usize,
    /// Exposed tool names (parallel to `idxs`).
    names: []const []const u8,
};

/// Register the codemode tool. It is declared to the model and callable by the
/// model; scripts can reach every other active tool (including codemode itself,
/// for recursion).
pub fn registerCodemode(registry: *tools.Registry) !void {
    try registry.register(.{
        .name = "codemode",
        .description = description,
        .parameters_json = params,
        .execute = executeCodemode,
    });
}

fn executeCodemode(_: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    const alloc = ctx.alloc;
    const reg = ctx.registry orelse
        return .{ .content = alloc.dupe(u8, "error: codemode has no tool registry") catch "", .is_error = true };

    const parsed = tools.parseArgs(args_json, alloc) orelse
        return .{ .content = alloc.dupe(u8, "error: invalid JSON") catch "", .is_error = true };
    defer parsed.deinit();
    const obj = parsed.value;
    const code = tools.getStr(obj, "code") orelse
        return .{ .content = alloc.dupe(u8, "error: missing code") catch "", .is_error = true };
    var timeout_ms: u64 = DEFAULT_TIMEOUT_MS;
    if (tools.getFloat(obj, "timeout")) |t| {
        if (t > 0) timeout_ms = @min(@as(usize, @intFromFloat(t)), MAX_TIMEOUT_MS);
    }

    // Load the store accumulated on this branch so load() sees prior writes and
    // store() mutates that snapshot. "{}" when there is no session store.
    var initial_store: []const u8 = "{}";
    var initial_store_owned = false;
    if (ctx.store_load) |load| {
        const s = load(ctx.store_load_ctx, alloc);
        if (s) |loaded| {
            initial_store = alloc.dupe(u8, loaded) catch "{}";
            initial_store_owned = true;
            alloc.free(@constCast(loaded));
        }
    }

    // Build per-run state: every active tool (including codemode).
    // Build the sandbox: one cm.Tool per script-callable tool. pi's rule:
    // callable = active `direct` tools + every `codemode`/`deferred` tool, minus
    // codemode itself (scripts must not start other scripts — no recursion).
    // rpi-zig has only `direct` tools, so: active tools except codemode.
    var idxs = std.ArrayListUnmanaged(usize).empty;
    var names = std.ArrayListUnmanaged([]const u8).empty;
    {
        var reg_n: usize = 0;
        for (reg.tools.items) |t| {
            const callable = t.active and !std.mem.eql(u8, t.name, "codemode");
            if (callable) {
                idxs.append(alloc, reg_n) catch return .{ .content = alloc.dupe(u8, "error: oom") catch "", .is_error = true };
                const nm = alloc.dupe(u8, t.name) catch return .{ .content = alloc.dupe(u8, "error: oom") catch "", .is_error = true };
                names.append(alloc, nm) catch return .{ .content = alloc.dupe(u8, "error: oom") catch "", .is_error = true };
            }
            reg_n += 1;
        }
    }
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
        idxs.deinit(alloc);
    }

    const state = alloc.create(RunState) catch
        return .{ .content = alloc.dupe(u8, "error: oom") catch "", .is_error = true };
    errdefer alloc.destroy(state);
    state.* = RunState{ .reg = reg, .ctx = ctx, .idxs = idxs.items, .names = names.items };

    // Build the sandbox: one cm.Tool per exposed tool, `user` -> state.
    var sandbox = cm.Sandbox.init(alloc) catch
        return .{ .content = alloc.dupe(u8, "error: sandbox init failed") catch "", .is_error = true };
    var ok = true;
    for (state.names) |nm| {
        const t = cm.Tool{
            .name = nm,
            .description = "",
            .user = @as(?*anyopaque, @ptrFromInt(@intFromPtr(state))),
            .execute = dispatchTool,
            .pre_gate = nestedPreGate,
            .post_call = nestedPostCall,
        };
        sandbox.addTool(t) catch {
            ok = false;
            break;
        };
    }
    if (ok) {
        sandbox.setup() catch {
            ok = false;
        };
    }
    if (!ok) {
        sandbox.deinit();
        alloc.destroy(state);
        return .{ .content = alloc.dupe(u8, "error: sandbox setup failed") catch "", .is_error = true };
    }

    const result = sandbox.run(code, timeout_ms, initial_store) catch |err| {
        sandbox.deinit();
        alloc.destroy(state);
        if (initial_store_owned) alloc.free(initial_store);
        return .{ .content = alloc.dupe(u8, @errorName(err)) catch "", .is_error = true };
    };
    defer sandbox.freeResult(&result);
    defer sandbox.deinit();
    defer alloc.destroy(state);
    defer if (initial_store_owned) alloc.free(initial_store);

    // Persist the store delta (final vs initial) as a codemode-store entry,
    // so later scripts' load() sees these writes on this branch.
    if (result.ok and ctx.store_save != null) {
        var delta = std.ArrayListUnmanaged([]const u8).empty;
        const set_json = storeDelta(alloc, initial_store, result.store, &delta) catch null;
        if (set_json) |s| {
            const save = ctx.store_save.?;
            save(ctx.store_save_ctx, alloc, s, delta.items);
            alloc.free(s);
        }
        for (delta.items) |k| alloc.free(k);
        delta.deinit(alloc);
    }

    // Compose the output: text()/console lines, then the returned value.
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    if (result.output.len > 0) out.appendSlice(result.output) catch {};
    if (result.ret) |ret| {
        if (result.output.len > 0) out.append('\n') catch {};
        out.appendSlice(ret) catch {};
    }
    if (out.items.len == 0) out.appendSlice("(no output)") catch {};

    if (result.ok) {
        return .{ .content = out.toOwnedSlice() catch "", .is_error = false };
    }
    // Failure: surface the error (and any partial output).
    const err_msg: []const u8 = result.err orelse "script failed";
    var final = std.array_list.Managed(u8).init(alloc);
    defer final.deinit();
    if (result.timed_out) {
        const t = std.fmt.allocPrint(alloc, "error: timed out after {d}ms", .{timeout_ms}) catch "error: timed out";
        defer alloc.free(t);
        final.appendSlice(t) catch {};
    } else {
        final.appendSlice("error: ") catch {};
    }
    final.appendSlice(err_msg) catch {};
    return .{ .content = final.toOwnedSlice() catch "", .is_error = true };
}

/// Shared dispatcher: `user` is the per-run *RunState (set as the cm.Tool's
/// user pointer). Resolves the tool by name in the state and invokes it,
/// returning its text content (with an "error: " prefix on failure).
fn dispatchTool(user: ?*anyopaque, name: []const u8, args_json: []const u8, alloc: std.mem.Allocator) cm.ToolExecError![]u8 {
    const state = @as(*RunState, @ptrFromInt(@intFromPtr(user.?)));
    var i: usize = 0;
    while (i < state.names.len) : (i += 1) {
        if (std.mem.eql(u8, state.names[i], name)) break;
    }
    if (i >= state.names.len) return cm.ToolExecError.UnknownTool;
    const idx = state.idxs[i];
    if (idx >= state.reg.tools.items.len) return cm.ToolExecError.UnknownTool;
    const tool = &state.reg.tools.items[idx];

    const res = tool.execute(tool, args_json, state.ctx);
    defer {
        alloc.free(res.content);
        if (res.image_data) |d| alloc.free(d);
        if (res.image_mime) |m| alloc.free(m);
    }
    const prefix: []const u8 = if (res.is_error) "error: " else "";
    const out = alloc.alloc(u8, prefix.len + res.content.len) catch return cm.ToolExecError.OOM;
    std.mem.copyForwards(u8, out[0..prefix.len], prefix);
    std.mem.copyForwards(u8, out[prefix.len..], res.content);
    return out;
}

/// Pre-call gate for nested calls: forwards to the ExecutionContext's
/// `pre_gate` (the session's `pre_tool_call` hook flow) with the context's
/// own closure pointer. No-op when the context has no gate.
fn nestedPreGate(user: ?*anyopaque, name: []const u8, args_json: []const u8, alloc: std.mem.Allocator) ?[]const u8 {
    const state = @as(*RunState, @ptrFromInt(@intFromPtr(user.?)));
    const gate = state.ctx.pre_gate orelse return null;
    return gate(state.ctx.pre_gate_ctx, name, args_json, alloc);
}

/// Observe-only post-call hook for nested calls (`post_tool_call`).
fn nestedPostCall(user: ?*anyopaque, name: []const u8, args_json: []const u8, result: []const u8, is_error: bool, duration_ms: u64) void {
    const state = @as(*RunState, @ptrFromInt(@intFromPtr(user.?)));
    const post = state.ctx.post_call orelse return;
    post(state.ctx.post_call_ctx, name, args_json, result, is_error, duration_ms);
}

/// Compute the store delta between `initial` and `final` (both JSON object
/// strings). Returns an owned compact JSON object string of the keys that were
/// written (new or changed), or null when nothing changed. `deleted` is filled
/// with the owned key names that existed initially but are absent now.
fn storeDelta(alloc: std.mem.Allocator, initial: []const u8, final: []const u8, deleted: *std.ArrayListUnmanaged([]const u8)) !?[]u8 {
    const init_p = std.json.parseFromSlice(std.json.Value, alloc, initial, .{}) catch return null;
    defer init_p.deinit();
    const fin_p = std.json.parseFromSlice(std.json.Value, alloc, final, .{}) catch return null;
    defer fin_p.deinit();
    const init_obj = switch (init_p.value) {
        .object => |o| o,
        else => return null,
    };
    const fin_obj = switch (fin_p.value) {
        .object => |o| o,
        else => return null,
    };

    var set_buf = std.array_list.Managed(u8).init(alloc);
    defer set_buf.deinit();
    var has_set = false;
    var it = fin_obj.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const val_str = std.json.Stringify.valueAlloc(alloc, e.value_ptr.*, .{}) catch continue;
        var changed = false;
        if (init_obj.get(key)) |present| {
            const init_val_str = std.json.Stringify.valueAlloc(alloc, present, .{}) catch {
                alloc.free(val_str);
                return null;
            };
            changed = !std.mem.eql(u8, init_val_str, val_str);
            alloc.free(init_val_str);
        } else {
            changed = true;
        }
        if (changed) {
            if (has_set) set_buf.append(',') catch { alloc.free(val_str); return null; };
            appendJsonKey(&set_buf, key) catch { alloc.free(val_str); return null; };
            set_buf.append(':') catch { alloc.free(val_str); return null; };
            set_buf.appendSlice(val_str) catch { alloc.free(val_str); return null; };
            has_set = true;
        }
        alloc.free(val_str);
    }
    if (!has_set) return null;
    set_buf.insert(0, '{') catch return null;
    set_buf.append('}') catch return null;

    var init_it = init_obj.iterator();
    while (init_it.next()) |e| {
        const key = e.key_ptr.*;
        if (fin_obj.get(key) == null) {
            const k = alloc.dupe(u8, key) catch continue;
            deleted.append(alloc, k) catch {};
        }
    }
    return try set_buf.toOwnedSlice();
}

/// Append `key` as a JSON string (with surrounding quotes and escapes).
fn appendJsonKey(out: *std.array_list.Managed(u8), key: []const u8) !void {
    out.append('"') catch return;
    for (key) |b| {
        switch (b) {
            '"' => { try out.appendSlice("\\\""); },
            '\\' => { try out.appendSlice("\\\\"); },
            '\n' => { try out.appendSlice("\\n"); },
            '\r' => { try out.appendSlice("\\r"); },
            '\t' => { try out.appendSlice("\\t"); },
            else => {
                if (b < 0x20) {
                    const hex = "0123456789abcdef";
                    try out.appendSlice("\\u00");
                    try out.append(hex[(b >> 4) & 0xF]);
                    try out.append(hex[b & 0xF]);
                } else {
                    try out.append(b);
                }
            },
        }
    }
    out.append('"') catch return;
}

// ── tests ───────────────────────────────────────────────────────────

test "storeDelta: new + changed keys, deletion" {
    const alloc = testing.allocator;
    var deleted = std.ArrayListUnmanaged([]const u8).empty;
    const set = try storeDelta(alloc, "{\"a\":1,\"b\":2,\"gone\":9}", "{\"a\":1,\"b\":3,\"c\":\"x\"}", &deleted);
    defer {
        for (deleted.items) |k| alloc.free(k);
        deleted.deinit(alloc);
    }
    defer if (set) |s| alloc.free(s);
    try testing.expectEqualStrings("{\"b\":3,\"c\":\"x\"}", set.?);
    try testing.expectEqual(@as(usize, 1), deleted.items.len);
    try testing.expectEqualStrings("gone", deleted.items[0]);
}

test "storeDelta: no change returns null" {
    const alloc = testing.allocator;
    var deleted = std.ArrayListUnmanaged([]const u8).empty;
    const set = try storeDelta(alloc, "{\"a\":1}", "{\"a\":1}", &deleted);
    defer deleted.deinit(alloc);
    try testing.expect(set == null);
    try testing.expectEqual(@as(usize, 0), deleted.items.len);
}

test "storeDelta: all new from empty" {
    const alloc = testing.allocator;
    var deleted = std.ArrayListUnmanaged([]const u8).empty;
    const set = try storeDelta(alloc, "{}", "{\"k\":42}", &deleted);
    defer deleted.deinit(alloc);
    defer if (set) |s| alloc.free(s);
    try testing.expectEqualStrings("{\"k\":42}", set.?);
}

/// A trivial registry tool for the integration test.
fn echoExec(_: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    const a = ctx.alloc;
    const p = tools.parseArgs(args_json, a) orelse return .{ .content = a.dupe(u8, "bad json") catch "", .is_error = true };
    defer p.deinit();
    const msg = tools.getStr(p.value, "msg") orelse return .{ .content = a.dupe(u8, "no msg") catch "", .is_error = true };
    return .{ .content = a.dupe(u8, msg) catch "", .is_error = false };
}

test "codemode tool: script calls a registry tool" {
    const alloc = testing.allocator;
    var registry = tools.Registry.init(alloc);
    defer registry.deinit();
    try registry.register(.{ .name = "echo", .description = "echo", .parameters_json = "{}", .execute = echoExec });
    try registerCodemode(&registry);

    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = testing.io, .cwd = "/tmp", .registry = &registry };
    const t = registry.find("codemode").?;
    const res = t.execute(t, "{\"code\":\"const r = await tools.echo({ msg: \\\"hi\\\" }); return r;\",\"timeout\":5000}", &ctx);
    defer alloc.free(@constCast(res.content));
    try testing.expect(!res.is_error);
    try testing.expect(std.mem.indexOf(u8, res.content, "hi") != null);
}

test "codemode tool: text() and return compose output" {
    const alloc = testing.allocator;
    var registry = tools.Registry.init(alloc);
    defer registry.deinit();
    try registerCodemode(&registry);
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = testing.io, .cwd = "/tmp", .registry = &registry };
    const t = registry.find("codemode").?;
    const res = t.execute(t, "{\"code\":\"text(\\\"hello\\\"); return 42;\"}", &ctx);
    defer alloc.free(@constCast(res.content));
    try testing.expect(!res.is_error);
    try testing.expect(std.mem.indexOf(u8, res.content, "hello") != null);
    try testing.expect(std.mem.indexOf(u8, res.content, "42") != null);
}

const hookState = struct {
    pre_calls: usize = 0,
    post_calls: usize = 0,
    last_post_ok: bool = false,
    block_on: ?[]const u8 = "bash",
};

fn testPostCall(user: ?*anyopaque, name: []const u8, args_json: []const u8, result: []const u8, is_error: bool, duration_ms: u64) void {
    _ = name;
    _ = args_json;
    _ = result;
    _ = duration_ms;
    const st = @as(*hookState, @ptrFromInt(@intFromPtr(user.?)));
    st.post_calls += 1;
    st.last_post_ok = !is_error;
}

fn testPreGate(user: ?*anyopaque, name: []const u8, args_json: []const u8, alloc: std.mem.Allocator) ?[]const u8 {
    _ = args_json;
    const st = @as(*hookState, @ptrFromInt(@intFromPtr(user.?)));
    st.pre_calls += 1;
    if (st.block_on) |b| {
        if (std.mem.eql(u8, b, name)) return std.fmt.allocPrint(alloc, "nested: {s} blocked by hook", .{name}) catch "blocked";
    }
    return null;
}

test "codemode tool: nested pre_gate blocks a tool" {
    const alloc = testing.allocator;
    var registry = tools.Registry.init(alloc);
    defer registry.deinit();
    try registry.register(.{ .name = "echo", .description = "echo", .parameters_json = "{}", .execute = echoExec });
    try registerCodemode(&registry);
    var st = hookState{ .block_on = "echo" };
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = testing.io, .cwd = "/tmp", .registry = &registry, .pre_gate = testPreGate, .pre_gate_ctx = &st };
    const t = registry.find("codemode").?;
    const arg_json = "{\"code\":\"try { await tools.echo({ msg: \\\"hi\\\" }); } catch (e) { return String(e); }\"}";
    const res = t.execute(t, arg_json, &ctx);
    defer alloc.free(@constCast(res.content));
    try testing.expect(st.pre_calls == 1);
    try testing.expect(!res.is_error);
    try testing.expect(std.mem.indexOf(u8, res.content, "blocked by hook") != null or std.mem.indexOf(u8, res.content, "blocked") != null);
}

test "codemode tool: nested post_call observes success" {
    const alloc = testing.allocator;
    var registry = tools.Registry.init(alloc);
    defer registry.deinit();
    try registry.register(.{ .name = "echo", .description = "echo", .parameters_json = "{}", .execute = echoExec });
    try registerCodemode(&registry);
    var st = hookState{ .block_on = null };
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = testing.io, .cwd = "/tmp", .registry = &registry, .post_call = testPostCall, .post_call_ctx = &st };
    const t = registry.find("codemode").?;
    const arg_json2 = "{\"code\":\"const r = await tools.echo({ msg: \\\"ok\\\" }); return r;\"}";
    const res = t.execute(t, arg_json2, &ctx);
    defer alloc.free(@constCast(res.content));
    try testing.expect(!res.is_error);
    try testing.expect(st.post_calls == 1);
    try testing.expect(st.last_post_ok);
}

test "codemode tool: missing code is an error" {
    const alloc = testing.allocator;
    var registry = tools.Registry.init(alloc);
    defer registry.deinit();
    try registerCodemode(&registry);
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = testing.io, .cwd = "/tmp", .registry = &registry };
    const t = registry.find("codemode").?;
    const res = t.execute(t, "{}", &ctx);
    defer alloc.free(@constCast(res.content));
    try testing.expect(res.is_error);
    try testing.expect(std.mem.indexOf(u8, res.content, "missing code") != null);
}
