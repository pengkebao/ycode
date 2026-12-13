/*
 * Codemode C trampolines for the QuickJS wrapper (src/js/codemode.zig).
 *
 * rpi-zig runs QuickJS natively (not as WASM in a worker thread, like pi), so
 * a script's `tools.<name>(args)` is a *synchronous* host call: the C function
 * below turns the JS args into a JSON string and calls back into Zig, which
 * dispatches to the tool. No worker, no message bridge, no promise pumping for
 * the tool call itself. Part of the Q2 codemode (Scheme A; MIT, same as
 * quickjs).
 *
 * The Zig runner (codemode.zig `setup`/`run`) wires up:
 *   - one C function per tool on a global `tools` object (magic = tool index)
 *   - `text(v)`, `console.log(...)`, `image(v)`, `exit()`, `store(k,v)`, `load(k)`
 *
 * Output and the store live in process-global char buffers. Only one codemode
 * script runs at a time in this build, so the runner resets them before each
 * run and reads them back after.
 */
#include "quickjs.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

/* Tool names the runner registered; tool `i`'s C function carries magic `i`. */
const char *zpi_cm_tool_names[512];
int zpi_cm_tool_count = 0;

/* api() result, filled by the Zig executor (name "__api__"). */
#define ZPI_CM_API_MAX 512
char zpi_cm_api_names[ZPI_CM_API_MAX][128];
char zpi_cm_api_descs[ZPI_CM_API_MAX][512];
int zpi_cm_api_count = 0;

/* The Zig executor: (name, args_json, user) -> malloc'd JSON result string,
 * or NULL on error (see zpi_cm_tool_error / zpi_cm_tool_err). Set by the
 * runner before a run. */
char *(*zpi_cm_executor)(const char *name, const char *args_json, void *user) = 0;

/* The Zig models.* executor: (method, args_json) -> malloc'd JSON result
 * string, or NULL on error (message via zpi_cm_tool_set_error). The per-run
 * provider (a *ModelsProvider) is held separately in zpi_cm_models_provider so
 * it doesn't collide with the context opaque (which is the Sandbox). Both are
 * set by the codemode tool for the duration of a run; NULL disables the global. */
char *(*zpi_cm_models_executor)(const char *method, const char *args_json) = 0;
void *zpi_cm_models_provider = 0;
void zpi_cm_models_set_provider(void *p) { zpi_cm_models_provider = p; }
int zpi_cm_tool_error = 0;
char zpi_cm_tool_err[512];
void zpi_cm_tool_set_error(const char *msg) {
    zpi_cm_tool_error = 1;
    size_t n = msg ? strlen(msg) : 0;
    if (n > 511) n = 511;
    memcpy(zpi_cm_tool_err, msg ? msg : "", n);
    zpi_cm_tool_err[n] = 0;
}
void zpi_cm_tool_clear_error(void) {
    zpi_cm_tool_error = 0;
    zpi_cm_tool_err[0] = 0;
}

/* ---- output buffer -------------------------------------------------------- */
static char *zpi_cm_out_ptr = 0;
static size_t zpi_cm_out_cap = 0;
static size_t zpi_cm_out_len_ = 0;

void zpi_cm_out_reset(char *buf, size_t cap) {
    zpi_cm_out_ptr = buf;
    zpi_cm_out_cap = cap;
    zpi_cm_out_len_ = 0;
    if (cap) buf[0] = 0;
}
size_t zpi_cm_out_length(void) { return zpi_cm_out_len_; }
void zpi_cm_out_append(const char *s, size_t n) {
    if (!zpi_cm_out_ptr || !n) return;
    if (zpi_cm_out_len_ + n + 1 > zpi_cm_out_cap)
        n = (zpi_cm_out_len_ + 1 < zpi_cm_out_cap) ? zpi_cm_out_cap - zpi_cm_out_len_ - 1 : 0;
    if (n <= 0) return;
    memcpy(zpi_cm_out_ptr + zpi_cm_out_len_, s, n);
    zpi_cm_out_len_ += n;
    zpi_cm_out_ptr[zpi_cm_out_len_] = 0;
}

/* ---- store buffer --------------------------------------------------------- */
static char *zpi_cm_store_buf = 0;
static size_t zpi_cm_store_cap = 0;
void zpi_cm_store_reset(char *buf, size_t cap, const char *init) {
    zpi_cm_store_buf = buf;
    zpi_cm_store_cap = cap;
    if (!buf) return;
    if (init && init[0]) {
        size_t n = strlen(init);
        if (n + 1 > cap) n = cap - 1;
        memcpy(buf, init, n);
        buf[n] = 0;
    } else {
        buf[0] = 0;
    }
}
const char *zpi_cm_store_get(void) { return zpi_cm_store_buf ? zpi_cm_store_buf : ""; }

/* ---- abort ---------------------------------------------------------------- */
#include <time.h>
static uint64_t zpi_cm_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)(ts.tv_nsec / 1000000ull);
}
uint64_t zpi_cm_clock_ms(void) { return zpi_cm_now_ms(); }

static int cm_abort = 0;
void zpi_cm_set_abort(int b) { cm_abort = b; }
/* Wall-clock deadline (ms, zpi_cm_clock_ms space); 0 = no deadline. */
static unsigned long long zpi_cm_deadline = 0;
void zpi_cm_deadline_ms(unsigned long long d) { zpi_cm_deadline = d; }
/* QuickJS interrupt handler: int (JSRuntime *rt, void *opaque). Fires when
 * aborted or when the wall-clock deadline has passed. */
int zpi_cm_interrupt(JSRuntime *rt, void *opaque) {
    (void)rt; (void)opaque;
    if (cm_abort) return 1;
    if (zpi_cm_deadline && zpi_cm_clock_ms() >= zpi_cm_deadline) return 1;
    return 0;
}

/* Throw a JS Error carrying `msg` as its message. Returns JS_EXCEPTION. */
JSValue zpi_cm_throw(JSContext *ctx, const char *msg) {
    JSValue err = JS_NewError(ctx);
    JSValue m = JS_NewString(ctx, msg ? msg : "error");
    JS_SetPropertyStr(ctx, err, "message", m); /* steals m */
    return JS_Throw(ctx, err);                 /* takes ownership of err */
}

/* Forward declaration: the promise-returning tool call used by the case/
 * punctuation-insensitive fallback (defined below). */
JSValue zpi_cm_tool_call(JSContext *ctx, JSValueConst this_val, int argc,
                         JSValueConst *argv);

/* ---- host functions ------------------------------------------------------- */

/* `tools.<name>(args)`: args is the single JS value (the tool's argument
 * object). Runs the tool synchronously and parses the JSON result back.
 * `magic` is the tool index. The executor's user pointer is the sandbox,
 * taken from the context opaque (so parallel codemode runs dispatch to the
 * right sandbox). */
JSValue zpi_cm_tool_fn(JSContext *ctx, JSValueConst this_val, int argc,
                       JSValueConst *argv, int magic, JSValue *func_data) {
    (void)this_val; (void)func_data;
    if (magic < 0 || magic >= zpi_cm_tool_count)
        return zpi_cm_throw(ctx, "codemode: bad tool id");
    const char *name = zpi_cm_tool_names[magic];
    if (!name) return zpi_cm_throw(ctx, "codemode: unknown tool");
    void *user = JS_GetContextOpaque(ctx); /* the Sandbox */
    /* Serialize the args object to JSON (so objects don't become "[object Object]"). */
    char *args_dup = 0;
    const char *args = "null";
    if (argc >= 1 && !JS_IsUndefined(argv[0])) {
        JSValue j = JS_JSONStringify(ctx, argv[0], 0, 0);
        if (!JS_IsException(j)) {
            const char *js = JS_ToCString(ctx, j);
            if (js) {
                args_dup = (char *)malloc(strlen(js) + 1);
                if (args_dup) { strcpy(args_dup, js); args = args_dup; }
                JS_FreeCString(ctx, js);
            }
            JS_FreeValue(ctx, j);
        }
    }
    zpi_cm_tool_clear_error();
    char *result = 0;
    if (zpi_cm_executor) result = zpi_cm_executor(name, args, user);
    free(args_dup);
    if (!result)
        return zpi_cm_throw(ctx, zpi_cm_tool_error ? zpi_cm_tool_err : "tool failed");
    JSValue v = JS_ParseJSON(ctx, result, strlen(result), "<tool>");
    free(result);
    if (JS_IsException(v)) return JS_EXCEPTION;
    return v;
}

/* Build a JS array of {name, description} objects from the C-side api()
 * result tables (parallel 2-D char arrays, NUL-terminated rows). */
JSValue zpi_cm_api_array(JSContext *ctx, int count) {
    JSValue arr = JS_NewArray(ctx);
    for (int i = 0; i < count && i < ZPI_CM_API_MAX; i++) {
        JSValue obj = JS_NewObject(ctx);
        JS_SetPropertyStr(ctx, obj, "name", JS_NewString(ctx, zpi_cm_api_names[i]));
        JS_SetPropertyStr(ctx, obj, "description", JS_NewString(ctx, zpi_cm_api_descs[i]));
        JS_SetPropertyUint32(ctx, arr, (uint32_t)i, obj); /* steals obj */
    }
    return arr;
}

/* `api(...names)`: discovery. Each string arg names a tool (resolved
 * case/punctuation-insensitively); with no args it lists every tool. The
 * Zig executor fills zpi_cm_api_* and this builds a JS array of
 * {name, description} objects. */
JSValue zpi_cm_api_fn(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    char *args_dup = 0;
    const char *args = "[]";
    if (argc > 0) {
        JSValue arr = JS_NewArray(ctx);
        for (int i = 0; i < argc; i++) JS_SetPropertyUint32(ctx, arr, (uint32_t)i, JS_DupValue(ctx, argv[i]));
        JSValue j = JS_JSONStringify(ctx, arr, 0, 0);
        JS_FreeValue(ctx, arr);
        if (!JS_IsException(j)) {
            const char *js = JS_ToCString(ctx, j);
            if (js) {
                args_dup = (char *)malloc(strlen(js) + 1);
                if (args_dup) { strcpy(args_dup, js); args = args_dup; }
                JS_FreeCString(ctx, js);
            }
            JS_FreeValue(ctx, j);
        }
    }
    void *user = JS_GetContextOpaque(ctx);
    zpi_cm_tool_clear_error();
    zpi_cm_api_count = 0;
    if (zpi_cm_executor) zpi_cm_executor("__api__", args, user);
    free(args_dup);
    if (zpi_cm_tool_error)
        return zpi_cm_throw(ctx, zpi_cm_tool_err);
    return zpi_cm_api_array(ctx, zpi_cm_api_count);
}

/* `text(value)`: append a text item. */
JSValue zpi_cm_text_fn(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc >= 1) {
        const char *s = JS_ToCString(ctx, argv[0]);
        if (s) { zpi_cm_out_append(s, strlen(s)); JS_FreeCString(ctx, s); }
    }
    return JS_UNDEFINED;
}

/* `console.log(...)` / friends: args space-separated, newline-terminated. */
JSValue zpi_cm_console_fn(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    for (int i = 0; i < argc; i++) {
        if (i) zpi_cm_out_append(" ", 1);
        const char *s = JS_ToCString(ctx, argv[i]);
        if (s) { zpi_cm_out_append(s, strlen(s)); JS_FreeCString(ctx, s); }
    }
    zpi_cm_out_append("\n", 1);
    return JS_UNDEFINED;
}

/* `image(value)`: placeholder (real image blocks are Q2-later). */
JSValue zpi_cm_image_fn(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)ctx; (void)this_val; (void)argc; (void)argv;
    zpi_cm_out_append("[image]\n", 9);
    return JS_UNDEFINED;
}

/* `exit()`: stop the script successfully. Throws a sentinel the runner
 * recognizes (it is not a real error). */
JSValue zpi_cm_exit_fn(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    return zpi_cm_throw(ctx, "__zpi_cm_exit__");
}

/* `store(key, value)`: set a JSON value, or delete the key when value is
 * undefined. */
JSValue zpi_cm_store_fn(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) { JS_ThrowTypeError(ctx, "store() key must be a string"); return JS_EXCEPTION; }
    JSValue obj = JS_ParseJSON(ctx, zpi_cm_store_get(), strlen(zpi_cm_store_get()), "<store>");
    if (JS_IsException(obj)) return JS_EXCEPTION;
    const char *key = JS_ToCString(ctx, argv[0]);
    if (!key) { JS_FreeValue(ctx, obj); return JS_EXCEPTION; }
    if (argc >= 2 && !JS_IsUndefined(argv[1])) {
        JS_SetPropertyStr(ctx, obj, key, JS_DupValue(ctx, argv[1]));
    } else {
        JSAtom a = JS_NewAtom(ctx, key);
        JSValue del = JS_DeleteProperty(ctx, obj, a, 0);
        JS_FreeValue(ctx, del);
        JS_FreeAtom(ctx, a);
    }
    JSValue j = JS_JSONStringify(ctx, obj, 0, 0);
    if (!JS_IsException(j)) {
        const char *out = JS_ToCString(ctx, j);
        if (out && zpi_cm_store_buf && strlen(out) + 1 <= zpi_cm_store_cap)
            strcpy(zpi_cm_store_buf, out);
        if (out) JS_FreeCString(ctx, out);
        JS_FreeValue(ctx, j);
    }
    JS_FreeCString(ctx, key);
    JS_FreeValue(ctx, obj);
    return JS_UNDEFINED;
}

/* models.* dispatch: serialize args to JSON, call the Zig models executor,
 * parse the JSON result back into a JS value. The 5 models methods all route
 * through here with a distinct `method` string. pi's classify/generateImages
 * do NOT throw on provider errors — the result carries stopReason "error" —
 * so a NULL return (a real failure, e.g. unknown method) is the only throw. */
JSValue zpi_cm_models_call(JSContext *ctx, JSValueConst this_val, int argc,
                           JSValueConst *argv, int magic, JSValue *func_data) {
    (void)this_val; (void)func_data;
    static const char *methods[] = {
        "getModelsOfType", "getAvailableOfType", "getModelOfType",
        "classify", "generateImages",
    };
    if (magic < 0 || magic > 4)
        return zpi_cm_throw(ctx, "codemode: bad models method");
    if (!zpi_cm_models_executor)
        return zpi_cm_throw(ctx, "codemode: models unavailable");
    /* Build the args array: every element is embedded raw (JS_DupValue). A
     * string arg arrives as a JSON string; an object/array arg arrives as a
     * JSON object/array. Zig unpacks positionally and re-serializes object
     * args as needed. (Stringifying strings here would double-encode them.) */
    JSValue arr = JS_NewArray(ctx);
    for (int i = 0; i < argc && i < 3; i++) {
        JS_SetPropertyUint32(ctx, arr, (uint32_t)i, JS_DupValue(ctx, argv[i]));
    }
    JSValue jarr = JS_JSONStringify(ctx, arr, 0, 0);
    JS_FreeValue(ctx, arr);
    if (JS_IsException(jarr)) return JS_EXCEPTION;
    const char *args = JS_ToCString(ctx, jarr);
    JS_FreeValue(ctx, jarr);
    if (!args) return JS_EXCEPTION;
    char *args_dup = (char *)malloc(strlen(args) + 1);
    if (!args_dup) { JS_FreeCString(ctx, args); return zpi_cm_throw(ctx, "codemode: oom"); }
    strcpy(args_dup, args);
    JS_FreeCString(ctx, args);
    zpi_cm_tool_clear_error();
    char *result = zpi_cm_models_executor(methods[magic], args_dup);
    free(args_dup);
    if (!result)
        return zpi_cm_throw(ctx, zpi_cm_tool_error ? zpi_cm_tool_err : "models call failed");
    JSValue v = JS_ParseJSON(ctx, result, strlen(result), "<models>");
    free(result);
    if (JS_IsException(v)) return JS_EXCEPTION;
    return v;
}

/* `load(key)`: read a JSON value from the store. */
JSValue zpi_cm_load_fn(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) return JS_UNDEFINED;
    JSValue obj = JS_ParseJSON(ctx, zpi_cm_store_get(), strlen(zpi_cm_store_get()), "<store>");
    if (JS_IsException(obj)) return JS_EXCEPTION;
    const char *key = JS_ToCString(ctx, argv[0]);
    JSValue v = JS_GetPropertyStr(ctx, obj, key ? key : "");
    if (key) JS_FreeCString(ctx, key);
    JS_FreeValue(ctx, obj);
    return v;
}

/* Case/punctuation-insensitive tool access, mirroring pi's JS Proxy get trap.
 * The Zig runner wraps the tools object in a Proxy whose get trap is this
 * function. It receives (target, prop): if `target` has an own property
 * `prop` (a registered tool or helper) it returns it unchanged; otherwise it
 * records the raw property name and returns a JS function (args) =>
 * Promise<result>. Awaiting that promise runs the tool after a normalized
 * (lowercase, [a-z0-9]) lookup in Zig, so `tools.ECHO` resolves to the
 * registered `echo`. The pending name is a process global (one codemode
 * script at a time). */
static char zpi_cm_pending_tool[256];
JSValue zpi_cm_proxy_get(JSContext *ctx, JSValueConst this_val, int argc,
                         JSValueConst *argv) {
    (void)this_val;
    if (argc < 2) return JS_UNDEFINED;
    JSValue target = JS_DupValue(ctx, argv[0]);
    JSValue prop = JS_DupValue(ctx, argv[1]);
    const char *pname = JS_ToCString(ctx, prop);
    if (!pname) {
        /* Non-string prop (Symbol): default behavior. */
        JSValue v = JS_GetProperty(ctx, target, prop);
        JS_FreeValue(ctx, target);
        JS_FreeValue(ctx, prop);
        return v;
    }
    JSAtom atom = JS_NewAtom(ctx, pname);
    int has = atom ? JS_HasProperty(ctx, target, atom) : 0;
    if (atom) JS_FreeAtom(ctx, atom);
    JS_FreeValue(ctx, prop);
    if (has > 0) {
        JSValue v = JS_GetPropertyStr(ctx, target, pname);
        JS_FreeCString(ctx, pname);
        JS_FreeValue(ctx, target);
        return v;
    }
    size_t n = strlen(pname);
    if (n >= sizeof(zpi_cm_pending_tool)) n = sizeof(zpi_cm_pending_tool) - 1;
    memcpy(zpi_cm_pending_tool, pname, n);
    zpi_cm_pending_tool[n] = 0;
    JS_FreeCString(ctx, pname);
    JS_FreeValue(ctx, target);
    JSCFunctionType ft = { .generic = zpi_cm_tool_call };
    return JS_NewCFunction2(ctx, ft.generic, "tool", 1, JS_CFUNC_generic, 0);
}
/* The function returned by zpi_cm_tool_fallback: (args) => Promise<result>.
 * Runs the tool synchronously via the Zig executor (which normalizes
 * zpi_cm_pending_tool) and resolves a promise with the parsed result. */
JSValue zpi_cm_tool_call(JSContext *ctx, JSValueConst this_val, int argc,
                         JSValueConst *argv) {
    (void)this_val;
    const char *name = zpi_cm_pending_tool[0] ? zpi_cm_pending_tool : "";
    char *args_dup = 0;
    const char *args = "null";
    if (argc >= 1 && !JS_IsUndefined(argv[0])) {
        JSValue j = JS_JSONStringify(ctx, argv[0], 0, 0);
        if (!JS_IsException(j)) {
            const char *js = JS_ToCString(ctx, j);
            if (js) {
                args_dup = (char *)malloc(strlen(js) + 1);
                if (args_dup) { strcpy(args_dup, js); args = args_dup; }
                JS_FreeCString(ctx, js);
            }
            JS_FreeValue(ctx, j);
        }
    }
    void *user = JS_GetContextOpaque(ctx);
    zpi_cm_tool_clear_error();
    char *result = 0;
    if (zpi_cm_executor) result = zpi_cm_executor(name, args, user);
    free(args_dup);
    JSValue promise, resolving_funcs[2];
    promise = JS_NewPromiseCapability(ctx, resolving_funcs);
    JSValue resolve = resolving_funcs[0];
    JSValue reject = resolving_funcs[1];
    if (!result) {
        JSValue err = JS_NewError(ctx);
        JSValue m = JS_NewString(ctx, zpi_cm_tool_error ? zpi_cm_tool_err : "tool failed");
        JS_SetPropertyStr(ctx, err, "message", m); /* steals m */
        JSValue call = JS_Call(ctx, reject, JS_UNDEFINED, 1, &err);
        JS_FreeValue(ctx, call);
        JS_FreeValue(ctx, err);
    } else {
        JSValue v = JS_ParseJSON(ctx, result, strlen(result), "<tool>");
        free(result);
        JSValue call = JS_Call(ctx, resolve, JS_UNDEFINED, 1, &v);
        JS_FreeValue(ctx, call);
        JS_FreeValue(ctx, v);
    }
    JS_FreeValue(ctx, resolve);
    JS_FreeValue(ctx, reject);
    return promise;
}

/* ---- linkable C-function creators ---------------------------------------- */
/* JS_NewCFunction / JS_NewCFunctionMagic are static inline in quickjs.h, so
 * they are not linkable symbols for the Zig wrapper. Re-expose them here. */
JSValue zpi_cm_new_cfunction(JSContext *ctx, JSCFunction *func, const char *name, int length) {
    return JS_NewCFunction2(ctx, func, name, length, JS_CFUNC_generic, 0);
}
JSValue zpi_cm_new_cfunction_magic(JSContext *ctx, JSCFunctionMagic *func, const char *name,
                                   int length, int magic) {
    JSCFunctionType ft = { .generic_magic = func };
    return JS_NewCFunction2(ctx, ft.generic, name, length, JS_CFUNC_generic_magic, magic);
}
