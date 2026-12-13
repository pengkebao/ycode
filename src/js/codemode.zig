//! Q2 — codemode: a sandboxed JavaScript tool.
//!
//! The model writes the raw body of an async function. Inside it, `tools.<name>`
//! calls other tools (synchronously — rpi-zig runs QuickJS natively, not as WASM
//! in a worker, so there is no async bridge). Only what the script `return`s or
//! `text()`s comes back to the model; nested tool results never enter the LLM
//! context. Mirrors pi's `codemode` tool (pi-coding-agent/extensions/codemode).
//!
//! Sandbox globals: `tools`, `ALL_TOOLS`, `text(v)`, `image(v)`, `exit()`,
//! `console.*`, `store(k,v)` / `load(k)`.
const std = @import("std");
const testing = std.testing;

// ---- C ABI (zpi_codemode.c + quickjs.h) -----------------------------------
const JSRuntime = opaque {};
const JSContext = opaque {};
const JSValue = u64;
const InterruptCb = *const fn (?*const JSRuntime, ?*anyopaque) callconv(.c) c_int;
const ToolFn = *const fn (?*JSContext, JSValue, c_int, ?*JSValue, c_int, ?*JSValue) callconv(.c) JSValue;
const GenericFn = *const fn (?*JSContext, JSValue, c_int, ?*JSValue) callconv(.c) JSValue;

pub extern "c" fn JS_NewRuntime() ?*JSRuntime;
pub extern "c" fn JS_FreeRuntime(rt: ?*JSRuntime) void;
pub extern "c" fn JS_NewContext(rt: ?*JSRuntime) ?*JSContext;
pub extern "c" fn JS_FreeContext(ctx: ?*JSContext) void;
pub extern "c" fn JS_Eval(ctx: ?*JSContext, input: [*]const u8, input_len: usize, filename: [*:0]const u8, eval_flags: c_int) JSValue;
pub extern "c" fn JS_GetGlobalObject(ctx: ?*JSContext) JSValue;
pub extern "c" fn JS_SetPropertyStr(ctx: ?*JSContext, this_obj: JSValue, prop: [*:0]const u8, v: JSValue) c_int;
pub extern "c" fn JS_GetContextOpaque(ctx: ?*JSContext) ?*anyopaque;
pub extern "c" fn JS_SetContextOpaque(ctx: ?*JSContext, opq: ?*anyopaque) void;
pub extern "c" fn JS_GetException(ctx: ?*JSContext) JSValue;
pub extern "c" fn JS_NewObject(ctx: ?*JSContext) JSValue;
pub extern "c" fn JS_GetPropertyStr(ctx: ?*JSContext, this_obj: JSValue, prop: [*:0]const u8) JSValue;
pub extern "c" fn JS_ExecutePendingJob(rt: ?*JSRuntime, pctx: ?*?*JSContext) c_int;
pub extern "c" fn JS_PromiseResult(ctx: ?*JSContext, promise: JSValue) JSValue;
pub extern "c" fn JS_SetMemoryLimit(rt: ?*JSRuntime, limit: usize) void;
pub extern "c" fn JS_SetInterruptHandler(rt: ?*JSRuntime, cb: ?InterruptCb, data: ?*anyopaque) void;
pub extern "c" fn zpi_js_free_value(ctx: ?*JSContext, v: JSValue) void;
pub extern "c" fn zpi_js_is_exception(v: JSValue) c_int;
pub extern "c" fn zpi_js_is_promise(ctx: ?*JSContext, v: JSValue) c_int;
pub extern "c" fn zpi_js_promise_state(ctx: ?*JSContext, v: JSValue) c_int;
pub extern "c" fn zpi_js_is_undefined(v: JSValue) c_int;
pub extern "c" fn zpi_js_to_cstring(ctx: ?*JSContext, v: JSValue) [*c]const u8;
pub extern "c" fn JS_FreeCString(ctx: ?*JSContext, str: [*c]const u8) void;
pub extern "c" fn JS_JSONStringify(ctx: ?*JSContext, obj: JSValue, replacer: JSValue, space0: JSValue) JSValue;

// zpi_codemode.c trampolines + helpers.
extern "c" fn zpi_cm_tool_fn(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue, magic: c_int, func_data: ?*JSValue) JSValue;
extern "c" fn zpi_cm_text_fn(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
extern "c" fn zpi_cm_console_fn(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
extern "c" fn zpi_cm_image_fn(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
extern "c" fn zpi_cm_exit_fn(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
extern "c" fn zpi_cm_store_fn(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
extern "c" fn zpi_cm_load_fn(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
extern "c" fn zpi_cm_api_fn(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
extern "c" fn zpi_cm_models_call(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue, magic: c_int, func_data: ?*JSValue) JSValue;
extern "c" var zpi_cm_models_executor: ?*const fn (method: [*:0]const u8, args_json: [*:0]const u8) ?[*:0]u8;
extern "c" var zpi_cm_api_names: [512][128]u8;
extern "c" var zpi_cm_api_descs: [512][512]u8;
extern "c" var zpi_cm_api_count: c_int;
// Case/punctuation-insensitive tool fallback (JS Proxy get-trap target).
// For unknown properties, records the raw name and returns a JS function
// (args) => Promise<result> that executes the tool after a normalized
// lookup in toolExecutor.
extern "c" fn zpi_cm_proxy_get(ctx: ?*JSContext, this_val: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
extern "c" fn zpi_cm_new_cfunction(ctx: ?*JSContext, func: ?GenericFn, name: [*:0]const u8, length: c_int) JSValue;
extern "c" fn zpi_cm_new_cfunction_magic(ctx: ?*JSContext, func: ?ToolFn, name: [*:0]const u8, length: c_int, magic: c_int) JSValue;
extern "c" fn zpi_cm_out_reset(buf: [*]u8, cap: usize) void;
extern "c" fn zpi_cm_out_length() usize;
extern "c" fn zpi_cm_store_reset(buf: [*]u8, cap: usize, init: [*:0]const u8) void;
extern "c" fn zpi_cm_store_get() [*:0]const u8;
extern "c" fn zpi_cm_set_abort(b: c_int) void;
extern "c" fn zpi_cm_interrupt(rt: ?*const JSRuntime, opq: ?*anyopaque) c_int;
extern "c" fn zpi_cm_deadline_ms(d: u64) void;
extern "c" fn zpi_cm_tool_set_error(msg: [*:0]const u8) void;
extern "c" fn zpi_cm_tool_clear_error() void;
extern "c" fn zpi_cm_clock_ms() u64;
// Globals owned by zpi_codemode.c.
extern "c" var zpi_cm_tool_names: [512]?[*:0]const u8;
extern "c" var zpi_cm_tool_count: c_int;
extern "c" var zpi_cm_executor: ?*const fn (name: [*:0]const u8, args_json: [*:0]const u8, user: ?*anyopaque) ?[*:0]u8;

const JSEvalTypeGlobal: c_int = 0;
const EXIT_SENTINEL = "__zpi_cm_exit__";

pub const Result = struct {
    /// The script's output (text() + console + returned value), for the model.
    output: []u8,
    /// The script's `return` value, rendered (null when undefined).
    ret: ?[]u8,
    ok: bool,
    /// Error text when !ok (null on success).
    err: ?[]u8,
    /// Wall time in ms.
    duration_ms: u64,
    /// True when the run was cut off by the wall-clock deadline.
    timed_out: bool = false,
    /// The store after the run (JSON object string), for persistence.
    store: []u8,
};

pub const Error = error{
    InitFailed,
    ScriptError,
    ToolError,
    OutOfMemory,
};

/// One tool the script may call as `tools.<name>`.
pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// Per-tool context pointer, passed to `execute` as its first argument.
    /// Lets a shared dispatcher reach per-tool state (e.g. the agent's
    /// codemode tool points this at the registry Tool + ExecutionContext).
    user: ?*anyopaque = null,
    /// Runs the tool synchronously; returns the tool's text content (owned by
    /// `alloc`). On failure, returns an error (the runner rejects the call).
    execute: *const fn (user: ?*anyopaque, name: []const u8, args_json: []const u8, alloc: std.mem.Allocator) ToolExecError![]u8,
    /// Optional pre-call gate (tool pipeline hooks, mirroring the agent's
    /// `pre_tool_call`). Return a reason to reject the call before it runs;
    /// the sandbox rejects with that text. `user` is this Tool's `user`
    /// pointer.
    pre_gate: ?*const fn (user: ?*anyopaque, name: []const u8, args_json: []const u8, alloc: std.mem.Allocator) ?[]const u8 = null,
    /// Optional observe-only post-call callback (mirrors `post_tool_call`).
    /// `result` is the tool output or the error name; `is_error` matches.
    post_call: ?*const fn (user: ?*anyopaque, name: []const u8, args_json: []const u8, result: []const u8, is_error: bool, duration_ms: u64) void = null,
};


pub const ToolExecError = error{
    ToolFailed,
    UnknownTool,
    OOM,
};

pub const Sandbox = struct {
    rt: ?*JSRuntime,
    ctx: ?*JSContext,
    alloc: std.mem.Allocator,
    out_buf: []u8,
    store_buf: []u8,
    name_buf: []u8,
    tools: std.ArrayListUnmanaged(Tool),
    /// Install a `models` global (the 5 models.* methods) during setup().
    /// The executor is set by the caller via `setModelsExecutor` before run().
    has_models: bool = false,

    pub const OUT_CAP: usize = 16 * 1024 * 1024;
    pub const STORE_CAP: usize = 1 * 1024 * 1024;
    pub const NAME_CAP: usize = 512 * 64;
    pub const MEMORY_LIMIT: usize = 256 * 1024 * 1024;

    pub fn init(alloc: std.mem.Allocator) Error!Sandbox {
        const rt = JS_NewRuntime() orelse return Error.InitFailed;
        const ctx = JS_NewContext(rt) orelse {
            JS_FreeRuntime(rt);
            return Error.InitFailed;
        };
        JS_SetMemoryLimit(rt, MEMORY_LIMIT);
        JS_SetInterruptHandler(rt, &zpi_cm_interrupt, null);
        return Sandbox{
            .rt = rt,
            .ctx = ctx,
            .alloc = alloc,
            .out_buf = try alloc.alloc(u8, OUT_CAP),
            .store_buf = try alloc.alloc(u8, STORE_CAP),
            .name_buf = try alloc.alloc(u8, NAME_CAP),
            .tools = .empty,
        };
    }

    pub fn deinit(self: *Sandbox) void {
        for (self.tools.items) |t| {
            self.alloc.free(t.name);
            self.alloc.free(t.description);
        }
        self.tools.deinit(self.alloc);
        JS_FreeContext(self.ctx);
        JS_FreeRuntime(self.rt);
        self.alloc.free(self.out_buf);
        self.alloc.free(self.store_buf);
        self.alloc.free(self.name_buf);
    }

    /// Free the slices a Result owns.
    pub fn freeResult(self: *Sandbox, r: *const Result) void {
        self.alloc.free(r.output);
        if (r.ret) |ret| self.alloc.free(ret);
        if (r.err) |err| self.alloc.free(err);
        self.alloc.free(r.store);
    }

    /// Register a tool the script can call as `tools.<name>`.
    /// Register a tool the script can call as `tools.<name>`. The sandbox
    /// takes a copy of `name` (and `description`) so the caller may pass
    /// static or heap strings.
    pub fn addTool(self: *Sandbox, tool: Tool) !void {
        const name = try self.alloc.dupe(u8, tool.name);
        const desc = try self.alloc.dupe(u8, tool.description);
        errdefer {
            self.alloc.free(name);
            self.alloc.free(desc);
        }
        try self.tools.append(self.alloc, .{
            .name = name,
            .description = desc,
            .user = tool.user,
            .execute = tool.execute,
            .pre_gate = tool.pre_gate,
            .post_call = tool.post_call,
        });
    }


    /// Install the sandbox globals (tools object + helpers) into the context.
    /// Call once after addTool() and before run().
    pub fn setup(self: *Sandbox) Error!void {
        const ctx = self.ctx.?;
        const alloc = self.alloc;

        // tools object: one C function per tool (magic = index).
        const tools_obj = JS_GetGlobalObject(ctx);
        const t = JS_NewObject(ctx);
        for (self.tools.items, 0..) |tool, i| {
            const n = try self.nul(alloc, tool.name);
            const cfn = zpi_cm_new_cfunction_magic(ctx, &zpi_cm_tool_fn, @as([*:0]const u8, @ptrCast(n.ptr)), 1, @intCast(i));
            if (zpi_js_is_exception(cfn) != 0) {
                zpi_js_free_value(ctx, cfn);
                zpi_js_free_value(ctx, t);
                zpi_js_free_value(ctx, tools_obj);
                return Error.ScriptError;
            }
            _ = JS_SetPropertyStr(ctx, t, @as([*:0]const u8, @ptrCast(n.ptr)), cfn); // steals cfn
            alloc.free(n);
        }
        _ = JS_SetPropertyStr(ctx, tools_obj, "tools".ptr, t); // steals t

        // Wrap `tools` in a JS Proxy so unknown property lookups fall back
        // to case/punctuation-insensitive tool resolution (pi behavior):
        // `tools.ECHO` resolves to the registered `echo`.
        const proxy_fn = zpi_cm_new_cfunction(ctx, &zpi_cm_proxy_get, "zpi_cm_proxy_get".ptr, 2);
        _ = JS_SetPropertyStr(ctx, tools_obj, "zpi_cm_proxy_get".ptr, proxy_fn);
        const proxy_src = "tools = new Proxy(tools, { get: (t, p) => zpi_cm_proxy_get(t, p) });";
        const pv = JS_Eval(ctx, proxy_src.ptr, proxy_src.len, "<proxy>".ptr, JSEvalTypeGlobal);
        if (zpi_js_is_exception(pv) != 0) {
            zpi_js_free_value(ctx, pv);
            zpi_js_free_value(ctx, tools_obj);
            return Error.ScriptError;
        }
        zpi_js_free_value(ctx, pv);

        self.bind();

        // Helper functions.
        const helpers = comptime [_][]const u8{
            "text",
            "image",
            "exit",
            "store",
            "load",
            "api",
        };
        for (helpers) |h| {
            const cfn = zpi_cm_new_cfunction(ctx, self.helperPtr(h), @as([*:0]const u8, @ptrCast(h.ptr)), 1);
            _ = JS_SetPropertyStr(ctx, tools_obj, @as([*:0]const u8, @ptrCast(h.ptr)), cfn);
        }
        // console.log / info / warn / error / debug -> zpi_cm_console_fn.
        const console_obj = JS_NewObject(ctx);
        const console_methods = comptime [5][]const u8{ "log", "info", "warn", "error", "debug" };
        for (console_methods) |m| {
            const n = try self.nul(alloc, m);
            const cfn = zpi_cm_new_cfunction(ctx, &zpi_cm_console_fn, @as([*:0]const u8, @ptrCast(n.ptr)), 1);
            _ = JS_SetPropertyStr(ctx, console_obj, @as([*:0]const u8, @ptrCast(n.ptr)), cfn);
            alloc.free(n);
        }
        _ = JS_SetPropertyStr(ctx, tools_obj, "console".ptr, console_obj);

        // models.* global (Q2 tail): the 5 methods are C functions that route
        // through zpi_cm_models_call with a distinct magic (method index).
        if (self.has_models) {
            const models_obj = JS_NewObject(ctx);
            const mnames = comptime [_][]const u8{
                "getModelsOfType",
                "getAvailableOfType",
                "getModelOfType",
                "classify",
                "generateImages",
            };
            for (mnames, 0..) |mn, i| {
                const cfn = zpi_cm_new_cfunction_magic(ctx, &zpi_cm_models_call, @as([*:0]const u8, @ptrCast(mn.ptr)), 3, @as(c_int, @intCast(i)));
                if (zpi_js_is_exception(cfn) != 0) {
                    zpi_js_free_value(ctx, cfn);
                    zpi_js_free_value(ctx, models_obj);
                    zpi_js_free_value(ctx, tools_obj);
                    return Error.ScriptError;
                }
                _ = JS_SetPropertyStr(ctx, models_obj, @as([*:0]const u8, @ptrCast(mn.ptr)), cfn); // steals cfn
            }
            _ = JS_SetPropertyStr(ctx, tools_obj, "models".ptr, models_obj); // steals models_obj
        }
        zpi_js_free_value(ctx, tools_obj);
    }

    /// Enable the `models` global and point the C models executor at `exec`
    /// (a callconv(.c) closure that resolves against the session's model
    /// registry). The executor is installed at run() time (with the sandbox
    /// bound) so the C side can reach per-run state.
    pub fn setModelsExecutor(self: *Sandbox, exec: ?*const fn (method: [*:0]const u8, args_json: [*:0]const u8) ?[*:0]u8) void {
        self.has_models = exec != null;
        zpi_cm_models_executor = exec;
    }

    /// Copy tool names into name_buf (NUL-terminated) and point the C name
    /// table at them.
    fn publishNames(self: *Sandbox) Error!void {
        var off: usize = 0;
        var n: usize = 0;
        while (n < self.tools.items.len and n < 512) : (n += 1) {
            const name = self.tools.items[n].name;
            if (off + name.len + 1 > self.name_buf.len) break;
            std.mem.copyForwards(u8, self.name_buf[off..], name);
            self.name_buf[off + name.len] = 0;
            zpi_cm_tool_names[n] = @as([*:0]const u8, @ptrCast(self.name_buf[off..].ptr));
            off += name.len + 1;
        }
        zpi_cm_tool_count = @intCast(n);
    }

    fn helperPtr(self: *Sandbox, name: []const u8) GenericFn {
        _ = self;
        if (std.mem.eql(u8, name, "text")) return &zpi_cm_text_fn;
        if (std.mem.eql(u8, name, "image")) return &zpi_cm_image_fn;
        if (std.mem.eql(u8, name, "exit")) return &zpi_cm_exit_fn;
        if (std.mem.eql(u8, name, "store")) return &zpi_cm_store_fn;
        if (std.mem.eql(u8, name, "api")) return &zpi_cm_api_fn;
        return &zpi_cm_load_fn;
    }

    /// C callback: (name, args_json, user) -> malloc'd JSON string, or null on
    /// error (message via zpi_cm_tool_set_error). Runs synchronously on the VM
    /// thread. `user` is the sandbox (set via the context opaque pointer).
    fn toolExecutor(name: [*:0]const u8, args_json: [*:0]const u8, user: ?*anyopaque) callconv(.c) ?[*:0]u8 {
        const s = @as(*Sandbox, @ptrFromInt(@intFromPtr(user.?)));
        const alloc = s.alloc;
        zpi_cm_tool_clear_error();
        const nm = cstr(name);
        const a = cstr(args_json);
        // Discovery: `api(...)` is routed here as a pseudo-tool. Args are a
        // JSON array of names (empty = list everything). Answer is a JSON
        // array of {name, description}.
        if (std.mem.eql(u8, nm, "__api__")) {
            apiAnswer(s, a) catch {
                zpi_cm_tool_set_error("api() failed");
                return null;
            };
            // The C api_fn ignores the returned string (it builds the JS
            // array from zpi_cm_api_*), but it frees it — hand back a real
            // C-allocated string.
            const dummy = std.heap.c_allocator.alloc(u8, 3) catch return null;
            dummy[0] = '[';
            dummy[1] = ']';
            dummy[2] = 0;
            return @ptrCast(dummy);
        }
        // Exact match first (fast path).
        var idx: usize = 0;
        while (idx < s.tools.items.len) : (idx += 1) {
            if (std.mem.eql(u8, s.tools.items[idx].name, nm)) break;
        }
        // Fallback: case/punctuation-insensitive match (pi's Proxy get trap).
        if (idx >= s.tools.items.len) {
            const norm = normalizeToolName(alloc, nm) catch return null;
            var matches: usize = 0;
            var match_idx: usize = 0;
            var i: usize = 0;
            while (i < s.tools.items.len) : (i += 1) {
                const tnorm = normalizeToolName(alloc, s.tools.items[i].name) catch continue;
                if (std.mem.eql(u8, tnorm, norm)) {
                    matches += 1;
                    match_idx = i;
                }
                alloc.free(tnorm);
            }
            alloc.free(norm);
            if (matches == 1) {
                idx = match_idx;
            } else if (matches > 1) {
                var buf = std.ArrayListUnmanaged(u8).empty;
                buf.appendSlice(alloc, "ambiguous tool '") catch return null;
                buf.appendSlice(alloc, nm) catch return null;
                buf.appendSlice(alloc, "'; matching: ") catch return null;
                var first = true;
                for (s.tools.items) |t| {
                    const tnorm = normalizeToolName(alloc, t.name) catch continue;
                    if (std.mem.eql(u8, tnorm, norm)) {
                        if (!first) buf.appendSlice(alloc, ", ") catch return null;
                        buf.appendSlice(alloc, t.name) catch return null;
                        first = false;
                    }
                    alloc.free(tnorm);
                }
                buf.appendSlice(alloc, "'") catch return null;
                const msg = buf.toOwnedSlice(alloc) catch return null;
                _ = s.setErr(alloc, msg);
                alloc.free(msg);
                return null;
            } else {
                _ = s.setErr(alloc, "unknown tool");
                return null;
            }
        }
        const t = s.tools.items[idx];
        // Pre-call gate: a returned reason (allocated with `alloc`) rejects
        // the call before it runs.
        if (t.pre_gate) |gate| {
            if (gate(t.user, t.name, a, alloc)) |reason| {
                _ = s.setErr(alloc, reason);
                alloc.free(@constCast(reason));
                return null;
            }
        }
        const started = zpi_cm_clock_ms();
        const res = t.execute(t.user, t.name, a, alloc) catch |err| {
            const err_name = @errorName(err);
            if (t.post_call) |post| post(t.user, t.name, a, err_name, true, zpi_cm_clock_ms() - started);
            _ = s.setErr(alloc, err_name);
            return null;
        };
        if (t.post_call) |post| post(t.user, t.name, a, res, false, zpi_cm_clock_ms() - started);
        const json = jsonEncodeString(std.heap.c_allocator, res) catch {
            alloc.free(res);
            _ = s.setErr(alloc, "encode error");
            return null;
        };
        alloc.free(res);
        return @as([*:0]u8, @ptrCast(json));
    }

    /// Set the C-side tool error message. Returns true on failure (OOM).
    fn setErr(self: *Sandbox, alloc: std.mem.Allocator, msg: []const u8) bool {
        _ = self;
        const m = alloc.dupe(u8, msg) catch return true;
        defer alloc.free(m);
        zpi_cm_tool_set_error(@as([*:0]const u8, @ptrCast(m.ptr)));
        return false;
    }

    /// Run one codemode script. `code` is the raw body of an async function
    /// (top-level `await` and `return` work).
    /// Run the script body. `timeout_ms` is a wall-clock deadline (0 = none);
    /// when it elapses the VM is interrupted and the run is reported as
    /// timed_out. `initial_store` is a JSON object string seeding the store
    /// (so `load()` sees prior writes and `store()` mutates that snapshot);
    /// pass "{}" for an empty store.
    /// Bind the executor to `self`: refresh the tool name table and the
    /// context opaque pointer (the executor's `user` argument) so tool calls
    /// dispatch to this sandbox instance. Idempotent — call again from run()
    /// because the sandbox may have been copied by value since setup().
    fn bind(self: *Sandbox) void {
        const ctx = self.ctx orelse return;
        self.publishNames() catch return;
        JS_SetContextOpaque(ctx, @as(?*anyopaque, @ptrFromInt(@intFromPtr(self))));
        zpi_cm_executor = @as(?*const fn (name: [*:0]const u8, args_json: [*:0]const u8, user: ?*anyopaque) ?[*:0]u8, @ptrFromInt(@intFromPtr(&toolExecutor)));
    }

    pub fn run(self: *Sandbox, code: []const u8, timeout_ms: u64, initial_store: []const u8) Error!Result {
        self.bind();
        const ctx = self.ctx.?;
        const rt = self.rt.?;
        const alloc = self.alloc;
        const start = zpi_cm_clock_ms();

        zpi_cm_out_reset(self.out_buf.ptr, self.out_buf.len);
        const init_buf = initStoreCstr(alloc, initial_store);
        const init_cstr = init_buf orelse "{}".ptr;
        zpi_cm_store_reset(self.store_buf.ptr, self.store_buf.len, init_cstr);
        zpi_cm_set_abort(0);
        if (timeout_ms > 0) zpi_cm_deadline_ms(start + timeout_ms);
        defer zpi_cm_deadline_ms(0);

        // Wrap the body in an async IIFE so `return`/top-level `await` work.
        const src = try alloc.alloc(u8, code.len + 40);
        const pre = "(async () => {\n";
        const post = "\n})()";
        @memcpy(src, pre);
        @memcpy(src[pre.len .. pre.len + code.len], code);
        @memcpy(src[pre.len + code.len ..], post);
        const srclen = pre.len + code.len + post.len;
        defer alloc.free(src);

        var v = JS_Eval(ctx, src.ptr, srclen, "<codemode>".ptr, JSEvalTypeGlobal);
        var ok = true;
        var err_text: ?[]u8 = null;
        var exited = false;
        if (zpi_js_is_exception(v) != 0) {
            ok = false;
            const ex = JS_GetException(ctx);
            err_text = try self.describeError(alloc, ex);
            if (std.mem.indexOf(u8, err_text.?, EXIT_SENTINEL)) |_| exited = true;
            zpi_js_free_value(ctx, ex);
        } else if (zpi_js_is_promise(ctx, v) == 1) {
            var jobs: usize = 0;
            while (jobs < 1_000_000) : (jobs += 1) {
                var job_ctx: ?*JSContext = null;
                const r = JS_ExecutePendingJob(rt, &job_ctx);
                if (r <= 0) break;
            }
            const rejected = zpi_js_promise_state(ctx, v) == 2;
            const res = JS_PromiseResult(ctx, v);
            zpi_js_free_value(ctx, v);
            v = res;
            if (zpi_js_is_exception(v) != 0) {
                ok = false;
                const ex = JS_GetException(ctx);
                err_text = try self.describeError(alloc, ex);
                if (std.mem.indexOf(u8, err_text.?, EXIT_SENTINEL)) |_| exited = true;
                zpi_js_free_value(ctx, ex);
            } else if (rejected) {
                ok = false;
                err_text = try self.describeError(alloc, v);
                if (std.mem.indexOf(u8, err_text.?, EXIT_SENTINEL)) |_| exited = true;
            }
        }

        const timed_out = timeout_ms > 0 and zpi_cm_clock_ms() >= start + timeout_ms and !ok;
        const ret = if (ok and zpi_js_is_undefined(v) == 0) try self.valueToString(alloc, v) else null;
        zpi_js_free_value(ctx, v);

        const out_len = zpi_cm_out_length();
        const out = try alloc.dupe(u8, self.out_buf[0..out_len]);
        const store = try alloc.dupe(u8, cstr(zpi_cm_store_get()));
        if (init_buf) |b| alloc.free(@constCast(b)[0 .. initial_store.len + 1]);
        // exit() is a clean stop, not an error.
        if (exited) ok = true;
        if (ok) {
            if (err_text) |err| alloc.free(err);
            err_text = null;
        }

        return Result{
            .output = out,
            .ret = ret,
            .ok = ok,
            .err = if (ok) null else err_text,
            .duration_ms = zpi_cm_clock_ms() - start,
            .store = store,
            .timed_out = timed_out,
        };
    }

    fn describeError(self: *Sandbox, alloc: std.mem.Allocator, ex: JSValue) ![]u8 {
        const ctx = self.ctx.?;
        // For Error objects, surface the .message property; else string form.
        var msg = JS_GetPropertyStr(ctx, ex, "message".ptr);
        var is_str = true;
        if (zpi_js_is_exception(msg) != 0) {
            zpi_js_free_value(ctx, msg);
            msg = ex;
            is_str = false;
        }
        const c = zpi_js_to_cstring(ctx, msg);
        if (is_str) zpi_js_free_value(ctx, msg);
        if (c == null) return alloc.dupe(u8, "Error");
        defer JS_FreeCString(ctx, c);
        return alloc.dupe(u8, cstr(c));
    }

    fn valueToString(self: *Sandbox, alloc: std.mem.Allocator, v: JSValue) ![]u8 {
        const ctx = self.ctx.?;
        // JSON-encode so numbers/strings/objects all render consistently.
        const j = JS_JSONStringify(ctx, v, 0, 0);
        if (zpi_js_is_exception(j) != 0) {
            zpi_js_free_value(ctx, j);
            return alloc.dupe(u8, "");
        }
        defer zpi_js_free_value(ctx, j);
        const c = zpi_js_to_cstring(ctx, j);
        if (c == null) return alloc.dupe(u8, "");
        defer JS_FreeCString(ctx, c);
        return alloc.dupe(u8, cstr(c));
    }

    fn nul(self: *Sandbox, alloc: std.mem.Allocator, s: []const u8) ![]u8 {
        _ = self;
        var out = try alloc.alloc(u8, s.len + 1);
        @memcpy(out, s);
        out[s.len] = 0;
        return out;
    }
};

/// `api(...)` discovery: fill the C-side result arrays (zpi_cm_api_*) with
/// matching tools. `args_json` is a JSON array of requested names (empty =
/// list everything). Names resolve case/punctuation-insensitively; unknown
/// names are skipped.
fn apiAnswer(s: *Sandbox, args_json: []const u8) !void {
    const alloc = s.alloc;
    // Parse the requested names.
    var names = std.ArrayListUnmanaged([]const u8).empty;
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }
    if (std.mem.indexOfScalar(u8, args_json, '[') != null) {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch {
            return;
        };
        defer parsed.deinit();
        switch (parsed.value) {
            .array => |arr| for (arr.items) |item| switch (item) {
                .string => |str| names.append(alloc, alloc.dupe(u8, str) catch return) catch return,
                else => {},
            },
            else => {},
        }
    }

    var count: u32 = 0;
    if (names.items.len == 0) {
        for (s.tools.items) |t| {
            count = pushApiEntry(t, count);
        }
    } else {
        for (names.items) |want| {
            const norm_want = normalizeToolName(alloc, want) catch return;
            var i: usize = 0;
            while (i < s.tools.items.len) : (i += 1) {
                const t = s.tools.items[i];
                var match = std.mem.eql(u8, t.name, want);
                if (!match) {
                    const norm_t = normalizeToolName(alloc, t.name) catch {
                        alloc.free(norm_want);
                        return;
                    };
                    match = std.mem.eql(u8, norm_t, norm_want);
                    alloc.free(norm_t);
                }
                if (match) {
                    count = pushApiEntry(t, count);
                    break; // first match only
                }
            }
            alloc.free(norm_want);
        }
    }
    zpi_cm_api_count = @intCast(count);
}

/// Copy one tool into the C-side api() result arrays; returns the new count.
fn pushApiEntry(t: Tool, count: u32) u32 {
    if (count >= 512) return count;
    const nb = zpi_cm_api_names[count][0..127];
    const db = zpi_cm_api_descs[count][0..511];
    const nl = @min(t.name.len, nb.len);
    @memcpy(nb[0..nl], t.name[0..nl]);
    nb[nl] = 0;
    const dl = @min(t.description.len, db.len);
    @memcpy(db[0..dl], t.description[0..dl]);
    db[dl] = 0;
    return count + 1;
}

fn cstr(p: [*:0]const u8) []const u8 {
    var len: usize = 0;
    while (p[len] != 0) len += 1;
    return p[0..len];
}

/// Normalize a tool name for case/punctuation-insensitive matching (pi's
/// `comparable`): lowercase, keep only [a-z0-9]. Returns an owned slice.
fn normalizeToolName(alloc: std.mem.Allocator, name: []const u8) ![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    defer out.deinit(alloc);
    for (name) |c| {
        const lc = if (c >= 'A' and c <= 'Z') c + 32 else c;
        if ((lc >= 'a' and lc <= 'z') or (lc >= '0' and lc <= '9')) {
            try out.append(alloc, lc);
        }
    }
    return out.toOwnedSlice(alloc) catch error.OutOfMemory;
}

/// NUL-terminate `s` for the C store-reset call. Returns null (the C side
/// treats that as an empty store) or a heap copy (caller frees).
fn initStoreCstr(alloc: std.mem.Allocator, s: []const u8) ?[*:0]const u8 {
    if (s.len == 0) return null;
    const buf = alloc.alloc(u8, s.len + 1) catch return null;
    @memcpy(buf, s);
    buf[s.len] = 0;
    return @as([*:0]const u8, @ptrCast(buf.ptr));
}

/// Reinterpret a const fn pointer as the ?*anyopaque the C creator expects.
fn fnPtr(comptime f: anytype) ?*anyopaque {
    return @ptrFromInt(@intFromPtr(&f));
}

/// Encode `s` as a JSON string (with surrounding quotes), escaping control
/// chars, quotes, and backslashes.
fn jsonEncodeString(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    // Worst case: every byte becomes \u00XX (6 chars) + 2 quotes.
    const cap = s.len * 6 + 2;
    var out = try alloc.alloc(u8, cap);
    var n: usize = 0;
    out[n] = '"';
    n += 1;
    for (s) |b| {
        switch (b) {
            '"' => { out[n] = '\\'; n += 1; out[n] = '"'; n += 1; },
            '\\' => { out[n] = '\\'; n += 1; out[n] = '\\'; n += 1; },
            '\n' => { out[n] = '\\'; n += 1; out[n] = 'n'; n += 1; },
            '\r' => { out[n] = '\\'; n += 1; out[n] = 'r'; n += 1; },
            '\t' => { out[n] = '\\'; n += 1; out[n] = 't'; n += 1; },
            else => {
                if (b < 0x20) {
                    const hex = "0123456789abcdef";
                    out[n] = '\\';
                    out[n + 1] = 'u';
                    out[n + 2] = '0';
                    out[n + 3] = '0';
                    out[n + 4] = hex[(b >> 4) & 0xF];
                    out[n + 5] = hex[b & 0xF];
                    n += 6;
                } else {
                    out[n] = b;
                    n += 1;
                }
            },
        }
    }
    out[n] = '"';
    n += 1;
    return out[0..n];
}

// ---- tests -----------------------------------------------------------------

const testTool = Tool{
    .name = "echo",
    .description = "echoes its args",
    .execute = echoExec,
};

fn echoExec(user: ?*anyopaque, name: []const u8, args_json: []const u8, alloc: std.mem.Allocator) ToolExecError![]u8 {
    _ = user;
    _ = name;
    return extractField(alloc, args_json, "msg") catch return ToolExecError.ToolFailed;
}

fn extractField(alloc: std.mem.Allocator, json: []const u8, field: []const u8) ![]u8 {
    // Build the quoted key at runtime, then find the string value after it.
    var key = try alloc.alloc(u8, field.len + 2);
    key[0] = '"';
    @memcpy(key[1 .. 1 + field.len], field);
    key[field.len + 1] = '"';
    defer alloc.free(key);
    const kpos = std.mem.indexOf(u8, json, key) orelse return error.Parse;
    const colon = std.mem.indexOfScalar(u8, json[kpos..], ':') orelse return error.Parse;
    const rest = json[kpos + colon + 1 ..];
    var i: usize = 0;
    while (i < rest.len and rest[i] != '"') i += 1;
    if (i >= rest.len) return error.Parse;
    const start = i + 1;
    var j = start;
    while (j < rest.len and rest[j] != '"') j += 1;
    return alloc.dupe(u8, rest[start..j]);
}

fn makeSandbox(alloc: std.mem.Allocator) !Sandbox {
    var s = try Sandbox.init(alloc);
    try s.addTool(testTool);
    try s.setup();
    return s;
}

test "codemode: tool call returns text" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("const x = await tools.echo({ msg: \"hello\" }); return x;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("\"hello\"", r.ret.?);
}

test "codemode: text() output" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("text(\"line1\\n\"); text(\"line2\");", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expect(std.mem.indexOf(u8, r.output, "line1") != null);
    try testing.expect(std.mem.indexOf(u8, r.output, "line2") != null);
}

test "codemode: console.log" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("console.log(\"a\", 1);", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expect(std.mem.indexOf(u8, r.output, "a 1") != null);
}

test "codemode: store/load round-trip" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("store(\"k\", 42); const v = load(\"k\"); return v;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("42", r.ret.?);
}

test "codemode: initial store seeds load()" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    // Seed the store from a prior run; load() must see it and store() must
    // mutate that snapshot (final store reflects both).
    const r = try s.run(
        \\const prior = load("k");
        \\store("k", prior + 1);
        \\store("new", "v");
        \\return load("k");
        , 0, "{\"k\":41}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("42", r.ret.?);
    try testing.expect(std.mem.indexOf(u8, r.store, "\"k\":42") != null);
    try testing.expect(std.mem.indexOf(u8, r.store, "\"new\":\"v\"") != null);
}

test "codemode: script error" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("throw new Error(\"boom\");", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(!r.ok);
    try testing.expect(std.mem.indexOf(u8, r.err.?, "boom") != null);
}

test "codemode: case-insensitive tool access" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    // `tools.ECHO` (unknown exact property) falls through the proxy get trap
    // to the normalized lookup and resolves to the registered `echo`.
    const r = try s.run("const x = await tools.ECHO({ msg: \"hi\" }); return x;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("\"hi\"", r.ret.?);
}

test "codemode: punctuation-insensitive tool access" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    try s.addTool(Tool{
        .name = "my-tool",
        .description = "dashed name",
        .execute = echoExec,
    });
    try s.setup();
    // `tools.My_Tool` normalizes to `mytool`, matching `my-tool`.
    const r = try s.run("const x = await tools.My_Tool({ msg: \"dash\" }); return x;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("\"dash\"", r.ret.?);
}

test "codemode: proxy keeps exact tools working" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    // Exact property access (and helpers) must bypass the fallback path.
    const r = try s.run("const x = await tools.echo({ msg: \"x\" }); text(\"t\"); console.log(\"c\"); return x;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("\"x\"", r.ret.?);
    try testing.expect(std.mem.indexOf(u8, r.output, "t") != null);
    try testing.expect(std.mem.indexOf(u8, r.output, "c") != null);
}

test "codemode: unknown tool rejects" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("await tools.nope({});", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(!r.ok);
}

test "codemode: exit() is clean" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("text(\"before\"); exit(); text(\"after\");", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expect(std.mem.indexOf(u8, r.output, "before") != null);
    try testing.expect(std.mem.indexOf(u8, r.output, "after") == null);
}

test "codemode: async tool calls" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run(
        \\const a = await tools.echo({ msg: "A" });
        \\const b = await tools.echo({ msg: "B" });
        \\return a + b;
        , 0, "{}");

    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("\"AB\"", r.ret.?);
}

test "codemode: api() lists all tools" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("const list = await api(); return list.length;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("1", r.ret.?); // only `echo` registered
}

test "codemode: api(name) returns description" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("const d = await api(\"echo\"); return d[0].description;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("\"echoes its args\"", r.ret.?);
}

test "codemode: api() resolves case-insensitively" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("const d = await api(\"ECHO\"); return d[0].name;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("\"echo\"", r.ret.?);
}

test "codemode: api(unknown) returns empty" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("const d = await api(\"nope\"); return d.length;", 0, "{}");
    defer s.freeResult(&r);
    try testing.expect(r.ok);
    try testing.expectEqualStrings("0", r.ret.?);
}

test "codemode: timeout interrupts a busy loop" {
    var s = try makeSandbox(testing.allocator);
    defer s.deinit();
    const r = try s.run("while (true) {} // infinite", 100, "{}");
    defer s.freeResult(&r);
    try testing.expect(!r.ok);
    try testing.expect(r.timed_out);
}

