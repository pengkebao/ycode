//! llama.cpp router integration (pi C3, 1.8/1.9).
//!
//! pi ships llama.cpp support as an extension (`extensions/llama/`) that talks
//! to a `llama-server --router` HTTP API: `GET /models` lists models with
//! their status (loaded / sleeping / unloaded / downloading), plus
//! load/unload/download endpoints and an SSE progress stream. This module is
//! the pure, unit-testable core of that integration — no HTTP yet (the client
//! + TUI dialog + provider registration build on top of it):
//!
//!   * `normalizeServerUrl` / `inferenceUrl` — URL plumbing (pi client.js).
//!   * `RouterModel` + `parseCatalog` — the `GET /models` entry shape.
//!   * `contextWindowOf` — runtime > configured(--ctx-size) > cached >
//!     trained (n_ctx_train / context_length) > 128000 (pi provider.js).
//!   * `Kind` + `classify` + `rank`/`label` — preset / models-dir / hf-cache /
//!     preset-repo / preset-draft classification and sort order (pi
//!     model-kind.js).
//!   * `toConfigModel` / `toChatModels` — map a router model to a
//!     `config.Model` (api=openai-completions, zero cost, inference base URL,
//!     reasoning detected from the chat template).
//!
//! The router reports `context_length` for *unloaded* models (the trained
//! context); loaded models carry `meta.n_ctx`. pi's `/model` lists these
//! alongside the built-in catalog, sorted loaded-first then by rank then id.

const std = @import("std");
const config = @import("../core/config.zig");
const platform = @import("../platform.zig");
const connect_guard = @import("connect_guard.zig");
const Model = config.Config.Model;

pub const PROVIDER_ID = "llama.cpp";
pub const DEFAULT_SERVER_URL = "http://127.0.0.1:9931";

/// The llama.cpp router HTTP client (pi extensions/llama/client.js). Talks to
/// a `llama-server --router` instance: `GET /models` lists models with their
/// status; `POST /models/load` / `/models/unload` manage residency. Download
/// + SSE progress are deferred (they need a long-lived SSE stream).
pub const Client = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    server_url: []u8, // normalized (no trailing slash / /v1)
    api_key: []const u8,
    client: std.http.Client,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, server_url: []const u8, api_key: []const u8) !Client {
        return .{
            .alloc = alloc,
            .io = io,
            .server_url = try normalizeServerUrl(alloc, server_url),
            .api_key = api_key,
            .client = .{ .allocator = alloc, .io = io },
        };
    }

    pub fn deinit(self: *Client) void {
        std.http.Client.deinit(&self.client);
        self.alloc.free(self.server_url);
    }

    /// The absolute URL for a router path (e.g. "/models"). The caller frees
    /// the returned string.
    pub fn url(self: *const Client, path: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.server_url, path });
    }

    /// `GET /models` → the router catalog (parseCatalog). The caller frees the
    /// catalog with `freeCatalog`.
    pub fn list(self: *Client) ![]RouterModel {
        const url_str = try self.url("/models");
        defer self.alloc.free(url_str);
        const uri = std.Uri.parse(url_str) catch return error.InvalidUri;
        const body = try self.doRequest(.GET, uri, "");
        defer self.alloc.free(body);
        const catalog = try parseCatalog(self.alloc, body);
        return catalog;
    }

    /// `POST /models/load` with `{"model": id}`.
    pub fn load(self: *Client, model_id: []const u8) !void {
        const url_str = try self.url("/models/load");
        defer self.alloc.free(url_str);
        const uri = std.Uri.parse(url_str) catch return error.InvalidUri;
        var buf: [1024]u8 = undefined;
        const body = jsonModelBody(&buf, model_id);
        _ = try self.doRequest(.POST, uri, body);
    }

    /// `POST /models/unload` with `{"model": id}`.
    pub fn unload(self: *Client, model_id: []const u8) !void {
        const url_str = try self.url("/models/unload");
        defer self.alloc.free(url_str);
        const uri = std.Uri.parse(url_str) catch return error.InvalidUri;
        var buf: [1024]u8 = undefined;
        const body = jsonModelBody(&buf, model_id);
        _ = try self.doRequest(.POST, uri, body);
    }

    /// `GET /props[?model=&autoload=false]` → the router's `models_autoload`
    /// flag and `chat_template` (pi client.js props). Both fields are `null`
    /// when the server omits them.
    pub const Props = struct {
        models_autoload: ?bool = null,
        chat_template: ?[]const u8 = null,
    };

    pub fn props(self: *Client, model_id: ?[]const u8) !Props {
        var path_buf: [512]u8 = undefined;
        var path: []const u8 = "/props";
        if (model_id) |m| {
            const p = std.fmt.bufPrint(&path_buf, "/props?model={s}&autoload=false", .{m}) catch "/props";
            path = p;
        }
        const url_str = try self.url(path);
        defer self.alloc.free(url_str);
        const uri = std.Uri.parse(url_str) catch return error.InvalidUri;
        const body = try self.doRequest(.GET, uri, "");
        defer self.alloc.free(body);
        var result: Props = .{};
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, body, .{}) catch return result;
        switch (parsed.value) {
            .object => |o| {
                if (o.get("models_autoload")) |v| switch (v) {
                    .bool => |b| result.models_autoload = b,
                    else => {},
                };
                if (o.get("chat_template")) |v| switch (v) {
                    .string => |s| result.chat_template = try self.alloc.dupe(u8, s),
                    else => {},
                };
            },
            else => {},
        }
        return result;
    }

    /// `POST /models` with `{"model": id}` — start a download (pi client.js
    /// download). Progress is observed via `watch` / `downloadAndWait`.
    pub fn download(self: *Client, model_id: []const u8) !void {
        const url_str = try self.url("/models");
        defer self.alloc.free(url_str);
        const uri = std.Uri.parse(url_str) catch return error.InvalidUri;
        var buf: [1024]u8 = undefined;
        const body = jsonModelBody(&buf, model_id);
        _ = try self.doRequest(.POST, uri, body);
    }

    /// An atomic cancellation flag shared between a wait loop and its caller.
    /// `true` = cancelled (pi `AbortSignal`).
    pub const Abort = std.atomic.Value(bool);

    /// A progress callback invoked from the wait loop's thread. `progress`
    /// is valid only for the duration of the call (the wait loop frees it).
    pub const ProgressFn = *const fn (progress: Progress, user: ?*anyopaque) void;

    /// `GET /models/sse` — open the long-lived SSE stream and pump `data:` JSON
    /// payloads to `onEvent` (pi client.js watch). The caller frees `uri`.
    /// Returns when the stream closes or `abort` is set.
    pub fn watch(self: *Client, onEvent: *const fn (event: SseEvent, user: ?*anyopaque) void, user: ?*anyopaque, abort: *Abort) !void {
        const url_str = try self.url("/models/sse");
        defer self.alloc.free(url_str);
        const uri = std.Uri.parse(url_str) catch return error.InvalidUri;
        // Authorization goes in the built-in field (copied by value); the
        // extra_headers slice aliases a local array_list buffer that is
        // corrupted by the time sendBodyComplete serializes it in ReleaseFast.
        const auth = if (self.api_key.len > 0)
            try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{self.api_key})
        else
            &[_]u8{};
        defer if (self.api_key.len > 0) self.alloc.free(auth);
        // request() (DNS + TCP connect + head) runs cancellably: a network
        // router that black-holes the connect otherwise hangs this thread
        // with no timeout and no cancel path (the abort flag is only checked
        // inside the SSE loop below).
        const AbShim = struct {
            flag: *Abort,
            fn check(ctx: ?*anyopaque) bool {
                const s: *@This() = @ptrCast(@alignCast(ctx.?));
                return s.flag.load(.acquire);
            }
        };
        var ab_shim = AbShim{ .flag = abort };
        const cg = connect_guard.run(
            self.io,
            &self.client,
            .GET,
            uri,
            .{
                .headers = .{
                    .authorization = if (self.api_key.len > 0) .{ .override = auth } else .omit,
                },
                .extra_headers = &.{ .{ .name = "Accept", .value = "text/event-stream" } },
                .keep_alive = false,
            },
            AbShim.check,
            &ab_shim,
        );
        var request = cg.request catch return error.Transport;
        if (request.connection) |conn| conn.closing = true;
        defer request.deinit();
        request.sendBodyComplete(&[_]u8{}) catch return error.Transport;
        var response = request.receiveHead(&[_]u8{}) catch return error.Transport;
        var rbuf: [16384]u8 = undefined;
        var reader = response.reader(&rbuf);
        while (true) {
            if (abort.load(.acquire)) break;
            const line = reader.takeDelimiterInclusive('\n') catch {
                break;
            };
            const trimmed = std.mem.trim(u8, line, " \r\n");
            if (trimmed.len == 0 or !std.mem.startsWith(u8, trimmed, "data:")) continue;
            const data = std.mem.trim(u8, trimmed["data:".len..], " \r\n");
            if (data.len == 0) continue;
            // data aliases the line buffer; parseSseEvent aliases `data`, so
            // the event is only valid inside this callback.
            if (parseSseEvent(data)) |ev| onEvent(ev, user);
        }
    }

    /// `load` then poll `list` (plus an SSE watcher) until the model is
    /// `loaded` (pi client.js loadAndWait). `onProgress` may be null. The
    /// returned entry is owned by the caller (free the id string + deinit the
    /// rest, or just free the id when built synthetically). Returns
    /// `error.Cancelled` when `abort` is set.
    pub fn loadAndWait(self: *Client, model_id: []const u8, onProgress: ?ProgressFn, user: ?*anyopaque, abort: *Abort) !RouterModel {
        // Watcher thread: a separate http.Client (std's client is not
        // thread-safe) streaming /models/sse and forwarding load progress.
        var watcher_client = std.http.Client{ .allocator = self.alloc, .io = self.io };
        defer watcher_client.deinit();
        var watcher_self = Client{
            .alloc = self.alloc,
            .io = self.io,
            .server_url = self.server_url,
            .api_key = self.api_key,
            .client = watcher_client,
        };
        var watcher = std.Thread.spawn(.{}, watchThread, .{ &watcher_self, model_id, onProgress, user, abort }) catch return error.ThreadSpawnFailed;
        defer {
            abort.store(true, .release);
            watcher.join();
        }
        try self.load(model_id);
        if (onProgress) |cb| cb(Progress{ .message = "Loading model" }, user);
        while (true) {
            if (abort.load(.acquire)) return error.Cancelled;
            const catalog = try self.list();
            defer freeCatalog(catalog, self.alloc);
            var entry: ?*const RouterModel = null;
            for (catalog) |*m| {
                if (std.mem.eql(u8, m.id, model_id)) entry = m;
            }
            if (entry) |e| {
                if (e.statusEq("loaded")) {
                    var copy = e.*;
                    copy.id = try self.alloc.dupe(u8, e.id);
                    return copy;
                }
            }
            self.io.sleep(std.Io.Duration.fromMilliseconds(250), .real) catch continue;
        }
    }

    /// `download` then poll `list` (plus an SSE watcher) until the model stops
    /// being `downloading` (pi client.js downloadAndWait). Returns the fresh
    /// catalog (owned by the caller; free with `freeCatalog`).
    pub fn downloadAndWait(self: *Client, model_id: []const u8, onProgress: ?ProgressFn, user: ?*anyopaque, abort: *Abort) ![]RouterModel {
        var watcher_client = std.http.Client{ .allocator = self.alloc, .io = self.io };
        defer watcher_client.deinit();
        var watcher_self = Client{
            .alloc = self.alloc,
            .io = self.io,
            .server_url = self.server_url,
            .api_key = self.api_key,
            .client = watcher_client,
        };
        var watcher = std.Thread.spawn(.{}, watchThread, .{ &watcher_self, model_id, onProgress, user, abort }) catch return error.ThreadSpawnFailed;
        defer {
            abort.store(true, .release);
            watcher.join();
        }
        try self.download(model_id);
        if (onProgress) |cb| cb(Progress{ .message = "Downloading model" }, user);
        var saw_downloading = false;
        var polls: u32 = 0;
        while (true) {
            if (abort.load(.acquire)) return error.Cancelled;
            const catalog = try self.list();
            defer freeCatalog(catalog, self.alloc);
            polls += 1;
            var entry: ?*const RouterModel = null;
            for (catalog) |*m| {
                if (std.mem.eql(u8, m.id, model_id)) entry = m;
            }
            if (entry) |e| {
                if (e.statusEq("downloading")) {
                    saw_downloading = true;
                    if (onProgress) |cb| {
                        if (e.status_progress) |sp| {
                            const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, sp, .{}) catch null;
                            if (parsed) |p| {
                                defer p.deinit();
                                if (parseDownloadProgress(self.alloc, p.value) catch null) |prog| {
                                    cb(prog, user);
                                    prog.free(self.alloc);
                                }
                            }
                        }
                    }
                } else if (saw_downloading or polls >= 2) {
                    const fresh = try self.list();
                    return fresh;
                }
            } else if (polls >= 2) {
                const fresh = try self.list();
                return fresh;
            }
            self.io.sleep(std.Io.Duration.fromMilliseconds(500), .real) catch continue;
        }
    }

    /// `unload` then poll `list` until the model is `unloaded` (pi client.js
    /// unloadAndWait).
    pub fn unloadAndWait(self: *Client, model_id: []const u8, abort: *const Abort) !void {
        try self.unload(model_id);
        while (true) {
            if (abort.load(.acquire)) return error.Cancelled;
            const catalog = try self.list();
            defer freeCatalog(catalog, self.alloc);
            var found = false;
            for (catalog) |m| {
                if (std.mem.eql(u8, m.id, model_id)) {
                    found = true;
                    if (!m.statusEq("unloaded")) continue;
                    return;
                }
            }
            if (!found) return;
            self.io.sleep(std.Io.Duration.fromMilliseconds(100), .real) catch continue;
        }
    }

    /// Send a request and return the full response body (drained into memory).
    /// Errors on a non-2xx status (the body is freed; the status is reported
    /// via the error union). The caller frees the returned body.
    fn doRequest(self: *Client, method: std.http.Method, uri: std.Uri, body: []const u8) ![]u8 {
        // The Authorization header is carried in the built-in `authorization`
        // field (NOT extra_headers): the extra_headers slice aliases a local
        // array_list buffer that is corrupted by the time sendBodyComplete
        // serializes it in ReleaseFast. The built-in field is copied by value.
        const auth = if (self.api_key.len > 0)
            try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{self.api_key})
        else
            &[_]u8{};
        defer if (self.api_key.len > 0) self.alloc.free(auth);
        // Only set Content-Type when there is a body — the llama.cpp router
        // tries to parse the body as JSON on GET /models when it sees the
        // header, and returns 400 for an empty body.
        var request = self.client.request(method, uri, .{
            .headers = .{
                .content_type = if (body.len > 0) .{ .override = "application/json" } else .omit,
                .authorization = if (self.api_key.len > 0) .{ .override = auth } else .omit,
            },
            .keep_alive = false,
        }) catch return error.Transport;
        if (request.connection) |conn| conn.closing = true;
        defer request.deinit();
        request.sendBodyComplete(@constCast(body)) catch return error.Transport;
        var response = request.receiveHead(&[_]u8{}) catch return error.Transport;
        var rbuf: [8192]u8 = undefined;
        var reader = response.reader(&rbuf);
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        var ebuf: [8192]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&ebuf) catch return error.Transport;
            if (n == 0) break;
            out.appendSlice(ebuf[0..n]) catch return error.OutOfMemory;
        }
        const status = @as(u16, @intFromEnum(response.head.status));
        if (status < 200 or status >= 300) {
            const msg = out.toOwnedSlice() catch &[_]u8{};
            self.alloc.free(msg);
            return error.HttpStatus;
        }
        return out.toOwnedSlice() catch return error.OutOfMemory;
    }
};

/// The SSE watcher thread body (spawned by `loadAndWait` / `downloadAndWait`).
/// Streams `/models/sse` and forwards load/download progress for `model_id`
/// to `onProgress`. The event data aliases the read buffer, so the progress is
/// parsed and delivered inside the callback. Errors are swallowed — the
/// catalog polling in the wait loop remains authoritative (pi client.js).
/// State passed to the SSE watcher's event callback (one per wait call).
const WatchState = struct {
    self: *Client,
    model_id: []const u8,
    on_progress: ?Client.ProgressFn,
    user: ?*anyopaque,
};

fn watchEventCb(ev: SseEvent, u: ?*anyopaque) void {
    const p = @as(*const WatchState, @ptrCast(@alignCast(u orelse return)));
    if (ev.model == null or ev.event == null) return;
    if (!std.mem.eql(u8, ev.model.?, p.model_id)) return;
    const evn = ev.event.?;
    if (std.mem.eql(u8, evn, "model_status") or std.mem.eql(u8, evn, "status_change")) {
        if (p.on_progress) |cb| {
            if (parseLoadProgress(p.self.alloc, ev.data) catch null) |pr| {
                cb(pr, p.user);
                pr.free(p.self.alloc);
            }
        }
    } else if (std.mem.eql(u8, evn, "download_progress")) {
        if (p.on_progress) |cb| {
            if (parseDownloadProgress(p.self.alloc, ev.data) catch null) |pr| {
                cb(pr, p.user);
                pr.free(p.self.alloc);
            }
        }
    }
}

/// The SSE watcher thread body (spawned by `loadAndWait` / `downloadAndWait`).
/// Streams `/models/sse` and forwards load/download progress for `model_id`
/// to `onProgress`. The event data aliases the read buffer, so the progress is
/// parsed and delivered inside the callback. Errors are swallowed — the
/// catalog polling in the wait loop remains authoritative (pi client.js).
fn watchThread(self: *Client, model_id: []const u8, onProgress: ?Client.ProgressFn, user: ?*anyopaque, abort: *Client.Abort) void {
    var state = WatchState{ .self = self, .model_id = model_id, .on_progress = onProgress, .user = user };
    self.watch(watchEventCb, &state, abort) catch {};
}

/// Free a catalog produced by `parseCatalog` (each model's strings + the
/// array).
pub fn freeCatalog(catalog: []const RouterModel, alloc: std.mem.Allocator) void {
    for (catalog) |*m| m.deinit(alloc);
    alloc.free(catalog);
}

/// JSON-encode `{"model":"<id>"}` for the load/unload endpoints into `buf`
/// (a caller-owned buffer that outlives the request). Model ids are repo:tag /
/// file names (no quotes/backslashes in practice), but the two are escaped to
/// be safe. Returns the used prefix of `buf`.
fn jsonModelBody(buf: []u8, model_id: []const u8) []const u8 {
    var i: usize = 0;
    buf[i] = '{'; i += 1;
    const key = "\"model\":\"";
    @memcpy(buf[i .. i + key.len], key);
    i += key.len;
    for (model_id) |c| {
        if (c == '"' or c == '\\') {
            if (i + 2 >= buf.len) break;
            buf[i] = '\\'; buf[i + 1] = c; i += 2;
        } else {
            if (i + 1 >= buf.len) break;
            buf[i] = c; i += 1;
        }
    }
    buf[i] = '"'; i += 1;
    buf[i] = '}'; i += 1;
    return buf[0..i];
}

/// A single entry from the llama.cpp router's `GET /models`. Only the fields
/// the catalog mapping needs are parsed; the rest are ignored. String fields
/// are null when the server omitted them.
pub const RouterModel = struct {
    id: []const u8,
    /// "preset" | "models_dir" | "cache" | (other) — the router's source tag.
    source: ?[]const u8 = null,
    /// Trained context length (unloaded models report it here).
    context_length: ?usize = null,
    /// Architecture output modalities (e.g. ["text"], ["decisions"]).
    output_modalities: []const []const u8 = &.{},
    /// Architecture input modalities (e.g. ["text", "image"]).
    input_modalities: []const []const u8 = &.{},
    /// Current status value: "loaded" | "sleeping" | "unloaded" | "downloading".
    status_value: ?[]const u8 = null,
    /// The `status.progress` subtree, serialized to JSON (downloading models
    /// only). Parsed by `parseDownloadProgress` when rendering progress.
    status_progress: ?[]const u8 = null,
    /// Runtime context (loaded models only).
    meta_n_ctx: ?usize = null,
    /// Trained context (loaded models only).
    meta_n_ctx_train: ?usize = null,
    /// The chat template (reasoning detected from "enable_thinking").
    chat_template: ?[]const u8 = null,
    /// The process args the router launched this model with (preset flags).
    args: []const []const u8 = &.{},

    fn statusEq(m: *const RouterModel, want: []const u8) bool {
        if (m.status_value) |sv| return std.mem.eql(u8, sv, want);
        return false;
    }

    /// Free every allocation owned by this model (only valid for a model
    /// produced by `parseCatalog`; hand-built test models own their strings).
    pub fn deinit(m: *const RouterModel, alloc: std.mem.Allocator) void {
        alloc.free(m.id);
        if (m.source) |s| alloc.free(s);
        if (m.output_modalities.len > 0) {
            for (m.output_modalities) |s| alloc.free(s);
            alloc.free(m.output_modalities);
        }
        if (m.input_modalities.len > 0) {
            for (m.input_modalities) |s| alloc.free(s);
            alloc.free(m.input_modalities);
        }
        if (m.status_value) |s| alloc.free(s);
        if (m.status_progress) |s| alloc.free(s);
        if (m.chat_template) |s| alloc.free(s);
        if (m.args.len > 0) {
            for (m.args) |s| alloc.free(s);
            alloc.free(m.args);
        }
    }
};

/// Strip trailing slashes and a trailing `/v1` (the router serves both the
/// root and `/v1` for the same endpoints). pi client.js normalizeLlamaServerUrl.
pub fn normalizeServerUrl(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len > 0 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    if (std.mem.endsWith(u8, s, "/v1")) s = s[0 .. s.len - 3];
    return alloc.dupe(u8, s);
}

/// The OpenAI-compatible inference base URL: the server root with `/v1`
/// appended (pi client.js llamaInferenceUrl).
pub fn inferenceUrl(alloc: std.mem.Allocator, server_url: []const u8) ![]u8 {
    const norm = try normalizeServerUrl(alloc, server_url);
    defer alloc.free(norm);
    return std.fmt.allocPrint(alloc, "{s}/v1", .{norm});
}

/// Whether the model is currently resident (loaded or idle-slept; the next
/// request wakes a sleeping model). pi model-kind.js llamaModelIsLoaded.
pub fn isLoaded(m: *const RouterModel) bool {
    return m.statusEq("loaded") or m.statusEq("sleeping");
}

fn modEq(mods: []const []const u8, want: []const u8) bool {
    for (mods) |x| if (std.mem.eql(u8, x, want)) return true;
    return false;
}

/// A native decision model reports "decisions" in its output modalities.
pub fn isDecisionModel(m: *const RouterModel) bool {
    return modEq(m.output_modalities, "decisions");
}

/// A chat model generates text (not decision-only). pi isChatModel.
pub fn isChatModel(m: *const RouterModel) bool {
    if (!isDecisionModel(m)) return true;
    return modEq(m.output_modalities, "text");
}

/// Context window resolution (pi provider.js contextWindowOf): runtime
/// n_ctx > configured --ctx-size/-c/-ctx > cached > trained (n_ctx_train /
/// context_length) > 128000.
pub fn contextWindowOf(m: *const RouterModel, cached: ?usize) usize {
    if (m.meta_n_ctx) |v| if (v > 0) return v;
    if (configuredContext(m)) |v| return v;
    if (cached) |v| if (v > 0) return v;
    if (m.meta_n_ctx_train) |v| if (v > 0) return v;
    if (m.context_length) |v| if (v > 0) return v;
    return 128000;
}

/// The --ctx-size / -c / -ctx value from the model's launch args.
fn configuredContext(m: *const RouterModel) ?usize {
    const args = m.args;
    if (args.len < 2) return null;
    for (args[0 .. args.len - 1], 0..) |_, i| {
        if (std.mem.eql(u8, args[i], "--ctx-size") or std.mem.eql(u8, args[i], "-c") or std.mem.eql(u8, args[i], "-ctx")) {
            const n = std.fmt.parseInt(usize, args[i + 1], 10) catch continue;
            if (n > 0) return n;
        }
    }
    return null;
}

/// A model's classification for ranking/labeling (pi model-kind.js kindOf).
pub const Kind = enum {
    preset,
    models_dir,
    cache,
    preset_repo,
    preset_draft,
    unknown,
};

/// A preset's `--hf-repo` / `--hf-repo-draft` claim (repo it owns in the HF cache).
pub const Claim = struct { preset: []const u8, repo: []const u8 };

/// One catalog entry with its kind (pi model-kind.js classifyLlamaModels).
pub const Classified = struct {
    model: *const RouterModel,
    kind: Kind,
    /// The owning preset id (preset_repo / preset_draft only).
    preset: []const u8 = "",
};

/// Classify the whole catalog (pi model-kind.js). A preset naming
/// `--hf-repo owner/name` claims every cached `owner/name:<tag>`;
/// `--hf-repo-draft` claims drafts.
pub fn classify(alloc: std.mem.Allocator, catalog: []const RouterModel) ![]Classified {
    var repos = std.array_list.Managed(Claim).init(alloc);
    defer repos.deinit();
    var drafts = std.array_list.Managed(Claim).init(alloc);
    defer drafts.deinit();
    for (catalog) |*m| {
        if (!(m.source != null and std.mem.eql(u8, m.source.?, "preset"))) continue;
        if (flagRepo(m.args, "--hf-repo")) |r| repos.append(.{ .preset = m.id, .repo = r }) catch return error.OutOfMemory;
        if (flagRepo(m.args, "--hf-repo-draft")) |r| drafts.append(.{ .preset = m.id, .repo = r }) catch return error.OutOfMemory;
    }
    var out = std.array_list.Managed(Classified).init(alloc);
    defer out.deinit();
    for (catalog) |*m| {
        const c = Classified{ .model = m, .kind = kindOf(m, repos.items, drafts.items) };
        out.append(c) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn kindOf(m: *const RouterModel, repos: []const Claim, drafts: []const Claim) Kind {
    const src = m.source orelse return .unknown;
    if (std.mem.eql(u8, src, "preset")) return .preset;
    if (std.mem.eql(u8, src, "models_dir")) return .models_dir;
    if (std.mem.eql(u8, src, "cache")) {
        for (repos) |r| if (cacheMatches(m.id, r.repo)) return .preset_repo;
        for (drafts) |d| if (cacheMatches(m.id, d.repo)) return .preset_draft;
        return .cache;
    }
    return .unknown;
}

/// --hf-repo / --hf-repo-draft value from a preset's args.
fn flagRepo(args: []const []const u8, flag: []const u8) ?[]const u8 {
    if (args.len < 2) return null;
    for (args[0 .. args.len - 1], 0..) |_, i| {
        if (std.mem.eql(u8, args[i], flag)) return args[i + 1];
    }
    return null;
}

fn eqFold(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, 0..) |c, i| if (std.ascii.toLower(c) != std.ascii.toLower(b[i])) return false;
    return true;
}

fn startsFold(a: []const u8, b: []const u8) bool {
    if (a.len < b.len) return false;
    for (b, 0..) |c, i| if (std.ascii.toLower(c) != std.ascii.toLower(a[i])) return false;
    return true;
}

/// A cache id `owner/name:tag` matches repo `owner/name` (any tag) or an exact
/// `owner/name:tag`, case-insensitively. pi model-kind.js cacheEntryOf.
fn cacheMatches(id: []const u8, repo: []const u8) bool {
    if (std.mem.indexOfScalar(u8, repo, ':')) |_| {
        return eqFold(id, repo);
    } else {
        return startsFold(id, repo) and (id.len == repo.len or id[repo.len] == ':');
    }
}

/// Sort rank (pi model-kind.js llamaModelRank): presets + own model files
/// first, then cache, then preset secondaries.
pub fn rank(kind: Kind) u32 {
    return switch (kind) {
        .preset, .models_dir, .unknown => 0,
        .cache => 1,
        .preset_repo => 2,
        .preset_draft => 3,
    };
}

/// Display label (pi model-kind.js llamaModelLabel). Allocates a duped string
/// (the caller frees it); the fixed cases return a comptime-allocated copy.
pub fn label(alloc: std.mem.Allocator, kind: Kind, preset: []const u8) ![]u8 {
    return switch (kind) {
        .preset => alloc.dupe(u8, "preset"),
        .models_dir => alloc.dupe(u8, "models-dir"),
        .cache => alloc.dupe(u8, "hf cache"),
        .preset_repo => std.fmt.allocPrint(alloc, "hf cache · same repo as {s}", .{preset}),
        .preset_draft => std.fmt.allocPrint(alloc, "hf cache · draft for {s}", .{preset}),
        .unknown => alloc.dupe(u8, ""),
    };
}

/// Map a (chat) router model to a `config.Model` (pi provider.js toPiModel).
/// The caller must free the returned Model's strings with `alloc`.
pub fn toConfigModel(alloc: std.mem.Allocator, m: *const RouterModel, server_url: []const u8, cached_ctx: ?usize) !Model {
    const base = try inferenceUrl(alloc, server_url);
    const ctx = contextWindowOf(m, cached_ctx);
    const reasoning = m.chat_template != null and std.mem.indexOf(u8, m.chat_template.?, "enable_thinking") != null;
    const images = modEq(m.input_modalities, "image");
    var tm = [6]?[]u8{null, null, null, null, null, null};
    if (reasoning) {
        // pi: { off:"off", minimal:null, low:null, medium:"medium", high:null, xhigh:null }
        tm[3] = try alloc.dupe(u8, "medium");
    }
    return .{
        .provider = try alloc.dupe(u8, PROVIDER_ID),
        .id = try alloc.dupe(u8, m.id),
        .name = try alloc.dupe(u8, m.id),
        .base_url = base,
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
        .context_window = ctx,
        .max_tokens = ctx,
        .reasoning = reasoning,
        .thinking_level_map = tm,
        .supports_images = images,
        .supports_reasoning_effort = false,
    };
}

/// Map the chat-model subset of a catalog to config.Models (pi setCatalog:
/// selectable chat models only). The caller frees each Model.
pub fn toChatModels(alloc: std.mem.Allocator, catalog: []const RouterModel, server_url: []const u8, cached_ctx: ?usize) ![]Model {
    var out = std.array_list.Managed(Model).init(alloc);
    defer out.deinit();
    for (catalog) |*m| {
        if (!isChatModel(m)) continue;
        out.append(try toConfigModel(alloc, m, server_url, cached_ctx)) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// Whether a router model is selectable in `/model` (pi provider.js
/// modelIsSelectable): loaded/sleeping always; unloaded only when the router
/// autoloads (and it hasn't failed).
pub fn modelIsSelectable(m: *const RouterModel, router_autoload: bool) bool {
    if (m.statusEq("loaded")) return true;
    if (m.statusEq("sleeping")) return true;
    return router_autoload and m.statusEq("unloaded");
}

/// The selectable entries of a catalog, sorted loaded-first then by rank then
/// by id (pi provider.js selectableEntries + model-kind.js compareLlamaEntries).
/// The returned array is owned by the caller (free with `alloc.free`).
pub fn selectableEntries(alloc: std.mem.Allocator, catalog: []const RouterModel, router_autoload: bool) ![]Classified {
    const cls = try classify(alloc, catalog);
    defer alloc.free(cls);
    var out = std.array_list.Managed(Classified).init(alloc);
    defer out.deinit();
    for (cls) |c| {
        if (modelIsSelectable(c.model, router_autoload)) {
            out.append(c) catch return error.OutOfMemory;
        }
    }
    std.sort.pdq(Classified, out.items, {}, compareClassified);
    return out.toOwnedSlice();
}

fn compareClassified(_: void, a: Classified, b: Classified) bool {
    // Loaded first.
    const a_loaded = isLoaded(a.model);
    const b_loaded = isLoaded(b.model);
    if (a_loaded != b_loaded) return a_loaded;
    const ar = rank(a.kind);
    const br = rank(b.kind);
    if (ar != br) return ar < br;
    return std.mem.lessThan(u8, a.model.id, b.model.id);
}

/// Parse the `GET /models` JSON array into RouterModels (caller frees each
/// model with `RouterModel.deinit`).
pub fn parseCatalog(alloc: std.mem.Allocator, json: []const u8) ![]RouterModel {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // The router wraps the list in {"data":[...],"object":"list"} (OpenAI-style);
    // a bare array is accepted too for forward-compat.
    const arr = switch (parsed.value) {
        .array => |a| a,
        .object => |o| switch (o.get("data") orelse return error.BadJson) {
            .array => |a| a,
            else => return error.BadJson,
        },
        else => return error.BadJson,
    };
    var out = std.array_list.Managed(RouterModel).init(alloc);
    defer out.deinit();
    for (arr.items) |v| {
        const o = switch (v) {
            .object => |o| o,
            else => continue,
        };
        const id = try jsonStr(alloc, o.get("id")) orelse continue;
        const src = try jsonStr(alloc, o.get("source"));
        var m = RouterModel{ .id = id, .source = src };
        m.context_length = if (o.get("context_length")) |cv| jsonU64(cv) else null;
        if (o.get("architecture")) |av| {
            switch (av) {
                .object => |arch| {
                    m.output_modalities = try jsonStrArray(alloc, arch.get("output_modalities"));
                    m.input_modalities = try jsonStrArray(alloc, arch.get("input_modalities"));
                },
                else => {},
            }
        }
        if (o.get("status")) |sv| {
            switch (sv) {
                .object => |st| {
                    m.status_value = try jsonStr(alloc, st.get("value"));
                    m.args = try jsonStrArray(alloc, st.get("args"));
                    if (st.get("progress")) |pp| {
                        m.status_progress = std.json.Stringify.valueAlloc(alloc, pp, .{}) catch null;
                    }
                },
                else => {},
            }
        }
        if (o.get("meta")) |mv| {
            switch (mv) {
                .object => |meta| {
                    m.meta_n_ctx = if (meta.get("n_ctx")) |nv| jsonU64(nv) else null;
                    m.meta_n_ctx_train = if (meta.get("n_ctx_train")) |nt| jsonU64(nt) else null;
                },
                else => {},
            }
        }
        m.chat_template = try jsonStr(alloc, o.get("chat_template"));
        out.append(m) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

fn jsonStr(alloc: std.mem.Allocator, v: ?std.json.Value) !?[]u8 {
    if (v) |val| {
        if (val == .string) {
            const s = try alloc.dupe(u8, val.string);
            return s;
        }
    }
    return null;
}

fn jsonU64(v: std.json.Value) ?usize {
    if (v == .integer) return @intCast(v.integer);
    return null;
}

fn jsonStrArray(alloc: std.mem.Allocator, v: ?std.json.Value) ![]const []const u8 {
    if (v) |val| {
        switch (val) {
            .array => |arr| {
                var out = std.array_list.Managed([]const u8).init(alloc);
                defer out.deinit();
                for (arr.items) |e| {
                    switch (e) {
                        .string => |s| out.append(try alloc.dupe(u8, s)) catch return error.OutOfMemory,
                        else => {},
                    }
                }
                const r = out.toOwnedSlice();
                return r;
            },
            else => {},
        }
    }
    return &.{};
}

// ---------------------------------------------------------------------------
// SSE progress (pi client.js): parseLoadProgress / parseDownloadProgress /
// formatBytes, plus the `/models/sse` event shape.
// ---------------------------------------------------------------------------

/// A parsed `/models/sse` `data:` payload. `model`/`event` are the two
/// discriminator fields; `data` is the event-specific object (load progress,
/// download progress, status). String fields point into the input buffer and
/// are only valid for the duration of the parsing call.
pub const SseEvent = struct {
    model: ?[]const u8 = null,
    event: ?[]const u8 = null,
    /// The event.data subtree (valid only while the input JSON buffer lives).
    data: std.json.Value = .null,
};

/// Parse one SSE `data:` JSON payload into an `SseEvent`. Returns `null` when
/// the payload is not a `{model,event}` object (malformed events are ignored,
/// pi client.js). The returned strings alias `json`; keep `json` alive for the
/// lifetime of the event.
pub fn parseSseEvent(json: []const u8) ?SseEvent {
    // Leaky parse: the event's strings alias the input buffer (no arena to
    // free), and the input is a short SSE line.
    const value = std.json.parseFromSliceLeaky(std.json.Value, std.heap.page_allocator, json, .{}) catch return null;
    var ev = SseEvent{};
    switch (value) {
        .object => |o| {
            if (o.get("model")) |v| switch (v) {
                .string => |s| ev.model = s,
                else => {},
            };
            if (o.get("event")) |v| switch (v) {
                .string => |s| ev.event = s,
                else => {},
            };
            if (o.get("data")) |v| ev.data = v;
        },
        else => {},
    }
    if (ev.model == null and ev.event == null) return null;
    return ev;
}

/// A load/download progress sample. `message` and `detail` are allocated and
/// owned by the caller (free with `Progress.free`).
pub const Progress = struct {
    message: []const u8,
    ratio: ?f64 = null,
    detail: ?[]const u8 = null,

    pub fn free(p: *const Progress, alloc: std.mem.Allocator) void {
        alloc.free(p.message);
        if (p.detail) |d| alloc.free(d);
    }
};

/// pi client.js `formatBytes`: `<1024` → `"N B"`; else KiB/MiB/GiB/TiB with one
/// decimal (≥10) or two decimals (<10). The caller frees the result.
pub fn formatBytes(alloc: std.mem.Allocator, bytes: u64) ![]u8 {
    if (bytes < 1024) return std.fmt.allocPrint(alloc, "{d} B", .{bytes});
    const units = [_][]const u8{ "KiB", "MiB", "GiB", "TiB" };
    var value: f64 = @as(f64, @floatFromInt(bytes)) / 1024;
    var unit = units[0];
    var i: usize = 1;
    while (i < units.len and value >= 1024) {
        value /= 1024;
        unit = units[i];
        i += 1;
    }
    if (value >= 10) {
        const r10 = @as(u64, @intFromFloat(std.math.round(value * 10)));
        return std.fmt.allocPrint(alloc, "{d}.{d} {s}", .{ r10 / 10, r10 % 10, unit });
    } else {
        const r100 = @as(u64, @intFromFloat(std.math.round(value * 100)));
        return std.fmt.allocPrint(alloc, "{d}.{d:0>2} {s}", .{ r100 / 100, r100 % 100, unit });
    }
}

/// pi client.js `parseLoadProgress`: reads `data.progress` (current/stage +
/// stages[] + value) and folds it into a 0..1 ratio plus a human message.
pub fn parseLoadProgress(alloc: std.mem.Allocator, data: std.json.Value) !?Progress {
    const parsed = blk: {
        switch (data) {
            .object => |o| {
                const p = o.get("progress") orelse break :blk null;
                switch (p) {
                    .object => |po| break :blk po,
                    else => break :blk null,
                }
            },
            else => break :blk null,
        }
    } orelse return null;

    var stage: ?[]const u8 = null;
    if (parsed.get("current")) |v| switch (v) {
        .string => |s| stage = s,
        else => {},
    };
    if (stage == null) {
        if (parsed.get("stage")) |v| switch (v) {
            .string => |s| stage = s,
            else => {},
        };
    }
    var stages: []const std.json.Value = &.{};
    if (parsed.get("stages")) |v| switch (v) {
        .array => |arr| stages = arr.items,
        else => {},
    };
    var stage_ratio: ?f64 = null;
    if (parsed.get("value")) |v| switch (v) {
        .float => |f| stage_ratio = f,
        .integer => |i| stage_ratio = @as(f64, @floatFromInt(i)),
        else => {},
    };
    if (stage_ratio) |r| stage_ratio = @max(0, @min(1, r));
    var ratio: ?f64 = stage_ratio;
    if (stage) |st| {
        if (stages.len > 0) {
            var idx: ?usize = null;
            for (stages, 0..) |s, i| {
                switch (s) {
                    .string => |str| {
                        if (std.mem.eql(u8, str, st)) idx = i;
                    },
                    else => {},
                }
            }
            if (idx) |k| {
                const frac = stage_ratio orelse 0;
                ratio = (@as(f64, @floatFromInt(k)) + frac) / @as(f64, @floatFromInt(stages.len));
            }
        }
    }
    const msg = if (stage) |st| blk: {
        const replaced = replaceUnderscores(alloc, st) catch return error.OutOfMemory;
        defer alloc.free(replaced);
        break :blk std.fmt.allocPrint(alloc, "Loading {s}", .{replaced}) catch return error.OutOfMemory;
    } else blk: {
        break :blk std.fmt.allocPrint(alloc, "Loading model", .{}) catch return error.OutOfMemory;
    };
    return Progress{ .message = msg, .ratio = ratio };
}

/// pi client.js `parseDownloadProgress`: sums `done`/`total` across the
/// per-file entries in `data.progress` (falling back to `data` itself).
pub fn parseDownloadProgress(alloc: std.mem.Allocator, data: std.json.Value) !?Progress {
    const files = blk: {
        switch (data) {
            .object => |o| {
                const nested = o.get("progress") orelse break :blk o;
                switch (nested) {
                    .object => |no| break :blk no,
                    else => break :blk o,
                }
            },
            else => return null,
        }
    };
    var done: u64 = 0;
    var total: u64 = 0;
    for (files.keys(), files.values()) |_, v| {
        switch (v) {
            .object => |entry| {
                const d = entry.get("done") orelse continue;
                const t = entry.get("total") orelse continue;
                const dn = switch (d) {
                    .integer => |i| @as(u64, @intCast(i)),
                    .float => |f| @as(u64, @intFromFloat(f)),
                    else => continue,
                };
                const tn = switch (t) {
                    .integer => |i| @as(u64, @intCast(i)),
                    .float => |f| @as(u64, @intFromFloat(f)),
                    else => continue,
                };
                done += dn;
                total += tn;
            },
            else => {},
        }
    }
    if (total <= 0) return null;
    const done_s = try formatBytes(alloc, done);
    defer alloc.free(done_s);
    const total_s = try formatBytes(alloc, total);
    defer alloc.free(total_s);
    const detail = std.fmt.allocPrint(alloc, "{s} / {s}", .{ done_s, total_s }) catch return error.OutOfMemory;
    const message = std.fmt.allocPrint(alloc, "Downloading model", .{}) catch return error.OutOfMemory;
    return Progress{ .message = message, .ratio = @as(f64, @floatFromInt(done)) / @as(f64, @floatFromInt(total)), .detail = detail };
}

/// `replace` `_` → ` ` (pi `stage.replaceAll("_", " ")`).
fn replaceUnderscores(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    for (s) |c| {
        try out.append(if (c == '_') ' ' else c);
    }
    return out.toOwnedSlice();
}

/// `owner/name[:quant]` — the `--hf-repo` / download model id form.
pub const HfModel = struct {
    owner: []const u8,
    name: []const u8,
    quant: ?[]const u8 = null,

    pub fn free(m: *const HfModel, alloc: std.mem.Allocator) void {
        alloc.free(m.owner);
        alloc.free(m.name);
        if (m.quant) |q| alloc.free(q);
    }
};

/// Parse `owner/name[:quant]`. Returns `null` when there is no `/` or either
/// side is empty. pi client.js `parseHuggingFaceModel`.
pub fn parseHuggingFaceModel(alloc: std.mem.Allocator, s: []const u8) !?HfModel {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return null;
    const owner = s[0..slash];
    var rest = s[slash + 1 ..];
    var quant: ?[]const u8 = null;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |c| {
        quant = rest[c + 1 ..];
        rest = rest[0..c];
    }
    if (owner.len == 0 or rest.len == 0) return null;
    return HfModel{
        .owner = try alloc.dupe(u8, owner),
        .name = try alloc.dupe(u8, rest),
        .quant = if (quant) |q| try alloc.dupe(u8, q) else null,
    };
}

// ---------------------------------------------------------------------------
// Hugging Face (pi huggingface.js): token discovery + search/details.
// ---------------------------------------------------------------------------

/// Find a Hugging Face token: `HF_TOKEN` env, `HF_TOKEN_PATH`, `$HF_HOME/token`,
/// `$XDG_CACHE_HOME/huggingface/token`, `~/.cache/huggingface/token`. The
/// returned string is owned by the caller.
pub fn findHfToken(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !?[]u8 {
    if (platform.envGet(environ, "HF_TOKEN")) |t| {
        const trimmed = std.mem.trim(u8, t, " \t\r\n");
        if (trimmed.len > 0) return alloc.dupe(u8, trimmed) catch null;
    }
    var paths: [4]?[]const u8 = .{ null, null, null, null };
    var n: usize = 0;
    if (platform.envGet(environ, "HF_TOKEN_PATH")) |p| {
        paths[n] = p;
        n += 1;
    }
    if (platform.envGet(environ, "HF_HOME")) |h| {
        paths[n] = std.fmt.allocPrint(alloc, "{s}/token", .{h}) catch return null;
        n += 1;
    }
    if (platform.envGet(environ, "XDG_CACHE_HOME")) |x| {
        paths[n] = std.fmt.allocPrint(alloc, "{s}/huggingface/token", .{x}) catch return null;
        n += 1;
    }
    if (platform.envGet(environ, "HOME")) |home| {
        paths[n] = std.fmt.allocPrint(alloc, "{s}/.cache/huggingface/token", .{home}) catch return null;
        n += 1;
    }
    for (paths[0..n]) |p| {
        if (p == null) continue;
        const content = std.Io.Dir.cwd().readFileAlloc(io, p.?, alloc, .limited(1 << 16)) catch continue;
        const trimmed = std.mem.trim(u8, content, " \t\r\n");
        if (trimmed.len > 0) return alloc.dupe(u8, trimmed) catch null;
    }
    return null;
}

/// A Hugging Face search hit (pi huggingface.js search).
pub const HfSearchHit = struct {
    id: []const u8,
    downloads: u64,
};

/// A quantization entry from `details` (pi huggingface.js details).
pub const HfQuant = struct {
    name: []const u8,
    size: ?u64 = null,
};

/// A Hugging Face model's details (pi huggingface.js details).
pub const HfDetails = struct {
    id: []const u8,
    gated: bool,
    quantizations: []const HfQuant,

    pub fn free(d: *const HfDetails, alloc: std.mem.Allocator) void {
        alloc.free(d.id);
        for (d.quantizations) |q| {
            alloc.free(q.name);
        }
        if (d.quantizations.len > 0) alloc.free(d.quantizations);
    }
};

/// Percent-encode a string for use in a URI path/query component (std.Uri.encode
/// was removed in 0.17). Unreserved characters pass through; everything else is
/// %XX. The result is owned by the caller.
pub fn uriEncode(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~' or c == '/' or c == ':') {
            try out.append(c);
        } else {
            try out.append(0x25); // '%'
            const hex = "0123456789ABCDEF";
            try out.append(hex[c >> 4]);
            try out.append(hex[c & 0x0f]);
        }
    }
    return out.toOwnedSlice();
}

/// The Hugging Face API client (pi huggingface.js HuggingFaceClient).
pub const HfClient = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    token: []const u8,
    base_url: []const u8, // no trailing slash
    client: std.http.Client,

    pub const DEFAULT_BASE_URL = "https://huggingface.co";

    pub fn init(alloc: std.mem.Allocator, io: std.Io, token: []const u8, base_url: []const u8) !HfClient {
        return .{
            .alloc = alloc,
            .io = io,
            .token = token,
            .base_url = std.mem.trimEnd(u8, base_url, "/"),
            .client = .{ .allocator = alloc, .io = io },
        };
    }

    pub fn deinit(self: *HfClient) void {
        std.http.Client.deinit(&self.client);
    }

    /// `GET /api/models?search=&filter=gguf&sort=downloads&direction=-1&limit=20`
    /// → the top GGUF repos by downloads (pi huggingface.js search).
    pub fn search(self: *HfClient, query: []const u8) ![]HfSearchHit {
        const q = uriEncode(self.alloc, query) catch return &.{};
        defer self.alloc.free(q);
        const path = try std.fmt.allocPrint(self.alloc, "/api/models?search={s}&filter=gguf&sort=downloads&direction=-1&limit=20", .{q});
        defer self.alloc.free(path);
        const body = try self.get(path);
        defer self.alloc.free(body);
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, body, .{}) catch return &.{};
        const arr = switch (parsed.value) {
            .array => |a| a,
            else => return &.{},
        };
        var out = std.array_list.Managed(HfSearchHit).init(self.alloc);
        defer out.deinit();
        for (arr.items) |v| {
            switch (v) {
                .object => |o| {
                    if (o.get("id")) |iv| switch (iv) {
                        .string => |id| {
                            var dl: u64 = 0;
                            if (o.get("downloads")) |dv| switch (dv) {
                                .integer => |i| dl = @as(u64, @intCast(i)),
                                .float => |f| dl = @as(u64, @intFromFloat(f)),
                                else => {},
                            };
                            out.append(HfSearchHit{ .id = try self.alloc.dupe(u8, id), .downloads = dl }) catch return error.OutOfMemory;
                        },
                        else => {},
                    };
                },
                else => {},
            }
        }
        return out.toOwnedSlice();
    }

    /// `GET /api/models/<id>?blobs=true` → the repo's GGUF quantizations with
    /// sizes (pi huggingface.js details). Q4_K_M sorts first, then by size.
    pub fn details(self: *HfClient, id: []const u8) !HfDetails {
        const enc = uriEncode(self.alloc, id) catch return HfDetails{ .id = try self.alloc.dupe(u8, id), .gated = false, .quantizations = &.{} };
        defer self.alloc.free(enc);
        const path = try std.fmt.allocPrint(self.alloc, "/api/models/{s}?blobs=true", .{enc});
        defer self.alloc.free(path);
        const body = try self.get(path);
        defer self.alloc.free(body);
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, body, .{}) catch return HfDetails{ .id = try self.alloc.dupe(u8, id), .gated = false, .quantizations = &.{} };
        var out_id = try self.alloc.dupe(u8, id);
        var gated = false;
        var quants = std.array_list.Managed(HfQuant).init(self.alloc);
        defer quants.deinit();
        switch (parsed.value) {
            .object => |o| {
                if (o.get("id")) |iv| switch (iv) {
                    .string => |s| {
                        self.alloc.free(out_id);
                        out_id = try self.alloc.dupe(u8, s);
                    },
                    else => {},
                };
                if (o.get("gated")) |gv| switch (gv) {
                    .string => |s| gated = std.mem.eql(u8, s, "auto") or std.mem.eql(u8, s, "manual"),
                    else => {},
                };
                if (o.get("siblings")) |sv| switch (sv) {
                    .array => |arr| {
                        // Aggregate per-quantization sizes across shards.
                        var names = std.array_list.Managed([]const u8).init(self.alloc);
                        defer names.deinit();
                        var totals = std.array_list.Managed(u64).init(self.alloc);
                        defer totals.deinit();
                        var complete = std.array_list.Managed(bool).init(self.alloc);
                        defer complete.deinit();
                        for (arr.items) |file_v| {
                            switch (file_v) {
                                .object => |f| {
                                    if (f.get("rfilename")) |rv| switch (rv) {
                                        .string => |rf| {
                                            if (isMmproj(rf)) continue;
                                            const quant = quantOfFilename(self.alloc, rf) catch continue orelse continue;
                                            defer self.alloc.free(quant);
                                            var found: ?usize = null;
                                            for (names.items, 0..) |n, i| {
                                                if (std.mem.eql(u8, n, quant)) found = i;
                                            }
                                            if (found) |idx| {
                                                if (f.get("size")) |szv| switch (szv) {
                                                    .integer => |i| totals.items[idx] += @as(u64, @intCast(i)),
                                                    .float => |f2| totals.items[idx] += @as(u64, @intFromFloat(f2)),
                                                    else => complete.items[idx] = false,
                                                };
                                            } else {
                                                names.append(try self.alloc.dupe(u8, quant)) catch continue;
                                                var total: u64 = 0;
                                                var ok = true;
                                                if (f.get("size")) |szv| switch (szv) {
                                                    .integer => |i| total = @as(u64, @intCast(i)),
                                                    .float => |f2| total = @as(u64, @intFromFloat(f2)),
                                                    else => ok = false,
                                                };
                                                totals.append(total) catch continue;
                                                complete.append(ok) catch continue;
                                            }
                                        },
                                        else => {},
                                    };
                                },
                                else => {},
                            }
                        }
                        // Build the quant list, Q4_K_M first, then by size.
                        for (names.items, 0..) |name, i| {
                            quants.append(HfQuant{ .name = name, .size = if (complete.items[i]) totals.items[i] else null }) catch return error.OutOfMemory;
                        }
                        sortQuants(quants.items);
                    },
                    else => {},
                };
            },
            else => {},
        }
        return HfDetails{ .id = out_id, .gated = gated, .quantizations = quants.toOwnedSlice() catch return error.OutOfMemory };
    }

    fn get(self: *HfClient, path: []const u8) ![]u8 {
        const url = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ self.base_url, path }) catch return error.OutOfMemory;
        defer self.alloc.free(url);
        const uri = std.Uri.parse(url) catch return error.UriParse;
        var extra = std.array_list.Managed(std.http.Header).init(self.alloc);
        defer extra.deinit();
        if (self.token.len > 0) {
            const auth = std.fmt.allocPrint(self.alloc, "Bearer {s}", .{self.token}) catch return error.OutOfMemory;
            defer self.alloc.free(auth);
            extra.append(.{ .name = "Authorization", .value = auth }) catch return error.OutOfMemory;
        }
        var request = self.client.request(.GET, uri, .{
            .extra_headers = extra.items,
            .keep_alive = false,
        }) catch return error.Transport;
        if (request.connection) |conn| conn.closing = true;
        defer request.deinit();
        request.sendBodyComplete(&[_]u8{}) catch return error.Transport;
        var response = request.receiveHead(&[_]u8{}) catch return error.Transport;
        const status = @as(u16, @intFromEnum(response.head.status));
        var rbuf: [8192]u8 = undefined;
        var reader = response.reader(&rbuf);
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        var ebuf: [8192]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&ebuf) catch return error.Transport;
            if (n == 0) break;
            out.appendSlice(ebuf[0..n]) catch return error.OutOfMemory;
        }
        if (status < 200 or status >= 300) {
            self.alloc.free(out.toOwnedSlice() catch &[_]u8{});
            return error.HttpStatus;
        }
        return out.toOwnedSlice() catch return error.OutOfMemory;
    }
};

/// Extract the quantization tag from a GGUF filename's stem (pi
/// huggingface.js QUANTIZATION_PATTERN). Returns a pointer into `rf` (the
/// matched suffix), or null when there is no recognisable quantization.
fn quantOfFilename(alloc: std.mem.Allocator, rf: []const u8) !?[]u8 {
    // Strip the .gguf extension.
    var stem = rf;
    if (std.mem.endsWith(u8, rf, ".gguf")) stem = rf[0 .. rf.len - 5];
    // Strip a shard suffix `-NNNNN-of-MMMM`.
    if (std.mem.lastIndexOf(u8, stem, "-of-")) |of| {
        var i = of;
        while (i > 0 and stem[i - 1] >= '0' and stem[i - 1] <= '9') i -= 1;
        if (i > 0 and stem[i - 1] == '-') stem = stem[0 .. i - 1];
    }
    // The quant token begins after a `-` or `.` (it may itself contain `_`).
    var start = stem.len;
    var j = stem.len;
    while (j > 0) {
        const c = stem[j - 1];
        if (c == '-' or c == '.') {
            start = j;
            break;
        }
        j -= 1;
    }
    const token = stem[start..];
    if (token.len == 0) return null;
    if (!isQuantToken(token)) return null;
    return alloc.dupe(u8, token) catch null;
}

/// Case-insensitive check for a trailing quantization token (pi
/// QUANTIZATION_PATTERN, simplified: Q\d, IQ\d, UD-IQ\d, MXFP\d, BF16/F16/F32).
fn isQuantToken(token: []const u8) bool {
    const eq = blk: {
        var b: [16]u8 = undefined;
        const n = @min(token.len, b.len);
        for (token[0..n], 0..) |c, i| b[i] = switch (c) {
            'a'...'z' => 'A' + (c - 'a'),
            else => c,
        };
        break :blk b[0..n];
    };
    if (std.mem.eql(u8, eq, "BF16") or std.mem.eql(u8, eq, "F16") or std.mem.eql(u8, eq, "F32")) return true;
    if (eq.len > 1 and eq[0] == 'Q' and eq[1] >= '0' and eq[1] <= '9') return true;
    if (eq.len > 2 and eq[0] == 'I' and eq[1] == 'Q' and eq[2] >= '0' and eq[2] <= '9') return true;
    if (eq.len > 5 and std.mem.startsWith(u8, eq, "UD-IQ") and eq[5] >= '0' and eq[5] <= '9') return true;
    if (eq.len > 4 and std.mem.startsWith(u8, eq, "MXFP") and eq[4] >= '0' and eq[4] <= '9') return true;
    return false;
}

/// True when the filename is a multimodal projection file (skipped by pi).
fn isMmproj(rf: []const u8) bool {
    var lower: [16]u8 = undefined;
    const n = @min(rf.len, lower.len);
    for (rf[0..n], 0..) |c, i| lower[i] = switch (c) {
        'A'...'Z' => 'a' + (c - 'A'),
        else => c,
    };
    return std.mem.indexOf(u8, lower[0..n], "mmproj") != null;
}

fn quantLessThan(_: void, a: HfQuant, b: HfQuant) bool {
    const a_q4 = std.mem.eql(u8, a.name, "Q4_K_M");
    const b_q4 = std.mem.eql(u8, b.name, "Q4_K_M");
    if (a_q4 and !b_q4) return true;
    if (!a_q4 and b_q4) return false;
    const as = a.size orelse std.math.maxInt(u64);
    const bs = b.size orelse std.math.maxInt(u64);
    if (as != bs) return as < bs;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Sort quants: Q4_K_M first, then by size (unknown sizes last), then name.
fn sortQuants(quants: []HfQuant) void {
    std.sort.pdq(HfQuant, quants, {}, quantLessThan);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "jsonModelBody encodes {model:id}" {
    var buf: [64]u8 = undefined;
    const b1 = jsonModelBody(&buf, "org/m:q4");
    try std.testing.expectEqualStrings("{\"model\":\"org/m:q4\"}", b1);
    const b2 = jsonModelBody(&buf, "a\"b\\c");
    try std.testing.expectEqualStrings("{\"model\":\"a\\\"b\\\\c\"}", b2);
}

test "Client.url builds the router path" {
    const a = std.testing.allocator;
    var c = Client{
        .alloc = a,
        .io = undefined,
        .server_url = @constCast("http://127.0.0.1:9931"),
        .api_key = "",
        .client = undefined,
    };
    const u = try c.url("/models");
    defer a.free(u);
    try std.testing.expectEqualStrings("http://127.0.0.1:9931/models", u);
}

test "normalizeServerUrl strips trailing slash and /v1" {
    const a = std.testing.allocator;
    const r1 = try normalizeServerUrl(a, "http://127.0.0.1:9931/");
    defer a.free(r1);
    try std.testing.expectEqualStrings("http://127.0.0.1:9931", r1);
    const r2 = try normalizeServerUrl(a, "http://x:1/v1");
    defer a.free(r2);
    try std.testing.expectEqualStrings("http://x:1", r2);
    const r3 = try normalizeServerUrl(a, "  https://h:2/path  ");
    defer a.free(r3);
    try std.testing.expectEqualStrings("https://h:2/path", r3);
}

test "inferenceUrl appends /v1" {
    const a = std.testing.allocator;
    const r = try inferenceUrl(a, "http://127.0.0.1:9931/");
    defer a.free(r);
    try std.testing.expectEqualStrings("http://127.0.0.1:9931/v1", r);
}

test "contextWindowOf precedence" {
    var m = RouterModel{ .id = "m", .context_length = 4096 };
    try std.testing.expectEqual(@as(usize, 4096), contextWindowOf(&m, null));
    m.meta_n_ctx = 8192;
    try std.testing.expectEqual(@as(usize, 8192), contextWindowOf(&m, null));
    m.meta_n_ctx = null;
    m.args = &[_][]const u8{ "--ctx-size", "16384" };
    try std.testing.expectEqual(@as(usize, 16384), contextWindowOf(&m, 9999));
    m.args = &.{};
    try std.testing.expectEqual(@as(usize, 9999), contextWindowOf(&m, 9999));
    m.context_length = null;
    try std.testing.expectEqual(@as(usize, 128000), contextWindowOf(&m, null));
}

test "configuredContext flag aliases" {
    var m = RouterModel{ .id = "m", .args = &[_][]const u8{ "-c", "2048" } };
    try std.testing.expectEqual(@as(usize, 2048), contextWindowOf(&m, null));
    m.args = &[_][]const u8{ "--ctx-size", "bad" };
    try std.testing.expectEqual(@as(usize, 128000), contextWindowOf(&m, null));
}

test "isLoaded / isChatModel / isDecisionModel" {
    var m = RouterModel{ .id = "m", .status_value = "sleeping" };
    try std.testing.expect(isLoaded(&m));
    m.status_value = "unloaded";
    try std.testing.expect(!isLoaded(&m));
    m.output_modalities = &[_][]const u8{"text"};
    try std.testing.expect(isChatModel(&m));
    m.output_modalities = &[_][]const u8{"decisions"};
    try std.testing.expect(isDecisionModel(&m));
    try std.testing.expect(!isChatModel(&m));
    m.output_modalities = &[_][]const u8{ "decisions", "text" };
    try std.testing.expect(isChatModel(&m));
}

test "classify preset / models_dir / cache / preset-repo / preset-draft" {
    const a = std.testing.allocator;
    const preset = RouterModel{ .id = "preset-a", .source = "preset", .args = &[_][]const u8{ "--hf-repo", "org/name", "--hf-repo-draft", "org/draft" } };
    const cache_same = RouterModel{ .id = "org/NAME:q4_k_m", .source = "cache" };
    const cache_draft = RouterModel{ .id = "org/draft:Q8_0", .source = "cache" };
    const cache_other = RouterModel{ .id = "other/x:q4", .source = "cache" };
    const md = RouterModel{ .id = "local.gguf", .source = "models_dir" };
    const catalog = [_]RouterModel{ preset, cache_same, cache_draft, cache_other, md };
    const cls = try classify(a, &catalog);
    defer a.free(cls);
    try std.testing.expectEqual(@as(Kind, .preset), cls[0].kind);
    try std.testing.expectEqual(@as(Kind, .preset_repo), cls[1].kind); // org/name:q4 (case-insensitive)
    try std.testing.expectEqual(@as(Kind, .preset_draft), cls[2].kind); // org/draft:Q8
    try std.testing.expectEqual(@as(Kind, .cache), cls[3].kind); // other/x
    try std.testing.expectEqual(@as(Kind, .models_dir), cls[4].kind);
}

test "rank and label" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(@as(u32, 0), rank(.preset));
    try std.testing.expectEqual(@as(u32, 0), rank(.models_dir));
    try std.testing.expectEqual(@as(u32, 1), rank(.cache));
    try std.testing.expectEqual(@as(u32, 2), rank(.preset_repo));
    try std.testing.expectEqual(@as(u32, 3), rank(.preset_draft));
    const l1 = try label(a, .preset, "");
    defer a.free(l1);
    try std.testing.expectEqualStrings("preset", l1);
    const l2 = try label(a, .cache, "");
    defer a.free(l2);
    try std.testing.expectEqualStrings("hf cache", l2);
    const l3 = try label(a, .preset_draft, "p1");
    defer a.free(l3);
    try std.testing.expectEqualStrings("hf cache · draft for p1", l3);
}

test "toConfigModel maps a chat model" {
    const a = std.testing.allocator;
    const m = RouterModel{
        .id = "org/model",
        .context_length = 32768,
        .input_modalities = &[_][]const u8{ "text", "image" },
        .chat_template = "{{ if .enable_thinking }}x{{ end }}",
    };
    const model = try toConfigModel(a, &m, "http://srv:9931", null);
    defer {
        a.free(model.provider); a.free(model.id); a.free(model.name);
        a.free(model.base_url); a.free(model.api_key); a.free(model.api);
        for (model.thinking_level_map) |s| if (s) |x| a.free(x);
    }
    try std.testing.expectEqualStrings("llama.cpp", model.provider);
    try std.testing.expectEqualStrings("openai-completions", model.api);
    try std.testing.expectEqualStrings("http://srv:9931/v1", model.base_url);
    try std.testing.expectEqual(@as(usize, 32768), model.context_window);
    try std.testing.expect(model.reasoning);
    try std.testing.expect(model.supports_images);
    try std.testing.expectEqualStrings("medium", model.thinking_level_map[3] orelse "");
}

test "toChatModels skips decision-only models" {
    const a = std.testing.allocator;
    const chat = RouterModel{ .id = "chat", .context_length = 1000 };
    const decision = RouterModel{ .id = "dec", .context_length = 1000, .output_modalities = &[_][]const u8{"decisions"} };
    const catalog = [_]RouterModel{ chat, decision };
    const models = try toChatModels(a, &catalog, "http://srv", null);
    defer {
        for (models) |*m| {
            a.free(m.provider); a.free(m.id); a.free(m.name); a.free(m.base_url); a.free(m.api_key); a.free(m.api);
        }
        a.free(models);
    }
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("chat", models[0].id);
}

test "parseCatalog parses a GET /models array" {
    const a = std.testing.allocator;
    const json =
        \\[
        \\  {"id":"org/m:q4","source":"cache","context_length":2048,"status":{"value":"unloaded","args":["--hf-repo","org/m"]},"architecture":{"output_modalities":["text"],"input_modalities":["text"]}},
        \\  {"id":"p1","source":"preset","status":{"value":"loaded","args":["--hf-repo","org/m"]},"meta":{"n_ctx":4096,"n_ctx_train":32768},"chat_template":"enable_thinking"}
        \\]
    ;
    const catalog = try parseCatalog(a, json);
    defer {
        for (catalog) |*m| m.deinit(a);
        a.free(catalog);
    }
    try std.testing.expectEqual(@as(usize, 2), catalog.len);
    try std.testing.expectEqualStrings("org/m:q4", catalog[0].id);
    try std.testing.expectEqual(@as(usize, 2048), catalog[0].context_length orelse 0);
    try std.testing.expectEqualStrings("preset", catalog[1].source orelse "");
    try std.testing.expect(isLoaded(&catalog[1]));
    try std.testing.expectEqual(@as(usize, 4096), catalog[1].meta_n_ctx orelse 0);
    // context resolution: preset loaded → meta_n_ctx
    try std.testing.expectEqual(@as(usize, 4096), contextWindowOf(&catalog[1], null));
    // reasoning detected from chat_template
    try std.testing.expect(catalog[1].chat_template != null and std.mem.indexOf(u8, catalog[1].chat_template.?, "enable_thinking") != null);
}

test "parseCatalog unwraps the router's {data:[...]} envelope" {
    const a = std.testing.allocator;
    // The real llama-server --router returns the OpenAI-style envelope, not a
    // bare array (GET /models on llama.cpp 0.6.0).
    const json =
        \\{
        \\  "data": [
        \\    {"id":"Qwen3.5-4B-Q4_K_M","source":"models_dir","status":{"value":"unloaded","args":["--model","/tmp/x.gguf"]},"architecture":{"input_modalities":["text"],"output_modalities":["text"]}}
        \\  ],
        \\  "object": "list"
        \\}
    ;
    const catalog = try parseCatalog(a, json);
    defer {
        for (catalog) |*m| m.deinit(a);
        a.free(catalog);
    }
    try std.testing.expectEqual(@as(usize, 1), catalog.len);
    try std.testing.expectEqualStrings("Qwen3.5-4B-Q4_K_M", catalog[0].id);
    try std.testing.expectEqualStrings("models_dir", catalog[0].source orelse "");
    try std.testing.expectEqualStrings("unloaded", catalog[0].status_value orelse "");
}

test "formatBytes matches pi client.js" {
    const a = std.testing.allocator;
    const cases = [_]struct { u64, []const u8 }{
        .{0, "0 B"},
        .{512, "512 B"},
        .{1023, "1023 B"},
        .{1024, "1.00 KiB"},
        .{1536, "1.50 KiB"},
        .{1024 * 1024, "1.00 MiB"},
        .{1024 * 1024 * 1024, "1.00 GiB"},
        .{@as(u64, @intFromFloat(1024 * 1024 * 1024 * 3.5)), "3.50 GiB"},
        .{1024 * 1024 * 1024 * 10, "10.0 GiB"},
        .{@as(u64, @intFromFloat(1024 * 1024 * 1024 * 123.4)), "123.4 GiB"},
    };
    for (cases) |c| {
        const got = try formatBytes(a, c[0]);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

test "parseSseEvent extracts model/event/data" {
    const ev = parseSseEvent("{\"model\":\"m1\",\"event\":\"download_progress\",\"data\":{\"progress\":{\"f\":{\"done\":1,\"total\":2}}}}") orelse
        @panic("null");
    try std.testing.expectEqualStrings("m1", ev.model.?);
    try std.testing.expectEqualStrings("download_progress", ev.event.?);
    // malformed (no model/event) → null
    try std.testing.expect(parseSseEvent("{\"foo\":1}") == null);
    try std.testing.expect(parseSseEvent("not json") == null);
}

test "parseLoadProgress folds stages" {
    const a = std.testing.allocator;
    // stage 1 of 2, value 0.5 → (1+0.5)/2 = 0.75
    var parsed = std.json.parseFromSlice(std.json.Value, a,
        \\{"progress":{"current":"load_tensors","stages":["init","load_tensors"],"value":0.5}}
    , .{}) catch @panic("parse");
    defer parsed.deinit();
    const p = parseLoadProgress(a, parsed.value) catch @panic("null") orelse @panic("null");
    try std.testing.expectEqualStrings("Loading load tensors", p.message);
    try std.testing.expect(@abs(p.ratio.? - 0.75) < 1e-9);
    a.free(p.message);
    // no stage → "Loading model", ratio = value
    var parsed2 = std.json.parseFromSlice(std.json.Value, a,
        \\{"progress":{"value":0.25}}
    , .{}) catch @panic("parse");
    defer parsed2.deinit();
    const p2 = parseLoadProgress(a, parsed2.value) catch @panic("null") orelse @panic("null");
    try std.testing.expectEqualStrings("Loading model", p2.message);
    try std.testing.expect(@abs(p2.ratio.? - 0.25) < 1e-9);
    a.free(p2.message);
}

test "parseDownloadProgress sums files" {
    const a = std.testing.allocator;
    var parsed = std.json.parseFromSlice(std.json.Value, a,
        \\{"progress":{"a":{"done":100,"total":200},"b":{"done":50,"total":100}}}
    , .{}) catch @panic("parse");
    defer parsed.deinit();
    const p = parseDownloadProgress(a, parsed.value) catch @panic("null") orelse @panic("null");
    try std.testing.expectEqualStrings("Downloading model", p.message);
    try std.testing.expect(@abs(p.ratio.? - 0.5) < 1e-9);
    try std.testing.expectEqualStrings("150 B / 300 B", p.detail.?);
    p.free(a);
    // total 0 → null
    var parsed2 = std.json.parseFromSlice(std.json.Value, a,
        \\{"progress":{"a":{"done":0,"total":0}}}
    , .{}) catch @panic("parse");
    defer parsed2.deinit();
    try std.testing.expect(parseDownloadProgress(a, parsed2.value) catch null == null);
}

test "parseHuggingFaceModel splits owner/name:quant" {
    const a = std.testing.allocator;
    const m1 = try parseHuggingFaceModel(a, "org/name") orelse @panic("null");
    try std.testing.expectEqualStrings("org", m1.owner);
    try std.testing.expectEqualStrings("name", m1.name);
    try std.testing.expect(m1.quant == null);
    m1.free(a);
    const m2 = try parseHuggingFaceModel(a, "org/name:Q4_K_M") orelse @panic("null");
    try std.testing.expectEqualStrings("org", m2.owner);
    try std.testing.expectEqualStrings("name", m2.name);
    try std.testing.expectEqualStrings("Q4_K_M", m2.quant.?);
    m2.free(a);
    // no slash → null
    try std.testing.expect((try parseHuggingFaceModel(a, "noslash")) == null);
}

test "isQuantToken recognises quant tags" {
    try std.testing.expect(isQuantToken("Q4_K_M"));
    try std.testing.expect(isQuantToken("q8_0"));
    try std.testing.expect(isQuantToken("IQ2_XXS"));
    try std.testing.expect(isQuantToken("UD-IQ4_XL"));
    try std.testing.expect(isQuantToken("BF16"));
    try std.testing.expect(isQuantToken("f16"));
    try std.testing.expect(isQuantToken("MXFP4"));
    try std.testing.expect(!isQuantToken("latest"));
    try std.testing.expect(!isQuantToken("main"));
}

test "quantOfFilename extracts trailing quant" {
    const a = std.testing.allocator;
    const q1 = try quantOfFilename(a, "model-Q4_K_M.gguf") orelse @panic("null");
    defer a.free(q1);
    try std.testing.expectEqualStrings("Q4_K_M", q1);
    const q2 = try quantOfFilename(a, "model-Q8_0-00001-of-00002.gguf") orelse @panic("null");
    defer a.free(q2);
    try std.testing.expectEqualStrings("Q8_0", q2);
    try std.testing.expect((try quantOfFilename(a, "model.gguf")) == null);
    try std.testing.expect(isMmproj("mmproj-model-f16.gguf"));
    try std.testing.expect(!isMmproj("model-Q4_K_M.gguf"));
}

test "modelIsSelectable / selectableEntries sort loaded-first then rank" {
    const a = std.testing.allocator;
    const loaded = RouterModel{ .id = "z-loaded", .source = "cache", .status_value = "loaded" };
    const unloaded = RouterModel{ .id = "a-unloaded", .source = "cache", .status_value = "unloaded" };
    const sleeping = RouterModel{ .id = "b-sleep", .source = "preset", .status_value = "sleeping" };
    const catalog = [_]RouterModel{ unloaded, loaded, sleeping };
    // Without autoload: only loaded + sleeping are selectable. Both are
    // "loaded" (pi llamaModelIsLoaded includes sleeping), so they tie and sort
    // by rank: sleeping (preset rank 0) before loaded (cache rank 1).
    const sel1 = try selectableEntries(a, &catalog, false);
    defer a.free(sel1);
    try std.testing.expectEqual(@as(usize, 2), sel1.len);
    try std.testing.expectEqualStrings("b-sleep", sel1[0].model.id); // preset rank 0
    try std.testing.expectEqualStrings("z-loaded", sel1[1].model.id); // cache rank 1
    // With autoload: unloaded too. loaded/sleeping first (b-sleep rank0,
    // z-loaded rank1), then the unloaded a-unloaded.
    const sel2 = try selectableEntries(a, &catalog, true);
    defer a.free(sel2);
    try std.testing.expectEqual(@as(usize, 3), sel2.len);
    try std.testing.expectEqualStrings("b-sleep", sel2[0].model.id);
    try std.testing.expectEqualStrings("z-loaded", sel2[1].model.id);
    try std.testing.expectEqualStrings("a-unloaded", sel2[2].model.id);
}
