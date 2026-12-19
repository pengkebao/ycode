//! Anthropic Messages API adapter (Phase 6: anthropic-messages).
//! POST {base}/v1/messages — x-api-key + anthropic-version headers,
//! system as a top-level array, tool_result blocks in user messages,
//! SSE events: message_start / content_block_start / content_block_delta /
//! content_block_stop / message_delta / message_stop.

const std = @import("std");
const msg = @import("../core/message.zig");
const config = @import("../core/config.zig");
const json = @import("json.zig");
const openai = @import("openai.zig");
const sse = @import("sse.zig");

pub const ChatMessage = openai.OpenAiProvider.ChatMessage;
pub const FinishReason = openai.FinishReason;

pub const AnthropicProvider = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    base_url: []u8,
    api_key: []const u8,
    max_tokens: usize,
    client: std.http.Client,
    last_error_buf: [2048]u8 = undefined,
    last_error_len: usize = 0,
    /// Set by the terminal SSE event (message_stop / done). sse.postSse
    /// checks it to tell a clean stream end from a dropped connection.
    stream_done: bool = false,

    pub fn lastErrorText(self: *const AnthropicProvider) []const u8 {
        return self.last_error_buf[0..self.last_error_len];
    }

    /// Store a mid-stream error message (pi: errorMessage from the SSE
    /// error event); null clears.
    pub fn storeErrorText(self: *AnthropicProvider, text: ?[]const u8) void {
        if (text) |t| {
            const n = @min(t.len, self.last_error_buf.len);
            @memcpy(self.last_error_buf[0..n], t[0..n]);
            self.last_error_len = n;
        } else self.last_error_len = 0;
    }

    pub fn init(alloc: std.mem.Allocator, io: std.Io, base_url: []const u8, api_key: []const u8, max_tokens: usize) !AnthropicProvider {
        return .{
            .alloc = alloc,
            .io = io,
            .base_url = alloc.dupe(u8, base_url) catch return error.OutOfMemory,
            .api_key = api_key,
            .max_tokens = max_tokens,
            .client = .{ .allocator = alloc, .io = io },
        };
    }

    pub fn deinit(self: *AnthropicProvider) void {
        std.http.Client.deinit(&self.client);
        self.alloc.free(self.base_url);
    }


        /// Emit a retry notice through the session's output callback (TUI
        /// shows it in the scrollback; print mode ignores tool_info). Best
        /// effort — a notification failure must never break the retry.
        fn notifyRetry(self: *AnthropicProvider, session: anytype, attempt: usize, outcome: sse.SseOutcome) void {
            const what = switch (outcome) {
                .transport_error => "transport error",
                .retryable_status => "retryable status",
                else => "error",
            };
            // postSse records the concrete reason in lastErrorText (HTTP
            // status + body, or the transport error name) — show it so a
            // retry is never a mystery: which status, what the server said.
            var detail_buf: [512]u8 = undefined;
            const detail = sse.formatDetail(self.lastErrorText(), &detail_buf, 300);
            var what_buf: [400]u8 = undefined;
            const what_full = if (detail.len > 0)
                std.fmt.bufPrint(&what_buf, "{s}: {s}", .{ what, detail }) catch what
            else
                what;
            var buf: [1024]u8 = undefined;
            const note = std.fmt.bufPrint(&buf, "\n[connection lost ({s}) — retrying {d}/{d}]\n", .{ what_full, attempt, sse.provider_max_retries - 1 }) catch return;
            session.emit(.tool_info, note);
        }

    fn hasStreamedOutput(self: *AnthropicProvider, session: anytype) bool {
        _ = self;
        return session.stream_text.items.len > 0 or
            session.stream_thinking.items.len > 0 or
            session.stream_tools.items.len > 0;
    }

    pub fn streamChat(
        self: *AnthropicProvider,
        model: []const u8,
        messages: []const ChatMessage,
        tools_json: []const u8,
        supports_images: bool,
        thinking_level: config.ThinkingLevel,
        session: anytype,
    ) !void {
        var body = std.array_list.Managed(u8).init(self.alloc);
        defer body.deinit();
        try self.buildBody(&body, model, messages, tools_json, supports_images, thinking_level);

        const url_str = std.fmt.allocPrint(self.alloc, "{s}/v1/messages", .{self.base_url}) catch return error.OutOfMemory;
        defer self.alloc.free(url_str);

        var attempt: usize = 0;
        while (true) {
            attempt += 1;
            const had_output = self.hasStreamedOutput(session);
            self.stream_done = false;
            const outcome = sse.postSse(
                &self.client,
                self.alloc,
                url_str,
                "", // auth goes via x-api-key below
                &.{
                    .{ .name = "x-api-key", .value = self.api_key },
                    .{ .name = "anthropic-version", .value = "2023-06-01" },
                },
                body.items,
                &self.last_error_buf,
                &self.last_error_len,
                self,
                session,
            );
            if (outcome == .ok) return;
            if (session.isAborted()) return error.Aborted;
            if (attempt >= sse.provider_max_retries) return error.HttpError;
            // Unreachable gateway already burned the connect budget — more
            // attempts just multiply it (see sse.connect_budget_killed).
            if (sse.connect_budget_killed) return error.HttpError;
            const retryable = outcome == .transport_error or
                (outcome == .retryable_status and !had_output);
            if (!retryable) return error.HttpError;
            // Exhausted quota/billing (weekly/monthly cap, insufficient
            // credits): retrying cannot help until the window resets —
            // stop now (no "retrying" notice) and let the agent surface
            // the server's message (which usually carries the reset time).
            if (sse.isQuotaExhausted(self.lastErrorText())) return error.HttpError;
            // pi onRetryableError: surface the retry so a mid-turn stall is
            // never a silent pause ("Working" with nothing happening).
            self.notifyRetry(session, attempt, outcome);
            // Discard the failed attempt's partial output: a retry appends
            // deltas to whatever is still in the stream buffers, which
            // duplicated text and misaligned tool-argument JSON after a
            // mid-stream drop.
            session.resetStream();
            // Exponential backoff: 1s, 2s, 4s (abort-aware) — 250/500ms
            // re-hit the same gateway the moment it blips; a real stall
            // needs a beat before the next attempt (pi: backoff, abortable).
            // pi provider-retry getRetryDelayMs: the server's retry-after
            // wins; a hint above 60 s fails now instead of freezing the UI
            // for minutes (validateServerRetryDelayMs).
            const delay_ms: i64 = if (sse.takeRetryAfterMs()) |hint| blk: {
                if (sse.max_server_retry_ms > 0 and hint > sse.max_server_retry_ms) {
                    var db: [160]u8 = undefined;
                    self.storeErrorText(std.fmt.bufPrint(&db, "server asked for a {d}s retry delay (max {d}s)", .{ @divTrunc(hint, 1000), @divTrunc(sse.max_server_retry_ms, 1000) }) catch "server retry delay too long");
                    return error.HttpError;
                }
                break :blk hint;
            } else 1000 * @as(i64, @intCast(std.math.pow(u64, 2, attempt - 1)));
            var slept: i64 = 0;
            while (slept < delay_ms) {
                if (session.isAborted()) return error.Aborted;
                const step: i64 = @min(200, delay_ms - slept);
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(step), .real) catch break;
                slept += step;
            }
        }
    }

    fn textOf(blocks: []const msg.ContentBlock) []const u8 {
        for (blocks) |b| switch (b) {
            .text => |t| return t,
            else => {},
        };
        return "";
    }

    fn buildBody(
        self: *const AnthropicProvider,
        body: *std.array_list.Managed(u8),
        model: []const u8,
        messages: []const ChatMessage,
        tools_json: []const u8,
        supports_images: bool,
        thinking_level: config.ThinkingLevel,
    ) !void {
        try body.appendSlice("{");
        try writeField(body, "model", model);
        try body.append(',');
        try body.appendSlice("\"stream\":true,");
        const max_part = std.fmt.allocPrint(self.alloc, "\"max_tokens\":{d},", .{self.max_tokens}) catch return error.OutOfMemory;
        try body.appendSlice(max_part);
        self.alloc.free(max_part);

        // System prompt: leading system message(s) become the top-level
        // system array (Anthropic has no system role in messages).
        var wrote_system = false;
        for (messages) |m| {
            if (m.role != .system) continue;
            const text = textOf(m.blocks);
            if (text.len == 0) continue;
            if (!wrote_system) {
                try body.appendSlice("\"system\":[");
                wrote_system = true;
            } else {
                try body.append(',');
            }
            try body.appendSlice("{\"type\":\"text\",\"text\":");
            try writeJsonStr(body, text);
            try body.append('}');
        }
        if (wrote_system) try body.appendSlice("],");

        // Messages
        try body.appendSlice("\"messages\":[");
        var first = true;
        for (messages) |m| {
            if (m.role == .system) continue;
            if (!first) try body.append(',');
            first = false;
            switch (m.role) {
                .user, .bash_execution => {
                    try body.appendSlice("{\"role\":\"user\",\"content\":[");
                    var bfirst = true;
                    for (m.blocks) |b| switch (b) {
                        .text => |t| {
                            if (!bfirst) try body.append(',');
                            bfirst = false;
                            try body.appendSlice("{\"type\":\"text\",\"text\":");
                            try writeJsonStr(body, t);
                            try body.append('}');
                        },
                        .image => |img| {
                            if (!bfirst) try body.append(',');
                            bfirst = false;
                            try body.appendSlice("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
                            try writeJsonStr(body, img.mime);
                            try body.appendSlice(",\"data\":");
                            try writeJsonStr(body, img.data);
                            try body.appendSlice("}}");
                        },
                        else => {},
                    };
                    if (bfirst) {
                        // Empty user message — a bare space keeps the API happy.
                        try body.appendSlice("{\"type\":\"text\",\"text\":\" \"}");
                    }
                    try body.appendSlice("]}");
                },
                .assistant => {
                    try body.appendSlice("{\"role\":\"assistant\",\"content\":[");
                    var bfirst = true;
                    for (m.blocks) |b| switch (b) {
                        .text => |t| {
                            if (!bfirst) try body.append(',');
                            bfirst = false;
                            try body.appendSlice("{\"type\":\"text\",\"text\":");
                            try writeJsonStr(body, t);
                            try body.append('}');
                        },
                        .thinking => |t| {
                            // ycode does not persist thinking signatures; pi
                            // converts unsigned thinking to plain text for
                            // Anthropic (allowEmptySignature=false path).
                            if (t.len == 0) continue;
                            if (!bfirst) try body.append(',');
                            bfirst = false;
                            try body.appendSlice("{\"type\":\"text\",\"text\":");
                            try writeJsonStr(body, t);
                            try body.append('}');
                        },
                        .tool_call => |tc| {
                            if (!bfirst) try body.append(',');
                            bfirst = false;
                            try body.appendSlice("{\"type\":\"tool_use\",\"id\":");
                            try writeJsonStr(body, tc.id);
                            try body.appendSlice(",\"name\":");
                            try writeJsonStr(body, tc.name);
                            try body.appendSlice(",\"input\":");
                            try body.appendSlice(json.sanitizeToolArgs(self.alloc, tc.arguments));
                            try body.append('}');
                        },
                        else => {},
                    };
                    if (bfirst) {
                        try body.appendSlice("{\"type\":\"text\",\"text\":\" \"}");
                    }
                    try body.appendSlice("]}");
                },
                .tool => {
                    // tool_result blocks ride in a user message (Anthropic
                    // requires them to immediately follow the tool_use).
                    try body.appendSlice("{\"role\":\"user\",\"content\":[");
                    var bfirst = true;
                    for (m.blocks) |b| switch (b) {
                        .tool_result => |tr| {
                            if (!bfirst) try body.append(',');
                            bfirst = false;
                            try body.appendSlice("{\"type\":\"tool_result\",\"tool_use_id\":");
                            try writeJsonStr(body, tr.tool_call_id);
                            if (tr.is_error) try body.appendSlice(",\"is_error\":true");
                            try body.appendSlice(",\"content\":[{\"type\":\"text\",\"text\":");
                            try writeJsonStr(body, tr.content);
                            try body.appendSlice("}]");
                            // Images from the same tool result ride INSIDE the
                            // tool_result content array (Anthropic accepts
                            // image blocks there; this is where a `read` of a
                            // screenshot must land so the model can see it).
                            if (supports_images) {
                                for (m.blocks) |ob| switch (ob) {
                                    .image => |img| {
                                        try body.appendSlice(",{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
                                        try writeJsonStr(body, img.mime);
                                        try body.appendSlice(",\"data\":");
                                        try writeJsonStr(body, img.data);
                                        try body.appendSlice("}}");
                                    },
                                    else => {},
                                };
                            }
                            try body.append('}');
                        },
                        else => {},
                    };
                    try body.appendSlice("]}");
                },
                else => {},
            }
        }
        try body.appendSlice("]");

        // Tools: openai function schema → input_schema
        if (tools_json.len > 0) {
            try body.appendSlice(",\"tools\":");
            try convertTools(body, tools_json);
        }

        // Thinking (budget-based; level→budget like pi's defaults)
        if (thinking_level != .off) {
            const budget: usize = switch (thinking_level) {
                .low => 2048,
                .medium => 4096,
                .high => 8192,
                .xhigh => 16384,
                .max => 32768,
                else => 0,
            };
            if (budget > 0) {
                const tpart = std.fmt.allocPrint(self.alloc, ",\"thinking\":{{\"type\":\"enabled\",\"budget_tokens\":{d}}}", .{budget}) catch return error.OutOfMemory;
                try body.appendSlice(tpart);
                self.alloc.free(tpart);
            }
        }

        try body.appendSlice("}");
    }

    fn convertTools(body: *std.array_list.Managed(u8), tools_json: []const u8) !void {
        var parsed = std.json.parseFromSlice(std.json.Value, body.allocator, tools_json, .{}) catch {
            try body.appendSlice("[]");
            return;
        };
        defer parsed.deinit();
        const arr = switch (parsed.value) {
            .array => |a| a,
            else => {
                try body.appendSlice("[]");
                return;
            },
        };
        try body.append('[');
        var first = true;
        for (arr.items) |item| {
            const obj = switch (item) {
                .object => |o| o,
                else => continue,
            };
            // openai: {"type":"function","function":{name,description,parameters}}
            // tolerate the flat {type:"function",name,...} form too
            const fobj: std.json.ObjectMap = if (obj.get("function")) |fv| switch (fv) {
                .object => |o| o,
                else => continue,
            } else obj;
            if (!first) try body.append(',');
            first = false;
            try body.appendSlice("{\"name\":");
            try writeJsonStr(body, strOf(fobj, "name") orelse "");
            try body.appendSlice(",\"description\":");
            try writeJsonStr(body, strOf(fobj, "description") orelse "");
            try body.appendSlice(",\"input_schema\":");
            if (fobj.get("parameters")) |pv| {
                const rendered = std.json.Stringify.valueAlloc(body.allocator, pv, .{}) catch "{}";
                defer if (rendered.len > 0) body.allocator.free(@constCast(rendered));
                try body.appendSlice(rendered);
            } else {
                try body.appendSlice("{\"type\":\"object\",\"properties\":{},\"required\":[]}");
            }
            try body.append('}');
        }
        try body.append(']');
    }

    fn strOf(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
        const v = obj.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    /// SSE event handler (called by sse.postSse for each data line).
    pub fn parseSseData(self: *AnthropicProvider, data: []const u8, session: anytype) !void {
        self.stream_done = false;
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, data, .{}) catch return;
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => return,
        };

        const etype = strOf(obj, "type") orelse return;
        if (std.mem.eql(u8, etype, "message_stop")) self.stream_done = true;
        if (std.mem.eql(u8, etype, "error")) {
            // Mid-stream error event (e.g. overloaded): capture the message
            // so the TUI can show it (pi surfaces it as errorMessage).
            if (strOf(obj, "message")) |m| self.storeErrorText(m);
            return error.StreamError;
        }

        if (std.mem.eql(u8, etype, "message_start")) {
            // input usage (incl. cache counters)
            if (obj.get("message")) |mv| {
                switch (mv) {
                    .object => |mo| {
                        if (mo.get("usage")) |uv| {
                            switch (uv) {
                                .object => |uo| {
                                    var u = msg.Usage{};
                                    u.input = @max(0, intIn(uo, "input_tokens") orelse 0);
                                    u.cache_read = @max(0, intIn(uo, "cache_read_input_tokens") orelse 0);
                                    u.cache_write = @max(0, intIn(uo, "cache_creation_input_tokens") orelse 0);
                                    u.total = u.input + u.output + u.cache_read + u.cache_write;
                                    // Anthropic's input_tokens EXCLUDES the cache
                                    // counters: the context carried all three.
                                    u.context = u.input + u.cache_read + u.cache_write;
                                    session.onStreamEvent(.{ .usage = u });
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }
            return;
        }

        if (std.mem.eql(u8, etype, "content_block_start")) {
            const idx: usize = @intCast(@max(0, intIn(obj, "index") orelse 0));
            const cb = obj.get("content_block") orelse return;
            switch (cb) {
                .object => |cbo| {
                    const btype = strOf(cbo, "type") orelse return;
                    if (std.mem.eql(u8, btype, "tool_use")) {
                        var d = openai.ToolCallDelta{ .index = idx, .id = strOf(cbo, "id"), .name = strOf(cbo, "name"), .arguments_delta = "{}" };
                        // Anthropic sends `input: {}` up front and the real
                        // object via input_json_delta — don't seed "{}" when
                        // a delta will arrive; agent concatenates deltas, so
                        // start empty unless nothing else comes.
                        d.arguments_delta = "";
                        session.onStreamEvent(.{ .tool_call_delta = d });
                    } else if (std.mem.eql(u8, btype, "thinking")) {
                        if (strOf(cbo, "thinking")) |t| {
                            if (t.len > 0) {
                                const dup = self.alloc.dupe(u8, t) catch t;
                                session.onStreamEvent(.{ .thinking_delta = dup });
                                self.alloc.free(dup);
                            }
                        }
                    } else if (std.mem.eql(u8, btype, "text")) {
                        if (strOf(cbo, "text")) |t| {
                            if (t.len > 0) {
                                const dup = self.alloc.dupe(u8, t) catch t;
                                session.onStreamEvent(.{ .text_delta = dup });
                                self.alloc.free(dup);
                            }
                        }
                    }
                },
                else => {},
            }
            return;
        }

        if (std.mem.eql(u8, etype, "content_block_delta")) {
            const idx: usize = @intCast(@max(0, intIn(obj, "index") orelse 0));
            const dv = obj.get("delta") orelse return;
            switch (dv) {
                .object => |dobj| {
                    const dtype = strOf(dobj, "type") orelse return;
                    if (std.mem.eql(u8, dtype, "text_delta")) {
                        if (strOf(dobj, "text")) |t| {
                            if (t.len > 0) {
                                const dup = self.alloc.dupe(u8, t) catch t;
                                session.onStreamEvent(.{ .text_delta = dup });
                                self.alloc.free(dup);
                            }
                        }
                    } else if (std.mem.eql(u8, dtype, "thinking_delta")) {
                        if (strOf(dobj, "thinking")) |t| {
                            if (t.len > 0) {
                                const dup = self.alloc.dupe(u8, t) catch t;
                                session.onStreamEvent(.{ .thinking_delta = dup });
                                self.alloc.free(dup);
                            }
                        }
                    } else if (std.mem.eql(u8, dtype, "input_json_delta")) {
                        if (strOf(dobj, "partial_json")) |pj| {
                            if (pj.len > 0) {
                                const d = openai.ToolCallDelta{ .index = idx, .id = null, .name = null, .arguments_delta = pj };
                                session.onStreamEvent(.{ .tool_call_delta = d });
                            }
                        }
                    }
                },
                else => {},
            }
            return;
        }

        if (std.mem.eql(u8, etype, "message_delta")) {
            // stop_reason + output usage
            if (obj.get("delta")) |dv| {
                switch (dv) {
                    .object => |dobj| {
                        if (strOf(dobj, "stop_reason")) |sr| {
                            const reason: FinishReason = if (std.mem.eql(u8, sr, "tool_use"))
                                .tool_calls
                            else if (std.mem.eql(u8, sr, "max_tokens"))
                                .length
                            else if (std.mem.eql(u8, sr, "refusal"))
                                .content_filter
                            else
                                .stop;
                            session.onStreamEvent(.{ .done = reason });
                        }
                    },
                    else => {},
                }
            }
            if (obj.get("usage")) |uv| {
                switch (uv) {
                    .object => |uo| {
                        var u = msg.Usage{};
                        u.output = @max(0, intIn(uo, "output_tokens") orelse 0);
                        u.total = u.output;
                        session.onStreamEvent(.{ .usage = u });
                    },
                    else => {},
                }
            }
            return;
        }
        // content_block_stop / message_stop / ping: nothing to do
    }
};

fn intIn(o: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn writeField(body: *std.array_list.Managed(u8), key: []const u8, value: []const u8) !void {
    try body.append('"');
    try body.appendSlice(key);
    try body.appendSlice("\":");
    try writeJsonStr(body, value);
}

/// Append a JSON-escaped string (with surrounding quotes).
fn writeJsonStr(body: *std.array_list.Managed(u8), s: []const u8) !void {
    return json.writeJsonStr(body, s);
}

test "anthropic buildBody sanitizes truncated tool_call arguments into valid JSON" {
    const alloc = std.testing.allocator;
    var p = try AnthropicProvider.init(alloc, std.Io.Threaded.global_single_threaded.io(), "https://api.anthropic.com", "sk-test", 1024);
    defer p.deinit();
    const blocks = [_]msg.ContentBlock{.{
        .tool_call = .{
            .id = @constCast("toolu_1"),
            .name = @constCast("bash"),
            .arguments = @constCast("{\"command\":\"cd /tmp && python3 - << 'PYEOF'\\nm"),
        },
    }};
    const msgs = [_]ChatMessage{.{ .role = .assistant, .blocks = &blocks }};
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    try p.buildBody(&body, "claude-test", &msgs, "[]", false, .off);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body.items, .{});
    defer parsed.deinit();
    const content = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.array.items[0].object;
    try std.testing.expect(content.get("input").? == .object);
    try std.testing.expectEqual(@as(usize, 0), content.get("input").?.object.count());
}
