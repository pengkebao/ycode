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
        const uri = try std.Uri.parse(try self.url("/models"));
        defer self.alloc.free(uri.data);
        const body = try self.doRequest(.GET, uri, "");
        defer self.alloc.free(body);
        const catalog = try parseCatalog(self.alloc, body);
        return catalog;
    }

    /// `POST /models/load` with `{"model": id}`.
    pub fn load(self: *Client, model_id: []const u8) !void {
        const uri = try std.Uri.parse(try self.url("/models/load"));
        defer self.alloc.free(uri.data);
        var buf: [1024]u8 = undefined;
        const body = jsonModelBody(&buf, model_id);
        _ = try self.doRequest(.POST, uri, body);
    }

    /// `POST /models/unload` with `{"model": id}`.
    pub fn unload(self: *Client, model_id: []const u8) !void {
        const uri = try std.Uri.parse(try self.url("/models/unload"));
        defer self.alloc.free(uri.data);
        var buf: [1024]u8 = undefined;
        const body = jsonModelBody(&buf, model_id);
        _ = try self.doRequest(.POST, uri, body);
    }

    /// Send a request and return the full response body (drained into memory).
    /// Errors on a non-2xx status (the body is freed; the status is reported
    /// via the error union). The caller frees the returned body.
    fn doRequest(self: *Client, method: std.http.Method, uri: std.Uri, body: []const u8) ![]u8 {
        var extra = std.array_list.Managed(std.http.Header).init(self.alloc);
        defer extra.deinit();
        if (self.api_key.len > 0) {
            const auth = try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{self.api_key});
            defer self.alloc.free(auth);
            extra.append(.{ .name = "Authorization", .value = auth }) catch return error.OutOfMemory;
        }
        var request = self.client.request(method, uri, .{
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = extra.items,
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

/// Parse the `GET /models` JSON array into RouterModels (caller frees each
/// model with `RouterModel.deinit`).
pub fn parseCatalog(alloc: std.mem.Allocator, json: []const u8) ![]RouterModel {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const arr = switch (parsed.value) {
        .array => |a| a,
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
