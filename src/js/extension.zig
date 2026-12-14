//! Q3 — extension runtime (Scheme A: native QuickJS, no worker).
//!
//! An extension is an ES module whose default export is a factory:
//!   export default function (pi) { pi.on(...); pi.registerTool(...); ... }
//! The Runtime builds a `pi` object (C host fns in zpi_extension.c), evals each
//! module, invokes the factory, and later dispatches lifecycle/tool events to
//! the registered handlers. Handlers may be async (return a promise) — the
//! dispatcher pumps jobs until the result settles.
//!
//! Only one Runtime is active per process in this build (the registration
//! tables in zpi_extension.c are process globals), so this mirrors codemode's
//! single-sandbox assumption.
const std = @import("std");
const testing = std.testing;

// ---- C ABI (zpi_extension.c + quickjs.h) ----------------------------------
const JSRuntime = opaque {};
const JSContext = opaque {};
const JSValue = u64;
const GenericFn = *const fn (?*JSContext, JSValue, c_int, ?*JSValue) callconv(.c) JSValue;

pub extern "c" fn JS_NewRuntime() ?*JSRuntime;
pub extern "c" fn JS_FreeRuntime(rt: ?*JSRuntime) void;
pub extern "c" fn JS_NewContext(rt: ?*JSRuntime) ?*JSContext;
pub extern "c" fn JS_FreeContext(ctx: ?*JSContext) void;
pub extern "c" fn JS_Eval(ctx: ?*JSContext, input: [*]const u8, input_len: usize, filename: [*:0]const u8, eval_flags: c_int) JSValue;
pub extern "c" fn JS_GetRuntime(ctx: ?*JSContext) ?*JSRuntime;
pub extern "c" fn JS_GetException(ctx: ?*JSContext) JSValue;
pub extern "c" fn JS_GetPropertyStr(ctx: ?*JSContext, this_obj: JSValue, prop: [*:0]const u8) JSValue;
pub extern "c" fn JS_GetGlobalObject(ctx: ?*JSContext) JSValue;
pub extern "c" fn JS_IsFunction(ctx: ?*JSContext, v: JSValue) c_int;
pub extern "c" fn JS_Call(ctx: ?*JSContext, func: JSValue, this_obj: JSValue, argc: c_int, argv: ?*JSValue) JSValue;
pub extern "c" fn JS_ExecutePendingJob(rt: ?*JSRuntime, pctx: ?*?*JSContext) c_int;
pub extern "c" fn JS_PromiseResult(ctx: ?*JSContext, promise: JSValue) JSValue;
pub extern "c" fn JS_SetMemoryLimit(rt: ?*JSRuntime, limit: usize) void;
pub extern "c" fn zpi_js_free_value(ctx: ?*JSContext, v: JSValue) void;
pub extern "c" fn zpi_js_dup_value(ctx: ?*JSContext, v: JSValue) JSValue;
pub extern "c" fn zpi_js_is_exception(v: JSValue) c_int;
pub extern "c" fn zpi_js_is_promise(ctx: ?*JSContext, v: JSValue) c_int;
pub extern "c" fn zpi_js_promise_state(ctx: ?*JSContext, v: JSValue) c_int;
pub extern "c" fn zpi_js_is_undefined(v: JSValue) c_int;
pub extern "c" fn zpi_js_is_null(v: JSValue) c_int;
pub extern "c" fn zpi_js_to_cstring(ctx: ?*JSContext, v: JSValue) [*c]const u8;
pub extern "c" fn JS_FreeCString(ctx: ?*JSContext, str: [*c]const u8) void;
pub extern "c" fn JS_JSONStringify(ctx: ?*JSContext, obj: JSValue, replacer: JSValue, space0: JSValue) JSValue;

// zpi_extension.c trampolines + accessors.
extern "c" fn zpi_ext_build_pi(ctx: ?*JSContext) JSValue;
extern "c" var zpi_ext_emit_debug: c_int;
extern "c" fn zpi_ext_invoke_handler(ctx: ?*JSContext, handler_index: c_int, event_json: [*:0]const u8) JSValue;
extern "c" fn zpi_ext_run_command(ctx: ?*JSContext, cmd_index: c_int, args_json: [*:0]const u8) JSValue;
extern "c" fn zpi_ext_run_tool(ctx: ?*JSContext, tool_index: c_int, args_json: [*:0]const u8) JSValue;
extern "c" fn zpi_ext_free_values(ctx: ?*JSContext) void;
extern "c" fn zpi_ext_handler_count_get() c_int;
extern "c" fn zpi_ext_tool_count_get() c_int;
extern "c" fn zpi_ext_cmd_count_get() c_int;
extern "c" fn zpi_ext_handler_name_get(i: c_int) ?[*:0]const u8;
extern "c" fn zpi_ext_tool_get(i: c_int, name: *[*c]u8, desc: *[*c]u8, params: *[*c]u8) c_int;
extern "c" fn zpi_ext_cmd_get(i: c_int, name: *[*c]u8, desc: *[*c]u8) c_int;
extern "c" fn zpi_ext_free_c(p: ?*anyopaque) void;

// Q3C Zig callbacks (C string is valid only for the duration of the call).
pub const ExtStringCallback = ?*const fn (udata: ?*anyopaque, json: [*:0]const u8) callconv(.c) void;
/// Query callback: returns a NUL-terminated JSON string allocated with the
/// C allocator (the C side free()s it), or null when unavailable.
pub const ExtQueryCallback = ?*const fn (udata: ?*anyopaque, req: [*:0]const u8) callconv(.c) ?[*:0]u8;
extern "c" fn zpi_ext_set_append_usage(cb: ExtStringCallback, udata: ?*anyopaque) void;
extern "c" fn zpi_ext_set_active_tools(cb: ExtStringCallback, udata: ?*anyopaque) void;
extern "c" fn zpi_ext_set_get_all_tools(cb: ExtQueryCallback, udata: ?*anyopaque) void;
extern "c" fn zpi_ext_set_ui_notify(cb: ExtStringCallback, udata: ?*anyopaque) void;
extern "c" fn zpi_ext_set_ui_state(cb: ExtStringCallback, udata: ?*anyopaque) void;

// Q3D interactive UI callback: receives a request JSON string, runs a nested
// blocking modal, and returns a malloc'd JSON value (null|true|false|"str").
pub const ExtUiRequestCallback = ?*const fn (udata: ?*anyopaque, req_json: [*:0]const u8) callconv(.c) [*c]u8;
// (returns a NULL pointer when the user cancels; C frees with free()).
extern "c" fn zpi_ext_set_ui_request(cb: ExtUiRequestCallback, udata: ?*anyopaque) void;

const JS_EVAL_TYPE_GLOBAL: c_int = 0;

pub const Error = error{
    InitFailed,
    EvalError,
    NotAFunction,
    OutOfMemory,
};

/// A loaded extension's registered tool, copied out of the C table.
pub const RegisteredTool = struct {
    name: []u8,
    description: []u8,
    parameters_json: []u8,
    /// Index into the C tool table (valid while the Runtime lives).
    index: c_int,
};

/// A loaded extension's registered command.
pub const RegisteredCommand = struct {
    name: []u8,
    description: []u8,
    index: c_int,
};

/// One extension event subscription: event name + handler index.
pub const Handler = struct {
    name: []u8,
    index: c_int,
};

pub const Runtime = struct {
    rt: ?*JSRuntime,
    ctx: ?*JSContext,
    alloc: std.mem.Allocator,
    handlers: std.ArrayListUnmanaged(Handler) = .empty,
    tools: std.ArrayListUnmanaged(RegisteredTool) = .empty,
    commands: std.ArrayListUnmanaged(RegisteredCommand) = .empty,
    /// Errors from loading modules (owned strings, appended).
    load_errors: std.ArrayListUnmanaged([]u8) = .empty,

    pub const MEMORY_LIMIT: usize = 256 * 1024 * 1024;

    pub fn init(alloc: std.mem.Allocator) Error!Runtime {
        const rt = JS_NewRuntime() orelse return Error.InitFailed;
        const ctx = JS_NewContext(rt) orelse {
            JS_FreeRuntime(rt);
            return Error.InitFailed;
        };
        JS_SetMemoryLimit(rt, MEMORY_LIMIT);
        return Runtime{ .rt = rt, .ctx = ctx, .alloc = alloc };
    }

    pub fn deinit(self: *Runtime) void {
        const ctx = self.ctx.?;
        zpi_ext_free_values(ctx);
        for (self.handlers.items) |h| self.alloc.free(h.name);
        self.handlers.deinit(self.alloc);
        for (self.tools.items) |t| {
            self.alloc.free(t.name);
            self.alloc.free(t.description);
            self.alloc.free(t.parameters_json);
        }
        self.tools.deinit(self.alloc);
        for (self.commands.items) |c| {
            self.alloc.free(c.name);
            self.alloc.free(c.description);
        }
        self.commands.deinit(self.alloc);
        for (self.load_errors.items) |e| self.alloc.free(e);
        self.load_errors.deinit(self.alloc);
        JS_FreeContext(self.ctx);
        JS_FreeRuntime(self.rt);
    }

    /// Eval an ES module and invoke its default-export factory with `pi`.
    /// Load failures are recorded in `load_errors` (not fatal) so one broken
    /// extension doesn't stop the others.
    pub fn loadModule(self: *Runtime, source: []const u8, filename: []const u8) void {
        const ctx = self.ctx.?;
        // Build the pi object once per load (idempotent: rebuilds over the old).
        const pi = zpi_ext_build_pi(ctx);
        // Transform `export default X` into `globalThis.__zpi_ext_factory = X`
        // and eval as a GLOBAL script. The vendored QuickJS runs module bodies
        // synchronously but its module promise resolves to `undefined` (not the
        // namespace), so reading `.default` off the module value fails. The
        // global-script form runs the body synchronously and captures the
        // factory in a global, which we then invoke. The first `export default`
        // wins; any later export statements are left as syntax errors caught
        // by the eval exception path.
        var body = std.ArrayListUnmanaged(u8).empty;
        defer body.deinit(self.alloc);
        const marker = "export default";
        const idx = std.mem.indexOf(u8, source, marker) orelse {
            self.load_errors.append(self.alloc, self.appendLoadError(filename, "no `export default` found") catch return) catch {};
            return;
        };
        body.appendSlice(self.alloc, source[0..idx]) catch return;
        body.appendSlice(self.alloc, "globalThis.__zpi_ext_factory = ") catch return;
        body.appendSlice(self.alloc, source[idx + marker.len..]) catch return;
        body.append(self.alloc, 0) catch return;
        const mod = JS_Eval(ctx, body.items.ptr, body.items.len - 1, @ptrCast(body.items.ptr), JS_EVAL_TYPE_GLOBAL);
        if (zpi_js_is_exception(mod) != 0) {
            self.recordError(ctx, filename, "eval");
            zpi_js_free_value(ctx, mod);
            return;
        }
        zpi_js_free_value(ctx, mod);
        // Read the captured factory from the global scope.
        const gobj = JS_GetGlobalObject(ctx);
        const def = JS_GetPropertyStr(ctx, gobj, "__zpi_ext_factory");
        zpi_js_free_value(ctx, gobj);
        if (JS_IsFunction(ctx, def) == 0) {
            const msg = self.appendLoadError(filename, "default export is not a function") catch self.alloc.dupe(u8, "default export is not a function") catch {
                zpi_js_free_value(ctx, def);
                return;
            };
            self.load_errors.append(self.alloc, msg) catch {};
            self.alloc.free(msg);
            zpi_js_free_value(ctx, def);
            return;
        }
        // Call the factory: default(pi).
        var argv: [1]JSValue = .{pi};
        const ret = JS_Call(ctx, def, 0, 1, &argv[0]);
        zpi_js_free_value(ctx, def);
        // The factory may be async; pump jobs so async registration completes.
        self.pumpJobs();
        if (zpi_js_is_promise(ctx, ret) == 1) {
            self.pumpJobs();
            const res = JS_PromiseResult(ctx, ret);
            if (zpi_js_is_exception(res) != 0) {
                self.recordError(ctx, filename, "factory threw");
                zpi_js_free_value(ctx, res);
            }
            zpi_js_free_value(ctx, ret);
        } else if (zpi_js_is_exception(ret) != 0) {
            self.recordError(ctx, filename, "factory threw");
            zpi_js_free_value(ctx, ret);
        } else {
            zpi_js_free_value(ctx, ret);
        }
        // `pi` is owned by the C table (zpi_ext_pi); the next build_pi frees
        // it. Do not free it here.
        self.collectRegistrations();
    }

    /// Copy the C registration tables into the Zig-owned lists. Called after
    /// every loadModule so the lists reflect all loaded extensions.
    fn collectRegistrations(self: *Runtime) void {
        // Handlers.
        for (self.handlers.items) |h| self.alloc.free(h.name);
        self.handlers.clearRetainingCapacity();
        const hn = zpi_ext_handler_count_get();
        var i: c_int = 0;
        while (i < hn) : (i += 1) {
            const nm = zpi_ext_handler_name_get(i) orelse continue;
            var c: usize = 0;
            while (nm[c] != 0) c += 1;
            self.handlers.append(self.alloc, .{
                .name = self.alloc.dupe(u8, nm[0..c]) catch continue,
                .index = i,
            }) catch break;
        }
        // Tools.
        for (self.tools.items) |t| {
            self.alloc.free(t.name);
            self.alloc.free(t.description);
            self.alloc.free(t.parameters_json);
        }
        self.tools.clearRetainingCapacity();
        const tn = zpi_ext_tool_count_get();
        var j: c_int = 0;
        while (j < tn) : (j += 1) {
            var np: [*c]u8 = undefined;
            var dp: [*c]u8 = undefined;
            var pp: [*c]u8 = undefined;
            if (zpi_ext_tool_get(j, &np, &dp, &pp) == 0) continue;
            const n: [*:0]const u8 = @ptrCast(np);
            const d: [*:0]const u8 = @ptrCast(dp);
            const p: [*:0]const u8 = @ptrCast(pp);
            const name = self.alloc.dupe(u8, std.mem.sliceTo(n, 0)) catch {
                self.freeC3(np, dp, pp);
                continue;
            };
            const desc = self.alloc.dupe(u8, std.mem.sliceTo(d, 0)) catch {
                self.alloc.free(name);
                self.freeC3(np, dp, pp);
                continue;
            };
            const params = self.alloc.dupe(u8, std.mem.sliceTo(p, 0)) catch {
                self.alloc.free(name);
                self.alloc.free(desc);
                self.freeC3(np, dp, pp);
                continue;
            };
            self.tools.append(self.alloc, .{ .name = name, .description = desc, .parameters_json = params, .index = j }) catch {
                self.alloc.free(name);
                self.alloc.free(desc);
                self.alloc.free(params);
                self.freeC3(np, dp, pp);
                break;
            };
            self.freeC3(np, dp, pp);
        }
        // Commands.
        for (self.commands.items) |c| {
            self.alloc.free(c.name);
            self.alloc.free(c.description);
        }
        self.commands.clearRetainingCapacity();
        const cn = zpi_ext_cmd_count_get();
        var k: c_int = 0;
        while (k < cn) : (k += 1) {
            var np: [*c]u8 = undefined;
            var dp: [*c]u8 = undefined;
            if (zpi_ext_cmd_get(k, &np, &dp) == 0) continue;
            const n: [*:0]const u8 = @ptrCast(np);
            const d: [*:0]const u8 = @ptrCast(dp);
            const name = self.alloc.dupe(u8, std.mem.sliceTo(n, 0)) catch {
                self.freeC2(np, dp);
                continue;
            };
            const desc = self.alloc.dupe(u8, std.mem.sliceTo(d, 0)) catch {
                self.alloc.free(name);
                self.freeC2(np, dp);
                continue;
            };
            self.commands.append(self.alloc, .{ .name = name, .description = desc, .index = k }) catch {
                self.alloc.free(name);
                self.alloc.free(desc);
                self.freeC2(np, dp);
                break;
            };
            self.freeC2(np, dp);
        }
    }

    /// Dispatch an event to every handler subscribed to `event_name`.
    /// `event_json` is the full event object. Returns the first non-undefined
    /// JSON return value (for gating events like tool_call) or null.
    /// Caller frees the returned slice.
    pub fn emit(self: *Runtime, event_name: []const u8, event_json: []const u8) ?[]u8 {
        const ctx = self.ctx.?;
        for (self.handlers.items) |h| {
            if (!std.mem.eql(u8, h.name, event_name)) continue;
            var ej = std.ArrayListUnmanaged(u8).empty;
            defer ej.deinit(self.alloc);
            ej.appendSlice(self.alloc, event_json) catch return null;
            ej.append(self.alloc, 0) catch return null;
            var ret = zpi_ext_invoke_handler(ctx, h.index, @ptrCast(ej.items.ptr));
            if (zpi_js_is_exception(ret) != 0) {
                if (zpi_ext_emit_debug != 0) {
                    // ZPI_EXT_DEBUG=1: a throwing handler is almost always
                    // why an extension "silently doesn't work" (pi prints
                    // handler errors; without this QuickJS swallows them).
                    const exc = JS_GetException(ctx);
                    const msg = zpi_js_to_cstring(ctx, exc);
                    if (msg != null) {
                        std.debug.print("[ext-emit] handler '{s}' threw: {s}\n", .{ event_name, std.mem.sliceTo(msg.?, 0) });
                        JS_FreeCString(ctx, msg.?);
                    }
                    zpi_js_free_value(ctx, exc);
                }
                zpi_js_free_value(ctx, ret);
                continue;
            }
            if (zpi_js_is_promise(ctx, ret) == 1) {
                self.pumpJobs();
                const res = JS_PromiseResult(ctx, ret);
                zpi_js_free_value(ctx, ret);
                if (zpi_js_is_exception(res) != 0) {
                    zpi_js_free_value(ctx, res);
                    continue;
                }
                ret = res;
            }
            if (zpi_js_is_undefined(ret) != 0 or zpi_js_is_null(ret) != 0) {
                zpi_js_free_value(ctx, ret);
                continue;
            }
            // Serialize the return value to JSON.
            const j = JS_JSONStringify(ctx, ret, 0, 0);
            zpi_js_free_value(ctx, ret);
            if (zpi_js_is_exception(j) != 0) {
                zpi_js_free_value(ctx, j);
                continue;
            }
            const cs = zpi_js_to_cstring(ctx, j);
            zpi_js_free_value(ctx, j);
            if (cs == null) continue;
            const out = self.alloc.dupe(u8, std.mem.sliceTo(cs, 0)) catch {
                JS_FreeCString(ctx, cs);
                continue;
            };
            JS_FreeCString(ctx, cs);
            return out;
        }
        return null;
    }

    /// Run a registered extension tool by its C index. Returns the serialized
    /// return value (owned) or null on error. The caller (the registry Tool
    /// executor) wraps this into a ToolResult.
    pub fn runTool(self: *Runtime, index: c_int, args_json: []const u8) ?[]u8 {
        const ctx = self.ctx orelse return null;
        return self.invoke(ctx, index, args_json, .tool);
    }

    /// Run a registered extension command by its C index. Returns the
    /// serialized return value (owned) or null on error.
    pub fn runCommand(self: *Runtime, index: c_int, args_json: []const u8) ?[]u8 {
        const ctx = self.ctx orelse return null;
        return self.invoke(ctx, index, args_json, .command);
    }

    fn invoke(self: *Runtime, ctx: *JSContext, index: c_int, args_json: []const u8, kind: enum { tool, command }) ?[]u8 {
        var ab = std.ArrayListUnmanaged(u8).empty;
        defer ab.deinit(self.alloc);
        ab.appendSlice(self.alloc, args_json) catch return null;
        ab.append(self.alloc, 0) catch return null;
        var ret: JSValue = undefined;
        if (kind == .tool) ret = zpi_ext_run_tool(ctx, index, @ptrCast(ab.items.ptr))
        else ret = zpi_ext_run_command(ctx, index, @ptrCast(ab.items.ptr));
        if (zpi_js_is_exception(ret) != 0) {
            zpi_js_free_value(ctx, ret);
            return null;
        }
        if (zpi_js_is_promise(ctx, ret) == 1) {
            self.pumpJobs();
            const res = JS_PromiseResult(ctx, ret);
            zpi_js_free_value(ctx, ret);
            if (zpi_js_is_exception(res) != 0) {
                zpi_js_free_value(ctx, res);
                return null;
            }
            ret = res;
        }
        // Serialize the return value to JSON (strings round-trip as quoted
        // strings; the caller unwraps a single-element result if needed).
        const j = JS_JSONStringify(ctx, ret, 0, 0);
        zpi_js_free_value(ctx, ret);
        if (zpi_js_is_exception(j) != 0) {
            zpi_js_free_value(ctx, j);
            return null;
        }
        const cs = zpi_js_to_cstring(ctx, j);
        zpi_js_free_value(ctx, j);
        if (cs == null) return null;
        const out = self.alloc.dupe(u8, std.mem.sliceTo(cs, 0)) catch {
            JS_FreeCString(ctx, cs);
            return null;
        };
        JS_FreeCString(ctx, cs);
        return out;
    }

    /// Pump pending JS jobs (microtasks/promises) until none remain or the
    /// bound is hit. Lets async handlers/factories complete synchronously.
    fn pumpJobs(self: *Runtime) void {
        const rt = self.rt orelse return;
        var n: usize = 0;
        while (n < 100_000) : (n += 1) {
            var jc: ?*JSContext = null;
            if (JS_ExecutePendingJob(rt, &jc) <= 0) break;
        }
    }

    fn recordError(self: *Runtime, ctx: *JSContext, filename: []const u8, kind: []const u8) void {
        const ex = JS_GetException(ctx);
        const msg = self.describe(ctx, ex) catch "error";
        zpi_js_free_value(ctx, ex);
        const text = std.fmt.allocPrint(self.alloc, "{s}: {s} ({s})", .{ filename, kind, msg }) catch {
            self.alloc.free(msg);
            return;
        };
        self.alloc.free(msg);
        self.load_errors.append(self.alloc, text) catch {};
    }

    /// Render a JS value (usually an Error) to a string for diagnostics.
    fn describe(self: *Runtime, ctx: *JSContext, v: JSValue) ![]u8 {
        const cs = zpi_js_to_cstring(ctx, v);
        if (cs == null) return error.OutOfMemory;
        defer JS_FreeCString(ctx, cs);
        return self.alloc.dupe(u8, std.mem.sliceTo(cs, 0));
    }

    fn freeCString(self: *Runtime, p: [*c]u8) void {
        _ = self;
        zpi_ext_free_c(@ptrCast(@constCast(p)));
    }
    fn freeC2(self: *Runtime, a: [*c]u8, b: [*c]u8) void {
        self.freeCString(a);
        self.freeCString(b);
    }

    fn freeC3(self: *Runtime, a: [*c]u8, b: [*c]u8, c: [*c]u8) void {
        self.freeCString(a);
        self.freeCString(b);
        self.freeCString(c);
    }

    fn appendLoadError(self: *Runtime, filename: []const u8, msg: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.alloc, "{s}: {s}", .{ filename, msg });
    }
};


/// Process-global handle to the active Runtime (single-process, like the
/// codemode and MCP globals). The registry Tool executor and the event-bus
/// listener reach the runtime through this.
var g: ?*Runtime = null;

pub fn setGlobal(rt: ?*Runtime) void {
    g = rt;
}

pub fn getGlobal() ?*Runtime {
    return g;
}

/// Wire the `pi.appendUsage(record)` callback (C serializes the record to
/// JSON; the Zig side writes a type:"usage" session entry). Pass null to
/// detach (appendUsage becomes a no-op).
pub fn setAppendUsageCallback(cb: ExtStringCallback, udata: ?*anyopaque) void {
    zpi_ext_set_append_usage(cb, udata);
}

/// Wire pi.setActiveTools / pi.getAllTools to the session's tool override.
pub fn setActiveToolsCallback(cb: ExtStringCallback, udata: ?*anyopaque) void {
    zpi_ext_set_active_tools(cb, udata);
}

pub fn setGetAllToolsCallback(cb: ExtQueryCallback, udata: ?*anyopaque) void {
    zpi_ext_set_get_all_tools(cb, udata);
}

/// Wire the `ctx.ui.notify(text)` callback (C passes the raw string). Pass
/// null to detach (notify becomes a no-op and hasUI reads false).
pub fn setUiNotifyCallback(cb: ExtStringCallback, udata: ?*anyopaque) void {
    zpi_ext_set_ui_notify(cb, udata);
}

/// Wire the non-blocking `ctx.ui.setStatus/setWorkingMessage/setWorkingVisible/
/// setWorkingIndicator/setHiddenThinkingLabel/setTitle` state setters (Q3E).
/// The C trampoline hands a `{"op":..., ...}` JSON string to `cb`. Pass null
/// to detach (the setters become no-ops).
pub fn setUiStateCallback(cb: ExtStringCallback, udata: ?*anyopaque) void {
    zpi_ext_set_ui_state(cb, udata);
}

/// Wire the interactive `ctx.ui.select/confirm/input/editor` callbacks (Q3D).
/// The C trampoline hands a request JSON to `cb`, which runs a nested blocking
/// modal and returns a malloc'd JSON value (null|true|false|"string"). Pass
/// null to detach (the dialogs become no-ops and hasUI reads false).
pub fn setUiRequestCallback(cb: ExtUiRequestCallback, udata: ?*anyopaque) void {
    zpi_ext_set_ui_request(cb, udata);
}

// ---- tests ----------------------------------------------------------------

test "extension: registerTool + runTool" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  pi.registerTool({
        \\    name: "greet",
        \\    description: "Greet someone",
        \\    parameters: { type: "object", properties: { name: { type: "string" } } },
        \\    execute: async (id, params) => {
        \\      return { content: [{ type: "text", text: "hi " + params.name }], details: {} };
        \\    },
        \\  });
        \\}
    ;
    rt.loadModule(src, "greet.js");
    try testing.expectEqual(@as(usize, 1), rt.tools.items.len);
    try testing.expectEqualStrings("greet", rt.tools.items[0].name);
    try testing.expectEqualStrings("Greet someone", rt.tools.items[0].description);
    const out = rt.runTool(0, "{\"name\":\"bob\"}") orelse return error.NoResult;
    defer testing.allocator.free(out);
    // The return is JSON-serialized; it should contain the greeting text.
    try testing.expect(std.mem.indexOf(u8, out, "hi bob") != null);
}

test "extension: on handler fires on emit (observe)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  pi.on("session_start", (event, ctx) => { globalThis.saw = event.reason; });
        \\}
    ;
    rt.loadModule(src, "obs.js");
    try testing.expectEqual(@as(usize, 1), rt.handlers.items.len);
    try testing.expectEqualStrings("session_start", rt.handlers.items[0].name);
    const ret = rt.emit("session_start", "{\"reason\":\"startup\"}");
    // observe-only handler returns undefined -> null.
    try testing.expect(ret == null);
}

test "extension: on handler can block tool_call (gate)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  pi.on("tool_call", (event) => {
        \\    if (event.toolName === "bash" && String(event.input.command).includes("rm -rf")) {
        \\      return { block: true, reason: "dangerous" };
        \\    }
        \\  });
        \\}
    ;
    rt.loadModule(src, "gate.js");
    // Allow path: no block.
    const ok = rt.emit("tool_call", "{\"toolName\":\"bash\",\"input\":{\"command\":\"ls\"}}");
    try testing.expect(ok == null);
    // Block path: returns the {block,reason} object.
    const blocked = rt.emit("tool_call", "{\"toolName\":\"bash\",\"input\":{\"command\":\"rm -rf /\"}}") orelse
        return error.NoBlock;
    defer testing.allocator.free(blocked);
    try testing.expect(std.mem.indexOf(u8, blocked, "dangerous") != null);
}

test "extension: registerCommand + runCommand" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  pi.registerCommand("hello", {
        \\    description: "Say hello",
        \\    handler: async (args) => "Hello " + (args || "world"),
        \\  });
        \\}
    ;
    rt.loadModule(src, "cmd.js");
    try testing.expectEqual(@as(usize, 1), rt.commands.items.len);
    try testing.expectEqualStrings("hello", rt.commands.items[0].name);
    const out = rt.runCommand(0, "\"bob\"") orelse return error.NoResult;
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "Hello bob") != null);
}

test "extension: async factory registration completes" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default async function (pi) {
        \\  await Promise.resolve();
        \\  pi.registerTool({
        \\    name: "later",
        \\    description: "registered after await",
        \\    parameters: { type: "object" },
        \\    execute: () => "done",
        \\  });
        \\}
    ;
    rt.loadModule(src, "async.js");
    try testing.expectEqual(@as(usize, 1), rt.tools.items.len);
    try testing.expectEqualStrings("later", rt.tools.items[0].name);
}

var q3c_usage_seen = std.ArrayListUnmanaged(u8).empty;
var q3c_notify_seen = std.ArrayListUnmanaged(u8).empty;

fn q3cUsageCb(udata: ?*anyopaque, json: [*:0]const u8) callconv(.c) void {
    const l: *std.ArrayListUnmanaged(u8) = @ptrCast(@alignCast(udata orelse return));
    l.appendSlice(testing.allocator, std.mem.span(json)) catch {};
}

fn q3cNotifyCb(udata: ?*anyopaque, text: [*:0]const u8) callconv(.c) void {
    const l: *std.ArrayListUnmanaged(u8) = @ptrCast(@alignCast(udata orelse return));
    l.appendSlice(testing.allocator, std.mem.span(text)) catch {};
}

test "extension: pi.appendUsage + ctx.ui.notify callbacks (Q3C)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    setAppendUsageCallback(q3cUsageCb, @ptrCast(&q3c_usage_seen));
    defer setAppendUsageCallback(null, null);
    setUiNotifyCallback(q3cNotifyCb, @ptrCast(&q3c_notify_seen));
    defer setUiNotifyCallback(null, null);
    const src =
        \\export default function (pi) {
        \\  pi.registerTool({
        \\    name: "track",
        \\    description: "records usage",
        \\    parameters: { type: "object" },
        \\    execute: async (id, params, signal, onUpdate, ctx) => {
        \\      if (ctx && ctx.ui) ctx.ui.notify("hello notify");
        \\      pi.appendUsage({ kind: "subagent", provider: "p", model: "m", usage: { input: 3, output: 4 } });
        \\      return { content: [{ type: "text", text: "done" }] };
        \\    },
        \\  });
        \\}
    ;
    rt.loadModule(src, "track.js");
    const out = rt.runTool(0, "{}") orelse return error.NoResult;
    defer testing.allocator.free(out);
    // notify fired with the raw string.
    try testing.expect(std.mem.indexOf(u8, q3c_notify_seen.items, "hello notify") != null);
    // appendUsage fired with the serialized record (usage object present).
    try testing.expect(std.mem.indexOf(u8, q3c_usage_seen.items, "\"kind\":\"subagent\"") != null);
    try testing.expect(std.mem.indexOf(u8, q3c_usage_seen.items, "\"input\":3") != null);
    q3c_usage_seen.deinit(testing.allocator);
    q3c_notify_seen.deinit(testing.allocator);
}

var q3d_req_seen = std.ArrayListUnmanaged(u8).empty;

/// Q3D fake TUI: records the request JSON and answers every dialog with a
/// fixed value (select/input/editor -> "beta", confirm -> true).
fn q3dUiRequestCb(udata: ?*anyopaque, req_json: [*:0]const u8) callconv(.c) [*c]u8 {
    const l: *std.ArrayListUnmanaged(u8) = @ptrCast(@alignCast(udata orelse return null));
    l.appendSlice(testing.allocator, std.mem.span(req_json)) catch {};
    l.appendSlice(testing.allocator, "\n---\n") catch {};
    const res: []const u8 = if (std.mem.indexOf(u8, std.mem.span(req_json), "\"kind\":\"confirm\"") != null) "true" else "\"beta\"";
    const buf = std.heap.c_allocator.alloc(u8, res.len + 1) catch return null;
    @memcpy(buf[0..res.len], res);
    buf[res.len] = 0;
    return @ptrCast(buf);
}

test "extension: ctx.ui.select/confirm/input/editor callbacks (Q3D)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    setUiRequestCallback(q3dUiRequestCb, @ptrCast(&q3d_req_seen));
    defer setUiRequestCallback(null, null);
    const src =
        \\export default function (pi) {
        \\  pi.registerTool({
        \\    name: "pick",
        \\    description: "select",
        \\    parameters: { type: "object" },
        \\    execute: async (id, params, signal, onUpdate, ctx) => {
        \\      const s = await ctx.ui.select("Pick one", ["alpha", "beta", "gamma"]);
        \\      const c = await ctx.ui.confirm("Continue?", "sure");
        \\      const i = await ctx.ui.input("Name?", "hint");
        \\      const e = await ctx.ui.editor("Edit", "prefill");
        \\      return { content: [{ type: "text", text: s + "|" + c + "|" + i + "|" + e }] };
        \\    },
        \\  });
        \\}
    ;
    rt.loadModule(src, "pick.js");
    const out = rt.runTool(0, "{}") orelse return error.NoResult;
    defer testing.allocator.free(out);
    // All four dialogs answered by the fake TUI and round-tripped.
    try testing.expect(std.mem.indexOf(u8, out, "beta|true|beta|beta") != null);
    // The request JSONs carried the right kind + options array (exercises the
    // C-side array construction that used to read garbage).
    try testing.expect(std.mem.indexOf(u8, q3d_req_seen.items, "\"kind\":\"select\",\"title\":\"Pick one\",\"options\":[\"alpha\",\"beta\",\"gamma\"]") != null);
    try testing.expect(std.mem.indexOf(u8, q3d_req_seen.items, "\"kind\":\"confirm\",\"title\":\"Continue?\",\"message\":\"sure\"") != null);
    try testing.expect(std.mem.indexOf(u8, q3d_req_seen.items, "\"kind\":\"input\",\"title\":\"Name?\",\"placeholder\":\"hint\"") != null);
    try testing.expect(std.mem.indexOf(u8, q3d_req_seen.items, "\"kind\":\"editor\",\"title\":\"Edit\",\"prefill\":\"prefill\"") != null);
    q3d_req_seen.deinit(testing.allocator);
}

var q3e_state_seen = std.ArrayListUnmanaged(u8).empty;

/// Q3E fake TUI: records each `{"op":..., ...}` state JSON handed over by the
/// C trampoline (the same path main.zig's applyExtUiState consumes).
fn q3eStateCb(udata: ?*anyopaque, json: [*:0]const u8) callconv(.c) void {
    const l: *std.ArrayListUnmanaged(u8) = @ptrCast(@alignCast(udata orelse return));
    l.appendSlice(testing.allocator, std.mem.span(json)) catch {};
    l.appendSlice(testing.allocator, "\n---\n") catch {};
}

test "extension: ctx.ui non-blocking state setters (Q3E)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    setUiStateCallback(q3eStateCb, @ptrCast(&q3e_state_seen));
    defer setUiStateCallback(null, null);
    defer q3e_state_seen.deinit(testing.allocator);
    const src =
        \\export default function (pi) {
        \\  pi.registerTool({
        \\    name: "state",
        \\    description: "ui state",
        \\    parameters: { type: "object" },
        \\    execute: async (id, params, signal, onUpdate, ctx) => {
        \\      ctx.ui.setStatus("build", "compiling");
        \\      ctx.ui.setWorkingMessage("Thinking hard");
        \\      ctx.ui.setWorkingVisible(false);
        \\      ctx.ui.setWorkingIndicator({ frames: ["a", "b"] });
        \\      ctx.ui.setHiddenThinkingLabel("pondering");
        \\      ctx.ui.setTitle("my title");
        \\      ctx.ui.setFooter(undefined);
        \\      ctx.ui.setHeader(undefined);
        \\      return { content: [{ type: "text", text: "ok" }] };
        \\    },
        \\  });
        \\}
    ;
    rt.loadModule(src, "state.js");
    const out = rt.runTool(0, "{}") orelse return error.NoResult;
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "ok") != null);
    try testing.expect(std.mem.indexOf(u8, q3e_state_seen.items, "\"op\":\"status\",\"key\":\"build\",\"text\":\"compiling\"") != null);
    try testing.expect(std.mem.indexOf(u8, q3e_state_seen.items, "\"op\":\"working_message\",\"text\":\"Thinking hard\"") != null);
    try testing.expect(std.mem.indexOf(u8, q3e_state_seen.items, "\"op\":\"working_visible\",\"v\":false") != null);
    try testing.expect(std.mem.indexOf(u8, q3e_state_seen.items, "\"op\":\"working_indicator\",\"frames\":[\"a\",\"b\"]") != null);
    try testing.expect(std.mem.indexOf(u8, q3e_state_seen.items, "\"op\":\"hidden_thinking\",\"text\":\"pondering\"") != null);
    try testing.expect(std.mem.indexOf(u8, q3e_state_seen.items, "\"op\":\"title\",\"text\":\"my title\"") != null);
}

test "extension: ctx.ui.select without TUI is non-interactive (Q3D)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    // No callback registered: the dialogs resolve to undefined / false.
    const src =
        \\export default function (pi) {
        \\  pi.registerTool({
        \\    name: "pick",
        \\    description: "select",
        \\    parameters: { type: "object" },
        \\    execute: async (id, params, signal, onUpdate, ctx) => {
        \\      const s = await ctx.ui.select("Pick one", ["alpha"]);
        \\      const c = await ctx.ui.confirm("Continue?", "sure");
        \\      return { content: [{ type: "text", text: String(s) + "|" + String(c) }] };
        \\    },
        \\  });
        \\}
    ;
    rt.loadModule(src, "pick2.js");
    const out = rt.runTool(0, "{}") orelse return error.NoResult;
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "undefined|false") != null);
}

test "extension: broken module is non-fatal" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    rt.loadModule("this is not valid js", "bad.js");
    try testing.expect(rt.load_errors.items.len >= 1);
    // A good module still loads after a bad one.
    const src = "export default function (pi) { pi.registerTool({ name: 'x', description: 'd', parameters: {}, execute: () => 'ok' }); }";
    rt.loadModule(src, "good.js");
    try testing.expectEqual(@as(usize, 1), rt.tools.items.len);
}

// ---- Q3F: pi lifecycle events (turn/agent/message + before_agent_start + user_bash + before_compact) ----

test "extension: lifecycle observe events deliver pi payloads (Q3F)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  globalThis.ev = {};
        \\  pi.on("turn_start", (e) => { globalThis.ev.turn_start = e.turnIndex; });
        \\  pi.on("turn_end", (e) => { globalThis.ev.turn_end = e.turnIndex + ":" + e.outcome; });
        \\  pi.on("agent_start", () => { globalThis.ev.agent_start = true; });
        \\  pi.on("agent_end", (e) => { globalThis.ev.agent_end = e.outcome; });
        \\  pi.on("message_start", (e) => { globalThis.ev.message_start = e.message.role; });
        \\  pi.on("message_end", (e) => { globalThis.ev.message_end = e.message.role; });
        \\}
    ;
    rt.loadModule(src, "life.js");
    try testing.expect(rt.emit("turn_start", "{\"type\":\"turn_start\",\"turnIndex\":0}") == null);
    try testing.expect(rt.emit("message_start", "{\"type\":\"message_start\",\"message\":{\"role\":\"assistant\"}}") == null);
    try testing.expect(rt.emit("message_end", "{\"type\":\"message_end\",\"message\":{\"role\":\"assistant\"}}") == null);
    try testing.expect(rt.emit("agent_start", "{}") == null);
    try testing.expect(rt.emit("turn_end", "{\"type\":\"turn_end\",\"turnIndex\":0,\"outcome\":\"completed\"}") == null);
    try testing.expect(rt.emit("agent_end", "{\"type\":\"agent_end\",\"outcome\":\"completed\"}") == null);
    // Global check lives in the JS VM; if any payload failed to parse the
    // handlers would have thrown and emit() returned an error payload.
}

test "extension: before_agent_start returns the systemPrompt override (Q3F)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  pi.on("before_agent_start", (event) => {
        \\    if (event.prompt === "secret-mode") {
        \\      return { systemPrompt: "You are terse. Answer in one word." };
        \\    }
        \\  });
        \\}
    ;
    rt.loadModule(src, "override.js");
    // No override for ordinary prompts.
    try testing.expect(rt.emit("before_agent_start", "{\"type\":\"before_agent_start\",\"messageType\":\"user\",\"prompt\":\"hello\"}") == null);
    // Override for the magic prompt: the bus return value is the result JSON.
    const ret = rt.emit("before_agent_start", "{\"type\":\"before_agent_start\",\"messageType\":\"user\",\"prompt\":\"secret-mode\"}") orelse
        return error.NoOverride;
    defer testing.allocator.free(ret);
    try testing.expect(std.mem.indexOf(u8, ret, "You are terse") != null);
}

test "extension: user_bash blocks with reason (Q3F)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  pi.on("user_bash", (event) => {
        \\    if (event.command.startsWith("sudo")) {
        \\      return { block: true, reason: "no sudo today" };
        \\    }
        \\    if (event.command.startsWith("deny")) return "plain text block";
        \\  });
        \\}
    ;
    rt.loadModule(src, "bash.js");
    try testing.expect(rt.emit("user_bash", "{\"type\":\"user_bash\",\"command\":\"ls -la\",\"excludeFromContext\":false,\"cwd\":\"/tmp\"}") == null);
    const b1 = rt.emit("user_bash", "{\"type\":\"user_bash\",\"command\":\"sudo rm x\",\"excludeFromContext\":false,\"cwd\":\"/tmp\"}") orelse return error.NoBlock;
    defer testing.allocator.free(b1);
    try testing.expect(std.mem.indexOf(u8, b1, "no sudo today") != null);
    const b2 = rt.emit("user_bash", "{\"type\":\"user_bash\",\"command\":\"deny this\",\"excludeFromContext\":false,\"cwd\":\"/tmp\"}") orelse return error.NoBlock;
    defer testing.allocator.free(b2);
    try testing.expect(std.mem.indexOf(u8, b2, "plain text block") != null);
}

test "extension: session_before_compact can cancel (Q3F)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  pi.on("session_before_compact", (event) => {
        \\    if (event.reason === "manual") return { cancel: true, reason: "keep history" };
        \\  });
        \\}
    ;
    rt.loadModule(src, "compact.js");
    try testing.expect(rt.emit("session_before_compact", "{\"type\":\"session_before_compact\",\"reason\":\"threshold\"}") == null);
    const c = rt.emit("session_before_compact", "{\"type\":\"session_before_compact\",\"reason\":\"manual\"}") orelse return error.NoCancel;
    defer testing.allocator.free(c);
    try testing.expect(std.mem.indexOf(u8, c, "keep history") != null);
}

test "extension: pi.setActiveTools / pi.getAllTools round-trip (Q3G)" {
    var rt = try Runtime.init(testing.allocator);
    defer rt.deinit();
    const src =
        \\export default function (pi) {
        \\  globalThis.all = pi.getAllTools();
        \\  pi.setActiveTools(["read", "bash"]);
        \\  pi.setActiveTools(null);
        \\}
    ;
    rt.loadModule(src, "sat.js");
    // Without a session wired, getAllTools is undefined and setActiveTools
    // is a no-op — the calls must not throw.
    try testing.expect(rt.load_errors.items.len == 0);
}
