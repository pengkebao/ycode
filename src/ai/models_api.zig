//! Q2 tail — codemode `models.*` API (pi 1.9.1 docs/codemode.md "Models").
//!
//! Lets a codemode script list and RUN non-chat models with the session's
//! credentials: classifier models (typed questions over JSON state) and image
//! models (prompt -> base64 images). Chat models are listed but not runnable
//! (pi: "Chat models are listed but cannot be run from scripts").
//!
//! Wire protocols implemented (reachable with a plain API key, used by pi's
//! own extensions):
//!   * typesafe-system-one       classifier  POST {base}/systemone
//!   * openai-decisions          classifier  POST {base}/decisions
//!   * openrouter-images         image       POST {base}/images
//!   * openrouter-chat-images    image       POST {base}/chat/completions
//! Skipped (documented): cloudflare-* (placeholder baseUrls), pi-image /
//! pi-decision (radius), llama-cpp-classify (needs llama-server native
//! /tokenize//apply-template//completion endpoints).
//!
//! Result shapes mirror pi-ai's public types (ClassifierResult /
//! AssistantImages): `{api, provider, model, answers|output, stopReason,
//! usage?, errorMessage?}` — provider errors are NOT thrown to the script;
//! the script checks `stopReason` / `errorMessage` (pi semantics).

const std = @import("std");
const config = @import("../core/config.zig");
const connect_guard = @import("connect_guard.zig");

pub const Model = config.Config.Model;
const ModelType = config.ModelType;

/// Parse a pi model-type string ("chat" | "classifier" | "image").
pub fn parseModelType(s: ?[]const u8) ?ModelType {
    return config.parseModelType(s);
}

pub const Error = error{
    Transport,
    HttpStatus,
    BadJson,
    OOM,
    UnsupportedApi,
    UnknownModel,
    BadContext,
};

/// One model row as exposed to scripts (pi toModelInfo: catalog entry minus
/// credentials — keys never cross the sandbox boundary). Fields alias the
/// backing cfg rows or static strings; nothing to free per entry.
pub const ModelInfo = struct {
    provider: []const u8,
    id: []const u8,
    name: []const u8,
    api: []const u8,
    baseUrl: []const u8,
    type: []const u8, // "chat" | "classifier" | "image"
    input: []const []const u8,
    output: []const []const u8,
    contextWindow: ?u32,
    cost: Cost,
};

pub const Cost = struct {
    input: ?f64 = null,
    output: ?f64 = null,
    cacheRead: ?f64 = null,
    cacheWrite: ?f64 = null,
    imageOutput: ?f64 = null,
};

/// input/output modality lists for a ModelInfo row (static slices).
const ModSets = struct {
    input: []const []const u8,
    output: []const []const u8,
};

const MOD_TEXT = ModSets{ .input = &.{ "text" }, .output = &.{ "text" } };
const MOD_TEXT_IMG = ModSets{ .input = &.{ "text", "image" }, .output = &.{ "text", "image" } };

/// The script-facing registry (pi model-registry, trimmed to codemode's
/// surface). Backed by cfg.models (chat rows) + cfg.special_models.
pub const Registry = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,
    chat: []const Model,
    special: []const Model,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, chat: []const Model, special: []const Model) !Registry {
        return .{
            .alloc = alloc,
            .io = io,
            .client = .{ .allocator = alloc, .io = io },
            .chat = chat,
            .special = special,
        };
    }

    pub fn deinit(self: *Registry) void {
        std.http.Client.deinit(&self.client);
    }

    /// Every model of `type` (provider filter optional). Returns an owned
    /// slice (free with `freeModels`); entries alias cfg rows.
    pub fn getModelsOfType(self: *Registry, mtype: ModelType, provider: ?[]const u8) ![]ModelInfo {
        var out = std.array_list.Managed(ModelInfo).init(self.alloc);
        errdefer out.deinit();
        for (self.chat) |m| {
            if (m.model_type != .chat or mtype != .chat) continue;
            if (provider) |p| {
                if (!std.mem.eql(u8, m.provider, p)) continue;
            }
            try out.append(try self.info(&m, MOD_TEXT));
        }
        for (self.special) |m| {
            if (m.model_type != mtype) continue;
            if (provider) |p| {
                if (!std.mem.eql(u8, m.provider, p)) continue;
            }
            try out.append(try self.info(&m, modsFor(m.input_image, m.output_image)));
        }
        return out.toOwnedSlice() catch error.OOM;
    }

    /// Models of `type` with a usable credential (pi getAvailableOfType:
    /// chat rows always count — the session runs them; special rows need a
    /// non-empty api_key).
    pub fn getAvailableOfType(self: *Registry, mtype: ModelType, provider: ?[]const u8) ![]ModelInfo {
        const all = try self.getModelsOfType(mtype, provider);
        defer self.freeModels(all);
        var out = std.array_list.Managed(ModelInfo).init(self.alloc);
        errdefer out.deinit();
        for (all) |mi| {
            if (mtype == .chat or self.hasKey(mtype, mi.provider, mi.id)) {
                try out.append(mi);
            }
        }
        return out.toOwnedSlice() catch error.OOM;
    }

    /// Exact provider+id lookup across chat and special rows; null when
    /// absent. Entries alias cfg rows.
    pub fn getModelOfType(self: *Registry, mtype: ModelType, provider: []const u8, id: []const u8) !?ModelInfo {
        for (self.chat) |m| {
            if (m.model_type == .chat and std.mem.eql(u8, m.provider, provider) and std.mem.eql(u8, m.id, id)) {
                return try self.info(&m, MOD_TEXT);
            }
        }
        for (self.special) |m| {
            if (m.model_type == mtype and std.mem.eql(u8, m.provider, provider) and std.mem.eql(u8, m.id, id)) {
                return try self.info(&m, modsFor(m.input_image, m.output_image));
            }
        }
        return null;
    }

    /// The type `provider/id` actually is (pi's "is a X model, not a Y
    /// model" error hint); null when unknown.
    pub fn actualTypeOf(self: *Registry, provider: []const u8, id: []const u8) ?ModelType {
        for (self.chat) |m| {
            if (std.mem.eql(u8, m.provider, provider) and std.mem.eql(u8, m.id, id)) return .chat;
        }
        for (self.special) |m| {
            if (std.mem.eql(u8, m.provider, provider) and std.mem.eql(u8, m.id, id)) return m.model_type;
        }
        return null;
    }

    fn hasKey(self: *Registry, mtype: ModelType, provider: []const u8, id: []const u8) bool {
        for (self.special) |m| {
            if (m.model_type == mtype and std.mem.eql(u8, m.provider, provider) and std.mem.eql(u8, m.id, id)) return m.api_key.len > 0;
        }
        return false;
    }

    fn modsFor(input_image: bool, output_image: bool) ModSets {
        if (input_image and output_image) return MOD_TEXT_IMG;
        if (input_image) return .{ .input = &.{ "text", "image" }, .output = &.{ "text" } };
        if (output_image) return .{ .input = &.{ "text" }, .output = &.{ "text", "image" } };
        return MOD_TEXT;
    }

    fn info(self: *Registry, m: *const Model, mods: ModSets) !ModelInfo {
        _ = self;
        return ModelInfo{
            .provider = m.provider,
            .id = m.id,
            .name = m.name,
            .api = m.api,
            .baseUrl = m.base_url,
            .type = switch (m.model_type) {
                .chat => "chat",
                .classifier => "classifier",
                .image => "image",
            },
            .input = mods.input,
            .output = mods.output,
            .contextWindow = if (m.context_window > 0 and m.context_window <= std.math.maxInt(u32)) @as(?u32, @intCast(m.context_window)) else null,
            .cost = .{
                .input = m.cost_input,
                .output = m.cost_output,
                .cacheRead = m.cost_cache_read,
                .cacheWrite = m.cost_cache_write,
                .imageOutput = m.cost_image_output,
            },
        };
    }

    pub fn freeModels(self: *Registry, list: []ModelInfo) void {
        self.alloc.free(list);
    }

    // ── JSON variants (for the codemode sandbox) ───────────────────────

    /// Serialize one ModelInfo to a JSON object (pi's modelInfo shape; headers
    /// and credentials are never included).
    pub fn modelInfoJson(self: *Registry, mi: *const ModelInfo) ![]u8 {
        var out = std.array_list.Managed(u8).init(self.alloc);
        errdefer out.deinit();
        out.append('{') catch return error.OOM;
        out.appendSlice("\"provider\":") catch return error.OOM;
        qsJson(&out, mi.provider) catch return error.OOM;
        out.appendSlice(",\"id\":") catch return error.OOM;
        qsJson(&out, mi.id) catch return error.OOM;
        out.appendSlice(",\"name\":") catch return error.OOM;
        qsJson(&out, mi.name) catch return error.OOM;
        out.appendSlice(",\"api\":") catch return error.OOM;
        qsJson(&out, mi.api) catch return error.OOM;
        out.appendSlice(",\"baseUrl\":") catch return error.OOM;
        qsJson(&out, mi.baseUrl) catch return error.OOM;
        out.appendSlice(",\"type\":") catch return error.OOM;
        qsJson(&out, mi.type) catch return error.OOM;
        out.appendSlice(",\"input\":[") catch return error.OOM;
        for (mi.input, 0..) |m, i| {
            if (i > 0) out.append(',') catch return error.OOM;
            qsJson(&out, m) catch return error.OOM;
        }
        out.appendSlice("],\"output\":[") catch return error.OOM;
        for (mi.output, 0..) |m, i| {
            if (i > 0) out.append(',') catch return error.OOM;
            qsJson(&out, m) catch return error.OOM;
        }
        out.append(']') catch return error.OOM;
        if (mi.contextWindow) |cw| {
            out.appendSlice(",\"contextWindow\":") catch return error.OOM;
            const s = std.fmt.allocPrint(self.alloc, "{d}", .{cw}) catch return error.OOM;
            defer self.alloc.free(s);
            out.appendSlice(s) catch return error.OOM;
        }
        out.appendSlice(",\"cost\":{") catch return error.OOM;
        var first = true;
        // Inline cost fields (no closure: Zig 0.17 nested fns can't capture
        // mutable locals).
        if (mi.cost.input) |v| {
            if (!first) out.append(',') catch return error.OOM;
            first = false;
            out.appendSlice("\"input\":") catch return error.OOM;
            appendFloat(&out, v) catch return error.OOM;
        }
        if (mi.cost.output) |v| {
            if (!first) out.append(',') catch return error.OOM;
            first = false;
            out.appendSlice("\"output\":") catch return error.OOM;
            appendFloat(&out, v) catch return error.OOM;
        }
        if (mi.cost.cacheRead) |v| {
            if (!first) out.append(',') catch return error.OOM;
            first = false;
            out.appendSlice("\"cacheRead\":") catch return error.OOM;
            appendFloat(&out, v) catch return error.OOM;
        }
        if (mi.cost.cacheWrite) |v| {
            if (!first) out.append(',') catch return error.OOM;
            first = false;
            out.appendSlice("\"cacheWrite\":") catch return error.OOM;
            appendFloat(&out, v) catch return error.OOM;
        }
        if (mi.cost.imageOutput) |v| {
            if (!first) out.append(',') catch return error.OOM;
            first = false;
            out.appendSlice("\"imageOutput\":") catch return error.OOM;
            appendFloat(&out, v) catch return error.OOM;
        }
        out.appendSlice("}}") catch return error.OOM;
        return out.toOwnedSlice() catch error.OOM;
    }

    /// `models.getModelsOfType(type, provider?)` as a JSON array of ModelInfo.
    pub fn getModelsOfTypeJson(self: *Registry, mtype: ModelType, provider: ?[]const u8) ![]u8 {
        const list = try self.getModelsOfType(mtype, provider);
        errdefer self.freeModels(list);
        var out = std.array_list.Managed(u8).init(self.alloc);
        errdefer out.deinit();
        out.append('[') catch return error.OOM;
        for (list, 0..) |mi, i| {
            if (i > 0) out.append(',') catch return error.OOM;
            const mj = try self.modelInfoJson(&mi);
            defer self.alloc.free(mj);
            out.appendSlice(mj) catch return error.OOM;
        }
        out.append(']') catch return error.OOM;
        return out.toOwnedSlice() catch error.OOM;
    }

    /// `models.getAvailableOfType(type, provider?)` as a JSON array of ModelInfo.
    pub fn getAvailableOfTypeJson(self: *Registry, mtype: ModelType, provider: ?[]const u8) ![]u8 {
        const list = try self.getAvailableOfType(mtype, provider);
        errdefer self.freeModels(list);
        var out = std.array_list.Managed(u8).init(self.alloc);
        errdefer out.deinit();
        out.append('[') catch return error.OOM;
        for (list, 0..) |mi, i| {
            if (i > 0) out.append(',') catch return error.OOM;
            const mj = try self.modelInfoJson(&mi);
            defer self.alloc.free(mj);
            out.appendSlice(mj) catch return error.OOM;
        }
        out.append(']') catch return error.OOM;
        return out.toOwnedSlice() catch error.OOM;
    }

    /// `models.getModelOfType(type, provider, id)` as a single ModelInfo
    /// (JSON `null` when absent).
    pub fn getModelOfTypeJson(self: *Registry, mtype: ModelType, provider: []const u8, id: []const u8) ![]u8 {
        const mi = try self.getModelOfType(mtype, provider, id);
        if (mi) |m2| {
            // getModelOfType returns a borrowed (non-allocated) ModelInfo; no
            // free needed.
            return self.modelInfoJson(&m2);
        }
        return try self.alloc.dupe(u8, "null");
    }

    // ── classify ────────────────────────────────────────────────────────

    /// `models.classify(model, context)`. `context_json` is the script's
    /// ClassifierContext `{state, images?, questions}`. Returns an owned
    /// ClassifierResult JSON string (pi shape; provider errors are NOT
    /// thrown — the script checks stopReason/errorMessage).
    pub fn classify(self: *Registry, mi: *const ModelInfo, context_json: []const u8) ![]u8 {
        const model = self.resolve(mi) catch return self.errResult(mi.api, mi.provider, mi.id, "Unknown model");
        var ctx = try parseClassifierContext(self, context_json);
        defer freeClassifierContext(self, &ctx);

        if (std.mem.eql(u8, model.api, "typesafe-system-one")) {
            return classifySystemOne(self, model, &ctx);
        }
        if (std.mem.eql(u8, model.api, "openai-decisions")) {
            return classifyOpenAi(self, model, &ctx);
        }
        {
            const msg = std.fmt.allocPrint(self.alloc, "Unsupported classifier api: {s}", .{model.api}) catch return self.errResult(model.api, model.provider, model.id, "Unsupported classifier api");
            defer self.alloc.free(msg);
            return self.errResult(model.api, model.provider, model.id, msg);
        }
    }

    // ── generateImages ──────────────────────────────────────────────────

    /// `models.generateImages(model, context, options?)`. `context_json` is
    /// `{input: [text|image blocks]}`; `options_json` is `{aspectRatio?,
    /// size?}` or null. Returns an owned AssistantImages JSON string.
    pub fn generateImages(self: *Registry, mi: *const ModelInfo, context_json: []const u8, options_json: ?[]const u8) ![]u8 {
        const model = self.resolve(mi) catch return self.errResult(mi.api, mi.provider, mi.id, "Unknown model");
        var ctx = try parseImagesContext(self, context_json);
        defer freeImagesContext(self, &ctx);
        var opts = ImagesOptions{};
        if (options_json) |oj| opts = try parseImagesOptions(self, oj);

        if (std.mem.eql(u8, model.api, "openrouter-images")) {
            return imagesOpenRouter(self, model, &ctx, &opts);
        }
        if (std.mem.eql(u8, model.api, "openrouter-chat-images")) {
            return imagesOpenRouterChat(self, model, &ctx, &opts);
        }
        {
            const msg = std.fmt.allocPrint(self.alloc, "Unsupported image api: {s}", .{model.api}) catch return self.errResult(model.api, model.provider, model.id, "Unsupported image api");
            defer self.alloc.free(msg);
            return self.errResult(model.api, model.provider, model.id, msg);
        }
    }

    /// Resolve a script ModelInfo back to the live cfg row (credentials live
    /// there and never cross the sandbox).
    fn resolve(self: *Registry, mi: *const ModelInfo) !*const Model {
        for (self.special) |m| {
            if (std.mem.eql(u8, m.provider, mi.provider) and std.mem.eql(u8, m.id, mi.id)) return &m;
        }
        for (self.chat) |m| {
            if (std.mem.eql(u8, m.provider, mi.provider) and std.mem.eql(u8, m.id, mi.id)) return &m;
        }
        return error.UnknownModel;
    }

    /// pi errorResult: a well-formed result object with stopReason "error".
    fn errResult(self: *Registry, api: []const u8, provider: []const u8, id: []const u8, msg: []const u8) []u8 {
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        out.appendSlice("{\"api\":\"") catch return self.alloc.dupe(u8, "error") catch unreachable;
        writeJsonStr(&out, api) catch return self.alloc.dupe(u8, "error") catch unreachable;
        out.appendSlice("\",\"provider\":\"") catch return self.alloc.dupe(u8, "error") catch unreachable;
        writeJsonStr(&out, provider) catch return self.alloc.dupe(u8, "error") catch unreachable;
        out.appendSlice("\",\"model\":\"") catch return self.alloc.dupe(u8, "error") catch unreachable;
        writeJsonStr(&out, id) catch return self.alloc.dupe(u8, "error") catch unreachable;
        out.appendSlice("\",\"stopReason\":\"error\",\"errorMessage\":\"") catch return self.alloc.dupe(u8, "error") catch unreachable;
        writeJsonEsc(&out, msg) catch return self.alloc.dupe(u8, "error") catch unreachable;
        out.appendSlice("\"}") catch return self.alloc.dupe(u8, "error") catch unreachable;
        return out.toOwnedSlice() catch self.alloc.dupe(u8, "error") catch unreachable;
    }
};

// ── parsed script input (owned) ──────────────────────────────────────────

pub const Question = union(enum) {
    choice: ChoiceQuestion,
    score: ScoreQuestion,
    bool: BoolQuestion,
};

pub const ChoiceQuestion = struct {
    instructions: []u8,
    /// ordered option keys (choice values).
    keys: [][]u8,
    /// parallel to keys (may be empty strings).
    meanings: [][]u8,
};

pub const ScoreQuestion = struct {
    instructions: []u8,
    /// levels, lowest first.
    levels: [][]u8,
};

pub const BoolQuestion = struct {
    instructions: []u8,
    true_meaning: []u8,
    false_meaning: []u8,
};

pub const ImageRef = struct {
    data: []u8,
    mime: []u8,
};

const ClassifierContext = struct {
    state_json: []u8,
    images: []ImageRef,
    question_ids: [][]u8,
    questions: []Question,
};

pub const ImagesOptions = struct {
    aspect_ratio: ?[]u8 = null,
    size: ?[]u8 = null,
};

const ImagesContext = struct {
    /// text blocks joined with "\n\n" (pi).
    prompt: []u8,
    images: []ImageRef,
};

// ── typesafe-system-one (typesafe / openrouter / baseten / copilot / ...) ─

fn classifySystemOne(self: *Registry, model: *const Model, ctx: *const ClassifierContext) ![]u8 {
    // pi wireRequest: bool questions go out as type "noul".
    var body = std.array_list.Managed(u8).init(self.alloc);
    errdefer body.deinit();
    body.appendSlice("{\"model\":\"") catch return error.OOM;
    writeJsonStr(&body, model.id) catch return error.OOM;
    body.appendSlice("\",") catch return error.OOM;

    // Image input (pi addImages). Two transports:
    //  * state-image-urls (OpenRouter-style): state becomes [image parts..., state]
    //  * assets (native TypeSafe): state becomes [names..., state] + assets map,
    //    plus the TypeSafe-Danger-Zone-Images opt-in header when required.
    var image_opt_in = false;
    if (ctx.images.len > 0) {
        if (!model.input_image) {
            return self.errResult(model.api, model.provider, model.id, "classifier does not support image input");
        }
        var use_state_urls = false;
        if (model.image_input_compat) |c| use_state_urls = std.mem.eql(u8, c, "state-image-urls");
        if (use_state_urls) {
            body.appendSlice("\"state\":[") catch return error.OOM;
            for (ctx.images, 0..) |img, i| {
                if (i > 0) body.append(',') catch return error.OOM;
                body.appendSlice("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:") catch return error.OOM;
                writeJsonStr(&body, img.mime) catch return error.OOM;
                body.appendSlice(";base64,") catch return error.OOM;
                body.appendSlice(img.data) catch return error.OOM;
                body.appendSlice("\"}}") catch return error.OOM;
            }
            body.append(',') catch return error.OOM;
            body.appendSlice(ctx.state_json) catch return error.OOM;
            body.appendSlice("],") catch return error.OOM;
        } else {
            image_opt_in = model.image_opt_in_header;
            body.appendSlice("\"state\":[") catch return error.OOM;
            for (ctx.images, 0..) |img, i| {
                _ = img;
                if (i > 0) body.append(',') catch return error.OOM;
                tryAppendAssetName(&body, self.alloc, i) catch return error.OOM;
            }
            body.append(',') catch return error.OOM;
            body.appendSlice(ctx.state_json) catch return error.OOM;
            body.appendSlice("],\"assets\":{") catch return error.OOM;
            for (ctx.images, 0..) |img, i| {
                if (i > 0) body.append(',') catch return error.OOM;
                tryAppendAssetName(&body, self.alloc, i) catch return error.OOM;
                body.appendSlice("\":{\"type\":\"image\",\"format\":\"") catch return error.OOM;
                const fmt = if (std.mem.eql(u8, img.mime, "image/png")) "png" else "jpeg";
                body.appendSlice(fmt) catch return error.OOM;
                body.appendSlice("\",\"data_base64\":\"") catch return error.OOM;
                body.appendSlice(img.data) catch return error.OOM;
                body.append('\"') catch return error.OOM;
            }
            body.appendSlice("},") catch return error.OOM;
        }
    } else {
        body.appendSlice("\"state\":") catch return error.OOM;
        body.appendSlice(ctx.state_json) catch return error.OOM;
        body.append(',') catch return error.OOM;
    }

    body.appendSlice("\"questions\":{") catch return error.OOM;
    for (ctx.question_ids, 0..) |qid, i| {
        if (i > 0) body.append(',') catch return error.OOM;
        writeJsonStr(&body, qid) catch return error.OOM;
        body.append(':') catch return error.OOM;
        appendQuestionWire(&body, self.alloc, qid, ctx.questions[i], true) catch return error.OOM;
    }
    body.appendSlice("}}") catch return error.OOM;

    const url_str = try url(self, model.base_url, "systemone");
    defer self.alloc.free(url_str);
    const resp = try post(self, model, url_str, body.items, image_opt_in);
    defer self.alloc.free(resp);
    return parseSystemOneResult(self, model, ctx, resp);
}

/// pi parseAnswers over the System One response, remapped to the public
/// answer shape (wire "noul" -> public "bool").
pub fn parseSystemOneResult(self: *Registry, model: *const Model, ctx: *const ClassifierContext, resp: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, resp, .{ .ignore_unknown_fields = true }) catch return error.BadJson;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.BadJson,
    };

    var out = std.array_list.Managed(u8).init(self.alloc);
    errdefer out.deinit();
    out.appendSlice("{\"api\":\"") catch return error.OOM;
    writeJsonStr(&out, model.api) catch return error.OOM;
    out.appendSlice("\",\"provider\":\"") catch return error.OOM;
    writeJsonStr(&out, model.provider) catch return error.OOM;
    out.appendSlice("\",\"model\":\"") catch return error.OOM;
    writeJsonStr(&out, model.id) catch return error.OOM;
    switch (root.get("id") orelse .null) {
        .string => |rid| {
            out.appendSlice("\",\"responseId\":\"") catch return error.OOM;
            writeJsonEsc(&out, rid) catch return error.OOM;
        },
        else => {},
    }
    if (root.get("usage")) |u| {
        out.appendSlice("\",\"usage\":") catch return error.OOM;
        const uj = std.json.Stringify.valueAlloc(self.alloc, u, .{}) catch "{}";
        defer self.alloc.free(uj);
        out.appendSlice(uj) catch return error.OOM;
    }
    out.appendSlice("\",\"answers\":{") catch return error.OOM;
    const answers = switch (root.get("answers") orelse .null) {
        .object => |o| o,
        else => return error.BadJson,
    };
    for (ctx.question_ids, 0..) |qid, i| {
        if (i > 0) out.append(',') catch return error.OOM;
        writeJsonStr(&out, qid) catch return error.OOM;
        out.append(':') catch return error.OOM;
        const a = switch (answers.get(qid) orelse .null) {
            .object => |o| o,
            else => return error.BadJson,
        };
        const atype = switch (a.get("type") orelse .null) {
            .string => |s| s,
            else => return error.BadJson,
        };
        switch (ctx.questions[i]) {
            .choice => {
                if (!std.mem.eql(u8, atype, "choice")) return error.BadJson;
                const choice = switch (a.get("choice") orelse .null) {
                    .string => |s| s,
                    else => return error.BadJson,
                };
                out.appendSlice("{\"type\":\"choice\",\"choice\":\"") catch return error.OOM;
                writeJsonEsc(&out, choice) catch return error.OOM;
                out.appendSlice("\",\"probabilities\":{") catch return error.OOM;
                const probs = switch (a.get("probabilities") orelse .null) {
                    .object => |o| o,
                    else => return error.BadJson,
                };
                var it = probs.iterator();
                var first = true;
                while (it.next()) |e| {
                    if (!first) out.append(',') catch return error.OOM;
                    first = false;
                    writeJsonStr(&out, e.key_ptr.*) catch return error.OOM;
                    out.append(':') catch return error.OOM;
                    appendJsonNum(&out, self.alloc, e.value_ptr.*) catch return error.OOM;
                }
                out.append('}') catch return error.OOM;
                switch (a.get("confidence") orelse .null) {
                    .float => |c| {
                        out.appendSlice(",\"confidence\":") catch return error.OOM;
                        appendFloat(&out, c) catch return error.OOM;
                    },
                    else => {},
                }
                out.append('}') catch return error.OOM;
            },
            .score => {
                if (!std.mem.eql(u8, atype, "score")) return error.BadJson;
                out.appendSlice("{\"type\":\"score\",\"score\":") catch return error.OOM;
                appendJsonNum(&out, self.alloc, a.get("score") orelse .null) catch return error.OOM;
                switch (a.get("confidence") orelse .null) {
                    .float => |c| {
                        out.appendSlice(",\"confidence\":") catch return error.OOM;
                        appendFloat(&out, c) catch return error.OOM;
                    },
                    else => {},
                }
                out.append('}') catch return error.OOM;
            },
            .bool => {
                const is_noul = std.mem.eql(u8, atype, "noul");
                if (!is_noul and !std.mem.eql(u8, atype, "bool")) return error.BadJson;
                const key: []const u8 = if (is_noul) "noul" else "probability";
                out.appendSlice("{\"type\":\"bool\",\"probability\":") catch return error.OOM;
                appendJsonNum(&out, self.alloc, a.get(key) orelse .null) catch return error.OOM;
                out.append('}') catch return error.OOM;
            },
        }
    }
    out.appendSlice("},\"stopReason\":\"stop\"}") catch return error.OOM;
    return out.toOwnedSlice() catch error.OOM;
}

// ── openai-decisions (openai / github-copilot) ───────────────────────────

fn classifyOpenAi(self: *Registry, model: *const Model, ctx: *const ClassifierContext) ![]u8 {
    var body = std.array_list.Managed(u8).init(self.alloc);
    errdefer body.deinit();
    body.appendSlice("{\"model\":\"") catch return error.OOM;
    writeJsonStr(&body, model.id) catch return error.OOM;
    body.appendSlice("\",\"input\":") catch return error.OOM;
    if (ctx.images.len == 0) {
        body.appendSlice(ctx.state_json) catch return error.OOM;
    } else {
        if (!model.input_image) {
            return self.errResult(model.api, model.provider, model.id, "classifier does not support image input");
        }
        body.appendSlice("[{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":") catch return error.OOM;
        body.appendSlice(ctx.state_json) catch return error.OOM;
        body.append('}') catch return error.OOM;
        for (ctx.images) |img| {
            body.appendSlice(",{\"type\":\"input_image\",\"image_url\":\"data:") catch return error.OOM;
            writeJsonStr(&body, img.mime) catch return error.OOM;
            body.appendSlice(";base64,") catch return error.OOM;
            body.appendSlice(img.data) catch return error.OOM;
            body.append('\"') catch return error.OOM;
        }
        body.appendSlice("]}}") catch return error.OOM;
    }
    body.appendSlice(",\"questions\":[") catch return error.OOM;
    for (ctx.question_ids, 0..) |qid, i| {
        if (i > 0) body.append(',') catch return error.OOM;
        appendQuestionWire(&body, self.alloc, qid, ctx.questions[i], false) catch return error.OOM;
    }
    body.appendSlice("]}") catch return error.OOM;

    const url_str = try url(self, model.base_url, "decisions");
    defer self.alloc.free(url_str);
    const resp = try post(self, model, url_str, body.items, false);
    defer self.alloc.free(resp);
    return parseOpenAiResult(self, model, ctx, resp);
}

/// pi wireQuestion: choice/score pass through; bool becomes "predicate" with
/// the true/false meanings appended to the instructions.
fn appendQuestionWire(out: *std.array_list.Managed(u8), alloc: std.mem.Allocator, qid: []const u8, q: Question, system_one: bool) !void {
    switch (q) {
        .choice => |c| {
            out.appendSlice("{\"type\":\"choice\",\"name\":\"") catch return;
            writeJsonEsc(out, qid) catch return;
            out.appendSlice("\",\"instructions\":\"") catch return;
            writeJsonEsc(out, c.instructions) catch return;
            if (system_one) {
                // System One criteria: {key: meaning}
                out.appendSlice("\",\"criteria\":{") catch return;
                for (c.keys, 0..) |k, j| {
                    if (j > 0) out.append(',') catch return;
                    out.append('"') catch return;
                    writeJsonStr(out, k) catch return;
                    out.appendSlice("\":") catch return;
                    out.append('"') catch return;
                    writeJsonStr(out, c.meanings[j]) catch return;
                    out.append('"') catch return;
                }
                out.append('}') catch return;
            } else {
                // OpenAI decisions: choices [{value, description?}]
                out.appendSlice("\",\"choices\":[") catch return;
                for (c.keys, 0..) |k, j| {
                    if (j > 0) out.append(',') catch return;
                    out.appendSlice("{\"value\":\"") catch return;
                    writeJsonEsc(out, k) catch return;
                    if (c.meanings[j].len > 0) {
                        out.appendSlice("\",\"description\":\"") catch return;
                        writeJsonEsc(out, c.meanings[j]) catch return;
                    }
                    out.append('\"') catch return;
                    out.append('}') catch return;
                }
                out.append(']') catch return;
            }
            out.append('}') catch return;
        },
        .score => |s| {
            out.appendSlice("{\"type\":\"score\",\"name\":\"") catch return;
            writeJsonEsc(out, qid) catch return;
            out.appendSlice("\",\"instructions\":\"") catch return;
            writeJsonEsc(out, s.instructions) catch return;
            if (system_one) {
                out.appendSlice("\",\"criteria\":[") catch return;
                for (s.levels, 0..) |lv, j| {
                    if (j > 0) out.append(',') catch return;
                    out.append('"') catch return;
                    writeJsonStr(out, lv) catch return;
                    out.append('"') catch return;
                }
                out.append(']') catch return;
            } else {
                out.appendSlice("\",\"levels\":[") catch return;
                for (s.levels, 0..) |lv, j| {
                    if (j > 0) out.append(',') catch return;
                    out.appendSlice("{\"label\":\"") catch return;
                    writeJsonEsc(out, lv) catch return;
                    out.append('\"') catch return;
                    out.append('}') catch return;
                }
                out.append(']') catch return;
            }
            out.append('}') catch return;
        },
        .bool => |b| {
            if (system_one) {
                // wire-level "noul" (pi wireRequest maps bool -> noul).
                out.appendSlice("{\"type\":\"noul\",\"name\":\"") catch return;
                writeJsonEsc(out, qid) catch return;
                out.appendSlice("\",\"instructions\":\"") catch return;
                writeJsonEsc(out, b.instructions) catch return;
                out.appendSlice("\",\"criteria\":{\"true\":\"") catch return;
                writeJsonEsc(out, b.true_meaning) catch return;
                out.appendSlice("\",\"false\":\"") catch return;
                writeJsonEsc(out, b.false_meaning) catch return;
                out.appendSlice("\"}}") catch return;
            } else {
                // pi predicateInstructions: meanings appended to instructions.
                var instr = b.instructions;
                var meanings: ?[]u8 = null;
                defer if (meanings) |m| alloc.free(m);
                if (b.true_meaning.len > 0 and b.false_meaning.len > 0) {
                    meanings = std.fmt.allocPrint(alloc, "{s}\n\nTrue means: {s}\nFalse means: {s}", .{ b.instructions, b.true_meaning, b.false_meaning }) catch return;
                    instr = meanings.?;
                } else if (b.true_meaning.len > 0) {
                    meanings = std.fmt.allocPrint(alloc, "{s}\n\nTrue means: {s}", .{ b.instructions, b.true_meaning }) catch return;
                    instr = meanings.?;
                } else if (b.false_meaning.len > 0) {
                    meanings = std.fmt.allocPrint(alloc, "{s}\n\nFalse means: {s}", .{ b.instructions, b.false_meaning }) catch return;
                    instr = meanings.?;
                }
                out.appendSlice("{\"type\":\"predicate\",\"name\":\"") catch return;
                writeJsonEsc(out, qid) catch return;
                out.appendSlice("\",\"instructions\":\"") catch return;
                writeJsonEsc(out, instr) catch return;
                out.appendSlice("\"}") catch return;
            }
        },
    }
}

/// pi parseAnswers (OpenAI decisions): response is an array of answers keyed
/// by `name`; choice probabilities are [{value, probability}].
/// Find the answer object with `name == qid` in a System One / OpenAI
/// decisions answers array (small; linear scan).
pub fn answerByName(answers: []const std.json.Value, qid: []const u8) ?std.json.Value {
    for (answers) |a| {
        switch (a) {
            .object => |o| {
                switch (o.get("name") orelse .null) {
                    .string => |n| {
                        if (std.mem.eql(u8, n, qid)) return a;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    return null;
}

pub fn parseOpenAiResult(self: *Registry, model: *const Model, ctx: *const ClassifierContext, resp: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, resp, .{ .ignore_unknown_fields = true }) catch return error.BadJson;
    defer parsed.deinit();
    const answers_arr = switch (parsed.value) {
        .array => |a| a,
        else => return error.BadJson,
    };
    // answers_arr is a small linear list; look up each qid by scanning it.

    var out = std.array_list.Managed(u8).init(self.alloc);
    errdefer out.deinit();
    out.appendSlice("{\"api\":\"") catch return error.OOM;
    writeJsonStr(&out, model.api) catch return error.OOM;
    out.appendSlice("\",\"provider\":\"") catch return error.OOM;
    writeJsonStr(&out, model.provider) catch return error.OOM;
    out.appendSlice("\",\"model\":\"") catch return error.OOM;
    writeJsonStr(&out, model.id) catch return error.OOM;
    out.appendSlice("\",\"answers\":{") catch return error.OOM;
    for (ctx.question_ids, 0..) |qid, i| {
        if (i > 0) out.append(',') catch return error.OOM;
        writeJsonStr(&out, qid) catch return error.OOM;
        out.append(':') catch return error.OOM;
        const a = answerByName(answers_arr.items, qid) orelse return error.BadJson;
        const ao = switch (a) {
            .object => |o| o,
            else => return error.BadJson,
        };
        const atype = switch (ao.get("type") orelse .null) {
            .string => |s| s,
            else => return error.BadJson,
        };
        switch (ctx.questions[i]) {
            .choice => {
                if (!std.mem.eql(u8, atype, "choice")) return error.BadJson;
                const choice = switch (ao.get("choice") orelse .null) {
                    .string => |s| s,
                    else => return error.BadJson,
                };
                out.appendSlice("{\"type\":\"choice\",\"choice\":\"") catch return error.OOM;
                writeJsonEsc(&out, choice) catch return error.OOM;
                out.appendSlice("\",\"probabilities\":{") catch return error.OOM;
                const probs = switch (ao.get("probabilities") orelse .null) {
                    .array => |arr| arr,
                    else => return error.BadJson,
                };
                for (probs.items, 0..) |p, j| {
                    if (j > 0) out.append(',') catch return error.OOM;
                    const po = switch (p) {
                        .object => |o| o,
                        else => return error.BadJson,
                    };
                    const v = switch (po.get("value") orelse .null) {
                        .string => |s| s,
                        else => return error.BadJson,
                    };
                    writeJsonStr(&out, v) catch return error.OOM;
                    out.append(':') catch return error.OOM;
                    appendJsonNum(&out, self.alloc, po.get("probability") orelse .null) catch return error.OOM;
                }
                out.append('}') catch return error.OOM;
                switch (ao.get("confidence") orelse .null) {
                    .float => |c| {
                        out.appendSlice(",\"confidence\":") catch return error.OOM;
                        appendFloat(&out, c) catch return error.OOM;
                    },
                    else => {},
                }
                out.append('}') catch return error.OOM;
            },
            .score => {
                if (!std.mem.eql(u8, atype, "score")) return error.BadJson;
                out.appendSlice("{\"type\":\"score\",\"score\":") catch return error.OOM;
                appendJsonNum(&out, self.alloc, ao.get("score") orelse .null) catch return error.OOM;
                switch (ao.get("confidence") orelse .null) {
                    .float => |c| {
                        out.appendSlice(",\"confidence\":") catch return error.OOM;
                        appendFloat(&out, c) catch return error.OOM;
                    },
                    else => {},
                }
                out.append('}') catch return error.OOM;
            },
            .bool => {
                if (!std.mem.eql(u8, atype, "predicate")) return error.BadJson;
                out.appendSlice("{\"type\":\"bool\",\"probability\":") catch return error.OOM;
                appendJsonNum(&out, self.alloc, ao.get("probability") orelse .null) catch return error.OOM;
                out.append('}') catch return error.OOM;
            },
        }
    }
    out.appendSlice("},\"stopReason\":\"stop\"}") catch return error.OOM;
    return out.toOwnedSlice() catch error.OOM;
}

// ── openrouter images (POST /images, b64_json) ───────────────────────────

fn imagesOpenRouter(self: *Registry, model: *const Model, ctx: *const ImagesContext, opts: *const ImagesOptions) ![]u8 {
    var body = std.array_list.Managed(u8).init(self.alloc);
    errdefer body.deinit();
    body.appendSlice("{\"model\":\"") catch return error.OOM;
    writeJsonStr(&body, model.id) catch return error.OOM;
    body.appendSlice("\",\"prompt\":\"") catch return error.OOM;
    writeJsonEsc(&body, ctx.prompt) catch return error.OOM;
    body.appendSlice("\",\"response_format\":\"b64_json\"") catch return error.OOM;
    if (opts.aspect_ratio) |ar| {
        body.appendSlice(",\"aspect_ratio\":\"") catch return error.OOM;
        writeJsonEsc(&body, ar) catch return error.OOM;
        body.append('\"') catch return error.OOM;
    }
    if (opts.size) |sz| {
        body.appendSlice(",\"resolution\":\"") catch return error.OOM;
        writeJsonEsc(&body, sz) catch return error.OOM;
        body.append('\"') catch return error.OOM;
    }
    if (ctx.images.len > 0) {
        body.appendSlice(",\"input_references\":[") catch return error.OOM;
        for (ctx.images, 0..) |img, i| {
            if (i > 0) body.append(',') catch return error.OOM;
            body.appendSlice("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:") catch return error.OOM;
            writeJsonStr(&body, img.mime) catch return error.OOM;
            body.appendSlice(";base64,") catch return error.OOM;
            body.appendSlice(img.data) catch return error.OOM;
            body.appendSlice("\"}}") catch return error.OOM;
        }
        body.append(']') catch return error.OOM;
    }
    body.append('}') catch return error.OOM;

    const url_str = try url(self, model.base_url, "images");
    defer self.alloc.free(url_str);
    const resp = try post(self, model, url_str, body.items, false);
    defer self.alloc.free(resp);
    return parseImagesResponse(self, model, resp, .images_endpoint);
}

// ── openrouter chat-images (POST /chat/completions, modalities) ──────────

fn imagesOpenRouterChat(self: *Registry, model: *const Model, ctx: *const ImagesContext, opts: *const ImagesOptions) ![]u8 {
    var body = std.array_list.Managed(u8).init(self.alloc);
    errdefer body.deinit();
    body.appendSlice("{\"model\":\"") catch return error.OOM;
    writeJsonStr(&body, model.id) catch return error.OOM;
    body.appendSlice("\",\"messages\":[{\"role\":\"user\",\"content\":[") catch return error.OOM;
    if (ctx.prompt.len > 0) {
        body.appendSlice("{\"type\":\"text\",\"text\":\"") catch return error.OOM;
        writeJsonEsc(&body, ctx.prompt) catch return error.OOM;
        body.append('\"') catch return error.OOM;
    }
    for (ctx.images, 0..) |img, i| {
        if (ctx.prompt.len > 0 or i > 0) body.append(',') catch return error.OOM;
        body.appendSlice("{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:") catch return error.OOM;
        writeJsonStr(&body, img.mime) catch return error.OOM;
        body.appendSlice(";base64,") catch return error.OOM;
        body.appendSlice(img.data) catch return error.OOM;
        body.appendSlice("\"}}") catch return error.OOM;
    }
    body.appendSlice("]}},\"stream\":false,\"modalities\":[\"image\"") catch return error.OOM;
    if (model.output_image) body.appendSlice(",\"text\"") catch return error.OOM;
    body.append(']') catch return error.OOM;
    if (opts.aspect_ratio != null or opts.size != null) {
        body.appendSlice(",\"image_config\":{") catch return error.OOM;
        if (opts.aspect_ratio) |ar| {
            body.appendSlice("\"aspect_ratio\":\"") catch return error.OOM;
            writeJsonEsc(&body, ar) catch return error.OOM;
            body.append('\"') catch return error.OOM;
        }
        if (opts.size) |sz| {
            if (opts.aspect_ratio != null) body.append(',') catch return error.OOM;
            body.appendSlice("\"image_size\":\"") catch return error.OOM;
            writeJsonEsc(&body, sz) catch return error.OOM;
            body.append('\"') catch return error.OOM;
        }
        body.append('}') catch return error.OOM;
    }
    body.append('}') catch return error.OOM;

    const url_str = try url(self, model.base_url, "chat/completions");
    defer self.alloc.free(url_str);
    const resp = try post(self, model, url_str, body.items, false);
    defer self.alloc.free(resp);
    return parseImagesResponse(self, model, resp, .chat_endpoint);
}

const ImagesEndpoint = enum { images_endpoint, chat_endpoint };

/// pi parseResponse (images) / parseChatResponse (chat) — both end in a list
/// of text + image blocks; provider errors become stopReason "error".
pub fn parseImagesResponse(self: *Registry, model: *const Model, resp: []const u8, endpoint: ImagesEndpoint) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, resp, .{ .ignore_unknown_fields = true }) catch return error.BadJson;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.BadJson,
    };

    if (root.get("error")) |e| {
        const msg = switch (e) {
            .object => |o| o.get("message") orelse .null,
            .string => e,
            else => .null,
        };
        if (msg == .string) {
            const m2 = msg.string;
            return self.errResult(model.api, model.provider, model.id, m2);
        }
    }

    var out = std.array_list.Managed(u8).init(self.alloc);
    errdefer out.deinit();
    out.appendSlice("{\"api\":\"") catch return error.OOM;
    writeJsonStr(&out, model.api) catch return error.OOM;
    out.appendSlice("\",\"provider\":\"") catch return error.OOM;
    writeJsonStr(&out, model.provider) catch return error.OOM;
    out.appendSlice("\",\"model\":\"") catch return error.OOM;
    writeJsonStr(&out, model.id) catch return error.OOM;
    out.appendSlice("\",\"output\":[") catch return error.OOM;
    var img = ImagesOut{ .out = &out };
    if (endpoint == .chat_endpoint) {
        const choices = switch (root.get("choices") orelse .null) {
            .array => |a| a,
            else => {
                out.deinit();
                return self.errResult(model.api, model.provider, model.id, "Provider returned no choices");
            },
        };
        for (choices.items) |c| {
            switch (c) {
            .object => |co| {
                switch (co.get("message") orelse .null) {
                    .object => |mo| {
                        switch (mo.get("content") orelse .null) {
                            .string => |ct| {
                                if (ct.len > 0) try img.pushText(ct);
                            },
                            else => {},
                        }
                        switch (mo.get("images") orelse .null) {
                            .array => |imgs| {
                                for (imgs.items) |im| {
                                    switch (im) {
                                    .object => |io| {
                                        const iu = io.get("image_url") orelse continue;
                                        var raw: ?[]const u8 = null;
                                        switch (iu) {
                                            .string => |s| raw = s,
                                            .object => |o| switch (o.get("url") orelse .null) {
                                                .string => |u| raw = u,
                                                else => {},
                                            },
                                            else => {},
                                        }
                                        if (raw) |r| {
                                            if (parseImageBlock(r)) |blk| {
                                                try img.pushImage(blk.data, blk.mime);
                                            }
                                        }
                                    },
                                    else => {},
                                    }
                                }
                            },
                            else => {},
                        }
                    },
                    else => {},
                }
            },
            else => {},
            }
        }
    } else {
        const data = switch (root.get("data") orelse .null) {
            .array => |a| a,
            else => {
                out.deinit();
                return self.errResult(model.api, model.provider, model.id, "Provider returned no images");
            },
        };
        for (data.items) |d| {
            switch (d) {
            .object => |do| {
                const b64 = switch (do.get("b64_json") orelse .null) {
                    .string => |b| b,
                    else => continue,
                };
                const mime = switch (do.get("media_type") orelse .null) {
                    .string => |mt| mt,
                    else => "image/png",
                };
                try img.pushImage(b64, mime);
            },
            else => {},
            }
        }
    }

    if (img.n_images == 0) {
        out.deinit();
        return self.errResult(model.api, model.provider, model.id, "Provider returned no inline image data");
    }

    // pi parseOpenRouterImageUsage: provider usage when present, else cost
    // from the catalog imageOutput price.
    if (root.get("usage")) |u| {
        const uj = std.json.Stringify.valueAlloc(self.alloc, u, .{}) catch "{}";
        defer self.alloc.free(uj);
        out.appendSlice("],\"usage\":") catch return error.OOM;
        out.appendSlice(uj) catch return error.OOM;
    } else if (model.cost_image_output) |per_image| {
        const cost = @as(f64, @floatFromInt(img.n_images)) * per_image;
        out.appendSlice("],\"usage\":{\"inputTokens\":0,\"outputTokens\":0,\"cacheReadTokens\":0,\"cacheWriteTokens\":0,\"cost\":{\"total\":") catch return error.OOM;
        appendFloat(&out, cost) catch return error.OOM;
        out.append('}') catch return error.OOM;
        out.append('}') catch return error.OOM;
    }
    out.appendSlice(",\"stopReason\":\"stop\"}") catch return error.OOM;
    return out.toOwnedSlice() catch error.OOM;
}

/// "data:image/png;base64,XXXX" -> {data, mime}; null when not a data URL.
pub fn parseImageBlock(data_url: []const u8) ?struct {
    data: []const u8,
    mime: []const u8,
} {
    const prefix = "data:";
    if (!std.mem.startsWith(u8, data_url, prefix)) return null;
    const comma = std.mem.indexOfScalar(u8, data_url, ',') orelse return null;
    const head = data_url[prefix.len .. comma];
    const semi = std.mem.indexOfScalar(u8, head, ';') orelse return null;
    const mime = head[0..semi];
    const rest = head[semi + 1 ..];
    if (!std.mem.eql(u8, rest, "base64")) return null;
    return .{ .data = data_url[comma + 1 ..], .mime = mime };
}

/// Builder state for the image output array (Zig has no closures; a small
/// struct carries the buffer + first-item flag + image count).
const ImagesOut = struct {
    out: *std.array_list.Managed(u8),
    first: bool = true,
    n_images: u32 = 0,

    pub fn pushText(self: *ImagesOut, text: []const u8) !void {
        if (!self.first) self.out.append(',') catch return error.OOM;
        self.first = false;
        self.out.appendSlice("{\"type\":\"text\",\"text\":\"") catch return error.OOM;
        writeJsonEsc(self.out, text) catch return error.OOM;
        self.out.appendSlice("\"}") catch return error.OOM;
    }

    pub fn pushImage(self: *ImagesOut, data: []const u8, mime: []const u8) !void {
        if (!self.first) self.out.append(',') catch return error.OOM;
        self.first = false;
        self.n_images += 1;
        self.out.appendSlice("{\"type\":\"image\",\"mimeType\":\"") catch return error.OOM;
        writeJsonStr(self.out, mime) catch return error.OOM;
        self.out.appendSlice("\",\"data\":\"") catch return error.OOM;
        self.out.appendSlice(data) catch return error.OOM;
        self.out.appendSlice("\"}") catch return error.OOM;
    }
};

/// Append `<image-N>` (JSON-quoted) to the body — the System One asset name.
fn tryAppendAssetName(out: *std.array_list.Managed(u8), alloc: std.mem.Allocator, i: usize) !void {
    const n = std.fmt.allocPrint(alloc, "\"<image-{d}>\",", .{i + 1}) catch return error.OOM;
    defer alloc.free(n);
    out.appendSlice(n) catch return error.OOM;
}

// ── context parsing (pi checkClassifierContext / checkImagesContext) ─────

pub fn parseClassifierContext(self: *Registry, json: []const u8) !ClassifierContext {
    const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, json, .{ .ignore_unknown_fields = true }) catch return error.BadContext;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.BadContext,
    };
    const state = root.get("state") orelse return error.BadContext;
    if (state != .object) return error.BadContext;
    const state_json = std.json.Stringify.valueAlloc(self.alloc, state, .{}) catch return error.OOM;

    var ctx = ClassifierContext{
        .state_json = state_json,
        .images = &.{},
        .question_ids = &.{},
        .questions = &.{},
    };
    errdefer freeClassifierContext(self, &ctx);

    if (root.get("images")) |imgs| {
        const imgs_arr = switch (imgs) {
            .array => |a| a,
            else => return error.BadContext,
        };
        var list = std.array_list.Managed(ImageRef).init(self.alloc);
        for (imgs_arr.items) |im| {
            const io = switch (im) {
                .object => |o| o,
                else => return error.BadContext,
            };
            const t = switch (io.get("type") orelse .null) {
                .string => |s| s,
                else => return error.BadContext,
            };
            if (!std.mem.eql(u8, t, "image")) return error.BadContext;
            const d = switch (io.get("data") orelse .null) {
                .string => |s| s,
                else => return error.BadContext,
            };
            const m = switch (io.get("mimeType") orelse .null) {
                .string => |s| s,
                else => return error.BadContext,
            };
            try list.append(.{ .data = try self.alloc.dupe(u8, d), .mime = try self.alloc.dupe(u8, m) });
        }
        ctx.images = list.toOwnedSlice() catch return error.OOM;
    }

    const qs = root.get("questions") orelse return error.BadContext;
    const qo = switch (qs) {
        .object => |o| o,
        else => return error.BadContext,
    };
    var ids = std.array_list.Managed([]u8).init(self.alloc);
    errdefer freeStrings(self, &ids);
    var questions = std.array_list.Managed(Question).init(self.alloc);
    errdefer freeQuestions(self, &questions);
    var it = qo.iterator();
    while (it.next()) |e| {
        const q = try parseQuestion(self, e.value_ptr.*);
        const qid = try self.alloc.dupe(u8, e.key_ptr.*);
        try ids.append(qid);
        try questions.append(q);
    }
    if (ids.items.len == 0) return error.BadContext;
    ctx.question_ids = ids.toOwnedSlice() catch return error.OOM;
    ctx.questions = questions.toOwnedSlice() catch return error.OOM;
    return ctx;
}

fn parseQuestion(self: *Registry, v: std.json.Value) !Question {
    const o = switch (v) {
        .object => |o| o,
        else => return error.BadContext,
    };
    const t = switch (o.get("type") orelse .null) {
        .string => |s| s,
        else => return error.BadContext,
    };
    const instr = switch (o.get("instructions") orelse .null) {
        .string => |s| try self.alloc.dupe(u8, s),
        else => return error.BadContext,
    };
    errdefer self.alloc.free(instr);
    if (std.mem.eql(u8, t, "choice")) {
        const crit = switch (o.get("criteria") orelse .null) {
            .object => |c| c,
            else => return error.BadContext,
        };
        var keys = std.array_list.Managed([]u8).init(self.alloc);
        var meanings = std.array_list.Managed([]u8).init(self.alloc);
        errdefer {
            freeStrings(self, &keys);
            freeStrings(self, &meanings);
        }
        var it = crit.iterator();
        while (it.next()) |e| {
            try keys.append(try self.alloc.dupe(u8, e.key_ptr.*));
            const meaning = switch (e.value_ptr.*) {
                .string => |s| try self.alloc.dupe(u8, s),
                else => try self.alloc.dupe(u8, ""),
            };
            try meanings.append(meaning);
        }
        // pi: 2..62 options (CHOICE_LABELS length).
        if (keys.items.len < 2 or keys.items.len > 62) return error.BadContext;
        return .{ .choice = .{
            .instructions = instr,
            .keys = keys.toOwnedSlice() catch return error.OOM,
            .meanings = meanings.toOwnedSlice() catch return error.OOM,
        } };
    }
    if (std.mem.eql(u8, t, "score")) {
        const crit = switch (o.get("criteria") orelse .null) {
            .array => |a| a,
            else => return error.BadContext,
        };
        var levels = std.array_list.Managed([]u8).init(self.alloc);
        errdefer freeStrings(self, &levels);
        for (crit.items) |lv| {
            switch (lv) {
                .string => |s| try levels.append(try self.alloc.dupe(u8, s)),
                else => return error.BadContext,
            }
        }
        // pi: 2..10 levels (SCORE_LABELS length).
        if (levels.items.len < 2 or levels.items.len > 10) return error.BadContext;
        return .{ .score = .{
            .instructions = instr,
            .levels = levels.toOwnedSlice() catch return error.OOM,
        } };
    }
    if (std.mem.eql(u8, t, "bool")) {
        var true_m: ?[]u8 = null;
        errdefer if (true_m) |v2| self.alloc.free(v2);
        var false_m: ?[]u8 = null;
        errdefer if (false_m) |v2| self.alloc.free(v2);
        switch (o.get("criteria") orelse .null) {
            .object => |co| {
                switch (co.get("true") orelse .null) {
                    .string => |s2| {
                        true_m = try self.alloc.dupe(u8, s2);
                    },
                    else => {},
                }
                switch (co.get("false") orelse .null) {
                    .string => |s2| {
                        false_m = try self.alloc.dupe(u8, s2);
                    },
                    else => {},
                }
            },
            else => {},
        }
        // pi: bool criteria must have both true and false strings.
        if (true_m == null or false_m == null) return error.BadContext;
        return .{ .bool = .{
            .instructions = instr,
            .true_meaning = true_m.?,
            .false_meaning = false_m.?,
        } };
    }
    return error.BadContext;
}

pub fn freeClassifierContext(self: *Registry, ctx: *ClassifierContext) void {
    self.alloc.free(ctx.state_json);
    for (ctx.images) |img| {
        self.alloc.free(img.data);
        self.alloc.free(img.mime);
    }
    if (ctx.images.len > 0) self.alloc.free(ctx.images);
    for (ctx.question_ids) |id| self.alloc.free(id);
    if (ctx.question_ids.len > 0) self.alloc.free(ctx.question_ids);
    for (ctx.questions) |q| switch (q) {
        .choice => |c| {
            for (c.keys) |k| self.alloc.free(k);
            for (c.meanings) |m| self.alloc.free(m);
            self.alloc.free(c.keys);
            self.alloc.free(c.meanings);
            self.alloc.free(c.instructions);
        },
        .score => |s| {
            for (s.levels) |l| self.alloc.free(l);
            self.alloc.free(s.levels);
            self.alloc.free(s.instructions);
        },
        .bool => |b| {
            self.alloc.free(b.true_meaning);
            self.alloc.free(b.false_meaning);
            self.alloc.free(b.instructions);
        },
    };
    if (ctx.questions.len > 0) self.alloc.free(ctx.questions);
}

fn freeStrings(self: *Registry, list: *std.array_list.Managed([]u8)) void {
    for (list.items) |s| self.alloc.free(s);
    list.deinit();
}

fn freeQuestions(self: *Registry, list: *std.array_list.Managed(Question)) void {
    for (list.items) |q| switch (q) {
        .choice => |c| {
            for (c.keys) |k| self.alloc.free(k);
            self.alloc.free(c.keys);
            for (c.meanings) |m| self.alloc.free(m);
            self.alloc.free(c.meanings);
            self.alloc.free(c.instructions);
        },
        .score => |sc| {
            for (sc.levels) |l| self.alloc.free(l);
            self.alloc.free(sc.levels);
            self.alloc.free(sc.instructions);
        },
        .bool => |b| {
            self.alloc.free(b.true_meaning);
            self.alloc.free(b.false_meaning);
            self.alloc.free(b.instructions);
        },
    };
    list.deinit();
}

pub fn parseImagesContext(self: *Registry, json: []const u8) !ImagesContext {
    const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, json, .{ .ignore_unknown_fields = true }) catch return error.BadContext;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.BadContext,
    };
    const input = switch (root.get("input") orelse .null) {
        .array => |a| a,
        else => return error.BadContext,
    };
    if (input.items.len == 0) return error.BadContext;

    var texts = std.array_list.Managed([]u8).init(self.alloc);
    defer {
        for (texts.items) |t| self.alloc.free(t);
        texts.deinit();
    }
    var imgs = std.array_list.Managed(ImageRef).init(self.alloc);
    errdefer {
        for (imgs.items) |img| {
            self.alloc.free(img.data);
            self.alloc.free(img.mime);
        }
        imgs.deinit();
    }
    for (input.items) |b| {
        const bo = switch (b) {
            .object => |o| o,
            else => return error.BadContext,
        };
        const t = switch (bo.get("type") orelse .null) {
            .string => |s| s,
            else => return error.BadContext,
        };
        if (std.mem.eql(u8, t, "text")) {
            const txt = switch (bo.get("text") orelse .null) {
                .string => |s| s,
                else => return error.BadContext,
            };
            try texts.append(try self.alloc.dupe(u8, txt));
        } else if (std.mem.eql(u8, t, "image")) {
            const d = switch (bo.get("data") orelse .null) {
                .string => |s| s,
                else => return error.BadContext,
            };
            const m = switch (bo.get("mimeType") orelse .null) {
                .string => |s| s,
                else => return error.BadContext,
            };
            try imgs.append(.{ .data = try self.alloc.dupe(u8, d), .mime = try self.alloc.dupe(u8, m) });
        } else {
            return error.BadContext;
        }
    }
    // pi: text blocks joined with "\n\n"; at least one text block required.
    if (texts.items.len == 0) return error.BadContext;
    var joined = std.array_list.Managed(u8).init(self.alloc);
    for (texts.items, 0..) |t, i| {
        if (i > 0) joined.appendSlice("\n\n") catch return error.OOM;
        joined.appendSlice(t) catch return error.OOM;
    }
    const prompt = joined.toOwnedSlice() catch return error.OOM;
    const images = imgs.toOwnedSlice() catch {
        self.alloc.free(prompt);
        return error.OOM;
    };
    return .{ .prompt = prompt, .images = images };
}

pub fn freeImagesContext(self: *Registry, ctx: *ImagesContext) void {
    if (ctx.prompt.len > 0) self.alloc.free(ctx.prompt);
    for (ctx.images) |img| {
        self.alloc.free(img.data);
        self.alloc.free(img.mime);
    }
    if (ctx.images.len > 0) self.alloc.free(ctx.images);
}

pub fn parseImagesOptions(self: *Registry, json: []const u8) !ImagesOptions {
    const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, json, .{ .ignore_unknown_fields = true }) catch return error.BadContext;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.BadContext,
    };
    var opts = ImagesOptions{};
    var it = root.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        if (std.mem.eql(u8, k, "aspectRatio")) {
            if (e.value_ptr.* == .string) opts.aspect_ratio = try self.alloc.dupe(u8, e.value_ptr.*.string);
        } else if (std.mem.eql(u8, k, "size")) {
            if (e.value_ptr.* == .string) opts.size = try self.alloc.dupe(u8, e.value_ptr.*.string);
        } else {
            // pi checkImagesOptions: unknown keys throw (typos must not pass).
            return error.BadContext;
        }
    }
    return opts;
}

// ── HTTP ──────────────────────────────────────────────────────────────────

fn url(self: *Registry, base_url: []const u8, path: []const u8) ![]u8 {
    var buf = std.array_list.Managed(u8).init(self.alloc);
    errdefer buf.deinit();
    var b = base_url;
    while (std.mem.endsWith(u8, b, "/")) b = b[0 .. b.len - 1];
    try buf.appendSlice(b);
    try buf.append('/');
    try buf.appendSlice(path);
    return buf.toOwnedSlice() catch error.OOM;
}

fn post(self: *Registry, model: *const Model, url_str: []const u8, body: []const u8, image_opt_in: bool) ![]u8 {
    const uri = std.Uri.parse(url_str) catch return error.Transport;
    const auth = if (model.api_key.len > 0)
        try std.fmt.allocPrint(self.alloc, "Bearer {s}", .{model.api_key})
    else
        &[_]u8{};
    defer if (model.api_key.len > 0) self.alloc.free(auth);

    // Custom headers (pi IMAGE_OPT_IN_HEADERS for native TypeSafe image input).
    // A kept-alive array_list buffer: stable (single append, no growth) across
    // request() + sendBodyComplete, so the slice aliases safely.
    var extra_headers = std.array_list.Managed(std.http.Header).init(self.alloc);
    defer extra_headers.deinit();
    if (image_opt_in) {
        extra_headers.append(.{ .name = "TypeSafe-Danger-Zone-Images", .value = "true" }) catch return error.OOM;
    }
    // request() runs under the connect budget (30 s) so a black-holed
    // image endpoint fails cleanly instead of hanging the worker thread
    // forever (no user abort channel exists at this layer; the budget is
    // the only protection, which is why it stays generous).
    const cg = connect_guard.run(
        self.io,
        &self.client,
        .POST,
        uri,
        .{
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = if (model.api_key.len > 0) .{ .override = auth } else .omit,
            },
            .extra_headers = extra_headers.items,
            .keep_alive = false,
        },
        struct {
            fn never(_: ?*anyopaque) bool {
                return false;
            }
        }.never,
        null,
    );
    var request = cg.request catch return error.Transport;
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
        const msg = out.toOwnedSlice() catch return error.Transport;
        defer self.alloc.free(msg);
        return error.HttpStatus;
    }
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

// ── JSON helpers ──────────────────────────────────────────────────────────

/// Append s as JSON string content (no surrounding quotes; call sites own
/// the quotes). Same escaping as writeJsonEsc.
fn qsJson(out: *std.array_list.Managed(u8), s: []const u8) !void {
    out.append('"') catch return error.OOM;
    writeJsonStr(out, s) catch return error.OOM;
    out.append('"') catch return error.OOM;
}

fn writeJsonStr(out: *std.array_list.Managed(u8), s: []const u8) !void {
    return writeJsonEsc(out, s);
}

/// Append s as JSON string content (no surrounding quotes).
fn writeJsonEsc(out: *std.array_list.Managed(u8), s: []const u8) !void {
    for (s) |b| {
        switch (b) {
            '"' => try out.appendSlice("\\\""),
            '\\' => try out.appendSlice("\\\\"),
            '\n' => try out.appendSlice("\\n"),
            '\r' => try out.appendSlice("\\r"),
            '\t' => try out.appendSlice("\\t"),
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
}

/// Append a std.json numeric value (int or float) as raw JSON.
fn appendJsonNum(out: *std.array_list.Managed(u8), alloc: std.mem.Allocator, v: std.json.Value) !void {
    switch (v) {
        .integer => |i| {
            const s = std.fmt.allocPrint(alloc, "{d}", .{i}) catch return error.OOM;
            defer alloc.free(s);
            try out.appendSlice(s);
        },
        .float => |f| {
            try appendFloat(out, f);
        },
        else => try out.appendSlice("0"),
    }
}

fn appendFloat(out: *std.array_list.Managed(u8), f: f64) !void {
    const s = std.fmt.allocPrint(out.allocator, "{any}", .{f}) catch return error.OOM;
    defer out.allocator.free(s);
    try out.appendSlice(s);
}

// ── tests ────────────────────────────────────────────────────────────────





const testing = std.testing;

fn testModel(alloc: std.mem.Allocator, mtype: ModelType, api: []const u8, key: []const u8) !Model {
    return .{
        .provider = try alloc.dupe(u8, "testprov"),
        .id = try alloc.dupe(u8, "test-model"),
        .name = try alloc.dupe(u8, "Test Model"),
        .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
        .api_key = try alloc.dupe(u8, key),
        .api = try alloc.dupe(u8, api),
        .model_type = mtype,
        .input_image = true,
        .output_image = mtype == .image,
        .cost_image_output = 2.5,
    };
}

fn freeModel(alloc: std.mem.Allocator, m: *Model) void {
    alloc.free(m.provider);
    alloc.free(m.id);
    alloc.free(m.name);
    alloc.free(m.base_url);
    alloc.free(m.api_key);
    alloc.free(m.api);
}

fn testRegistry(alloc: std.mem.Allocator, chat: []const Model, special: []const Model) !Registry {
    return Registry.init(alloc, testing.io, chat, special);
}

test "models_api: getModelsOfType filters by type and provider" {
    const alloc = testing.allocator;
    var chat = [_]Model{try testModel(alloc, .chat, "openai-completions", "k")};
    defer freeModel(alloc, &chat[0]);
    var special = [_]Model{
        try testModel(alloc, .classifier, "typesafe-system-one", "k"),
        try testModel(alloc, .image, "openrouter-images", "k"),
    };
    defer {
        freeModel(alloc, &special[0]);
        freeModel(alloc, &special[1]);
    }
    var r = try testRegistry(alloc, &chat, &special);
    defer r.deinit();

    const all_chat = try r.getModelsOfType(.chat, null);
    defer r.freeModels(all_chat);
    try testing.expectEqual(@as(usize, 1), all_chat.len);
    try testing.expectEqualStrings("chat", all_chat[0].type);

    const clf = try r.getModelsOfType(.classifier, null);
    defer r.freeModels(clf);
    try testing.expectEqual(@as(usize, 1), clf.len);
    try testing.expectEqualStrings("classifier", clf[0].type);
    try testing.expectEqualStrings("typesafe-system-one", clf[0].api);

    const img = try r.getModelsOfType(.image, null);
    defer r.freeModels(img);
    try testing.expectEqual(@as(usize, 1), img.len);
    try testing.expect(img[0].output.len == 2);

    const none = try r.getModelsOfType(.classifier, "otherprov");
    defer r.freeModels(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "models_api: getAvailableOfType requires a key for special models" {
    const alloc = testing.allocator;
    var chat = [_]Model{try testModel(alloc, .chat, "openai-completions", "k")};
    defer freeModel(alloc, &chat[0]);
    var special = [_]Model{
        try testModel(alloc, .classifier, "typesafe-system-one", ""),
        try testModel(alloc, .image, "openrouter-images", "key2"),
    };
    defer {
        freeModel(alloc, &special[0]);
        freeModel(alloc, &special[1]);
    }
    var r = try testRegistry(alloc, &chat, &special);
    defer r.deinit();

    const clf = try r.getAvailableOfType(.classifier, null);
    defer r.freeModels(clf);
    try testing.expectEqual(@as(usize, 0), clf.len);

    const img = try r.getAvailableOfType(.image, null);
    defer r.freeModels(img);
    try testing.expectEqual(@as(usize, 1), img.len);

    const c = try r.getAvailableOfType(.chat, null);
    defer r.freeModels(c);
    try testing.expectEqual(@as(usize, 1), c.len);
}

test "models_api: getModelOfType and actualTypeOf" {
    const alloc = testing.allocator;
    var chat = [_]Model{try testModel(alloc, .chat, "openai-completions", "k")};
    defer freeModel(alloc, &chat[0]);
    alloc.free(chat[0].id);
    chat[0].id = try alloc.dupe(u8, "chat-model");
    var special = [_]Model{try testModel(alloc, .classifier, "typesafe-system-one", "k")};
    defer freeModel(alloc, &special[0]);
    var r = try testRegistry(alloc, &chat, &special);
    defer r.deinit();

    const m = try r.getModelOfType(.classifier, "testprov", "test-model");
    try testing.expect(m != null);
    try testing.expectEqualStrings("test-model", m.?.id);

    const no = try r.getModelOfType(.image, "testprov", "test-model");
    try testing.expect(no == null);

    try testing.expectEqual(@as(?ModelType, .classifier), r.actualTypeOf("testprov", "test-model"));
    try testing.expectEqual(@as(?ModelType, .chat), r.actualTypeOf("testprov", "chat-model"));
}

test "models_api: classifier context parse + validation" {
    const alloc = testing.allocator;
    var special = [_]Model{try testModel(alloc, .classifier, "typesafe-system-one", "k")};
    defer freeModel(alloc, &special[0]);
    var r = try testRegistry(alloc, &.{}, &special);
    defer r.deinit();

    const good = "{\"state\":{\"a\":1},\"questions\":{\"q1\":{\"type\":\"choice\",\"instructions\":\"pick\",\"criteria\":{\"x\":\"x means\",\"y\":\"y means\"}},\"q2\":{\"type\":\"score\",\"instructions\":\"rate\",\"criteria\":[\"low\",\"mid\",\"high\"]},\"q3\":{\"type\":\"bool\",\"instructions\":\"ok?\",\"criteria\":{\"true\":\"yes\",\"false\":\"no\"}}}}";
    var ctx = try parseClassifierContext(&r, good);
    defer freeClassifierContext(&r, &ctx);
    try testing.expectEqual(@as(usize, 3), ctx.questions.len);
    try testing.expectEqualStrings("q1", ctx.question_ids[0]);
    switch (ctx.questions[0]) {
        .choice => |c| {
            try testing.expectEqual(@as(usize, 2), c.keys.len);
            try testing.expectEqualStrings("x", c.keys[0]);
        },
        else => try testing.expect(false),
    }
    switch (ctx.questions[1]) {
        .score => |s| try testing.expectEqual(@as(usize, 3), s.levels.len),
        else => try testing.expect(false),
    }

    try testing.expectError(error.BadContext, parseClassifierContext(&r, "{\"state\":1,\"questions\":{}}"));
    try testing.expectError(error.BadContext, parseClassifierContext(&r, "{\"state\":{},\"questions\":{}}"));
    try testing.expectError(error.BadContext, parseClassifierContext(&r,
        "{\"state\":{},\"questions\":{\"q\":{\"type\":\"choice\",\"instructions\":\"i\",\"criteria\":{\"only\":\"one\"}}}}"));
    try testing.expectError(error.BadContext, parseClassifierContext(&r,
        "{\"state\":{},\"questions\":{\"q\":{\"type\":\"bool\",\"instructions\":\"i\",\"criteria\":{\"true\":\"t\"}}}}"));
    try testing.expectError(error.BadContext, parseClassifierContext(&r,
        "{\"state\":{},\"questions\":{\"q\":{\"type\":\"nope\",\"instructions\":\"i\"}}}"));
}

test "models_api: system-one result parse (noul -> bool)" {
    const alloc = testing.allocator;
    var special = [_]Model{try testModel(alloc, .classifier, "typesafe-system-one", "k")};
    defer freeModel(alloc, &special[0]);
    var r = try testRegistry(alloc, &.{}, &special);
    defer r.deinit();

    const ctx_json = "{\"state\":{\"s\":true},\"questions\":{\"q1\":{\"type\":\"choice\",\"instructions\":\"i\",\"criteria\":{\"a\":\"A\",\"b\":\"B\"}},\"q2\":{\"type\":\"score\",\"instructions\":\"i\",\"criteria\":[\"lo\",\"hi\"]},\"q3\":{\"type\":\"bool\",\"instructions\":\"i\",\"criteria\":{\"true\":\"t\",\"false\":\"f\"}}}}";
    var ctx = try parseClassifierContext(&r, ctx_json);
    defer freeClassifierContext(&r, &ctx);

    const resp = "{\"id\":\"gen-1\",\"usage\":{\"inputTokens\":10,\"outputTokens\":2,\"cost\":{\"total\":0.001}},\"answers\":{\"q1\":{\"type\":\"choice\",\"choice\":\"a\",\"probabilities\":{\"a\":0.9,\"b\":0.1},\"confidence\":0.8},\"q2\":{\"type\":\"score\",\"score\":1.2,\"confidence\":0.7},\"q3\":{\"type\":\"noul\",\"noul\":0.66}}}";
    const out = try parseSystemOneResult(&r, &special[0], &ctx, resp);
    defer alloc.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"responseId\":\"gen-1\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"choice\":\"a\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"score\":1.2") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"type\":\"bool\",\"probability\":0.66") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"stopReason\":\"stop\"") != null);
}

test "models_api: openai decisions result parse" {
    const alloc = testing.allocator;
    var special = [_]Model{try testModel(alloc, .classifier, "openai-decisions", "k")};
    defer freeModel(alloc, &special[0]);
    var r = try testRegistry(alloc, &.{}, &special);
    defer r.deinit();

    const ctx_json = "{\"state\":{},\"questions\":{\"q1\":{\"type\":\"choice\",\"instructions\":\"i\",\"criteria\":{\"a\":\"A\",\"b\":\"B\"}},\"q2\":{\"type\":\"bool\",\"instructions\":\"i\",\"criteria\":{\"true\":\"t\",\"false\":\"f\"}}}}";
    var ctx = try parseClassifierContext(&r, ctx_json);
    defer freeClassifierContext(&r, &ctx);

    const resp = "[{\"name\":\"q1\",\"type\":\"choice\",\"choice\":\"b\",\"probabilities\":[{\"value\":\"a\",\"probability\":0.2},{\"value\":\"b\",\"probability\":0.8}],\"confidence\":0.75},{\"name\":\"q2\",\"type\":\"predicate\",\"probability\":0.4}]";
    const out = try parseOpenAiResult(&r, &special[0], &ctx, resp);
    defer alloc.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"choice\":\"b\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"type\":\"bool\",\"probability\":0.4") != null);
}

test "models_api: images response parse (b64_json endpoint)" {
    const alloc = testing.allocator;
    var special = [_]Model{try testModel(alloc, .image, "openrouter-images", "k")};
    defer freeModel(alloc, &special[0]);
    var r = try testRegistry(alloc, &.{}, &special);
    defer r.deinit();

    const resp = "{\"data\":[{\"b64_json\":\"AAAA\",\"media_type\":\"image/png\"},{\"b64_json\":\"BBBB\"}],\"usage\":{\"imageCount\":2}}";
    const out = try parseImagesResponse(&r, &special[0], resp, .images_endpoint);
    defer alloc.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"AAAA\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"data\":\"BBBB\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "usage") != null);
    try testing.expect(std.mem.indexOf(u8, out, "imageCount") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"stopReason\":\"stop\"") != null);

    const empty = try parseImagesResponse(&r, &special[0], "{\"data\":[]}", .images_endpoint);
    defer alloc.free(empty);
    try testing.expect(std.mem.indexOf(u8, empty, "\"stopReason\":\"error\"") != null);
}

test "models_api: images response parse (chat endpoint, data URLs)" {
    const alloc = testing.allocator;
    var special = [_]Model{try testModel(alloc, .image, "openrouter-chat-images", "k")};
    defer freeModel(alloc, &special[0]);
    var r = try testRegistry(alloc, &.{}, &special);
    defer r.deinit();

    const resp = "{\"choices\":[{\"message\":{\"content\":\"Here you go\",\"images\":[{\"image_url\":{\"url\":\"data:image/jpeg;base64,ZZZZ\"}}]}}]}";
    const out = try parseImagesResponse(&r, &special[0], resp, .chat_endpoint);
    defer alloc.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\"type\":\"text\",\"text\":\"Here you go\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"mimeType\":\"image/jpeg\",\"data\":\"ZZZZ\"") != null);
}

test "models_api: images context requires a text block" {
    const alloc = testing.allocator;
    var special = [_]Model{try testModel(alloc, .image, "openrouter-images", "k")};
    defer freeModel(alloc, &special[0]);
    var r = try testRegistry(alloc, &.{}, &special);
    defer r.deinit();

    var ctx = try parseImagesContext(&r, "{\"input\":[{\"type\":\"text\",\"text\":\"a cat\"}]}");
    try testing.expectEqualStrings("a cat", ctx.prompt);
    freeImagesContext(&r, &ctx);

    ctx = try parseImagesContext(&r, "{\"input\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"image\",\"data\":\"Q==\",\"mimeType\":\"image/png\"},{\"type\":\"text\",\"text\":\"b\"}]}");
    defer freeImagesContext(&r, &ctx);
    try testing.expectEqualStrings("a\n\nb", ctx.prompt);
    try testing.expectEqual(@as(usize, 1), ctx.images.len);

    try testing.expectError(error.BadContext, parseImagesContext(&r,
        "{\"input\":[{\"type\":\"image\",\"data\":\"Q==\",\"mimeType\":\"image/png\"}]}"));
    try testing.expectError(error.BadContext, parseImagesContext(&r, "{\"input\":[]}"));
    try testing.expectError(error.BadContext, parseImagesContext(&r, "{\"input\":[{\"type\":\"blob\"}]}"));
}

test "models_api: images options unknown key rejected" {
    const alloc = testing.allocator;
    var special = [_]Model{try testModel(alloc, .image, "openrouter-images", "k")};
    defer freeModel(alloc, &special[0]);
    var r = try testRegistry(alloc, &.{}, &special);
    defer r.deinit();

    const opts = try parseImagesOptions(&r, "{\"aspectRatio\":\"1:1\",\"size\":\"2K\"}");
    try testing.expectEqualStrings("1:1", opts.aspect_ratio.?);
    try testing.expectEqualStrings("2K", opts.size.?);
    if (opts.aspect_ratio) |a| alloc.free(a);
    if (opts.size) |sz| alloc.free(sz);

    try testing.expectError(error.BadContext, parseImagesOptions(&r, "{\"apiKey\":\"x\"}"));
}

test "models_api: parseImageBlock" {
    const ok = parseImageBlock("data:image/png;base64,AAAA") orelse {
        try testing.expect(false);
        return;
    };
    try testing.expectEqualStrings("image/png", ok.mime);
    try testing.expectEqualStrings("AAAA", ok.data);
    try testing.expect(parseImageBlock("https://x/y.png") == null);
    try testing.expect(parseImageBlock("data:image/png;utf8,xx") == null);
}
