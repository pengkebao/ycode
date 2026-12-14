/*
 * Extension-runtime C trampolines (src/js/extension.zig) — Q3, Scheme A.
 *
 * An extension is an ES module whose default export is a factory function
 *   function (pi) { pi.on(...); pi.registerTool(...); pi.registerCommand(...); }
 * The Zig runner (extension.zig) builds a `pi` object with C host functions
 * bound to this file's globals, evals the module, invokes the factory, and
 * later dispatches lifecycle/tool events to the registered handlers.
 *
 * Like codemode, this is a synchronous host bridge: handlers/commands/tools are
 * stored in process-global tables (JS function values + NUL-terminated strings)
 * and looked up by index. Only one extension runtime is active per process in
 * this build, so the tables are globals.
 */
#include "quickjs.h"
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

/* ---- handler table -------------------------------------------------------- */
#define ZPI_EXT_MAX_HANDLERS 256
static char zpi_ext_handler_names[ZPI_EXT_MAX_HANDLERS][128];
static JSValue zpi_ext_handlers[ZPI_EXT_MAX_HANDLERS];
static int zpi_ext_handler_count = 0;
/* ZPI_EXT_DEBUG=1: extension emit exceptions go to stderr (shipping debug aid). */
int zpi_ext_emit_debug = 0;

/* ---- tool table ----------------------------------------------------------- */
#define ZPI_EXT_MAX_TOOLS 128
static char zpi_ext_tool_names[ZPI_EXT_MAX_TOOLS][128];
static char zpi_ext_tool_descs[ZPI_EXT_MAX_TOOLS][512];
static char zpi_ext_tool_params[ZPI_EXT_MAX_TOOLS][4096];
static JSValue zpi_ext_tool_exec[ZPI_EXT_MAX_TOOLS];
static int zpi_ext_tool_count = 0;

/* ---- command table -------------------------------------------------------- */
#define ZPI_EXT_MAX_COMMANDS 128
static char zpi_ext_cmd_names[ZPI_EXT_MAX_COMMANDS][128];
static char zpi_ext_cmd_descs[ZPI_EXT_MAX_COMMANDS][512];
static JSValue zpi_ext_cmd_handlers[ZPI_EXT_MAX_COMMANDS];
static int zpi_ext_cmd_count = 0;

int zpi_ext_handler_count_get(void) { return zpi_ext_handler_count; }
int zpi_ext_tool_count_get(void) { return zpi_ext_tool_count; }
int zpi_ext_cmd_count_get(void) { return zpi_ext_cmd_count; }

/* The `pi` object under construction (set once before the factory runs). */
static JSValue zpi_ext_pi = JS_UNDEFINED;

static JSValue zpi_ext_throw(JSContext *ctx, const char *msg);
static JSValue zpi_ext_make_ctxobj(JSContext *ctx);

/* ---- Zig callbacks (Q3C: pi.appendUsage, ctx.ui.notify) ------------------ */
typedef void (*zpi_ext_string_cb)(void *udata, const char *json);
static zpi_ext_string_cb zpi_ext_append_usage_cb = 0;
static void *zpi_ext_append_usage_udata = 0;
static zpi_ext_string_cb zpi_ext_notify_cb = 0;
static void *zpi_ext_notify_udata = 0;

void zpi_ext_set_append_usage(zpi_ext_string_cb cb, void *udata) {
    zpi_ext_append_usage_cb = cb;
    zpi_ext_append_usage_udata = udata;
}

void zpi_ext_set_ui_notify(zpi_ext_string_cb cb, void *udata) {
    zpi_ext_notify_cb = cb;
    zpi_ext_notify_udata = udata;
}

/* ---- Q3E: non-blocking extension UI state setters ------------------------
 * ctx.ui.setStatus/setWorkingMessage/setWorkingVisible/setWorkingIndicator/
 * setHiddenThinkingLabel/setTitle build a small JSON object and hand it to
 * the Zig callback, which applies the state to the TUI. setFooter/setHeader
 * (JS component factories) are accepted as no-ops: zpi's TUI renders its own
 * footer/header and cannot host arbitrary JS components. */
typedef void (*zpi_ext_ui_state_cb)(void *udata, const char *json);
static zpi_ext_ui_state_cb zpi_ext_ui_state = 0;
static void *zpi_ext_ui_state_udata = 0;

void zpi_ext_set_ui_state(zpi_ext_ui_state_cb cb, void *udata) {
    zpi_ext_ui_state = cb;
    zpi_ext_ui_state_udata = udata;
}

/* Escape a C string for embedding inside a JSON string literal. */
static size_t zpi_ext_json_escape(char *dst, size_t cap, const char *src) {
    size_t o = 0;
    if (!src) return 0;
    for (const char *p = src; *p && o + 8 < cap; p++) {
        unsigned char c = (unsigned char)*p;
        if (c == '"') { dst[o++] = '\\'; dst[o++] = '"'; }
        else if (c == '\\') { dst[o++] = '\\'; dst[o++] = '\\'; }
        else if (c == '\n') { dst[o++] = '\\'; dst[o++] = 'n'; }
        else if (c == '\r') { dst[o++] = '\\'; dst[o++] = 'r'; }
        else if (c == '\t') { dst[o++] = '\\'; dst[o++] = 't'; }
        else if (c < 0x20) { o += (size_t)snprintf(dst + o, cap - o, "\\u%04x", c); }
        else { dst[o++] = (char)c; }
    }
    return o;
}

/* Append `,"key":"<escaped src>"` to buf (no-op when src is NULL). */
static size_t zpi_ext_json_str_field(char *buf, size_t used, size_t cap,
                                     const char *key, const char *src) {
    if (!src) return used;
    size_t o = (size_t)snprintf(buf + used, cap - used, ",\"%s\":\"", key);
    used += o;
    o = zpi_ext_json_escape(buf + used, cap - used, src);
    used += o;
    used += (size_t)snprintf(buf + used, cap - used, "\"");
    return used;
}

/* ---- Q3D: interactive UI callbacks (ctx.ui.select/confirm/input/editor) ---
 * The Zig callback runs a nested blocking modal on the thread that is blocked
 * in the JS eval (main or the turn watcher) and returns a malloc'd JSON value:
 *   null | true | false | "string".
 * The C trampoline parses that JSON back into a JSValue. */
typedef char *(*zpi_ext_ui_request_cb)(void *udata, const char *req_json);
static zpi_ext_ui_request_cb zpi_ext_ui_request = 0;
/* pi.setActiveTools(["a","b"]) / pi.getAllTools(): JSON names-array in and
 * out. setActiveTools forwards the requested list (null/undefined resets to
 * "all tools"); getAllTools expects the Zig callback to RETURN a malloc'd
 * JSON array (freed here with free()). */
static zpi_ext_string_cb zpi_ext_set_active_tools_cb = 0;
static void *zpi_ext_set_active_tools_udata = 0;
static zpi_ext_ui_request_cb zpi_ext_get_all_tools_cb = 0;
static void *zpi_ext_get_all_tools_udata = 0;

void zpi_ext_set_active_tools(zpi_ext_string_cb cb, void *udata) {
    zpi_ext_set_active_tools_cb = cb;
    zpi_ext_set_active_tools_udata = udata;
}

void zpi_ext_set_get_all_tools(zpi_ext_ui_request_cb cb, void *udata) {
    zpi_ext_get_all_tools_cb = cb;
    zpi_ext_get_all_tools_udata = udata;
}
static void *zpi_ext_ui_request_udata = 0;

void zpi_ext_set_ui_request(zpi_ext_ui_request_cb cb, void *udata) {
    zpi_ext_ui_request = cb;
    zpi_ext_ui_request_udata = udata;
}

/* Build a request object from the JS args, hand it to Zig, and parse the
 * returned JSON value back into a JSValue. `kind` distinguishes the dialog. */
static JSValue zpi_ext_ui_do_request(JSContext *ctx, const char *kind, int argc,
                                     JSValueConst *argv, int has_options) {
    if (!zpi_ext_ui_request) return JS_UNDEFINED; /* no TUI: non-interactive */
    JSValue req = JS_NewObject(ctx);
    char kind_buf[16];
    snprintf(kind_buf, sizeof(kind_buf), "%s", kind);
    JS_SetPropertyStr(ctx, req, "kind", JS_NewString(ctx, kind_buf)); /* steals */
    /* title = argv[0] (string). */
    if (argc >= 1) {
        JSValue t = JS_ToString(ctx, argv[0]);
        if (JS_IsException(t)) { JS_FreeValue(ctx, req); return JS_EXCEPTION; }
        JS_SetPropertyStr(ctx, req, "title", t); /* steals */
    } else {
        JS_SetPropertyStr(ctx, req, "title", JS_NewString(ctx, "")); /* steals */
    }
    if (has_options && argc >= 2 && JS_IsArray(ctx, argv[1])) {
        JSValue arr = JS_GetPropertyStr(ctx, argv[1], "length");
        int n = 0;
        JS_ToInt32(ctx, &n, arr);
        JS_FreeValue(ctx, arr);
        if (n < 0) n = 0;
        JSValue out = JS_NewArray(ctx);
        for (int i = 0; i < n && i < 512; i++) {
            JSValue item = JS_GetPropertyUint32(ctx, argv[1], (uint32_t)i);
            JSValue s = JS_ToString(ctx, item);
            JS_FreeValue(ctx, item);
            if (JS_IsException(s)) { JS_FreeValue(ctx, out); JS_FreeValue(ctx, req); return JS_EXCEPTION; }
            JS_SetPropertyUint32(ctx, out, (uint32_t)i, s); /* steals */
        }
        JS_SetPropertyStr(ctx, req, "options", out); /* steals */
    }
    if (argc >= 2 && !has_options) {
        /* confirm: message; input: placeholder; editor: prefill. */
        const char *field = (strcmp(kind, "confirm") == 0) ? "message"
                              : (strcmp(kind, "editor") == 0) ? "prefill" : "placeholder";
        JSValue p = JS_ToString(ctx, argv[1]);
        if (JS_IsException(p)) { JS_FreeValue(ctx, req); return JS_EXCEPTION; }
        JS_SetPropertyStr(ctx, req, field, p); /* steals */
    }
    JSValue j = JS_JSONStringify(ctx, req, 0, 0);
    JS_FreeValue(ctx, req);
    if (JS_IsException(j)) return JS_EXCEPTION;
    const char *s = JS_ToCString(ctx, j);
    JS_FreeValue(ctx, j);
    if (!s) return JS_UNDEFINED;
    const char *res_json = zpi_ext_ui_request(zpi_ext_ui_request_udata, s);
    JS_FreeCString(ctx, s);
    if (!res_json) return JS_UNDEFINED; /* cancelled / no answer */
    JSValue res = JS_ParseJSON(ctx, res_json, strlen(res_json), "<ui>");
    free(res_json); /* Zig allocated it with the c allocator */
    if (JS_IsException(res)) return JS_EXCEPTION;
    return res;
}

/* ---- pi.appendUsage(record) ---------------------------------------------- */
/* record = { kind, provider, model, usage, note? }. Serialized to JSON and
 * handed to the Zig callback (session store writes a type:"usage" entry). */
JSValue zpi_ext_append_usage_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) return zpi_ext_throw(ctx, "pi.appendUsage(record) needs a record");
    if (!zpi_ext_append_usage_cb) return JS_UNDEFINED; /* no session: no-op */
    JSValue j = JS_JSONStringify(ctx, argv[0], 0, 0);
    if (JS_IsException(j)) return JS_EXCEPTION;
    const char *s = JS_ToCString(ctx, j);
    JS_FreeValue(ctx, j);
    if (s) {
        zpi_ext_append_usage_cb(zpi_ext_append_usage_udata, s);
        JS_FreeCString(ctx, s);
    }
    return JS_UNDEFINED;
}

/* ---- pi.setActiveTools(names | null) -------------------------------------- */
/* names = JSON array of tool names to keep active; null/undefined resets to
 * "all tools". Forwarded to the Zig side (Session.active_tool_override), which
 * filters the wire request AND rejects execution of tools outside the list. */
JSValue zpi_ext_set_active_tools_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                    JSValueConst *argv) {
    (void)this_val;
    if (!zpi_ext_set_active_tools_cb) return JS_UNDEFINED; /* no session: no-op */
    if (argc >= 1 && (JS_IsNull(argv[0]) || JS_IsUndefined(argv[0]))) {
        zpi_ext_set_active_tools_cb(zpi_ext_set_active_tools_udata, "null");
        return JS_UNDEFINED;
    }
    if (argc < 1 || !JS_IsArray(ctx, argv[0]))
        return zpi_ext_throw(ctx, "pi.setActiveTools(names) needs an array of tool names (or null)");
    JSValue j = JS_JSONStringify(ctx, argv[0], 0, 0);
    if (JS_IsException(j)) return JS_EXCEPTION;
    const char *s = JS_ToCString(ctx, j);
    JS_FreeValue(ctx, j);
    if (s) {
        zpi_ext_set_active_tools_cb(zpi_ext_set_active_tools_udata, s);
        JS_FreeCString(ctx, s);
    }
    return JS_UNDEFINED;
}

/* ---- pi.getAllTools() ------------------------------------------------------ */
/* Returns [{name, description}] for every REGISTERED tool (active or not),
 * sourced from the Zig registry via a query callback (malloc'd JSON, freed
 * here). */
JSValue zpi_ext_get_all_tools_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                 JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    if (!zpi_ext_get_all_tools_cb) return JS_UNDEFINED;
    char *json = zpi_ext_get_all_tools_cb(zpi_ext_get_all_tools_udata, "{}");
    if (!json) return JS_UNDEFINED;
    JSValue v = JS_ParseJSON(ctx, json, strlen(json), "<allTools>");
    free(json);
    if (JS_IsException(v)) return JS_EXCEPTION;
    return v;
}

/* ---- ctx.ui.notify(text) -------------------------------------------------- */
/* Non-blocking note rendered by the TUI (zpi_ext_notify_cb). */
JSValue zpi_ext_ui_notify_fn(JSContext *ctx, JSValueConst this_val, int argc,
                             JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) return JS_UNDEFINED;
    if (!zpi_ext_notify_cb) return JS_UNDEFINED;
    const char *s = JS_ToCString(ctx, argv[0]);
    if (s) {
        zpi_ext_notify_cb(zpi_ext_notify_udata, s);
        JS_FreeCString(ctx, s);
    }
    return JS_UNDEFINED;
}

/* ---- ctx.ui.select(title, options) ---------------------------------------
 * Returns the chosen option string, or undefined when cancelled. */
JSValue zpi_ext_ui_select_fn(JSContext *ctx, JSValueConst this_val, int argc,
                             JSValueConst *argv) {
    (void)this_val;
    return zpi_ext_ui_do_request(ctx, "select", argc, argv, 1);
}

/* ---- ctx.ui.confirm(title, message) --------------------------------------
 * Returns a boolean (Esc = false). */
JSValue zpi_ext_ui_confirm_fn(JSContext *ctx, JSValueConst this_val, int argc,
                              JSValueConst *argv) {
    (void)this_val;
    JSValue r = zpi_ext_ui_do_request(ctx, "confirm", argc, argv, 0);
    if (JS_IsUndefined(r)) { JS_FreeValue(ctx, r); return JS_NewBool(ctx, 0); }
    int b = JS_ToBool(ctx, r);
    return JS_NewBool(ctx, b > 0);
}

/* ---- ctx.ui.input(title, placeholder) ------------------------------------
 * Returns the typed string, or undefined when cancelled. */
JSValue zpi_ext_ui_input_fn(JSContext *ctx, JSValueConst this_val, int argc,
                            JSValueConst *argv) {
    (void)this_val;
    return zpi_ext_ui_do_request(ctx, "input", argc, argv, 0);
}

/* ---- ctx.ui.editor(title, prefill) ---------------------------------------
 * Returns the edited string, or undefined when cancelled. */
JSValue zpi_ext_ui_editor_fn(JSContext *ctx, JSValueConst this_val, int argc,
                             JSValueConst *argv) {
    (void)this_val;
    return zpi_ext_ui_do_request(ctx, "editor", argc, argv, 0);
}

/* ---- Q3E: non-blocking state setters -------------------------------------
 * Each builds `{"op":..., ...}` and hands it to the Zig state callback. */

/* ctx.ui.setStatus(key, text) — footer status text; text undefined clears. */
JSValue zpi_ext_ui_set_status_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                 JSValueConst *argv) {
    (void)this_val;
    if (argc < 1 || !zpi_ext_ui_state) return JS_UNDEFINED;
    char buf[1024];
    size_t used = (size_t)snprintf(buf, sizeof(buf), "{\"op\":\"status\"");
    const char *key = (argc >= 1) ? JS_ToCString(ctx, argv[0]) : 0;
    const char *text = (argc >= 2 && !JS_IsUndefined(argv[1]) && !JS_IsNull(argv[1]))
                           ? JS_ToCString(ctx, argv[1]) : 0;
    used = zpi_ext_json_str_field(buf, used, sizeof(buf), "key", key);
    used = zpi_ext_json_str_field(buf, used, sizeof(buf), "text", text);
    used += (size_t)snprintf(buf + used, sizeof(buf) - used, "}");
    (void)used;
    if (key) JS_FreeCString(ctx, key);
    if (text) JS_FreeCString(ctx, text);
    zpi_ext_ui_state(zpi_ext_ui_state_udata, buf);
    return JS_UNDEFINED;
}

/* ctx.ui.setWorkingMessage(message) — top-border label during streaming. */
JSValue zpi_ext_ui_set_working_message_fn(JSContext *ctx, JSValueConst this_val,
                                          int argc, JSValueConst *argv) {
    (void)this_val;
    if (!zpi_ext_ui_state) return JS_UNDEFINED;
    char buf[512];
    size_t used = (size_t)snprintf(buf, sizeof(buf), "{\"op\":\"working_message\"");
    const char *msg = (argc >= 1 && !JS_IsUndefined(argv[0]) && !JS_IsNull(argv[0]))
                          ? JS_ToCString(ctx, argv[0]) : 0;
    used = zpi_ext_json_str_field(buf, used, sizeof(buf), "text", msg);
    used += (size_t)snprintf(buf + used, sizeof(buf) - used, "}");
    (void)used;
    if (msg) JS_FreeCString(ctx, msg);
    zpi_ext_ui_state(zpi_ext_ui_state_udata, buf);
    return JS_UNDEFINED;
}

/* ctx.ui.setWorkingVisible(visible) — show/hide the working loader row. */
JSValue zpi_ext_ui_set_working_visible_fn(JSContext *ctx, JSValueConst this_val,
                                          int argc, JSValueConst *argv) {
    (void)this_val;
    if (!zpi_ext_ui_state) return JS_UNDEFINED;
    char buf[128];
    int b = (argc >= 1) ? JS_ToBool(ctx, argv[0]) : 1;
    snprintf(buf, sizeof(buf), "{\"op\":\"working_visible\",\"v\":%s}", b ? "true" : "false");
    zpi_ext_ui_state(zpi_ext_ui_state_udata, buf);
    return JS_UNDEFINED;
}

/* ctx.ui.setWorkingIndicator(options) — spinner frames; [] hides it. */
JSValue zpi_ext_ui_set_working_indicator_fn(JSContext *ctx, JSValueConst this_val,
                                            int argc, JSValueConst *argv) {
    (void)this_val;
    if (!zpi_ext_ui_state) return JS_UNDEFINED;
    char buf[1024];
    size_t used = (size_t)snprintf(buf, sizeof(buf), "{\"op\":\"working_indicator\"");
    if (argc >= 1 && JS_IsObject(argv[0])) {
        JSValue frames = JS_GetPropertyStr(ctx, argv[0], "frames");
        if (!JS_IsException(frames) && JS_IsArray(ctx, frames)) {
            JSValue len = JS_GetPropertyStr(ctx, frames, "length");
            int n = 0;
            JS_ToInt32(ctx, &n, len);
            JS_FreeValue(ctx, len);
            if (n < 0) n = 0;
            for (int i = 0; i < n && i < 16; i++) {
                JSValue it = JS_GetPropertyUint32(ctx, frames, (uint32_t)i);
                const char *s = JS_ToCString(ctx, it);
                const char *pre = (i == 0) ? ",\"frames\":[" : ",";
                size_t o = (size_t)snprintf(buf + used, sizeof(buf) - used, "%s\"", pre);
                used += o;
                if (s) {
                    o = zpi_ext_json_escape(buf + used, sizeof(buf) - used, s);
                    used += o;
                    o = (size_t)snprintf(buf + used, sizeof(buf) - used, "\"");
                    used += o;
                    JS_FreeCString(ctx, s);
                }
                JS_FreeValue(ctx, it);
            }
            used += (size_t)snprintf(buf + used, sizeof(buf) - used, "]");
        }
        JS_FreeValue(ctx, frames);
        used += (size_t)snprintf(buf + used, sizeof(buf) - used, "}");
    } else {
        used += (size_t)snprintf(buf + used, sizeof(buf) - used, "}");
    }
    zpi_ext_ui_state(zpi_ext_ui_state_udata, buf);
    return JS_UNDEFINED;
}

/* ctx.ui.setHiddenThinkingLabel(label) — collapsed-thinking line label. */
JSValue zpi_ext_ui_set_hidden_thinking_label_fn(JSContext *ctx, JSValueConst this_val,
                                                int argc, JSValueConst *argv) {
    (void)this_val;
    if (!zpi_ext_ui_state) return JS_UNDEFINED;
    char buf[512];
    size_t used = (size_t)snprintf(buf, sizeof(buf), "{\"op\":\"hidden_thinking\"");
    const char *lab = (argc >= 1 && !JS_IsUndefined(argv[0]) && !JS_IsNull(argv[0]))
                          ? JS_ToCString(ctx, argv[0]) : 0;
    used = zpi_ext_json_str_field(buf, used, sizeof(buf), "text", lab);
    used += (size_t)snprintf(buf + used, sizeof(buf) - used, "}");
    (void)used;
    if (lab) JS_FreeCString(ctx, lab);
    zpi_ext_ui_state(zpi_ext_ui_state_udata, buf);
    return JS_UNDEFINED;
}

/* ctx.ui.setTitle(title) — terminal window/tab title. */
JSValue zpi_ext_ui_set_title_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                JSValueConst *argv) {
    (void)this_val;
    if (!zpi_ext_ui_state) return JS_UNDEFINED;
    char buf[512];
    size_t used = (size_t)snprintf(buf, sizeof(buf), "{\"op\":\"title\"");
    const char *t = (argc >= 1) ? JS_ToCString(ctx, argv[0]) : 0;
    used = zpi_ext_json_str_field(buf, used, sizeof(buf), "text", t);
    used += (size_t)snprintf(buf + used, sizeof(buf) - used, "}");
    (void)used;
    if (t) JS_FreeCString(ctx, t);
    zpi_ext_ui_state(zpi_ext_ui_state_udata, buf);
    return JS_UNDEFINED;
}

/* ctx.ui.setFooter(factory) — no-op (zpi renders its own footer). */
JSValue zpi_ext_ui_set_footer_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                 JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    return JS_UNDEFINED;
}

/* ctx.ui.setHeader(factory) — no-op (zpi renders its own header). */
JSValue zpi_ext_ui_set_header_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                 JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    return JS_UNDEFINED;
}

static JSValue zpi_ext_throw(JSContext *ctx, const char *msg) {
    JSValue err = JS_NewError(ctx);
    JSValue m = JS_NewString(ctx, msg ? msg : "extension error");
    JS_SetPropertyStr(ctx, err, "message", m); /* steals m */
    return JS_Throw(ctx, err);                 /* takes ownership of err */
}

/* Copy a JS string value into a fixed-width NUL-terminated row. */
static void zpi_ext_copy_str(JSContext *ctx, JSValue v, char *dst, size_t cap) {
    const char *s = JS_ToCString(ctx, v);
    if (s) {
        size_t n = strlen(s);
        if (n >= cap) n = cap - 1;
        memcpy(dst, s, n);
        dst[n] = 0;
        JS_FreeCString(ctx, s);
    } else {
        dst[0] = 0;
    }
}

/* ---- pi.on(name, handler) ------------------------------------------------- */
JSValue zpi_ext_on_fn(JSContext *ctx, JSValueConst this_val, int argc,
                      JSValueConst *argv) {
    (void)this_val;
    if (argc < 2) return zpi_ext_throw(ctx, "pi.on(name, handler) needs 2 args");
    if (!JS_IsFunction(ctx, argv[1]))
        return zpi_ext_throw(ctx, "pi.on handler must be a function");
    if (zpi_ext_handler_count >= ZPI_EXT_MAX_HANDLERS)
        return zpi_ext_throw(ctx, "too many extension handlers");
    zpi_ext_copy_str(ctx, argv[0], zpi_ext_handler_names[zpi_ext_handler_count], 128);
    zpi_ext_handlers[zpi_ext_handler_count] = JS_DupValue(ctx, argv[1]);
    zpi_ext_handler_count += 1;
    return JS_UNDEFINED;
}

/* ---- pi.registerTool({name, description, parameters, execute}) ------------ */
JSValue zpi_ext_register_tool_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                 JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) return zpi_ext_throw(ctx, "pi.registerTool(tool) needs an object");
    JSValue obj = argv[0];
    JSValue name = JS_GetPropertyStr(ctx, obj, "name");
    JSValue desc = JS_GetPropertyStr(ctx, obj, "description");
    JSValue params = JS_GetPropertyStr(ctx, obj, "parameters");
    JSValue exec = JS_GetPropertyStr(ctx, obj, "execute");
    if (!JS_IsFunction(ctx, exec)) {
        JS_FreeValue(ctx, name); JS_FreeValue(ctx, desc);
        JS_FreeValue(ctx, params); JS_FreeValue(ctx, exec);
        return zpi_ext_throw(ctx, "registerTool: execute must be a function");
    }
    if (zpi_ext_tool_count >= ZPI_EXT_MAX_TOOLS) {
        JS_FreeValue(ctx, name); JS_FreeValue(ctx, desc);
        JS_FreeValue(ctx, params); JS_FreeValue(ctx, exec);
        return zpi_ext_throw(ctx, "too many extension tools");
    }
    int i = zpi_ext_tool_count;
    zpi_ext_copy_str(ctx, name, zpi_ext_tool_names[i], 128);
    zpi_ext_copy_str(ctx, desc, zpi_ext_tool_descs[i], 512);
    /* parameters may be a JSON Schema object or a string; serialize to JSON. */
    zpi_ext_tool_params[i][0] = 0;
    if (!JS_IsUndefined(params) && !JS_IsNull(params)) {
        JSValue j = JS_JSONStringify(ctx, params, 0, 0);
        if (!JS_IsException(j)) {
            const char *s = JS_ToCString(ctx, j);
            if (s) {
                size_t n = strlen(s);
                if (n >= 4096) n = 4095;
                memcpy(zpi_ext_tool_params[i], s, n);
                zpi_ext_tool_params[i][n] = 0;
                JS_FreeCString(ctx, s);
            }
            JS_FreeValue(ctx, j);
        }
    }
    zpi_ext_tool_exec[i] = JS_DupValue(ctx, exec);
    zpi_ext_tool_count += 1;
    JS_FreeValue(ctx, name); JS_FreeValue(ctx, desc);
    JS_FreeValue(ctx, params); JS_FreeValue(ctx, exec);
    return JS_UNDEFINED;
}

/* ---- pi.registerCommand(name, {description, handler}) --------------------- */
JSValue zpi_ext_register_command_fn(JSContext *ctx, JSValueConst this_val, int argc,
                                    JSValueConst *argv) {
    (void)this_val;
    if (argc < 2) return zpi_ext_throw(ctx, "pi.registerCommand(name, def) needs 2 args");
    JSValue name = JS_GetPropertyStr(ctx, argv[1], "description");
    JSValue handler = JS_GetPropertyStr(ctx, argv[1], "handler");
    if (!JS_IsFunction(ctx, handler)) {
        JS_FreeValue(ctx, name); JS_FreeValue(ctx, handler);
        return zpi_ext_throw(ctx, "registerCommand: handler must be a function");
    }
    if (zpi_ext_cmd_count >= ZPI_EXT_MAX_COMMANDS) {
        JS_FreeValue(ctx, name); JS_FreeValue(ctx, handler);
        return zpi_ext_throw(ctx, "too many extension commands");
    }
    int i = zpi_ext_cmd_count;
    const char *n = JS_ToCString(ctx, argv[0]);
    if (n) {
        size_t len = strlen(n);
        if (len >= 128) len = 127;
        memcpy(zpi_ext_cmd_names[i], n, len);
        zpi_ext_cmd_names[i][len] = 0;
        JS_FreeCString(ctx, n);
    }
    zpi_ext_copy_str(ctx, name, zpi_ext_cmd_descs[i], 512);
    zpi_ext_cmd_handlers[i] = JS_DupValue(ctx, handler);
    zpi_ext_cmd_count += 1;
    JS_FreeValue(ctx, name); JS_FreeValue(ctx, handler);
    return JS_UNDEFINED;
}

/* Get the name/description/parameters of a registered tool by index into
 * malloc'd NUL-terminated strings (caller frees). Returns 0 on bad index. */
int zpi_ext_tool_get(int i, char **name, char **desc, char **params) {
    if (i < 0 || i >= zpi_ext_tool_count) return 0;
    *name = (char *)malloc(strlen(zpi_ext_tool_names[i]) + 1);
    *desc = (char *)malloc(strlen(zpi_ext_tool_descs[i]) + 1);
    *params = (char *)malloc(strlen(zpi_ext_tool_params[i]) + 1);
    if (!*name || !*desc || !*params) return 0;
    strcpy(*name, zpi_ext_tool_names[i]);
    strcpy(*desc, zpi_ext_tool_descs[i]);
    strcpy(*params, zpi_ext_tool_params[i]);
    return 1;
}

/* Get the name/description of a registered command by index into malloc'd
 * NUL-terminated strings (caller frees). Returns 0 on bad index. */
int zpi_ext_cmd_get(int i, char **name, char **desc) {
    if (i < 0 || i >= zpi_ext_cmd_count) return 0;
    *name = (char *)malloc(strlen(zpi_ext_cmd_names[i]) + 1);
    *desc = (char *)malloc(strlen(zpi_ext_cmd_descs[i]) + 1);
    if (!*name || !*desc) return 0;
    strcpy(*name, zpi_ext_cmd_names[i]);
    strcpy(*desc, zpi_ext_cmd_descs[i]);
    return 1;
}

/* Get the event name of a registered handler by index (returns a pointer to
 * the static row; valid until the runtime is freed). Returns NULL on bad index. */
const char *zpi_ext_handler_name_get(int i) {
    if (i < 0 || i >= zpi_ext_handler_count) return 0;
    return zpi_ext_handler_names[i];
}

/* Linkable C-function creator (JS_NewCFunction is static inline in quickjs.h). */
JSValue zpi_ext_new_cfunction(JSContext *ctx, JSCFunction *func, const char *name, int length) {
    return JS_NewCFunction2(ctx, func, name, length, JS_CFUNC_generic, 0);
}

/* ---- dispatch one event to one handler ----------------------------------- */
/* zpi_ext_invoke_handler(ctx, handler_index, event_json): builds the event
 * object by parsing event_json and calls handlers[handler_index](event, ctx).
 * Returns the handler's return value (possibly a promise; the runner pumps
 * jobs). event_json is the full event payload, pre-built by the Zig runner. */
JSValue zpi_ext_invoke_handler(JSContext *ctx, int handler_index,
                               const char *event_json) {
    if (handler_index < 0 || handler_index >= zpi_ext_handler_count)
        return zpi_ext_throw(ctx, "bad handler id");
    JSValue event = JS_ParseJSON(ctx, event_json ? event_json : "{}",
                                 event_json ? strlen(event_json) : 0, "<event>");
    if (JS_IsException(event)) return JS_EXCEPTION;
    /* Minimal ctx: hasUI=false in Q3A (no interactive UI yet). */
    JSValue ctxobj = zpi_ext_make_ctxobj(ctx);
    JSValueConst argv[2] = { event, ctxobj };
    JSValue ret = JS_Call(ctx, zpi_ext_handlers[handler_index], JS_UNDEFINED, 2, argv);
    JS_FreeValue(ctx, event);
    JS_FreeValue(ctx, ctxobj);
    return ret;
}

/* ---- command execution from Zig ------------------------------------------ */
/* zpi_ext_run_command(ctx, cmd_index, args_json): calls
 * cmd_handlers[cmd_index](args, ctxobj) and returns the value (the runner
 * pumps jobs + serializes). */
JSValue zpi_ext_run_command(JSContext *ctx, int cmd_index, const char *args_json) {
    if (cmd_index < 0 || cmd_index >= zpi_ext_cmd_count)
        return zpi_ext_throw(ctx, "bad command id");
    JSValue args = JS_ParseJSON(ctx, args_json ? args_json : "null",
                                args_json ? strlen(args_json) : 0, "<args>");
    if (JS_IsException(args)) return JS_EXCEPTION;
    JSValue ctxobj = zpi_ext_make_ctxobj(ctx);
    JSValueConst argv[2] = { args, ctxobj };
    JSValue ret = JS_Call(ctx, zpi_ext_cmd_handlers[cmd_index], JS_UNDEFINED, 2, argv);
    JS_FreeValue(ctx, args);
    JS_FreeValue(ctx, ctxobj);
    return ret;
}

/* ---- extension-tool execution from Zig ----------------------------------- */
/* zpi_ext_run_tool(ctx, tool_index, args_json): calls
 * tool_exec[tool_index](toolCallId, params, signal, onUpdate, ctxobj) with the
 * parsed args as params. Returns the execute() return value (possibly a
 * promise; the Zig runner pumps jobs and serializes it). */
JSValue zpi_ext_run_tool(JSContext *ctx, int tool_index, const char *args_json) {
    if (tool_index < 0 || tool_index >= zpi_ext_tool_count)
        return zpi_ext_throw(ctx, "bad tool id");
    JSValue params = JS_ParseJSON(ctx, args_json ? args_json : "null",
                                  args_json ? strlen(args_json) : 0, "<args>");
    if (JS_IsException(params)) return JS_EXCEPTION;
    JSValue ctxobj = zpi_ext_make_ctxobj(ctx);
    JSValueConst argv[5] = {
        JS_NewString(ctx, "ext"), /* toolCallId */
        params,
        JS_UNDEFINED, /* signal */
        JS_UNDEFINED, /* onUpdate */
        ctxobj,
    };
    JSValue ret = JS_Call(ctx, zpi_ext_tool_exec[tool_index], JS_UNDEFINED, 5, argv);
    JS_FreeValue(ctx, argv[0]);
    JS_FreeValue(ctx, params);
    JS_FreeValue(ctx, ctxobj);
    return ret;
}

/* Build the second-arg ctx object: { hasUI, ui: { notify } }. hasUI is true
 * when a Zig notify callback is registered (Q3C). */
JSValue zpi_ext_make_ctxobj(JSContext *ctx) {
    JSValue ctxobj = JS_NewObject(ctx);
    JSValue ui = JS_NewObject(ctx);
    JSValue notify = zpi_ext_new_cfunction(ctx, zpi_ext_ui_notify_fn, "notify", 1);
    JSValue select = zpi_ext_new_cfunction(ctx, zpi_ext_ui_select_fn, "select", 2);
    JSValue confirm = zpi_ext_new_cfunction(ctx, zpi_ext_ui_confirm_fn, "confirm", 2);
    JSValue input = zpi_ext_new_cfunction(ctx, zpi_ext_ui_input_fn, "input", 2);
    JSValue editor = zpi_ext_new_cfunction(ctx, zpi_ext_ui_editor_fn, "editor", 2);
    JSValue set_status = zpi_ext_new_cfunction(ctx, zpi_ext_ui_set_status_fn, "setStatus", 2);
    JSValue set_wmsg = zpi_ext_new_cfunction(ctx, zpi_ext_ui_set_working_message_fn, "setWorkingMessage", 1);
    JSValue set_wvis = zpi_ext_new_cfunction(ctx, zpi_ext_ui_set_working_visible_fn, "setWorkingVisible", 1);
    JSValue set_wind = zpi_ext_new_cfunction(ctx, zpi_ext_ui_set_working_indicator_fn, "setWorkingIndicator", 1);
    JSValue set_think = zpi_ext_new_cfunction(ctx, zpi_ext_ui_set_hidden_thinking_label_fn, "setHiddenThinkingLabel", 1);
    JSValue set_title = zpi_ext_new_cfunction(ctx, zpi_ext_ui_set_title_fn, "setTitle", 1);
    JSValue set_footer = zpi_ext_new_cfunction(ctx, zpi_ext_ui_set_footer_fn, "setFooter", 1);
    JSValue set_header = zpi_ext_new_cfunction(ctx, zpi_ext_ui_set_header_fn, "setHeader", 1);
    JS_SetPropertyStr(ctx, ui, "notify", notify);   /* steals */
    JS_SetPropertyStr(ctx, ui, "select", select);   /* steals */
    JS_SetPropertyStr(ctx, ui, "confirm", confirm); /* steals */
    JS_SetPropertyStr(ctx, ui, "input", input);     /* steals */
    JS_SetPropertyStr(ctx, ui, "editor", editor);   /* steals */
    JS_SetPropertyStr(ctx, ui, "setStatus", set_status);       /* steals */
    JS_SetPropertyStr(ctx, ui, "setWorkingMessage", set_wmsg); /* steals */
    JS_SetPropertyStr(ctx, ui, "setWorkingVisible", set_wvis); /* steals */
    JS_SetPropertyStr(ctx, ui, "setWorkingIndicator", set_wind); /* steals */
    JS_SetPropertyStr(ctx, ui, "setHiddenThinkingLabel", set_think); /* steals */
    JS_SetPropertyStr(ctx, ui, "setTitle", set_title);             /* steals */
    JS_SetPropertyStr(ctx, ui, "setFooter", set_footer);           /* steals */
    JS_SetPropertyStr(ctx, ui, "setHeader", set_header);           /* steals */
    JS_SetPropertyStr(ctx, ctxobj, "ui", ui);     /* steals ui */
    JS_SetPropertyStr(ctx, ctxobj, "hasUI", JS_NewBool(ctx, zpi_ext_ui_request != 0)); /* steals */
    return ctxobj;
}

/* ---- teardown: free owned JS values -------------------------------------- */
void zpi_ext_free_values(JSContext *ctx) {
    for (int i = 0; i < zpi_ext_handler_count; i++) JS_FreeValue(ctx, zpi_ext_handlers[i]);
    for (int i = 0; i < zpi_ext_tool_count; i++) JS_FreeValue(ctx, zpi_ext_tool_exec[i]);
    for (int i = 0; i < zpi_ext_cmd_count; i++) JS_FreeValue(ctx, zpi_ext_cmd_handlers[i]);
    if (!JS_IsUndefined(zpi_ext_pi)) JS_FreeValue(ctx, zpi_ext_pi);
    zpi_ext_pi = JS_UNDEFINED;
    zpi_ext_handler_count = 0;
    zpi_ext_tool_count = 0;
    zpi_ext_cmd_count = 0;
}

/* ---- build the pi object and run the factory ----------------------------- */
/* zpi_ext_build_pi(ctx): constructs the pi object with on/registerTool/
 * registerCommand bound to the C functions, stores it in zpi_ext_pi, and
 * returns it. The runner then calls the module's default export with it. */
JSValue zpi_ext_build_pi(JSContext *ctx) {
    if (!JS_IsUndefined(zpi_ext_pi)) {
        JS_FreeValue(ctx, zpi_ext_pi);
        zpi_ext_pi = JS_UNDEFINED;
    }
    JSValue pi = JS_NewObject(ctx);
    JSValue on = zpi_ext_new_cfunction(ctx, zpi_ext_on_fn, "on", 2);
    JSValue rt = zpi_ext_new_cfunction(ctx, zpi_ext_register_tool_fn, "registerTool", 1);
    JSValue rc = zpi_ext_new_cfunction(ctx, zpi_ext_register_command_fn, "registerCommand", 2);
    JSValue au = zpi_ext_new_cfunction(ctx, zpi_ext_append_usage_fn, "appendUsage", 1);
    JSValue sat = zpi_ext_new_cfunction(ctx, zpi_ext_set_active_tools_fn, "setActiveTools", 1);
    JSValue gat = zpi_ext_new_cfunction(ctx, zpi_ext_get_all_tools_fn, "getAllTools", 0);
    JS_SetPropertyStr(ctx, pi, "on", on);              /* steals */
    JS_SetPropertyStr(ctx, pi, "registerTool", rt);    /* steals */
    JS_SetPropertyStr(ctx, pi, "registerCommand", rc); /* steals */
    JS_SetPropertyStr(ctx, pi, "appendUsage", au);     /* steals */
    JS_SetPropertyStr(ctx, pi, "setActiveTools", sat); /* steals */
    JS_SetPropertyStr(ctx, pi, "getAllTools", gat);    /* steals */
    zpi_ext_pi = pi;
    return pi;
}

/* Free a malloc'd string returned by zpi_ext_tool_get / zpi_ext_cmd_get. */
void zpi_ext_free_c(void *p) {
    free(p);
}
