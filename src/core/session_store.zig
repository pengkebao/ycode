//! Session persistence: pi-compatible JSONL v3 session files.
//!
//! Layout (matches pi 1.5.0 session-format.md):
//!   ~/.ycode/sessions/--<cwd-with-separators-dashed>--/<ISO-ts>_<uuid>.jsonl
//!
//! Line 1: {"type":"session","version":3,"id":"<uuid>","timestamp":"<ISO>","cwd":"<abs>"}
//!   (+ "parentSession":"<path>" when forked)
//! Then entry lines:
//!   {"type":"message","id":"<8hex>","parentId":"<8hex>|null","timestamp":"<ISO>","message":{...}}
//!   {"type":"model_change",...,"provider":...,"modelId":...}
//!   {"type":"session_info",...,"name":"..."}
//!   {"type":"custom",...} / {"type":"compaction",...} (passthrough)
//!
//! Entries form a tree via id/parentId; the active branch is the parent chain
//! ending at the last entry (leaf). Persistence currently rewrites the whole
//! file per record (fine for KB-scale sessions; appendFile is a later优化).

const std = @import("std");
const platform = @import("../platform.zig");
const msg = @import("message.zig");
const compact = @import("compaction.zig");

// ── time / id helpers ───────────────────────────────────────────────

pub fn nowMs(io: std.Io) i64 {
    const ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    return @intCast(std.math.divTrunc(i96, ns, 1_000_000) catch 0);
}

/// Monotonic milliseconds for elapsed-time measurement (pi uses
/// `performance.now()` for durations and the live timer). The wall clock
/// (`nowMs`) jumps when NTP or the user adjusts the system time, which froze
/// or raced the `Elapsed` row and could even produce a negative duration;
/// `Clock.awake` never goes backwards (Linux CLOCK_MONOTONIC, macOS
/// CLOCK_UPTIME_RAW, Windows QueryPerformanceCounter). Rounded, not
/// truncated: a sub-millisecond tool shows `0.0s` either way but a 0.6 ms
/// call must not, matching pi's `Math.round(performance.now() - startedAt)`.
pub fn monoMs(io: std.Io) i64 {
    const ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    // round-half-up away from zero on a non-negative clock reading
    return @intCast(@divTrunc(ns + 500_000, 1_000_000));
}

/// "YYYY-MM-DDTHH:MM:SS.mmmZ" from unix milliseconds.
pub fn formatIso(ms: i64, buf: []u8) []const u8 {
    const secs = @divFloor(ms, 1000);
    const millis: u32 = @intCast(@mod(ms, 1000));
    const days = @divFloor(secs, 86400);
    var secs_of_day = @mod(secs, 86400);
    const h: u32 = @intCast(@divFloor(secs_of_day, 3600));
    secs_of_day = @mod(secs_of_day, 3600);
    const min: u32 = @intCast(@divFloor(secs_of_day, 60));
    const sec: u32 = @intCast(@mod(secs_of_day, 60));

    // Howard Hinnant's civil_from_days
    var z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    z = 0;
    const year = if (m <= 2) y + 1 else y;

    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u64, @intCast(year)), m, d, h, min, sec, millis,
    }) catch "1970-01-01T00:00:00.000Z";
}

/// UUID v4 string (36 chars), owned.
pub fn genUuid(alloc: std.mem.Allocator, io: std.Io) []u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
    bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 10
    const hex = "0123456789abcdef";
    var out = alloc.alloc(u8, 36) catch return "";
    var oi: usize = 0;
    for (bytes, 0..) |b, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[oi] = '-';
            oi += 1;
        }
        out[oi] = hex[b >> 4];
        out[oi + 1] = hex[b & 0xf];
        oi += 2;
    }
    return out;
}

/// 8-hex entry id, owned.
fn genEntryId(alloc: std.mem.Allocator, io: std.Io) []u8 {
    var bytes: [4]u8 = undefined;
    io.random(&bytes);
    return std.fmt.allocPrint(alloc, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ bytes[0], bytes[1], bytes[2], bytes[3] }) catch "";
}

// ── JSON emit helpers ───────────────────────────────────────────────

fn writeJsonStr(out: *std.array_list.Managed(u8), s: []const u8) !void {
    try out.append('"');
    // Sanitize first: tool output (bash stderr, binary files) can carry raw
    // invalid UTF-8, and this file IS the session — one bad byte made the
    // whole line unparseable on reload (observed: a `file` command output
    // containing Mach-O magic bytes landed raw and the record was lost).
    // Valid UTF-8 passes through untouched; invalid bytes become U+FFFD.
    if (!std.unicode.utf8ValidateSlice(s)) {
        const clean = sanitizeUtf8(out.allocator, s) catch {
            // OOM: fall back to the raw slice rather than lose the record.
            try writeJsonStrInner(out, s);
            try out.append('"');
            return;
        };
        try writeJsonStrInner(out, clean);
        out.allocator.free(clean);
        try out.append('"');
        return;
    }
    try writeJsonStrInner(out, s);
    try out.append('"');
}

fn writeJsonStrInner(out: *std.array_list.Managed(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice("\\\""),
            '\\' => try out.appendSlice("\\\\"),
            '\n' => try out.appendSlice("\\n"),
            '\r' => try out.appendSlice("\\r"),
            '\t' => try out.appendSlice("\\t"),
            else => {
                if (c < 0x20) {
                    var hex: [6]u8 = undefined;
                    const h = std.fmt.bufPrint(&hex, "\\u{X:0>4}", .{c}) catch continue;
                    try out.appendSlice(h);
                } else {
                    try out.append(c);
                }
            },
        }
    }
}

/// Copy `s` with every invalid UTF-8 byte replaced by U+FFFD (EF BF BD).
/// Byte-level: valid sequences pass through byte-identical.
fn sanitizeUtf8(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try buf.appendSlice(alloc, "\xEF\xBF\xBD");
            i += 1;
            continue;
        };
        if (i + seq_len > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + seq_len])) {
            try buf.appendSlice(alloc, "\xEF\xBF\xBD");
            i += 1;
            continue;
        }
        try buf.appendSlice(alloc, s[i .. i + seq_len]);
        i += seq_len;
    }
    return buf.toOwnedSlice(alloc);
}

fn writeJsonValue(out: *std.array_list.Managed(u8), v: std.json.Value) anyerror!void {
    switch (v) {
        .null => try out.appendSlice("null"),
        .bool => |b| try out.appendSlice(if (b) "true" else "false"),
        .integer => |n| try appendFmt(out, out.allocator, "{d}", .{n}),
        .float => |n| try appendFmt(out, out.allocator, "{d}", .{n}),
        .number_string => |s| try out.appendSlice(s),
        .string => |s| try writeJsonStr(out, s),
        .array => |a| {
            try out.append('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try out.append(',');
                try writeJsonValue(out, item);
            }
            try out.append(']');
        },
        .object => |o| {
            try out.append('{');
            var it = o.iterator();
            var first = true;
            while (it.next()) |e| {
                if (!first) try out.append(',');
                first = false;
                try writeJsonStr(out, e.key_ptr.*);
                try out.append(':');
                try writeJsonValue(out, e.value_ptr.*);
            }
            try out.append('}');
        },
    }
}


/// Extract a top-level string field from one JSONL entry line without a
/// full parse: scans for "key":"..." and returns an owned copy.
fn jsonStringField(alloc: std.mem.Allocator, line: []const u8, key: []const u8) ?[]u8 {
    var pat_buf: [96]u8 = undefined;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\":\"", .{key}) catch return null;
    const idx = std.mem.indexOf(u8, line, pat) orelse return null;
    var i = idx + pat.len;
    var out = std.array_list.Managed(u8).init(alloc);
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '"') return out.toOwnedSlice() catch null;
        if (c == '\\') {
            i += 1;
            if (i >= line.len) break;
            const esc = line[i];
            const rep: u8 = switch (esc) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => esc,
            };
            out.append(rep) catch return null;
            continue;
        }
        out.append(c) catch return null;
        if (out.items.len > 4096) break;
    }
    out.deinit();
    return null;
}

/// Copy text into the ChainItem preview with newlines collapsed to spaces.
fn copyPreview(item: *Store.ChainItem, text: []const u8) void {
    var len: usize = 0;
    for (text) |c| {
        if (len >= item.preview.len) break;
        item.preview[len] = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
        len += 1;
    }
    item.preview_len = len;
}

/// Fill a ChainItem's preview and user-message flag from the raw entry line.
fn extractPreview(alloc: std.mem.Allocator, e: EntryRef, item: *Store.ChainItem) void {
    switch (e.kind) {
        .message => {
            if (jsonStringField(alloc, e.line, "role")) |role| {
                defer alloc.free(role);
                item.is_user_message = std.mem.eql(u8, role, "user");
                item.is_tool_result = std.mem.eql(u8, role, "toolResult");
            }
            // Content is either a string or a block array: take the first
            // text block text, falling back to the raw string content.
            if (jsonStringField(alloc, e.line, "text")) |t| {
                defer alloc.free(t);
                copyPreview(item, t);
            } else if (jsonStringField(alloc, e.line, "content")) |t| {
                defer alloc.free(t);
                copyPreview(item, t);
            }
        },
        .session_info => {
            if (jsonStringField(alloc, e.line, "name")) |t| {
                defer alloc.free(t);
                copyPreview(item, t);
            }
        },
        .model_change => {
            const provider = jsonStringField(alloc, e.line, "provider");
            defer if (provider) |p| alloc.free(p);
            const model_id = jsonStringField(alloc, e.line, "modelId");
            defer if (model_id) |m| alloc.free(m);
            if (provider != null and model_id != null) {
                var tmp: [80]u8 = undefined;
                const joined = std.fmt.bufPrint(&tmp, "{s}/{s}", .{ provider.?, model_id.? }) catch "";
                copyPreview(item, joined);
            }
        },
        .thinking_level_change => {
            if (jsonStringField(alloc, e.line, "thinkingLevel")) |t| {
                defer alloc.free(t);
                copyPreview(item, t);
            }
        },
        .compaction, .branch_summary => {
            if (jsonStringField(alloc, e.line, "summary")) |t| {
                defer alloc.free(t);
                copyPreview(item, t);
            }
        },
        else => {},
    }
}

fn appendFmt(out: *std.array_list.Managed(u8), alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch {
        const big = try alloc.alloc(u8, 2048);
        defer alloc.free(big);
        return out.appendSlice(try std.fmt.bufPrint(big, fmt, args));
    };
    try out.appendSlice(s);
}

// ── message ↔ JSON (pi AgentMessage shapes) ─────────────────────────

fn writeUsage(out: *std.array_list.Managed(u8), u: msg.Usage) !void {
    try out.appendSlice("\"usage\":{\"input\":");
    try appendFmt(out, out.allocator, "{d},\"output\":{d},\"cacheRead\":{d},\"cacheWrite\":{d},\"reasoning\":{d},\"totalTokens\":{d},\"cost\":{{\"input\":{d},\"output\":{d},\"cacheRead\":{d},\"cacheWrite\":{d},\"total\":{d},\"totalFromProvider\":false}}}}", .{
        u.input, u.output,      u.cache_read,       u.cache_write,
        u.reasoning, u.total, u.cost_input, u.cost_output, u.cost_cache_read, u.cost_cache_write, u.cost,
    });
}

pub fn writeMessageJson(out: *std.array_list.Managed(u8), m: *const msg.Message) !void {
    const ts: i64 = m.timestamp_ms;
    switch (m.role) {
        .user => {
            try out.appendSlice("{\"role\":\"user\",\"content\":[");
            // The separator is keyed on blocks actually WRITTEN, not on the
            // block index: a skipped block (an image, before this fix) used
            // to leave a trailing `,]` — invalid JSON that orphaned every
            // later entry of the session (the GUI then showed the orphaned
            // tail twice).
            var written: usize = 0;
            for (m.blocks.items) |b| {
                switch (b) {
                    .text => |t| {
                        if (written > 0) try out.append(',');
                        written += 1;
                        try out.appendSlice("{\"type\":\"text\",\"text\":");
                        try writeJsonStr(out, t);
                        try out.append('}');
                    },
                    // pi: {"type":"image","data":"<base64>","mimeType":"image/png"}
                    .image => |img| {
                        if (written > 0) try out.append(',');
                        written += 1;
                        try out.appendSlice("{\"type\":\"image\",\"data\":");
                        try writeJsonStr(out, img.data);
                        try out.appendSlice(",\"mimeType\":");
                        try writeJsonStr(out, img.mime);
                        try out.append('}');
                    },
                    else => {},
                }
            }
            try out.appendSlice("],\"timestamp\":");
            try appendFmt(out, out.allocator, "{d}", .{ts});
            try out.append('}');
        },
        .assistant => {
            try out.appendSlice("{\"role\":\"assistant\",\"content\":[");
            var written: usize = 0;
            for (m.blocks.items) |b| {
                switch (b) {
                    .text => |t| {
                        if (written > 0) try out.append(',');
                        written += 1;
                        try out.appendSlice("{\"type\":\"text\",\"text\":");
                        try writeJsonStr(out, t);
                        try out.append('}');
                    },
                    .thinking => |t| {
                        if (written > 0) try out.append(',');
                        written += 1;
                        try out.appendSlice("{\"type\":\"thinking\",\"thinking\":");
                        try writeJsonStr(out, t);
                        try out.appendSlice(",\"thinkingSignature\":\"reasoning_content\"}");
                    },
                    .tool_call => |tc| {
                        if (written > 0) try out.append(',');
                        written += 1;
                        try out.appendSlice("{\"type\":\"toolCall\",\"id\":");
                        try writeJsonStr(out, tc.id);
                        try out.appendSlice(",\"name\":");
                        try writeJsonStr(out, tc.name);
                        try out.appendSlice(",\"arguments\":");
                        // pi stores arguments as a JSON object
                        var parsed = std.json.parseFromSlice(std.json.Value, out.allocator, tc.arguments, .{}) catch null;
                        defer if (parsed != null) parsed.?.deinit();
                        if (parsed) |*p| {
                            try writeJsonValue(out, p.value);
                        } else {
                            try writeJsonStr(out, tc.arguments);
                        }
                        try out.append('}');
                    },
                    else => {},
                }
            }
            try out.appendSlice("],\"api\":\"openai-completions\"");
            if (m.provider) |p| {
                try out.appendSlice(",\"provider\":");
                try writeJsonStr(out, p);
            }
            if (m.model_id) |mid| {
                try out.appendSlice(",\"model\":");
                try writeJsonStr(out, mid);
            }
            if (m.usage) |u| {
                try out.append(',');
                try writeUsage(out, u);
            }
            if (m.stop_reason) |sr| {
                try out.appendSlice(",\"stopReason\":");
                try writeJsonStr(out, sr);
            }
            try out.appendSlice(",\"timestamp\":");
            try appendFmt(out, out.allocator, "{d}", .{ts});
            try out.append('}');
        },
        .bash_execution => {
            // pi bashExecution entry: role + command/output/exitCode/exclude
            try out.appendSlice("{\"role\":\"bashExecution\",\"command\":");
            try writeJsonStr(out, m.bash_command orelse "");
            try out.appendSlice(",\"output\":");
            var bout = std.array_list.Managed(u8).init(out.allocator);
            defer bout.deinit();
            for (m.blocks.items) |b| switch (b) {
                .text => |t| bout.appendSlice(t) catch {},
                else => {},
            };
            try writeJsonStr(out, bout.items);
            try out.appendSlice(",\"exitCode\":");
            if (m.bash_exit_code) |c| {
                try appendFmt(out, out.allocator, "{d}", .{c});
            } else {
                try out.appendSlice("null");
            }
            try out.appendSlice(",\"excludeFromContext\":");
            try out.appendSlice(if (m.bash_exclude) "true" else "false");
            try out.appendSlice(",\"timestamp\":");
            try appendFmt(out, out.allocator, "{d}", .{ts});
            try out.append('}');
        },
        .tool => {
            // One entry per tool_result block (pi: one message per result)
            var first = true;
            for (m.blocks.items) |b| {
                switch (b) {
                    .tool_result => |tr| {
                        if (!first) try out.appendSlice("\n");
                        first = false;
                        try out.appendSlice("{\"role\":\"toolResult\",\"toolCallId\":");
                        try writeJsonStr(out, tr.tool_call_id);
                        if (tr.tool_name) |tn| {
                            try out.appendSlice(",\"toolName\":");
                            try writeJsonStr(out, tn);
                        }
                        try out.appendSlice(",\"content\":[{\"type\":\"text\",\"text\":");
                        try writeJsonStr(out, tr.content);
                        try out.append('}');
                        // pi: an image read by the read tool is part of the
                        // SAME message's content. The writer used to drop the
                        // image block, so the picture was lost on reload AND
                        // missing from the context replayed to the model on
                        // the next request.
                        for (m.blocks.items) |ob| switch (ob) {
                            .image => |img| {
                                try out.appendSlice(",{\"type\":\"image\",\"data\":");
                                try writeJsonStr(out, img.data);
                                try out.appendSlice(",\"mimeType\":");
                                try writeJsonStr(out, img.mime);
                                try out.append('}');
                            },
                            else => {},
                        };
                        try out.appendSlice("],\"isError\":");
                        try out.appendSlice(if (tr.is_error) "true" else "false");
                        if (tr.duration_ms) |d| {
                            try out.appendSlice(",\"durationMs\":");
                            try appendFmt(out, out.allocator, "{d}", .{d});
                        }
                        try out.appendSlice(",\"timestamp\":");
                        try appendFmt(out, out.allocator, "{d}", .{ts});
                        try out.append('}');
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
}

fn jsonU64(v: std.json.Value) u64 {
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else 0,
        .float => |n| if (n >= 0) @intFromFloat(n) else 0,
        else => 0,
    };
}

fn usageFromJson(o: std.json.ObjectMap) ?msg.Usage {
    var u = msg.Usage{};
    u.input = if (o.get("input")) |v| jsonU64(v) else 0;
    u.output = if (o.get("output")) |v| jsonU64(v) else 0;
    u.cache_read = if (o.get("cacheRead")) |v| jsonU64(v) else 0;
    u.cache_write = if (o.get("cacheWrite")) |v| jsonU64(v) else 0;
    u.reasoning = if (o.get("reasoning")) |v| jsonU64(v) else 0;
    u.total = if (o.get("totalTokens")) |v| jsonU64(v) else (u.input + u.output);
    if (o.get("cost")) |cv| {
        switch (cv) {
            .object => |co| {
                u.cost = if (co.get("total")) |v| switch (v) {
                    .float => |n| n,
                    .integer => |n| @floatFromInt(n),
                    else => 0,
                } else 0;
                u.cost_input = if (co.get("input")) |v| switch (v) {
                    .float => |n| n,
                    .integer => |n| @floatFromInt(n),
                    else => 0,
                } else 0;
                u.cost_output = if (co.get("output")) |v| switch (v) {
                    .float => |n| n,
                    .integer => |n| @floatFromInt(n),
                    else => 0,
                } else 0;
                u.cost_cache_read = if (co.get("cacheRead")) |v| switch (v) {
                    .float => |n| n,
                    .integer => |n| @floatFromInt(n),
                    else => 0,
                } else 0;
            },
            else => {},
        }
    }
    return u;
}

fn textFromContent(v: std.json.Value, alloc: std.mem.Allocator, m: *msg.Message, want_blocks: enum { text_thinking, text_only }) !void {
    switch (v) {
        .string => |s| try m.blocks.append(.{ .text = try alloc.dupe(u8, s) }),
        .array => |arr| {
            for (arr.items) |item| {
                switch (item) {
                    .object => |o| {
                        const t = if (o.get("type")) |tv| switch (tv) {
                            .string => |ts| ts,
                            else => "",
                        } else "";
                        if (std.mem.eql(u8, t, "text")) {
                            if (o.get("text")) |tv| {
                                switch (tv) {
                                    .string => |ts| try m.blocks.append(.{ .text = try alloc.dupe(u8, ts) }),
                                    else => {},
                                }
                            }
                        } else if (std.mem.eql(u8, t, "image")) {
                            // User attachments (pi format). Read in both modes
                            // so a reloaded session still shows/sends them.
                            var data: ?[]u8 = null;
                            var mime: ?[]u8 = null;
                            if (o.get("data")) |dv| switch (dv) {
                                .string => |ds| data = try alloc.dupe(u8, ds),
                                else => {},
                            };
                            if (o.get("mimeType")) |mv| switch (mv) {
                                .string => |ms| mime = try alloc.dupe(u8, ms),
                                else => {},
                            };
                            if (data != null and mime != null) {
                                try m.blocks.append(.{ .image = .{ .data = data.?, .mime = mime.? } });
                            } else {
                                if (data) |d| alloc.free(d);
                                if (mime) |mm| alloc.free(mm);
                            }
                        } else if (want_blocks == .text_thinking and std.mem.eql(u8, t, "thinking")) {
                            if (o.get("thinking")) |tv| {
                                switch (tv) {
                                    .string => |ts| try m.blocks.append(.{ .thinking = try alloc.dupe(u8, ts) }),
                                    else => {},
                                }
                            }
                        } else if (std.mem.eql(u8, t, "toolCall")) {
                            var tc = msg.ToolCall{ .id = "", .name = "", .arguments = "" };
                            if (o.get("id")) |iv| switch (iv) {
                                .string => |s| tc.id = try alloc.dupe(u8, s),
                                else => {},
                            };
                            if (o.get("name")) |nv| switch (nv) {
                                .string => |s| tc.name = try alloc.dupe(u8, s),
                                else => {},
                            };
                            if (o.get("arguments")) |av| {
                                var buf = std.array_list.Managed(u8).init(alloc);
                                writeJsonValue(&buf, av) catch {
                                    buf.deinit();
                                    continue;
                                };
                                tc.arguments = try buf.toOwnedSlice();
                            }
                            try m.blocks.append(.{ .tool_call = tc });
                        }
                        // image and unknown blocks skipped for now
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
}

/// Parse one AgentMessage JSON value into our Message model.
pub fn messageFromJson(alloc: std.mem.Allocator, v: std.json.Value) !msg.Message {
    var m = msg.Message.init(alloc);
    errdefer m.deinit();
    const o = switch (v) {
        .object => |o| o,
        else => return error.NotObject,
    };
    const role = if (o.get("role")) |rv| switch (rv) {
        .string => |s| s,
        else => "",
    } else "";

    if (o.get("timestamp")) |tv| {
        m.timestamp_ms = @intCast(jsonU64(tv));
    }

    if (std.mem.eql(u8, role, "user")) {
        m.role = .user;
        if (o.get("content")) |cv| try textFromContent(cv, alloc, &m, .text_only);
    } else if (std.mem.eql(u8, role, "assistant")) {
        m.role = .assistant;
        if (o.get("content")) |cv| try textFromContent(cv, alloc, &m, .text_thinking);
        if (o.get("usage")) |uv| {
            switch (uv) {
                .object => |uo| m.usage = usageFromJson(uo),
                else => {},
            }
        }
        if (o.get("stopReason")) |sv| switch (sv) {
            .string => |s| m.stop_reason = try alloc.dupe(u8, s),
            else => {},
        };
        if (o.get("provider")) |pv| switch (pv) {
            .string => |s| m.provider = try alloc.dupe(u8, s),
            else => {},
        };
        if (o.get("model")) |mv| switch (mv) {
            .string => |s| m.model_id = try alloc.dupe(u8, s),
            else => {},
        };
    } else if (std.mem.eql(u8, role, "bashExecution")) {
        m.role = .bash_execution;
        if (o.get("command")) |cv| switch (cv) {
            .string => |sv| m.bash_command = try alloc.dupe(u8, sv),
            else => {},
        };
        if (o.get("excludeFromContext")) |ev| switch (ev) {
            .bool => |b| m.bash_exclude = b,
            else => {},
        };
        if (o.get("exitCode")) |ev| switch (ev) {
            .integer => |n| m.bash_exit_code = @intCast(n),
            else => {},
        };
        if (o.get("output")) |ov| switch (ov) {
            .string => |sv| {
                const copy = try alloc.dupe(u8, sv);
                try m.blocks.append(.{ .text = copy });
            },
            else => {},
        };
    } else if (std.mem.eql(u8, role, "toolResult")) {
        m.role = .tool;
        var tr = msg.ToolResult{ .tool_call_id = "", .content = "", .is_error = false };
        if (o.get("toolCallId")) |tv| switch (tv) {
            .string => |s| tr.tool_call_id = try alloc.dupe(u8, s),
            else => {},
        };
        if (o.get("toolName")) |tv| switch (tv) {
            .string => |s| tr.tool_name = try alloc.dupe(u8, s),
            else => {},
        };
        if (o.get("isError")) |ev| switch (ev) {
            .bool => |b| tr.is_error = b,
            else => {},
        };
        if (o.get("durationMs")) |dv| switch (dv) {
            .integer => |n| if (n >= 0) {
                tr.duration_ms = @intCast(n);
            },
            // pi's Math.round(performance.now()) is always an integer, but be
            // lenient with a float that lands on one.
            .float => |f| if (f >= 0 and @floor(f) == f) {
                tr.duration_ms = @intFromFloat(f);
            },
            else => {},
        };
        // Concatenate text blocks into content
        var buf = std.array_list.Managed(u8).init(alloc);
        errdefer buf.deinit();
        if (o.get("content")) |cv| {
            switch (cv) {
                .string => |s| try buf.appendSlice(s),
                .array => |arr| {
                    for (arr.items) |item| {
                        switch (item) {
                            .object => |io| {
                                const t = if (io.get("type")) |tv| switch (tv) {
                                    .string => |ts| ts,
                                    else => "",
                                } else "";
                                if (std.mem.eql(u8, t, "text")) {
                                    if (io.get("text")) |txv| {
                                        switch (txv) {
                                            .string => |ts| {
                                                try buf.appendSlice(ts);
                                            },
                                            else => {},
                                        }
                                    }
                                }
                            },
                            else => {},
                        }
                    }
                },
                else => {},
            }
        }
        tr.content = try buf.toOwnedSlice();
        try m.blocks.append(.{ .tool_result = tr });
        // Sibling image blocks (a picture read by the read tool) follow the
        // result, as in memory. The reader used to drop them, so a reloaded
        // session lost the picture — and so did the context replayed to the
        // model on the next request. Same shape as the writer above.
        if (o.get("content")) |cv| {
            switch (cv) {
                .array => |arr| {
                    for (arr.items) |item| {
                        switch (item) {
                            .object => |io| {
                                const t = if (io.get("type")) |tv| switch (tv) {
                                    .string => |ts| ts,
                                    else => "",
                                } else "";
                                if (!std.mem.eql(u8, t, "image")) continue;
                                const data = if (io.get("data")) |dv| switch (dv) {
                                    .string => |ds| ds,
                                    else => "",
                                } else "";
                                const mime = if (io.get("mimeType")) |mv| switch (mv) {
                                    .string => |ms| ms,
                                    else => "",
                                } else "";
                                if (data.len == 0 or mime.len == 0) continue;
                                try m.blocks.append(.{ .image = .{
                                    .data = try alloc.dupe(u8, data),
                                    .mime = try alloc.dupe(u8, mime),
                                } });
                            },
                            else => {},
                        }
                    }
                },
                else => {},
            }
        }
    } else {
        return error.UnknownRole;
    }
    return m;
}

// ── Store ───────────────────────────────────────────────────────────

const EntryKind = enum { header, message, session_info, model_change, thinking_level_change, compaction, branch_summary, custom_message, custom, other };

const EntryRef = struct {
    kind: EntryKind,
    id: []u8,
    parent_id: ?[]u8,
    line: []u8, // raw JSON line (owned)
};

/// One compaction entry's display data (pi's "✂ Context compacted
/// (N input, M output tokens)." line).
pub const CompactionInfo = struct {
    tokens_before: u64 = 0,
    usage: ?msg.Usage = null,
};

/// One item of the UI transcript replay: a message or a compaction
/// marker, in the leaf path's conversation order (pi keeps the
/// compaction markers inline in the transcript; they shape only the
/// LLM context, never the view).
/// {"type":"custom","customType":"plan-mode","data":{"active":true}} → the
/// active bool. null when the shape doesn't match.
pub fn parsePlanModeActive(alloc: std.mem.Allocator, line: []const u8) ?bool {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const data = parsed.value.object.get("data") orelse return null;
    if (data != .object) return null;
    const active = data.object.get("active") orelse return null;
    return switch (active) {
        .bool => |b| b,
        else => null,
    };
}

/// {"type":"custom","customType":"goal","data":{...}} → the raw data JSON
/// (owned; "null" literal for a cleared goal). null when the shape doesn't
/// match.
pub fn parseGoalData(alloc: std.mem.Allocator, line: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const data = parsed.value.object.get("data") orelse return null;
    return std.json.Stringify.valueAlloc(alloc, data, .{}) catch null;
}

pub const ReplayItem = union(enum) {
    message: msg.Message,
    compaction: CompactionInfo,
    /// Persisted turn-failure marker ("type":"custom", subtype error) —
    /// pi shows agent failures inline and they survive restarts.
    error_text: []u8,
    /// Plan-mode toggle (native /plan): {"active":bool}. Replayed so the
    /// mode survives resume, exactly like pi-code's plan-mode entry.
    plan_mode: bool,
    /// Native /goal state: the LAST goal entry on the branch wins ("null"
    /// clears — an achieved/cleared goal is not restored, pi parity).
    goal: []u8, // owned raw data JSON

    pub fn deinit(self: ReplayItem, alloc: std.mem.Allocator) void {
        switch (self) {
            .message => |*m| m.deinit(),
            .compaction => {},
            .error_text => |t| alloc.free(t),
            .plan_mode => {},
            .goal => |d| alloc.free(d),
        }
    }
};

pub const SessionInfo = struct {
    path: []u8,
    id: []u8,
    name: ?[]u8,
    timestamp: []u8,
    msg_count: usize,
    /// First user message (trimmed); pi shows this for unnamed sessions.
    first_message: ?[]u8 = null,
    /// Last modified time (ms epoch, file mtime) for the age column.
    modified_ms: i64 = 0,
};

/// Free a list returned by `listForCwd`.
pub fn freeSessionInfos(alloc: std.mem.Allocator, list: []SessionInfo) void {
    for (list) |info| {
        alloc.free(info.path);
        alloc.free(info.id);
        if (info.name) |n| alloc.free(n);
        if (info.first_message) |fm| alloc.free(fm);
        alloc.free(info.timestamp);
    }
    alloc.free(list);
}

/// Aggregated /session info (pi session stats shape).
pub const SessionStats = struct {
    messages_total: usize = 0,
    messages_user: usize = 0,
    messages_assistant: usize = 0,
    tool_calls: usize = 0,
    tool_results: usize = 0,
    /// Compaction entries (pi computeStats: counted in the /session + /export
    /// header stats; their usage is folded into the token/cost totals).
    compactions: usize = 0,
    /// Branch-summary entries (same treatment as compactions).
    branch_summaries: usize = 0,
    tokens_input: u64 = 0,
    tokens_cached: u64 = 0,
    tokens_output: u64 = 0,
    tokens_total: u64 = 0,
    cost_total: f64 = 0,
    /// Per-model accumulation: "provider/model", tokens, cost.
    models: []ModelUsage = &.{},

    pub const ModelUsage = struct {
        key: []const u8,
        tokens: u64,
        cost: f64,
    };

    pub fn deinit(self: *SessionStats, alloc: std.mem.Allocator) void {
        for (self.models) |*m| alloc.free(m.key);
        if (self.models.len > 0) alloc.free(self.models);
        self.models = &.{};
    }
};

pub const Store = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    path: []u8,
    id: []u8,
    cwd: []u8,
    name: ?[]u8 = null,
    parent_session: ?[]u8 = null,
    leaf_id: ?[]u8 = null,
    entries: std.array_list.Managed(EntryRef),
    file_buf: std.array_list.Managed(u8),
    /// pi session-manager flushed flag (lazy file creation): the JSONL is
    /// written only once a real conversation message (user/assistant)
    /// exists — empty sessions never touch the disk, so quitting right
    /// after launch (or -r cancel) leaks no files.
    flushed: bool = false,
    /// Serializes appendLine (entries/file_buf/leaf_id mutation + persist)
    /// between the main thread (agent messages) and the watcher thread
    /// (slash commands like /name or /skill mid-turn).
    persist_mutex: std.Io.Mutex = .init,

    /// Stack budget for the persist() tmp path (path + ".tmp." + pid).
    const PATH_TMP_MAX = 1024;

    /// --mode json: write the session header entry (the store file's first
    /// line) to `out`. pi json mode starts its stream with the header.
    /// The session header as one JSON line (no trailing newline). Caller
    /// frees. Either the persisted header entry or a synthesized one.
    pub fn headerLine(self: *Store) ![]u8 {
        for (self.entries.items) |e| {
            if (e.kind != .header) continue;
            return self.alloc.dupe(u8, e.line);
        }
        var cwd_esc = std.array_list.Managed(u8).init(self.alloc);
        defer cwd_esc.deinit();
        for (self.cwd) |c| {
            if (c == '"' or c == '\\') {
                try cwd_esc.append('\\');
            }
            try cwd_esc.append(c);
        }
        return std.fmt.allocPrint(self.alloc,
            "{{\"type\":\"session\",\"id\":\"{s}\",\"cwd\":\"{s}\"}}",
            .{ self.id, cwd_esc.items });
    }

    pub fn emitHeader(self: *Store, out: std.Io.File, io: std.Io) !void {
        const line = try self.headerLine();
        defer self.alloc.free(line);
        try out.writeStreamingAll(io, line);
        try out.writeStreamingAll(io, "\n");
    }

    fn deinitEntries(self: *Store) void {
        for (self.entries.items) |e| {
            self.alloc.free(e.id);
            if (e.parent_id) |p| self.alloc.free(p);
            self.alloc.free(e.line);
        }
        self.entries.deinit();
    }

    pub fn deinit(self: *Store) void {
        self.deinitEntries();
        self.file_buf.deinit();
        self.alloc.free(self.path);
        self.alloc.free(self.id);
        self.alloc.free(self.cwd);
        if (self.name) |n| self.alloc.free(n);
        if (self.parent_session) |ps| self.alloc.free(ps);
        if (self.leaf_id) |l| self.alloc.free(l);
        self.alloc.destroy(self);
    }

    /// Encode cwd for the sessions subdir. Lossless (injective): strip
    /// leading '/' and '\\', then percent-encode '%' → %25 (first, so the
    /// escape is unambiguous), '/' → %2F, '\\' → %5C, ':' → %3A; all other
    /// characters are kept verbatim. Any two distinct absolute paths encode
    /// to distinct directory names. (Unlike the legacy scheme, '/' is not
    /// collapsed to '-', so existing directories are migrated once at
    /// startup — see migrateLegacyDirs.)
    pub fn encodeCwd(alloc: std.mem.Allocator, cwd: []const u8) ![]u8 {
        var out = std.array_list.Managed(u8).init(alloc);
        errdefer out.deinit();
        var s = cwd;
        while (s.len > 0 and (s[0] == '/' or s[0] == '\\')) s = s[1..];
        for (s) |c| {
            switch (c) {
                '%' => { try out.appendSlice("%25"); },
                '/' => { try out.appendSlice("%2F"); },
                '\\' => { try out.appendSlice("%5C"); },
                ':' => { try out.appendSlice("%3A"); },
                else => try out.append(c),
            }
        }
        return out.toOwnedSlice();
    }

    pub fn create(
        alloc: std.mem.Allocator,
        io: std.Io,
        sessions_dir: []const u8,
        cwd_abs: []const u8,
        opts: struct {
            id: ?[]const u8 = null,
            name: ?[]const u8 = null,
            parent_session: ?[]const u8 = null,
        },
    ) !*Store {
        const enc = try encodeCwd(alloc, cwd_abs);
        defer alloc.free(enc);
        const sub = try std.fmt.allocPrint(alloc, "{s}/--{s}--", .{ sessions_dir, enc });
        defer alloc.free(sub);
        std.Io.Dir.cwd().createDirPath(io, sub) catch {};

        const st = try alloc.create(Store);
        st.* = .{
            .alloc = alloc,
            .io = io,
            .path = "",
            .id = "",
            .cwd = "",
            .name = null,
            .parent_session = null,
            .leaf_id = null,
            .entries = .init(alloc),
            .file_buf = .init(alloc),
        };
        errdefer st.deinit();
        st.cwd = try alloc.dupe(u8, cwd_abs);
        if (opts.name) |n| st.name = try alloc.dupe(u8, n);
        if (opts.parent_session) |p| st.parent_session = try alloc.dupe(u8, p);
        st.id = if (opts.id) |i| try alloc.dupe(u8, i) else genUuid(alloc, io);

        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(io), &ts_buf);
        var fname_buf = std.array_list.Managed(u8).init(alloc);
        defer fname_buf.deinit();
        for (iso) |c| {
            try fname_buf.append(if (c == ':' or c == '.') '-' else c);
        }
        st.path = try std.fmt.allocPrint(alloc, "{s}/{s}_{s}.jsonl", .{ sub, fname_buf.items, st.id });

        // Header
        var line = std.array_list.Managed(u8).init(alloc);
        defer line.deinit();
        try line.appendSlice("{\"type\":\"session\",\"version\":3,\"id\":");
        try writeJsonStr(&line, st.id);
        try line.appendSlice(",\"timestamp\":");
        try writeJsonStr(&line, iso);
        try line.appendSlice(",\"cwd\":");
        try writeJsonStr(&line, cwd_abs);
        if (st.parent_session) |ps| {
            try line.appendSlice(",\"parentSession\":");
            try writeJsonStr(&line, ps);
        }
        try line.appendSlice("}\n");
        try st.file_buf.appendSlice(line.items);
        // pi _persist: NO initial write — the file appears with the first
        // real message (persist's lazy-flush gate below).
        return st;
    }

    /// pi SessionManager._hasConversation: at least one message entry with
    /// a user/assistant role. The role is matched against the entry line's
    /// compact JSON ("role":"user") — tool messages never satisfy it.
    fn hasConversation(self: *Store) bool {
        for (self.entries.items) |e| {
            // Model/thinking changes count too: a user who opens the GUI,
            // switches model and reloads must find the choice recorded —
            // with only "message" kinds here the file was never created,
            // so the reload fell back to the boot default ("页面刷新又恢复
            // 默认值了").
            if (e.kind == .model_change or e.kind == .thinking_level_change) return true;
            if (e.kind != .message) continue;
            if (std.mem.indexOf(u8, e.line, "\"role\":\"user\"") != null or
                std.mem.indexOf(u8, e.line, "\"role\":\"assistant\"") != null) return true;
        }
        return false;
    }

    fn persist(self: *Store) void {
        // pi session-manager _persist: lazy file creation. Until the first
        // flush the store lives only in memory (file_buf); an empty session
        // (opened and quit, -r cancel) never creates a file, so sessions
        // directories stay free of (unnamed) junk.
        if (!self.flushed) {
            if (!self.hasConversation()) return;
            self.flushed = true;
        }
        // Write to a sibling temp file, then rename over the target: a
        // crash mid-write can no longer leave a truncated/corrupt session
        // file behind (rename is atomic on POSIX). The tmp name includes
        // the pid so concurrent ycode instances never collide.
        var tmp_buf: [PATH_TMP_MAX]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tmp_buf, "{s}.tmp.{d}", .{ self.path, platform.pid() }) catch {
            // Path too long for the stack buffer: fall back to direct write.
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.path, .data = self.file_buf.items }) catch {};
            return;
        };
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = tmp, .data = self.file_buf.items }) catch {
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.path, .data = self.file_buf.items }) catch {};
            return;
        };
        const cwd = std.Io.Dir.cwd();
        std.Io.Dir.rename(cwd, tmp, cwd, self.path, self.io) catch {
            // Rename unsupported/failed: at least the direct write matches
            // the old behavior.
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = self.path, .data = self.file_buf.items }) catch {};
        };
    }

    fn appendLine(self: *Store, entry_id: []u8, parent: ?[]u8, kind: EntryKind, line: []const u8) !void {
        self.persist_mutex.lock(self.io) catch {};
        defer self.persist_mutex.unlock(self.io);
        try self.file_buf.appendSlice(line);
        if (line.len == 0 or line[line.len - 1] != '\n') try self.file_buf.append('\n');
        try self.entries.append(.{
            .kind = kind,
            .id = try self.alloc.dupe(u8, entry_id),
            .parent_id = if (parent) |p| try self.alloc.dupe(u8, p) else null,
            .line = try self.alloc.dupe(u8, line),
        });
        if (self.leaf_id) |l| self.alloc.free(l);
        self.leaf_id = try self.alloc.dupe(u8, entry_id);
        self.persist();
    }

    /// Best-effort append for internal copies (fork/import): same lock, no
    /// error propagation.
    fn lockAppend(self: *Store, entry_id: []u8, parent: ?[]u8, kind: EntryKind, line: []const u8) void {
        self.appendLine(entry_id, parent, kind, line) catch {};
    }

    /// Record one conversation message as a message entry (parent = leaf).
    pub fn recordMessage(self: *Store, m: *const msg.Message) void {
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);

        var body = std.array_list.Managed(u8).init(self.alloc);
        defer body.deinit();
        writeMessageJson(&body, m) catch return;

        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"message\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return;
        } else {
            line.appendSlice("null") catch return;
        }
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"message\":") catch return;
        line.appendSlice(body.items) catch return;
        line.appendSlice("}\n") catch return;

        // NOTE: our tool messages carry exactly one tool_result block, so
        // body is a single JSON object; one entry per line holds.
        self.appendLine(id, self.leaf_id, .message, line.items) catch {};
    }

    pub fn recordSessionInfo(self: *Store, name: []const u8) void {
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);
        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"session_info\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return;
        } else {
            line.appendSlice("null") catch return;
        }
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"name\":") catch return;
        writeJsonStr(&line, name) catch return;
        line.appendSlice("}\n") catch return;
        if (self.name) |n| self.alloc.free(n);
        self.name = self.alloc.dupe(u8, name) catch null;
        self.appendLine(id, self.leaf_id, .session_info, line.items) catch {};
    }

    pub fn recordModelChange(self: *Store, provider: []const u8, model_id: []const u8) void {
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);
        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"model_change\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return;
        } else {
            line.appendSlice("null") catch return;
        }
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"provider\":") catch return;
        writeJsonStr(&line, provider) catch return;
        line.appendSlice(",\"modelId\":") catch return;
        writeJsonStr(&line, model_id) catch return;
        line.appendSlice("}\n") catch return;
        self.appendLine(id, self.leaf_id, .model_change, line.items) catch {};
    }

    /// Record a compaction entry (pi v3: type "compaction"). `summary` is the
    /// structured checkpoint text (with file-op tags appended). `first_kept_id`
    /// is the store entry id of the first retained message.
    pub fn recordCompaction(
        self: *Store,
        summary: []const u8,
        first_kept_id: []const u8,
        tokens_before: u64,
        lists: compact.FileLists,
        usage: ?msg.Usage,
    ) void {
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);

        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"compaction\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return;
        } else {
            line.appendSlice("null") catch return;
        }
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"summary\":") catch return;
        writeJsonStr(&line, summary) catch return;
        line.appendSlice(",\"firstKeptEntryId\":") catch return;
        writeJsonStr(&line, first_kept_id) catch return;
        line.appendSlice(",\"tokensBefore\":") catch return;
        const tok = std.fmt.allocPrint(self.alloc, "{d}", .{tokens_before}) catch return;
        defer self.alloc.free(tok);
        line.appendSlice(tok) catch return;
        // details: { readFiles: [...], modifiedFiles: [...] }
        line.appendSlice(",\"details\":{\"readFiles\":[") catch return;
        for (lists.read, 0..) |f, i| {
            if (i > 0) line.appendSlice(",") catch return;
            writeJsonStr(&line, f) catch return;
        }
        line.appendSlice("],\"modifiedFiles\":[") catch return;
        for (lists.modified, 0..) |f, i| {
            if (i > 0) line.appendSlice(",") catch return;
            writeJsonStr(&line, f) catch return;
        }
        line.appendSlice("]}") catch return;
        if (usage) |u| {
            line.appendSlice(",\"usage\":{\"input\":") catch return;
            const a = std.fmt.allocPrint(self.alloc, "{d}", .{u.input}) catch return;
            defer self.alloc.free(a);
            line.appendSlice(a) catch return;
            line.appendSlice(",\"output\":") catch return;
            const b = std.fmt.allocPrint(self.alloc, "{d}", .{u.output}) catch return;
            defer self.alloc.free(b);
            line.appendSlice(b) catch return;
            line.appendSlice("}") catch return;
        }
        line.appendSlice("}\n") catch return;
        self.appendLine(id, self.leaf_id, .compaction, line.items) catch {};
    }

    /// Record an out-of-band usage entry (pi v3: type "usage", written by
    /// `pi.appendUsage()` in extensions, e.g. subagent runs). `usage_json` is
    /// the raw usage object (pi Usage shape, cost optional).
    pub fn recordUsage(self: *Store, kind: []const u8, provider: []const u8, model: []const u8, usage_json: []const u8, note: ?[]const u8) void {
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);
        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"usage\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return;
        } else {
            line.appendSlice("null") catch return;
        }
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"kind\":") catch return;
        writeJsonStr(&line, kind) catch return;
        line.appendSlice(",\"provider\":") catch return;
        writeJsonStr(&line, provider) catch return;
        line.appendSlice(",\"model\":") catch return;
        writeJsonStr(&line, model) catch return;
        line.appendSlice(",\"usage\":") catch return;
        line.appendSlice(usage_json) catch return;
        if (note) |n| {
            if (n.len > 0) {
                line.appendSlice(",\"note\":") catch return;
                writeJsonStr(&line, n) catch return;
            }
        }
        line.appendSlice("}\n") catch return;
        self.appendLine(id, self.leaf_id, .other, line.items) catch {};
    }

    /// Record a thinking level change (pi v3: type "thinking_level_change").
    /// Persist a turn failure (pi persists agent errors as custom entries so
    /// they survive restarts and show inline on replay).
    pub fn recordError(self: *Store, text: []const u8) void {
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);
        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"custom\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return;
        } else {
            line.appendSlice("null") catch return;
        }
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"customType\":\"ycode-error\",\"subtype\":\"error\",\"text\":") catch return;
        writeJsonStr(&line, text) catch return;
        line.appendSlice("}\n") catch return;
        self.appendLine(id, self.leaf_id, .custom, line.items) catch {};
    }

    /// Persist a generic custom entry (pi appendEntry): `data_json` is a
    /// JSON object body written after `"data":`. Used by native plan-mode
    /// state and any future session-scoped feature.
    pub fn appendCustomEntry(self: *Store, custom_type: []const u8, data_json: []const u8) !void {
        const id = genEntryId(self.alloc, self.io);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);
        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"custom\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return error.OutOfMemory;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return error.OutOfMemory;
        } else {
            line.appendSlice("null") catch return error.OutOfMemory;
        }
        line.appendSlice(",\"timestamp\":") catch return error.OutOfMemory;
        writeJsonStr(&line, iso) catch return error.OutOfMemory;
        line.appendSlice(",\"customType\":") catch return error.OutOfMemory;
        writeJsonStr(&line, custom_type) catch return error.OutOfMemory;
        line.appendSlice(",\"data\":") catch return error.OutOfMemory;
        line.appendSlice(data_json) catch return error.OutOfMemory;
        line.appendSlice("}\n") catch return error.OutOfMemory;
        self.appendLine(id, self.leaf_id, .custom, line.items) catch {};
    }

    /// Persist one codemode script's `store()` writes as a `codemode-store`
    /// custom entry (pi codemode-store: `{ set: {...}, delete: [...] }`).
    /// No-op when both are empty.
    pub fn recordCodemodeStore(self: *Store, set_json: []const u8, deleted: []const []const u8) void {
        if (set_json.len <= 2 and std.mem.eql(u8, set_json, "{}")) {
            if (deleted.len == 0) return;
        }
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);
        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"custom\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return;
        } else {
            line.appendSlice("null") catch return;
        }
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"customType\":\"codemode-store\",\"data\":{\"set\":") catch return;
        line.appendSlice(set_json) catch return;
        line.appendSlice(",\"delete\":[" ) catch return;
        for (deleted, 0..) |d, i| {
            if (i > 0) line.appendSlice(",") catch return;
            writeJsonStr(&line, d) catch return;
        }
        line.appendSlice("]}}\n") catch return;
        self.appendLine(id, self.leaf_id, .custom, line.items) catch {};
    }

    /// The codemode store along the leaf path (pi readCodemodeStore): the
    /// `codemode-store` entries applied from the root, later entries
    /// overriding earlier ones. Returns an owned compact JSON object string
    /// (caller frees with the same allocator), `"{}"` when empty.
    pub fn readCodemodeStore(self: *Store, alloc: std.mem.Allocator) []const u8 {
        const path = self.leafPath(alloc) catch return alloc.dupe(u8, "{}") catch "{}";
        defer path.deinit();

        // key -> serialized JSON value. Order not required for correctness.
        var map = std.StringHashMap([]u8).init(alloc);
        defer {
            var mi = map.iterator();
            while (mi.next()) |entry| alloc.free(entry.value_ptr.*);
            map.deinit();
        }

        for (path.items) |e| {
            if (e.kind != .custom) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, e.line, .{}) catch continue;
            defer parsed.deinit();
            const root_v = switch (parsed.value) {
                .object => |o| o,
                else => continue,
            };
            const ct = root_v.get("customType") orelse continue;
            const is_store = switch (ct) {
                .string => |cs| std.mem.eql(u8, cs, "codemode-store"),
                else => false,
            };
            if (!is_store) continue;
            const data = root_v.get("data") orelse continue;
            const data_obj = switch (data) {
                .object => |o| o,
                else => continue,
            };
            // deletes first, then sets (pi readCodemodeStore order).
            switch (data_obj.get("delete") orelse continue) {
                .array => |arr| {
                    for (arr.items) |item| {
                        switch (item) {
                            .string => |key| _ = map.remove(key),
                            else => {},
                        }
                    }
                },
                else => {},
            }
            switch (data_obj.get("set") orelse continue) {
                .object => |so| {
                    var it = so.iterator();
                    while (it.next()) |entry| {
                        // Serialize the value to a compact JSON string.
                        var val_buf = std.array_list.Managed(u8).init(alloc);
                        writeJsonValue(&val_buf, entry.value_ptr.*) catch {
                            val_buf.deinit();
                            continue;
                        };
                        const owned = val_buf.toOwnedSlice() catch {
                            val_buf.deinit();
                            continue;
                        };
                        map.put(entry.key_ptr.*, owned) catch {
                            alloc.free(owned);
                            continue;
                        };
                    }
                },
                else => {},
            }
        }

        // Emit the object.
        var out = std.array_list.Managed(u8).init(alloc);
        defer out.deinit();
        out.append('{') catch return alloc.dupe(u8, "{}") catch "{}";
        var it = map.iterator();
        var first = true;
        while (it.next()) |entry| {
            if (!first) out.append(',') catch return alloc.dupe(u8, "{}") catch "{}";
            first = false;
            writeJsonStr(&out, entry.key_ptr.*) catch return alloc.dupe(u8, "{}") catch "{}";
            out.append(':') catch return alloc.dupe(u8, "{}") catch "{}";
            out.appendSlice(entry.value_ptr.*) catch return alloc.dupe(u8, "{}") catch "{}";
        }
        out.append('}') catch return alloc.dupe(u8, "{}") catch "{}";
        return out.toOwnedSlice() catch alloc.dupe(u8, "{}") catch "{}";
    }

    pub fn recordThinkingLevel(self: *Store, level: []const u8) void {
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);
        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"thinking_level_change\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        if (self.leaf_id) |l| {
            writeJsonStr(&line, l) catch return;
        } else {
            line.appendSlice("null") catch return;
        }
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"thinkingLevel\":") catch return;
        writeJsonStr(&line, level) catch return;
        line.appendSlice("}\n") catch return;
        self.appendLine(id, self.leaf_id, .thinking_level_change, line.items) catch {};
    }

    /// The latest thinking level on the leaf path (owned), if any.
    pub fn latestThinkingLevel(self: *Store, alloc: std.mem.Allocator) ?[]u8 {
        // leafPath items borrow the store's entries: only the list is freed.
        const path = self.leafPath(alloc) catch return null;
        defer path.deinit();
        var i = path.items.len;
        while (i > 0) {
            i -= 1;
            const e = path.items[i];
            if (e.kind != .thinking_level_change) continue;
            if (jsonStringField(alloc, e.line, "thinkingLevel")) |lv| return lv;
        }
        return null;
    }

    /// The model the leaf path last used (owned fields), if any.
    ///
    /// pi getBranchSelection: walk back from the leaf and take whichever
    /// comes first — a `model_change` entry, or an assistant message (whose
    /// `provider`/`model` name the model that actually answered). The
    /// fallback matters because an explicit set_model is NOT recorded per
    /// prompt: a session started on the default model and never switched has
    /// no model_change at all, and without the fallback reopening it would
    /// keep whatever model was selected before the switch (the user:
    /// "模型没有随历史会话切换").
    pub const ModelChange = struct { provider: []u8, model_id: []u8 };

    pub fn latestModelChange(self: *Store, alloc: std.mem.Allocator) ?ModelChange {
        const path = self.leafPath(alloc) catch return null;
        defer path.deinit();
        var i = path.items.len;
        while (i > 0) {
            i -= 1;
            const e = path.items[i];
            if (e.kind == .message) {
                var m = parseMessageEntry(alloc, e.line) orelse continue;
                defer m.deinit();
                if (m.role != .assistant) continue;
                const mp = m.provider orelse continue;
                const mm = m.model_id orelse continue;
                if (mp.len == 0 or mm.len == 0) continue;
                const provider = alloc.dupe(u8, mp) catch return null;
                const model_id = alloc.dupe(u8, mm) catch {
                    alloc.free(provider);
                    return null;
                };
                return .{ .provider = provider, .model_id = model_id };
            }
            if (e.kind != .model_change) continue;
            const provider = jsonStringField(alloc, e.line, "provider") orelse continue;
            const model_id = jsonStringField(alloc, e.line, "modelId") orelse {
                alloc.free(provider);
                continue;
            };
            return .{ .provider = provider, .model_id = model_id };
        }
        return null;
    }

    /// Append a branch summary entry whose parent (and thus the new leaf) is
    /// `cut_entry_id`: the tree continues from the cut point with the summary
    /// of the abandoned path (pi: sessionManager.branchWithSummary).
    pub fn branchAt(self: *Store, cut_entry_id: []const u8, from_id: []const u8, summary: []const u8) void {
        const id = genEntryId(self.alloc, self.io);
        defer self.alloc.free(id);
        var ts_buf: [40]u8 = undefined;
        const iso = formatIso(nowMs(self.io), &ts_buf);
        var line = std.array_list.Managed(u8).init(self.alloc);
        defer line.deinit();
        appendFmt(&line, self.alloc, "{{\"type\":\"branch_summary\",\"id\":\"{s}\",\"parentId\":", .{id}) catch return;
        writeJsonStr(&line, cut_entry_id) catch return;
        line.appendSlice(",\"timestamp\":") catch return;
        writeJsonStr(&line, iso) catch return;
        line.appendSlice(",\"fromId\":") catch return;
        writeJsonStr(&line, from_id) catch return;
        line.appendSlice(",\"summary\":") catch return;
        writeJsonStr(&line, summary) catch return;
        line.appendSlice("}\n") catch return;
        const cut_copy = self.alloc.dupe(u8, cut_entry_id) catch return;
        defer self.alloc.free(cut_copy);
        self.appendLine(id, cut_copy, .branch_summary, line.items) catch {};
    }

    /// Fork into a NEW session copying the leaf chain up to (and including)
    /// `cut_entry_id` — pi /fork: create a new session from an earlier user
    /// message. Compaction/branch-summary entries are not copied.
    pub fn forkAt(self: *Store, cut_entry_id: []const u8, sessions_dir: []const u8, new_cwd: []const u8) !*Store {
        const st = try Store.create(self.alloc, self.io, sessions_dir, new_cwd, .{
            .parent_session = self.path,
            .name = self.name,
        });
        errdefer st.deinit();
        // Collect the chain from the cut point back to the root.
        var chain = std.array_list.Managed(EntryRef).init(self.alloc);
        defer chain.deinit();
        var cur: ?[]const u8 = cut_entry_id;
        while (cur) |cid| {
            var found: ?EntryRef = null;
            for (self.entries.items) |e| {
                if (std.mem.eql(u8, e.id, cid)) {
                    found = e;
                    break;
                }
            }
            const e = found orelse break;
            chain.append(e) catch break;
            cur = e.parent_id;
        }
        var i: usize = chain.items.len;
        while (i > 0) {
            i -= 1;
            const e = chain.items[i];
            if (e.kind == .compaction or e.kind == .branch_summary) continue;
            const eid = genEntryId(self.alloc, self.io);
            defer self.alloc.free(eid);
            st.lockAppend(eid, st.leaf_id, e.kind, e.line);
        }
        return st;
    }

    /// One selectable row along the leaf path: entry id, kind, whether it is
    /// a user message, and a short text preview extracted from the raw line.
    pub const ChainItem = struct {
        kind: EntryKind,
        id: [16]u8,
        id_len: usize,
        is_user_message: bool,
        /// role == "toolResult" (pi tree filter "no-tools" hides these).
        is_tool_result: bool = false,
        preview: [72]u8,
        preview_len: usize,
    };

    /// Leaf-path entries in conversation order (for the /tree and /fork
    /// selectors). Returns item count (capped to `out.len`).
    pub fn leafChain(self: *Store, out: []ChainItem) usize {
        const path = self.leafPath(self.alloc) catch return 0;
        defer path.deinit();
        var n: usize = 0;
        for (path.items) |e| {
            if (n >= out.len) break;
            if (e.kind == .header) continue;
            var item: ChainItem = .{
                .kind = e.kind,
                .id = undefined,
                .id_len = 0,
                .is_user_message = false,
                .preview = undefined,
                .preview_len = 0,
            };
            item.id_len = @min(e.id.len, item.id.len);
            @memcpy(item.id[0..item.id_len], e.id[0..item.id_len]);
            extractPreview(self.alloc, e, &item);
            out[n] = item;
            n += 1;
        }
        return n;
    }

    /// Delete a session file from disk (pi: /resume Ctrl+D; uses unlink —
    /// no trash CLI dependency).
    pub fn deleteSessionFile(io: std.Io, path: []const u8) void {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }

    /// Ids of message entries along the leaf path, in conversation order.
    /// Used to map a context-message index to a store entry id (compaction).
    pub fn branchMessageIds(self: *Store, alloc: std.mem.Allocator) ![][]const u8 {
        const path = try self.leafPath(alloc);
        defer path.deinit();
        var ids = std.array_list.Managed([]const u8).init(alloc);
        errdefer ids.deinit();
        for (path.items) |e| {
            if (e.kind != .message) continue;
            try ids.append(e.id);
        }
        return ids.toOwnedSlice();
    }

    /// Open an existing session file. Returns the active-branch messages in
    /// conversation order (caller owns them).
    pub fn open(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !*Store {
        const st = try alloc.create(Store);
        st.* = .{
            .alloc = alloc,
            .io = io,
            .path = "",
            .id = "",
            .cwd = "",
            .name = null,
            .parent_session = null,
            .leaf_id = null,
            .entries = .init(alloc),
            .file_buf = .init(alloc),
        };
        errdefer st.deinit();
        st.path = try alloc.dupe(u8, path);

        // Full file, unbounded: long-lived sessions grow past any fixed
        // stack buffer (the old 8MB read silently truncated 25MB session
        // files, cutting the replay/leaf-path at the buffer edge).
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited) catch return error.CannotRead;
        defer alloc.free(data);
        try st.file_buf.appendSlice(data);

        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \r");
            if (line.len == 0) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch continue;
            defer parsed.deinit();
            const root = switch (parsed.value) {
                .object => |o| o,
                else => continue,
            };
            const etype = if (root.get("type")) |tv| switch (tv) {
                .string => |s| s,
                else => "",
            } else "";

            var kind: EntryKind = .other;
            if (std.mem.eql(u8, etype, "session")) {
                kind = .header;
                if (root.get("id")) |iv| switch (iv) {
                    .string => |s| st.id = try alloc.dupe(u8, s),
                    else => {},
                };
                if (root.get("cwd")) |cv| switch (cv) {
                    .string => |s| st.cwd = try alloc.dupe(u8, s),
                    else => {},
                };
                if (root.get("parentSession")) |pv| switch (pv) {
                    .string => |s| st.parent_session = try alloc.dupe(u8, s),
                    else => {},
                };
            } else {
                if (std.mem.eql(u8, etype, "message")) {
                    kind = .message;
                } else if (std.mem.eql(u8, etype, "session_info")) {
                    kind = .session_info;
                    if (root.get("name")) |nv| switch (nv) {
                        .string => |s| {
                            if (st.name) |n| alloc.free(n);
                            st.name = try alloc.dupe(u8, s);
                        },
                        else => {},
                    };
                } else if (std.mem.eql(u8, etype, "model_change")) {
                    kind = .model_change;
                } else if (std.mem.eql(u8, etype, "thinking_level_change")) {
                    kind = .thinking_level_change;
                } else if (std.mem.eql(u8, etype, "compaction")) {
                    kind = .compaction;
                } else if (std.mem.eql(u8, etype, "branch_summary")) {
                    kind = .branch_summary;
                } else if (std.mem.eql(u8, etype, "custom_message")) {
                    kind = .custom_message;
                } else if (std.mem.eql(u8, etype, "custom")) {
                    kind = .custom;
                }
                const eid = if (root.get("id")) |iv| switch (iv) {
                    .string => |s| s,
                    else => continue,
                } else continue;
                const parent: ?[]const u8 = if (root.get("parentId")) |pv| switch (pv) {
                    .string => |s| s,
                    else => null,
                } else null;

                try st.entries.append(.{
                    .kind = kind,
                    .id = try alloc.dupe(u8, eid),
                    .parent_id = if (parent) |p| try alloc.dupe(u8, p) else null,
                    .line = try alloc.dupe(u8, line),
                });
                if (st.leaf_id) |l| alloc.free(l);
                st.leaf_id = try alloc.dupe(u8, eid);
            }
        }
        return st;
    }

    /// Active-branch messages (parent chain from leaf to root, reversed).
    /// Leaf path in conversation order (oldest → newest). Caller deinit.
    /// O(N): builds a throwaway id→entry index first. The old linear-scan
    /// chain-walk was O(N²) — 24k entries took ~1s per call, and every
    /// get_messages / export / compaction paid it.
    fn leafPath(self: *Store, alloc: std.mem.Allocator) !std.array_list.Managed(EntryRef) {
        var by_id = std.StringHashMap(*const EntryRef).init(alloc);
        defer by_id.deinit();
        for (self.entries.items) |*e| {
            try by_id.put(e.id, e);
        }
        var chain = std.array_list.Managed(EntryRef).init(alloc);
        errdefer chain.deinit();
        var cur: ?[]const u8 = self.leaf_id;
        while (cur) |cid| {
            const e = by_id.get(cid) orelse break;
            try chain.append(e.*);
            cur = e.parent_id;
        }
        // Reverse in place → conversation order.
        var i: usize = 0;
        var j: usize = chain.items.len;
        if (j > 0) j -= 1;
        while (i < j) : ({ i += 1; j -= 1; }) {
            const tmp = chain.items[i];
            chain.items[i] = chain.items[j];
            chain.items[j] = tmp;
        }
        return chain;
    }

    /// Parse one message entry's raw line into a Message (null on error).
    fn parseMessageEntry(alloc: std.mem.Allocator, line: []const u8) ?msg.Message {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return null;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const mv = root.get("message") orelse return null;
        return messageFromJson(alloc, mv) catch null;
    }

    /// Active-branch messages in conversation order, compaction-aware (pi:
    /// buildContextEntries + convertToLlm). If the leaf path has a
    /// compaction entry, the result is [synthetic summary] + [kept messages
    /// from firstKeptEntryId] + [messages after the compaction]. Branch
    /// summary entries are injected as user messages wrapped in pi's
    /// BRANCH_SUMMARY_PREFIX/SUFFIX (pi convertToLlm "branchSummary"), so
    /// the LLM sees the abandoned-branch context. Caller owns the returned
    /// messages and the id slice (free the slice with the same allocator;
    /// the id strings borrow the store's entries).
    pub const BranchContext = struct {
        messages: []msg.Message,
        /// Store entry id per message; null for synthetic summary messages
        /// (the compaction summary has no store entry of its own). Index-
        /// aligned with `messages` — unlike branchMessageIds, which lists
        /// only real message entries.
        ids: []?[]const u8,

        pub fn deinit(self: BranchContext, alloc: std.mem.Allocator) void {
            for (self.messages) |*m| m.deinit();
            alloc.free(self.messages);
            alloc.free(self.ids);
        }
    };

    pub fn branchMessages(self: *Store, alloc: std.mem.Allocator) !BranchContext {
        var out = std.array_list.Managed(msg.Message).init(alloc);
        var out_ids = std.array_list.Managed(?[]const u8).init(alloc);
        errdefer {
            for (out.items) |*m| m.deinit();
            out.deinit();
            out_ids.deinit();
        }

        const path = try self.leafPath(alloc);
        defer path.deinit();

        var compaction_idx: ?usize = null;
        for (path.items, 0..) |e, idx| {
            if (e.kind == .compaction) compaction_idx = idx;
        }

        if (compaction_idx) |cidx| {
            const ce_line = path.items[cidx].line;
            var cparsed = std.json.parseFromSlice(std.json.Value, alloc, ce_line, .{}) catch return emptyBranchContext(alloc);
            defer cparsed.deinit();
            const croot = switch (cparsed.value) {
                .object => |o| o,
                else => return emptyBranchContext(alloc),
            };
            const summary: []const u8 = if (croot.get("summary")) |sv| switch (sv) {
                .string => |s| s,
                else => "",
            } else "";
            const first_kept: []const u8 = if (croot.get("firstKeptEntryId")) |fv| switch (fv) {
                .string => |s| s,
                else => "",
            } else "";

            // Synthetic compaction summary as a user message (pi
            // COMPACTION_SUMMARY_PREFIX + summary + SUFFIX).
            if (summary.len > 0) {
                const wrapped = std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ compact.COMPACTION_SUMMARY_PREFIX, summary, compact.COMPACTION_SUMMARY_SUFFIX }) catch return emptyBranchContext(alloc);
                defer alloc.free(wrapped);
                try pushSummaryMsg(&out, &out_ids, alloc, null, wrapped);
            }
            // Kept messages before the compaction (from firstKeptEntryId
            // onward), including branch summaries recorded along the way.
            var found_first = false;
            for (path.items[0..cidx]) |e| {
                if (std.mem.eql(u8, e.id, first_kept)) found_first = true;
                if (!found_first) continue;
                try pushEntryMsg(&out, &out_ids, alloc, e);
            }
            // Messages after the compaction (branch summaries included).
            for (path.items[cidx + 1 ..]) |e| {
                try pushEntryMsg(&out, &out_ids, alloc, e);
            }
        } else {
            for (path.items) |e| {
                try pushEntryMsg(&out, &out_ids, alloc, e);
            }
        }
        return BranchContext{ .messages = try out.toOwnedSlice(), .ids = try out_ids.toOwnedSlice() };
    }

    fn emptyBranchContext(alloc: std.mem.Allocator) BranchContext {
        _ = alloc;
        return BranchContext{ .messages = &.{}, .ids = &.{} };
    }

    /// Full leaf-path transcript with NO compaction filtering (pi UI replay:
    /// the transcript keeps every message; compaction only shapes the LLM
    /// context via branchMessages). Used by the TUI replay so `--session` /
    /// `-c` shows the whole history, not just the post-compaction window.
    pub fn branchAllMessages(self: *Store, alloc: std.mem.Allocator) ![]msg.Message {
        var out = std.array_list.Managed(msg.Message).init(alloc);
        errdefer {
            for (out.items) |*m| m.deinit();
            out.deinit();
        }
        const path = try self.leafPath(alloc);
        defer path.deinit();
        for (path.items) |e| {
            if (e.kind != .message) continue;
            if (Store.parseMessageEntry(alloc, e.line)) |m| try out.append(m);
        }
        return out.toOwnedSlice();
    }

    /// A WINDOW of the leaf-path transcript, WITHOUT parsing the rest:
    /// `limit` messages ending `before_count` messages before the leaf.
    /// Returns { window, window_start, total }. The full-parse
    /// branchAllMessages parses every JSON line (~0.4s on a 24k-message
    /// session) even when the caller wants 300; walking the leaf path from
    /// the END and parsing only the window makes get_messages
    /// switch-session loads proportional to the page size, not history.
    pub const BranchWindow = struct {
        messages: []msg.Message,
        window_start: usize,
        total: usize,
    };

    pub fn branchWindow(self: *Store, alloc: std.mem.Allocator, limit: usize, before_count: usize) !BranchWindow {
        const path = try self.leafPath(alloc);
        defer path.deinit();
        // Message entries only (the same filter branchAllMessages applies).
        var n_msg: usize = 0;
        for (path.items) |e| {
            if (e.kind == .message) n_msg += 1;
        }
        const total = n_msg;
        const end = total -| before_count;
        const start = end -| limit;
        // Second pass: parse ONLY the slice [start, end).
        var out = std.array_list.Managed(msg.Message).init(alloc);
        errdefer {
            for (out.items) |*m| m.deinit();
            out.deinit();
        }
        var idx: usize = 0;
        for (path.items) |e| {
            if (e.kind != .message) continue;
            if (idx < start) {
                idx += 1;
                continue;
            }
            if (idx >= end) break;
            idx += 1;
            if (Store.parseMessageEntry(alloc, e.line)) |m| try out.append(m);
        }
        return .{ .messages = try out.toOwnedSlice(), .window_start = start, .total = total };
    }

    /// Compaction entries on the leaf path (pi "Session compacted N times").
    pub fn compactionCount(self: *Store, alloc: std.mem.Allocator) usize {
        const path = self.leafPath(alloc) catch return 0;
        defer path.deinit();
        var n: usize = 0;
        for (path.items) |e| {
            if (e.kind == .compaction) n += 1;
        }
        return n;
    }

    /// The newest compaction entry's summary on the leaf path (owned copy,
    /// caller frees), or null. Used as `previous_summary` for iterative
    /// compaction (pi prepareCompaction: the previous summary is merged into
    /// the next one instead of re-summarizing raw history).
    pub fn lastCompactionSummary(self: *Store, alloc: std.mem.Allocator) ?[]u8 {
        const path = self.leafPath(alloc) catch return null;
        defer path.deinit();
        var i: usize = path.items.len;
        while (i > 0) {
            i -= 1;
            if (path.items[i].kind != .compaction) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, path.items[i].line, .{}) catch return null;
            defer parsed.deinit();
            const root = switch (parsed.value) {
                .object => |o| o,
                else => return null,
            };
            if (root.get("summary")) |sv| switch (sv) {
                .string => |s| {
                    // Empty summaries don't produce a synthetic context
                    // message, so callers must not treat them as present.
                    if (s.len == 0) return null;
                    return alloc.dupe(u8, s) catch null;
                },
                else => {},
            };
            return null;
        }
        return null;
    }

    /// Parse one compaction entry's raw line (null on error).
    pub fn parseCompactionEntry(alloc: std.mem.Allocator, line: []const u8) ?CompactionInfo {
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return null;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return null,
        };
        var info = CompactionInfo{};
        if (root.get("tokensBefore")) |tv| {
            info.tokens_before = jsonU64(tv);
        }
        if (root.get("usage")) |uv| {
            switch (uv) {
                .object => |uo| info.usage = usageFromJson(uo),
                else => {},
            }
        }
        return info;
    }

    /// Messages + compaction markers of the leaf path in conversation order
    /// (the UI transcript, NOT the compaction-aware LLM context). Caller
    /// owns the returned items.
    pub fn branchReplayItems(self: *Store, alloc: std.mem.Allocator) ![]ReplayItem {
        var out = std.array_list.Managed(ReplayItem).init(alloc);
        errdefer {
            for (out.items) |*it| it.deinit(alloc);
            out.deinit();
        }
        const path = try self.leafPath(alloc);
        defer path.deinit();
        for (path.items) |e| {
            switch (e.kind) {
                .message => {
                    if (Store.parseMessageEntry(alloc, e.line)) |m| try out.append(.{ .message = m });
                },
                .compaction => {
                    if (parseCompactionEntry(alloc, e.line)) |ci| try out.append(.{ .compaction = ci });
                },
                .custom => {
                    // Persisted turn-failure marker (recordError) — replay it
                    // between the messages it happened between.
                    if (jsonStringField(alloc, e.line, "subtype")) |sub| {
                        defer alloc.free(sub);
                        if (std.mem.eql(u8, sub, "error")) {
                            if (jsonStringField(alloc, e.line, "text")) |txt| {
                                try out.append(.{ .error_text = txt });
                            }
                        }
                    }
                    // Native plan-mode toggle state (the LAST one on the
                    // branch wins — replay applies them in order).
                    if (jsonStringField(alloc, e.line, "customType")) |ct| {
                        defer alloc.free(ct);
                        if (std.mem.eql(u8, ct, "plan-mode")) {
                            if (parsePlanModeActive(alloc, e.line)) |active| {
                                try out.append(.{ .plan_mode = active });
                            }
                        } else if (std.mem.eql(u8, ct, "goal")) {
                            if (parseGoalData(alloc, e.line)) |d| {
                                try out.append(.{ .goal = d });
                            }
                        }
                    }
                },
                else => {},
            }
        }
        return out.toOwnedSlice();
    }

    /// Fork: new session file (new id, parentSession set) containing this
    /// store's active branch entries verbatim (ids/parent links preserved).
    pub fn fork(self: *Store, sessions_dir: []const u8, new_cwd: []const u8) !*Store {
        const st = try Store.create(self.alloc, self.io, sessions_dir, new_cwd, .{
            .parent_session = self.path,
            .name = self.name,
        });
        errdefer st.deinit();
        // Copy branch entry lines
        var chain = std.array_list.Managed(EntryRef).init(self.alloc);
        defer chain.deinit();
        var cur: ?[]const u8 = self.leaf_id;
        while (cur) |cid| {
            var found: ?EntryRef = null;
            for (self.entries.items) |e| {
                if (std.mem.eql(u8, e.id, cid)) {
                    found = e;
                    break;
                }
            }
            const e = found orelse break;
            chain.append(e) catch break;
            cur = e.parent_id;
        }
        var i: usize = chain.items.len;
        while (i > 0) {
            i -= 1;
            const e = chain.items[i];
            if (e.kind == .compaction or e.kind == .branch_summary) continue;
            const eid = genEntryId(self.alloc, self.io);
            defer self.alloc.free(eid);
            st.lockAppend(eid, st.leaf_id, e.kind, e.line);
        }
        return st;
    }

    /// Write the current file buffer to an export path.
    pub fn exportTo(self: *Store, out_path: []const u8) void {
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = out_path, .data = self.file_buf.items }) catch {};
    }

    /// Number of conversation-message entries in this session.
    pub fn msgCount(self: *const Store) usize {
        var n: usize = 0;
        for (self.entries.items) |e| {
            if (e.kind == .message) n += 1;
        }
        return n;
    }

    /// The user-assigned display name (set via /name), or null when unset.
    pub fn sessionName(self: *const Store) ?[]const u8 {
        return self.name;
    }

    /// Set (or rename) the session name; persists a session_info entry.
    pub fn setName(self: *Store, name: []const u8) void {
        self.recordSessionInfo(name);
    }

    /// Fold one `usage` object (parsed) into the token/cost totals of `stats`
    /// (pi computeStats.addUsage: input/output/cacheRead/cacheWrite + cost.total,
    /// falling back to the component sum when cost.total is absent).
    fn foldUsage(stats: *SessionStats, uv: std.json.Value) void {
        const uo = switch (uv) {
            .object => |x| x,
            else => return,
        };
        var u_input: u64 = 0;
        var u_output: u64 = 0;
        var u_cached: u64 = 0;
        var u_total: u64 = 0;
        var u_cost: f64 = 0;
        if (uo.get("input")) |v| u_input = intFromJson(v);
        if (uo.get("output")) |v| u_output = intFromJson(v);
        if (uo.get("cacheRead")) |v| u_cached = intFromJson(v);
        if (uo.get("totalTokens")) |v| u_total = intFromJson(v);
        if (uo.get("cost")) |cv2| {
            switch (cv2) {
                .object => |co| {
                    if (co.get("total")) |v| u_cost = floatFromJson(v);
                },
                else => {},
            }
        }
        stats.tokens_input += u_input;
        stats.tokens_cached += u_cached;
        stats.tokens_output += u_output;
        stats.tokens_total += u_total;
        stats.cost_total += u_cost;
    }

    /// One-line human summary for /session.
    /// Aggregate session-wide stats by re-parsing entry lines (pi /session
    /// stats: message counts, token totals, per-model cost). pi 1.9.1 #12762:
    /// compaction and branch-summary entries (and their usage) count toward the
    /// token/cost totals, not just conversation messages.
    pub fn collectStats(self: *const Store, alloc: std.mem.Allocator) SessionStats {
        var stats = SessionStats{};
        var models = std.array_list.Managed(SessionStats.ModelUsage).init(alloc);
        defer models.deinit();
        for (self.entries.items) |e| {
            // pi computeStats: compaction + branch_summary entries carry usage
            // that folds into the session totals (and are counted).
            if (e.kind == .compaction) {
                stats.compactions += 1;
                var p = std.json.parseFromSlice(std.json.Value, alloc, e.line, .{}) catch continue;
                defer p.deinit();
                const o = switch (p.value) {
                    .object => |x| x,
                    else => continue,
                };
                if (o.get("usage")) |uv| foldUsage(&stats, uv);
                continue;
            }
            if (e.kind == .branch_summary) {
                stats.branch_summaries += 1;
                var p = std.json.parseFromSlice(std.json.Value, alloc, e.line, .{}) catch continue;
                defer p.deinit();
                const o = switch (p.value) {
                    .object => |x| x,
                    else => continue,
                };
                if (o.get("usage")) |uv| foldUsage(&stats, uv);
                continue;
            }
            // pi appendUsage entries (type "usage", e.g. subagent runs):
            // their usage folds into the session token/cost totals.
            if (e.kind == .other and std.mem.indexOf(u8, e.line, "\"type\":\"usage\"") != null) {
                var up = std.json.parseFromSlice(std.json.Value, alloc, e.line, .{}) catch continue;
                defer up.deinit();
                const uo = switch (up.value) {
                    .object => |x| x,
                    else => continue,
                };
                if (uo.get("usage")) |uv| foldUsage(&stats, uv);
                continue;
            }
            if (e.kind != .message) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, e.line, .{}) catch continue;
            defer parsed.deinit();
            const mo = switch (parsed.value) {
                .object => |o| blk: {
                    const mv = o.get("message") orelse continue;
                    break :blk switch (mv) {
                        .object => |x| x,
                        else => continue,
                    };
                },
                else => continue,
            };
            stats.messages_total += 1;
            const role = jsonStringField(alloc, e.line, "role") orelse "";
            defer if (role.len > 0) alloc.free(@constCast(role));
            if (std.mem.eql(u8, role, "user")) stats.messages_user += 1;
            if (std.mem.eql(u8, role, "assistant")) stats.messages_assistant += 1;
            // tool calls (assistant blocks) and results (tool role).
            if (std.mem.eql(u8, role, "assistant")) {
                if (mo.get("content")) |cv| {
                    switch (cv) {
                        .array => |arr| {
                            for (arr.items) |blk| {
                                switch (blk) {
                                    .object => |bo| {
                                        const bt = bo.get("type") orelse continue;
                                        const bts = switch (bt) {
                                            .string => |x| x,
                                            else => continue,
                                        };
                                        if (std.mem.eql(u8, bts, "toolCall")) stats.tool_calls += 1;
                                    },
                                    else => {},
                                }
                            }
                        },
                        else => {},
                    }
                }
            }
            if (std.mem.eql(u8, role, "tool")) stats.tool_results += 1;
            // usage accumulation (pi computeStats.addUsage) + per-model bucket
            // (assistant only).
            const uv = mo.get("usage") orelse continue;
            foldUsage(&stats, uv);
            const uo = switch (uv) {
                .object => |x| x,
                else => continue,
            };
            var u_total: u64 = 0;
            var u_cost: f64 = 0;
            if (uo.get("totalTokens")) |v| u_total = intFromJson(v);
            if (uo.get("cost")) |cv2| {
                switch (cv2) {
                    .object => |co| {
                        if (co.get("total")) |v| u_cost = floatFromJson(v);
                    },
                    else => {},
                }
            }
            if (std.mem.eql(u8, role, "assistant")) {
                var key_buf = std.array_list.Managed(u8).init(alloc);
                defer key_buf.deinit();
                const prov = jsonStringField(alloc, e.line, "provider") orelse "";
                defer if (prov.len > 0) alloc.free(@constCast(prov));
                const mid = jsonStringField(alloc, e.line, "model") orelse "";
                defer if (mid.len > 0) alloc.free(@constCast(mid));
                if (prov.len > 0 and mid.len > 0) {
                    key_buf.appendSlice(prov) catch continue;
                    key_buf.append('/') catch continue;
                    key_buf.appendSlice(mid) catch continue;
                } else {
                    key_buf.appendSlice("(unknown)") catch continue;
                }
                var found = false;
                for (models.items) |*mu| {
                    if (std.mem.eql(u8, mu.key, key_buf.items)) {
                        mu.tokens += u_total;
                        mu.cost += u_cost;
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    models.append(.{
                        .key = alloc.dupe(u8, key_buf.items) catch continue,
                        .tokens = u_total,
                        .cost = u_cost,
                    }) catch {};
                }
            }
        }
        stats.models = models.toOwnedSlice() catch &.{};
        return stats;
    }

    pub fn infoLine(self: *const Store, alloc: std.mem.Allocator) ![]u8 {
        const name = self.name orelse "(unnamed)";
        const parent = self.parent_session orelse "-";
        return std.fmt.allocPrint(alloc,
            "\x1b[90msession {s}\x1b[0m\n  name: {s}\n  path: {s}\n  messages: {d}\n  parent: {s}\x1b[0m", .{
            self.id, name, self.path, self.msgCount(), parent,
        }) catch return error.OutOfMemory;
    }

    /// Render the entry chain as an indented tree (for /tree).
    pub fn renderTree(self: *const Store, alloc: std.mem.Allocator) ![]u8 {
        var out = std.array_list.Managed(u8).init(alloc);
        errdefer out.deinit();
        for (self.entries.items) |e| {
            var depth: usize = 0;
            var cur: ?[]const u8 = e.parent_id;
            var guard: usize = 0;
            while (cur) |cid| : ({
                guard += 1;
                if (guard > self.entries.items.len + 1) break;
            }) {
                depth += 1;
                var found: ?[]const u8 = null;
                for (self.entries.items) |other| {
                    if (std.mem.eql(u8, other.id, cid)) {
                        found = other.parent_id;
                        break;
                    }
                }
                cur = found;
            }
            var indent: [64]u8 = undefined;
            const n = @min(depth * 2, 64);
            for (indent[0..n]) |*c| c.* = ' ';
            const ind = indent[0..n];
            try out.appendSlice(ind);
            try out.appendSlice(if (e.kind == .message) "\x1b[96m" else "\x1b[90m");
            const snippet = treeSnippet(alloc, e.line);
            defer if (snippet) |s| alloc.free(s);
            try out.appendSlice(snippet orelse "");
            try out.appendSlice("\x1b[0m\n");
        }
        return out.toOwnedSlice() catch return error.OutOfMemory;
    }

    /// Render the active branch as a standalone HTML document.
    pub fn exportHtml(self: *const Store, alloc: std.mem.Allocator, out_path: []const u8) !void {
        var out = std.array_list.Managed(u8).init(alloc);
        defer out.deinit();
        try out.appendSlice("<!doctype html>\n<html><head><meta charset=\"utf-8\">");
        const title = self.name orelse self.id;
        try out.appendSlice("<title>");
        try appendHtmlEscaped(&out, title);
        try out.appendSlice("</title>");
        try out.appendSlice("<style>body{font:14px/1.5 system-ui,sans-serif;max-width:800px;margin:2rem auto;padding:0 1rem}");
        try out.appendSlice(".msg{margin:1rem 0;padding:.6rem 1rem;border-radius:8px}");
        try out.appendSlice(".user{background:#eef2ff}.assistant{background:#f0fdf4}.tool{background:#f8fafc;border-left:3px solid #94a3b8}");
        try out.appendSlice(".role{font-weight:600;font-size:12px;opacity:.6;text-transform:uppercase}");
        try out.appendSlice("pre{white-space:pre-wrap;word-break:break-word;font:13px/1.4 ui-monospace,monospace}");
        try out.appendSlice("</style></head><body>");
        try out.appendSlice("<h1>");
        try appendHtmlEscaped(&out, title);
        try out.appendSlice("</h1>");
        // Session stats header (pi 1.9.1 #12762 computeStats): message counts,
        // token + cost totals that include compaction and branch-summary usage,
        // and the models used. collectStats re-parses the entries (const-safe).
        var stats = self.collectStats(alloc);
        defer stats.deinit(alloc);
        try out.appendSlice("<div style=\"margin:.5rem 0 1rem;padding:.6rem .9rem;background:#f1f5f9;border-radius:8px;font-size:13px\">");
        // Models.
        try out.appendSlice("<div><b>Models:</b> ");
        if (stats.models.len == 0) {
            try out.appendSlice("unknown");
        } else {
            for (stats.models, 0..) |mu, i| {
                if (i > 0) try out.appendSlice(", ");
                try appendHtmlEscaped(&out, mu.key);
            }
        }
        try out.appendSlice("</div>");
        // Messages (pi computeStats msgParts: only non-zero categories shown).
        var msg_parts = std.array_list.Managed([]const u8).init(alloc);
        defer msg_parts.deinit();
        if (stats.messages_user > 0) try msg_parts.append(try std.fmt.allocPrint(alloc, "{d} user", .{stats.messages_user}));
        if (stats.messages_assistant > 0) try msg_parts.append(try std.fmt.allocPrint(alloc, "{d} assistant", .{stats.messages_assistant}));
        if (stats.tool_results > 0) try msg_parts.append(try std.fmt.allocPrint(alloc, "{d} tool results", .{stats.tool_results}));
        if (stats.compactions > 0) try msg_parts.append(try std.fmt.allocPrint(alloc, "{d} compactions", .{stats.compactions}));
        if (stats.branch_summaries > 0) try msg_parts.append(try std.fmt.allocPrint(alloc, "{d} branch summaries", .{stats.branch_summaries}));
        try out.appendSlice("<div><b>Messages:</b> ");
        if (msg_parts.items.len == 0) {
            try out.appendSlice("0");
        } else {
            for (msg_parts.items, 0..) |s, i| {
                if (i > 0) try out.appendSlice(", ");
                try out.appendSlice(s);
                alloc.free(s);
            }
        }
        try out.appendSlice("</div>");
        // Tokens (pi: ↑in ↓out Rcache) + tool calls + cost.
        try out.appendSlice("<div><b>Tokens:</b> ");
        try appendFmt(&out, alloc, "\u{2191}{d} \u{2193}{d} R{d}", .{ stats.tokens_input, stats.tokens_output, stats.tokens_cached });
        try out.appendSlice(" &nbsp; <b>Tool Calls:</b> ");
        try appendFmt(&out, alloc, "{d}", .{stats.tool_calls});
        try out.appendSlice(" &nbsp; <b>Cost:</b> $");
        // cost_total is f64 dollars; format to 3 decimals (pi $X.XXX).
        const cents = @as(usize, @intFromFloat(std.math.round(stats.cost_total * 1000)));
        try appendFmt(&out, alloc, "{d}.{d:0>3}", .{ cents / 1000, cents % 1000 });
        try out.appendSlice("</div>");
        try out.appendSlice("</div>");
        const branch = try @constCast(self).branchMessages(alloc);
        defer branch.deinit(alloc);
        for (branch.messages) |m| {
            const cls = switch (m.role) {
                .user => "user",
                .assistant => "assistant",
                else => "tool",
            };
            const role = @tagName(m.role);
            try out.appendSlice("<div class=\"");
            try out.appendSlice(cls);
            try out.appendSlice("\"><div class=\"role\">");
            try appendHtmlEscaped(&out, role);
            try out.appendSlice("</div><pre>");
            // Concatenate text-ish blocks
            var first = true;
            for (m.blocks.items) |b| {
                switch (b) {
                    .text => |t| {
                        if (!first) try out.appendSlice("\n");
                        first = false;
                        try appendHtmlEscaped(&out, t);
                    },
                    .thinking => |t| {
                        if (!first) try out.appendSlice("\n");
                        first = false;
                        try out.appendSlice("[thinking] ");
                        try appendHtmlEscaped(&out, t);
                    },
                    .tool_call => |tc| {
                        if (!first) try out.appendSlice("\n");
                        first = false;
                        try out.appendSlice("[call ");
                        try appendHtmlEscaped(&out, tc.name);
                        try out.appendSlice("] ");
                        try appendHtmlEscaped(&out, tc.arguments);
                    },
                    .tool_result => |tr| {
                        if (!first) try out.appendSlice("\n");
                        first = false;
                        try out.appendSlice("[result ");
                        try appendHtmlEscaped(&out, tr.tool_name orelse "tool");
                        try out.appendSlice("] ");
                        try appendHtmlEscaped(&out, tr.content);
                    },
                    .image => |img| {
                        if (!first) try out.appendSlice("\n");
                        first = false;
                        try out.appendSlice("<img src=\"data:");
                        try appendHtmlEscaped(&out, img.mime);
                        try out.appendSlice(";base64,");
                        try out.appendSlice(img.data);
                        try out.appendSlice("\">");
                    },
                }
            }
            try out.appendSlice("</pre></div>\n");
        }
        try out.appendSlice("</body></html>\n");
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = out_path, .data = out.items }) catch return error.CannotWrite;
    }
};

/// Short one-line description of an entry for the /tree view.
fn treeSnippet(alloc: std.mem.Allocator, line: []const u8) ?[]u8 {
    const v = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return null;
    defer v.deinit();
    const o = switch (v.value) {
        .object => |obj| obj,
        else => return null,
    };
    const kind = switch (o.get("type") orelse return null) {
        .string => |s| s,
        else => "?",
    };
    if (std.mem.eql(u8, kind, "message")) {
        const mobj = switch (o.get("message") orelse return null) {
            .object => |obj| obj,
            else => return null,
        };
        const role = switch (mobj.get("role") orelse return null) {
            .string => |s| s,
            else => "?",
        };
        var text: []const u8 = "";
        if (mobj.get("content")) |cv| {
            switch (cv) {
                .string => |s| text = s,
                .array => |arr| {
                    for (arr.items) |item| {
                        const obj = switch (item) {
                            .object => |o2| o2,
                            else => continue,
                        };
                        const tv = obj.get("text") orelse continue;
                        const ts = switch (tv) {
                            .string => |s2| s2,
                            else => continue,
                        };
                        text = ts;
                        break;
                    }
                },
                else => {},
            }
        }
        var clip: [64]u8 = undefined;
        const one = std.fmt.bufPrint(&clip, "{s}", .{ if (text.len > 48) text[0..48] else text }) catch "";
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ role, one }) catch null;
    }
    return std.fmt.allocPrint(alloc, "{s}", .{kind}) catch null;
}

/// Escape a string for safe embedding in HTML.
fn appendHtmlEscaped(out: *std.array_list.Managed(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice("&amp;"),
            '<' => try out.appendSlice("&lt;"),
            '>' => try out.appendSlice("&gt;"),
            else => try out.append(c),
        }
    }
}

/// One project (working directory) and its sessions. The GUI sidebar lists
/// projects, each expandable to its session list (pi/Codex-style grouping).
pub const Project = struct {
    /// Real working directory (decoded from the session file headers — the
    /// directory-name encoding is lossy and cannot be reversed).
    cwd: []u8,
    /// basename(cwd) for display; null when cwd is empty (shouldn't happen).
    name: ?[]u8,
    sessions: []SessionInfo,
};

/// Free a list returned by `listProjects`.
pub fn freeProjects(alloc: std.mem.Allocator, list: []Project) void {
    for (list) |p| {
        alloc.free(p.cwd);
        if (p.name) |n| alloc.free(n);
        freeSessionInfos(alloc, p.sessions);
    }
    alloc.free(list);
}

/// Outcome of merging one legacy dir into its lossless target.
pub const MergeResult = struct {
    moved: u32 = 0,
    stayed: u32 = 0,

    /// Nothing was left behind in the source dir.
    pub fn complete(self: MergeResult) bool {
        return self.stayed == 0;
    }
};

/// Move every file from `src_dir` into `dst_dir` (both absolute), never
/// overwriting: a file whose name already exists in `dst_dir` is kept where
/// it is (counted as `stayed`). When nothing stayed the (now empty) source
/// dir is removed. Sub-directories are not touched — session dirs are flat
/// by construction, so anything else in there is foreign and left alone.
fn mergeDirInto(alloc: std.mem.Allocator, io: std.Io, src_dir: []const u8, dst_dir: []const u8) MergeResult {
    var r = MergeResult{};
    var sdir = std.Io.Dir.openDirAbsolute(io, src_dir, .{ .iterate = true }) catch {
        r.stayed = 1;
        return r;
    };
    var names = std.array_list.Managed([]u8).init(alloc);
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit();
    }
    {
        var it = sdir.iterateAssumeFirstIteration();
        while (true) {
            const e = it.next(io) catch break orelse break;
            // Only regular files move; keep the name (snapshot: renaming
            // while iterating the same dir is undefined on some platforms).
            if (e.kind != .file) {
                if (e.kind != .unknown) r.stayed += 1;
                continue;
            }
            const n = alloc.dupe(u8, e.name) catch {
                r.stayed += 1;
                continue;
            };
            names.append(n) catch {
                alloc.free(n);
                r.stayed += 1;
            };
        }
    }
    sdir.close(io);

    for (names.items) |n| {
        const target = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dst_dir, n }) catch {
            r.stayed += 1;
            continue;
        };
        defer alloc.free(target);
        const exists = if (std.Io.Dir.accessAbsolute(io, target, .{})) |_| true else |_| false;
        if (exists) {
            // Same session already lives in the target: never clobber it.
            r.stayed += 1;
            continue;
        }
        const src_path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ src_dir, n }) catch {
            r.stayed += 1;
            continue;
        };
        defer alloc.free(src_path);
        if (std.Io.Dir.renameAbsolute(src_path, target, io)) |_| {
            r.moved += 1;
        } else |_| {
            r.stayed += 1;
        }
    }

    // Only prune when nothing was left behind; a dir with foreign entries
    // or name collisions stays (and is re-reported by the caller).
    if (r.stayed == 0) {
        std.Io.Dir.deleteDirAbsolute(io, src_dir) catch {
            r.stayed += 1;
        };
    }
    return r;
}

/// One-time migration of legacy (lossy '-') session subdirectories to the
/// lossless percent-encoding. Called at startup, before any listing.
///
/// A directory is a migration candidate when its name (inside the `--`)
/// contains no '%' (already new encoding) AND contains '-' (old encoding
/// signature — the legacy scheme collapsed '/' to '-'). Candidate dirs
/// whose sessions agree on a single header cwd are renamed to the new
/// encoding; ambiguous dirs (mixed or missing cwds) are left untouched and
/// reported via `skipped`. Idempotent: new names of paths containing '/'
/// always contain '%', so a second pass finds nothing.
///
/// When the lossless target dir ALREADY exists (the common upgrade path:
/// a new-encoding binary ran before the migration, or the user bounced
/// between builds), the legacy dir is MERGED into it file by file instead of
/// being skipped: every file without a same-named counterpart in the target
/// is renamed over, a same-named one is left alone (same session — never
/// clobber), and the legacy dir is removed once it is empty. A non-empty
/// remainder (name collisions) keeps the dir and counts as skipped.
///
/// All failures are non-fatal: a dir that cannot be migrated keeps its old
/// name and is listed as-is.
pub fn migrateLegacyDirs(alloc: std.mem.Allocator, io: std.Io, sessions_dir: []const u8) !struct { migrated: u32, skipped: u32 } {
    var migrated: u32 = 0;
    var skipped: u32 = 0;
    var sdir = std.Io.Dir.openDirAbsolute(io, sessions_dir, .{ .iterate = true }) catch return .{ .migrated = migrated, .skipped = skipped };
    defer sdir.close(io);
    var it = sdir.iterateAssumeFirstIteration();
    while (true) {
        const e = it.next(io) catch break orelse break;
        if (e.kind != .directory) continue;
        if (e.name.len < 4 or e.name[0] != '-' or e.name[1] != '-' or !std.mem.endsWith(u8, e.name, "--")) continue;
        const inner = e.name[2 .. e.name.len - 2];
        // New encoding always contains '%' when it differs from legacy;
        // legacy names never contain '%'. Names without '-' are identical
        // under both schemes — nothing to do.
        if (std.mem.indexOfScalar(u8, inner, '%') != null) continue;
        if (std.mem.indexOfScalar(u8, inner, '-') == null) continue;
        const sub = std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions_dir, e.name }) catch continue;
        // Collect the set of distinct header cwds in this dir.
        var d1: ?[]u8 = null;
        var ambiguous = false;
        var sdir2 = std.Io.Dir.openDirAbsolute(io, sub, .{ .iterate = true }) catch {
            alloc.free(sub);
            continue;
        };
        var it2 = sdir2.iterateAssumeFirstIteration();
        while (true) {
            const f = it2.next(io) catch break orelse break;
            if (f.kind != .file) continue;
            const fpath = std.fmt.allocPrint(alloc, "{s}/{s}", .{ sub, f.name }) catch break;
            if (headerCwd(alloc, io, fpath)) |c| {
                if (d1 == null) {
                    d1 = c;
                } else if (!std.mem.eql(u8, d1.?, c)) {
                    ambiguous = true;
                    alloc.free(c);
                } else {
                    alloc.free(c);
                }
            }
            alloc.free(fpath);
            if (ambiguous) break;
        }
        sdir2.close(io);
        if (ambiguous or d1 == null) {
            skipped += 1;
            if (d1) |c| alloc.free(c);
            alloc.free(sub);
            continue;
        }
        const enc = Store.encodeCwd(alloc, d1.?) catch {
            alloc.free(d1.?);
            alloc.free(sub);
            continue;
        };
        const newname = std.fmt.allocPrint(alloc, "--{s}--", .{enc}) catch {
            alloc.free(enc);
            alloc.free(d1.?);
            alloc.free(sub);
            continue;
        };
        if (std.mem.eql(u8, newname, e.name)) {
            // Encodings coincide (e.g. a cwd with '-' but no '/'): nothing
            // to do, and this must not count as a skip on every startup.
            alloc.free(newname);
            alloc.free(enc);
            alloc.free(d1.?);
            alloc.free(sub);
            continue;
        }
        const dest = std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions_dir, newname }) catch {
            alloc.free(newname);
            alloc.free(enc);
            alloc.free(d1.?);
            alloc.free(sub);
            continue;
        };
        if (std.Io.Dir.accessAbsolute(io, dest, .{})) |_| {
            // Target already exists: both encodings were in use side by side
            // (observed: a pre-migration binary kept writing to the legacy
            // dir while a post-migration one wrote to the new dir). Merge
            // the legacy files into the target; never overwrite.
            const merged = mergeDirInto(alloc, io, sub, dest);
            if (merged.complete()) {
                // Nothing left behind: the legacy dir is gone (or empty).
                migrated += 1;
            } else if (merged.moved > 0) {
                // Partial merge (name collisions stayed): report it so the
                // standing warning surfaces, but it IS progress.
                migrated += 1;
                skipped += 1;
            } else {
                skipped += 1;
            }
        } else |_| {
            if (std.Io.Dir.renameAbsolute(sub, dest, io)) |_| {
                migrated += 1;
            } else |_| {
                skipped += 1;
            }
        }
        alloc.free(dest);
        alloc.free(newname);
        alloc.free(enc);
        alloc.free(d1.?);
        alloc.free(sub);
    }
    return .{ .migrated = migrated, .skipped = skipped };
}

/// List ALL projects under `sessions_dir` (every `--{enc}--` subdirectory),
/// each with its sessions newest-first. Projects whose sessions all lack a
/// readable header cwd are grouped under the raw encoded directory name so
/// nothing is silently dropped. Empty projects (no real sessions) are
/// omitted.
pub fn listProjects(alloc: std.mem.Allocator, io: std.Io, sessions_dir: []const u8) ![]Project {
    var out = std.array_list.Managed(Project).init(alloc);
    errdefer out.deinit();
    var sdir = std.Io.Dir.openDirAbsolute(io, sessions_dir, .{ .iterate = true }) catch return &.{};
    defer sdir.close(io);
    var it = sdir.iterateAssumeFirstIteration();
    while (true) {
        const e = it.next(io) catch break orelse break;
        if (e.kind != .directory) continue;
        if (e.name.len < 4 or e.name[0] != '-' or e.name[1] != '-') continue;
        if (!std.mem.endsWith(u8, e.name, "--")) continue;
        const sub = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions_dir, e.name });
        const sessions = try listSubdirSessions(alloc, io, sub);
        if (sessions.len == 0) {
            freeSessionInfos(alloc, sessions);
            alloc.free(sub);
            continue;
        }
        // Real cwd: first session file with a header cwd wins (all files in a
        // subdir share the cwd — Store.create encodes it into the path).
        var cwd: ?[]u8 = null;
        for (sessions) |info| {
            if (headerCwd(alloc, io, info.path)) |c| {
                cwd = c;
                break;
            }
        }
        const cwd_final = cwd orelse try alloc.dupe(u8, e.name);
        const base = std.fs.path.basename(cwd_final);
        const name = if (base.len > 0) try alloc.dupe(u8, base) else null;
        try out.append(.{ .cwd = cwd_final, .name = name, .sessions = sessions });
        alloc.free(sub);
    }
    // Most recently active project first (newest session mtime desc).
    std.mem.sort(Project, out.items, {}, struct {
        fn newestMs(p: Project) i64 {
            var m: i64 = 0;
            for (p.sessions) |s| {
                if (s.modified_ms > m) m = s.modified_ms;
            }
            return m;
        }
        fn gt(_: void, a: Project, b: Project) bool {
            return newestMs(a) > newestMs(b);
        }
    }.gt);
    return try out.toOwnedSlice();
}

/// Read the `cwd` field of a session file's header line (owned dupe, or null
/// when the file/header is unreadable or has no cwd — legacy files).
///
/// Only the FIRST line is needed, but session files grow to many MB, so we
/// must NOT readFileAlloc the whole thing. `.limited(N)` is a hard cap (it
/// returns StreamTooLong when the file EXCEEDS N), not a "read at most N" —
/// so we open the file and do a single bounded read of the leading chunk.
pub fn headerCwd(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    // Heap buffers: this runs on the GUI's per-connection thread, whose stack
    // is only 256 KB (server.zig). Two 64 KB stack arrays here (128 KB) plus
    // the listProjects loop + sort frame overflow that stack (observed as
    // KERN_PROTECTION_FAILURE in mem.sort when the settings page loads
    // list_projects). A header line is at most a few KB; 64 KB is generous.
    const rbuf = alloc.alloc(u8, 65536) catch return null;
    defer alloc.free(rbuf);
    var out = alloc.alloc(u8, 65536) catch return null;
    // Free on EVERY exit: errdefer only fires on error returns, and the
    // success path returns below — without this the 64 KB buffer leaked on
    // the success path too (SafeAllocator caught it in test_rpc_gui_sequence).
    defer alloc.free(out);
    var reader = file.reader(io, rbuf);
    const n = std.Io.Reader.readSliceShort(&reader.interface, out) catch return null;
    if (n == 0) return null;
    const data = out[0..n];
    const nl = std.mem.indexOfScalar(u8, data, '\n') orelse data.len;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, data[0..nl], .{}) catch return null;
    defer parsed.deinit();
    const o = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const v = o.get("cwd") orelse return null;
    return switch (v) {
        .string => |s| alloc.dupe(u8, s) catch return null,
        else => null,
    };
}

/// List sessions stored under `sessions_dir` for `cwd_abs`, newest first
/// (filename timestamp prefix sorts chronologically).
pub fn listForCwd(alloc: std.mem.Allocator, io: std.Io, sessions_dir: []const u8, cwd_abs: []const u8) ![]SessionInfo {
    const enc = try Store.encodeCwd(alloc, cwd_abs);
    defer alloc.free(enc);
    const sub = try std.fmt.allocPrint(alloc, "{s}/--{s}--", .{ sessions_dir, enc });
    defer alloc.free(sub);
    return listSubdirSessions(alloc, io, sub);
}

/// Shared body of listForCwd / listProjects: enumerate + parse one
/// `--{enc}--` subdirectory, newest first.
/// Per-file metadata cache keyed by path: full JSONL parses here cost
/// seconds on big histories (24k msgs / 51MB ≈ 2s) and list_sessions /
/// list_projects run on EVERY agent_start/settled. Entry: mtime+size as
/// the validity key — a session file only ever APPENDS, so an unchanged
/// (mtime,size) means the cached metadata is still exact. Entries for
/// files that vanished are dropped; the cache itself is process-lifetime.
const ListMetaCache = struct {
    mutex: std.Io.Mutex = .init,
    map: std.StringHashMapUnmanaged(Entry) = .empty,

    const Entry = struct {
        mtime_ms: i64,
        size: u64,
        id: []u8,
        name: ?[]u8,
        first_message: ?[]u8,
        msg_count: usize,
        has_conv: bool,

        fn dupeMeta(self: Entry, alloc: std.mem.Allocator) !struct { id: []u8, name: ?[]u8, first_message: ?[]u8, msg_count: usize, has_conv: bool } {
            return .{
                .id = try alloc.dupe(u8, self.id),
                .name = if (self.name) |n| try alloc.dupe(u8, n) else null,
                .first_message = if (self.first_message) |f| try alloc.dupe(u8, f) else null,
                .msg_count = self.msg_count,
                .has_conv = self.has_conv,
            };
        }
    };

    fn deinitEntry(map: *std.StringHashMapUnmanaged(Entry), alloc: std.mem.Allocator, e: *Entry, key: []const u8) void {
        _ = map;
        alloc.free(@constCast(key));
        alloc.free(e.id);
        if (e.name) |n| alloc.free(n);
        if (e.first_message) |f| alloc.free(f);
    }
};

var list_meta_cache = ListMetaCache{};

/// Test hook: the cache holds process-lifetime allocations, which a
/// checking allocator reports as leaks when the test binary exits. Test
/// fixtures call this in teardown (production code never does).
pub fn clearListMetaCacheForTests(alloc: std.mem.Allocator, io: std.Io) void {
    list_meta_cache.mutex.lock(io) catch return;
    var it = list_meta_cache.map.iterator();
    while (it.next()) |slot| {
        alloc.free(@constCast(slot.key_ptr.*));
        alloc.free(slot.value_ptr.id);
        if (slot.value_ptr.name) |n| alloc.free(n);
        if (slot.value_ptr.first_message) |f| alloc.free(f);
    }
    list_meta_cache.map.deinit(alloc);
    list_meta_cache.map = .empty;
    list_meta_cache.mutex.unlock(io);
}

pub fn listSubdirSessions(alloc: std.mem.Allocator, io: std.Io, sub: []const u8) ![]SessionInfo {
    var paths = std.array_list.Managed([]u8).init(alloc);
    defer {
        for (paths.items) |p| alloc.free(p);
        paths.deinit();
    }
    var sdir = std.Io.Dir.openDirAbsolute(io, sub, .{ .iterate = true }) catch return &.{};
    defer sdir.close(io);
    var it = sdir.iterateAssumeFirstIteration();
    while (true) {
        const e = it.next(io) catch break orelse break;
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".jsonl")) continue;
        const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ sub, e.name }) catch continue;
        paths.append(p) catch continue;
    }
    // Newest last in dir listing order is not guaranteed; sort by filename desc
    std.mem.sort([]u8, paths.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, std.fs.path.basename(a), std.fs.path.basename(b)) == .gt;
        }
    }.lt);

    var out = std.array_list.Managed(SessionInfo).init(alloc);
    errdefer out.deinit();
    for (paths.items) |p| {
        // Fast stat first: the cache lookup needs (mtime,size) and the
        // listing itself needs mtime, so pay the stat once either way.
        const st = std.Io.Dir.cwd().statFile(io, p, .{}) catch continue;
        const mtime_ms: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms));

        list_meta_cache.mutex.lock(io) catch continue;
        const hit = list_meta_cache.map.getEntry(p);
        if (hit != null and hit.?.value_ptr.mtime_ms == mtime_ms and hit.?.value_ptr.size == st.size) {
            const meta = hit.?.value_ptr.dupeMeta(alloc) catch {
                list_meta_cache.mutex.unlock(io);
                continue;
            };
            list_meta_cache.mutex.unlock(io);
            if (!meta.has_conv) {
                if (meta.name) |n| alloc.free(n);
                if (meta.first_message) |f| alloc.free(f);
                alloc.free(meta.id);
                continue;
            }
            try out.append(.{
                .path = try alloc.dupe(u8, p),
                .id = meta.id,
                .name = meta.name,
                .timestamp = try alloc.dupe(u8, std.fs.path.basename(p)),
                .msg_count = meta.msg_count,
                .first_message = meta.first_message,
                .modified_ms = mtime_ms,
            });
            continue;
        }
        list_meta_cache.mutex.unlock(io);

        // Cache miss (or file changed): full parse. Session files only ever
        // APPEND, so (mtime,size) is an exact validity key.
        const meta = parseSessionMeta(alloc, io, p) catch continue;
        if (!meta.has_conv) {
            var m = meta;
            m.free(alloc);
            continue;
        }
        // Store the parsed copy in the cache (meta's strings move in), then
        // re-dupe for the returned list so the cache keeps its own copy.
        list_meta_cache.mutex.lock(io) catch {};
        if (list_meta_cache.map.fetchRemove(p)) |kv| {
            alloc.free(@constCast(kv.key));
            alloc.free(kv.value.id);
            if (kv.value.name) |n| alloc.free(n);
            if (kv.value.first_message) |f| alloc.free(f);
        }
        list_meta_cache.map.put(alloc, try alloc.dupe(u8, p), .{
            .mtime_ms = mtime_ms,
            .size = st.size,
            .id = meta.id,
            .name = meta.name,
            .first_message = meta.first_message,
            .msg_count = meta.msg_count,
            .has_conv = meta.has_conv,
        }) catch {
            // Cache insert failed (OOM): still serve this request.
            list_meta_cache.mutex.unlock(io);
            try out.append(.{
                .path = try alloc.dupe(u8, p),
                .id = meta.id,
                .name = meta.name,
                .timestamp = try alloc.dupe(u8, std.fs.path.basename(p)),
                .msg_count = meta.msg_count,
                .first_message = meta.first_message,
                .modified_ms = mtime_ms,
            });
            continue;
        };
        list_meta_cache.mutex.unlock(io);
        try out.append(.{
            .path = try alloc.dupe(u8, p),
            .id = try alloc.dupe(u8, meta.id),
            .name = if (meta.name) |n| try alloc.dupe(u8, n) else null,
            .timestamp = try alloc.dupe(u8, std.fs.path.basename(p)),
            .msg_count = meta.msg_count,
            .first_message = if (meta.first_message) |f| try alloc.dupe(u8, f) else null,
            .modified_ms = mtime_ms,
        });
        // meta's strings now belong to the CACHE (moved in via put) — do NOT
        // free them here; the OOM branch above is the only path that keeps
        // ownership.
    }
    // NO global sweep: listSubdirSessions sees ONE subdir, and wiping entries
    // for other projects here invalidated the whole cache on EVERY call —
    // listProjects (78 dirs) re-parsed all 361MB every time, forever. Stale
    // entries are harmless (a vanished file is simply never looked up; its
    // memory is bounded by the number of sessions ever created) and
    // clearListMetaCacheForTests releases everything at teardown.
    return out.toOwnedSlice();
}

/// One session file's metadata from a full parse (the LISTING shape, not a
/// Store: no entry tree, no per-message blocks beyond what the picker needs).
const ParsedMeta = struct {
    id: []u8,
    name: ?[]u8,
    first_message: ?[]u8,
    msg_count: usize,
    has_conv: bool,

    fn free(self: *ParsedMeta, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        if (self.name) |n| alloc.free(n);
        if (self.first_message) |f| alloc.free(f);
    }
};

fn parseSessionMeta(alloc: std.mem.Allocator, io: std.Io, p: []const u8) !ParsedMeta {
    // Full file, unbounded: long sessions grow past any fixed stack
    // buffer, and the old 64KB read silently DROPPED those files from
    // the listing (catch continue) — the picker and -c both lost them.
    const data = std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .unlimited) catch return error.CannotRead;
    defer alloc.free(data);
    // header = first line; name = last session_info with name
    var id: []u8 = "";
    var name: ?[]u8 = null;
    var count: usize = 0;
    var first_message: ?[]u8 = null;
    // pi _persist lazy gate: a session file only exists once a real
    // user/assistant message was written. Legacy eager-create junk
    // (header-only files) is invisible to listings, resume and -c.
    var has_conv = false;
        var lines = std.mem.splitScalar(u8, data, '\n');
        var first = true;
        while (lines.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \r");
            if (line.len == 0) continue;
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch continue;
            defer parsed.deinit();
            const o = switch (parsed.value) {
                .object => |o| o,
                else => continue,
            };
            const t = if (o.get("type")) |tv| switch (tv) {
                .string => |s| s,
                else => "",
            } else "";
            if (first and std.mem.eql(u8, t, "session")) {
                first = false;
                if (o.get("id")) |iv| switch (iv) {
                    .string => |s| id = try alloc.dupe(u8, s),
                    else => {},
                };
                continue;
            }
            first = false;
            if (std.mem.eql(u8, t, "message")) {
                count += 1;
                const mv = o.get("message") orelse continue;
                const mo = switch (mv) {
                    .object => |x| x,
                    else => continue,
                };
                var role: []const u8 = "";
                if (mo.get("role")) |rv| {
                    role = switch (rv) {
                        .string => |s| s,
                        else => "",
                    };
                }
                const is_user = std.mem.eql(u8, role, "user");
                // pi _hasConversation: only user/assistant messages make a
                // session real; tool-message-only files are not listed.
                if (is_user or std.mem.eql(u8, role, "assistant")) has_conv = true;
                // First USER message text (pi session selector preview).
                if (first_message == null and is_user) {
                    const cv = mo.get("content") orelse continue;
                    switch (cv) {
                        .string => |x| first_message = userPreview(alloc, x),
                        .array => |arr| {
                            for (arr.items) |blk| {
                                switch (blk) {
                                    .object => |bo| {
                                        const bt = bo.get("type") orelse continue;
                                        const bt_s = switch (bt) {
                                            .string => |x| x,
                                            else => continue,
                                        };
                                        if (!std.mem.eql(u8, bt_s, "text")) continue;
                                        const txt = bo.get("text") orelse continue;
                                        switch (txt) {
                                            .string => |x| first_message = userPreview(alloc, x),
                                            else => {},
                                        }
                                        break;
                                    },
                                    else => {},
                                }
                            }
                        },
                        else => {},
                    }
                }
            }
            if (std.mem.eql(u8, t, "session_info")) {
                if (o.get("name")) |nv| switch (nv) {
                    .string => |s| {
                        if (name) |n| alloc.free(n);
                        name = try alloc.dupe(u8, s);
                    },
                    else => {},
                };
            }
        }
    // Header-only / tool-only files: not sessions (pi never creates
    // them; our legacy eager-create era left them behind).
    return .{
        .id = id,
        .name = name,
        .first_message = first_message,
        .msg_count = count,
        .has_conv = has_conv,
    };
}

/// Preview of a user message for the session list: a `/skill:name` submit
/// is persisted as the full `<skill name="..." location="...">SKILL.md
/// body</skill>\n\n<args>` block (pi _expandSkillCommand), and a raw 200-char
/// slice of that XML is useless.  Collapse it: trailing args become the
/// preview (the real user intent); a bare invocation shows `skill: <name>`.
/// Non-skill text falls back to the plain preview.
fn userPreview(alloc: std.mem.Allocator, text: []const u8) ?[]u8 {
    if (skillPreview(alloc, text)) |sp| return sp;
    return sanitizePreview(alloc, text);
}

/// Match the pi skill-expansion shape and return the collapsed preview, or
/// null when the text is not a skill block (caller falls back).
fn skillPreview(alloc: std.mem.Allocator, text: []const u8) ?[]u8 {
    if (!std.mem.startsWith(u8, text, "<skill ")) return null;
    const tag = std.mem.indexOf(u8, text, "name=\"") orelse return null;
    const after = text[tag + "name=\"".len..];
    const name_end = std.mem.indexOfScalar(u8, after, '"') orelse return null;
    const name = after[0..name_end];
    // pi expansion ends with "\n</skill>", optionally followed by "\n\n<args>".
    const close = std.mem.indexOf(u8, text, "</skill>") orelse return null;
    const args = std.mem.trim(u8, text[close + "</skill>".len..], " \t\r\n");
    if (args.len > 0) return sanitizePreview(alloc, args);
    return std.fmt.allocPrint(alloc, "skill: {s}", .{name}) catch null;
}

/// Trim control characters and cap the preview length (pi selector).
fn sanitizePreview(alloc: std.mem.Allocator, text: []const u8) ?[]u8 {
    var tmp = std.array_list.Managed(u8).init(alloc);
    for (text) |c| {
        if (c >= 0x20 and c != 0x7f) tmp.append(c) catch break;
        if (tmp.items.len >= 200) break;
    }
    const trimmed = std.mem.trim(u8, tmp.items, " \t");
    if (trimmed.len == 0) {
        tmp.deinit();
        return null;
    }
    // Trimmed may alias tmp's buffer; dupe the trimmed range and free.
    const out = alloc.dupe(u8, trimmed) catch {
        tmp.deinit();
        return null;
    };
    tmp.deinit();
    return out;
}

fn intFromJson(v: std.json.Value) u64 {
    return switch (v) {
        .integer => |n| @intCast(@max(0, n)),
        .float => |f| @intFromFloat(@max(0, f)),
        else => 0,
    };
}

fn floatFromJson(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => 0,
    };
}

/// File mtime in ms epoch (0 when unavailable).
fn statFileMtime(io: std.Io, path: []const u8) i64 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    return @intCast(@divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms));
}

/// Find a session by partial/full id across all dirs under sessions_dir.
pub fn findById(alloc: std.mem.Allocator, io: std.Io, sessions_dir: []const u8, id_ref: []const u8) ?[]u8 {
    var dirs = std.array_list.Managed([]u8).init(alloc);
    defer {
        for (dirs.items) |d| alloc.free(d);
        dirs.deinit();
    }
    var sdir = std.Io.Dir.openDirAbsolute(io, sessions_dir, .{ .iterate = true }) catch return null;
    defer sdir.close(io);
    var it = sdir.iterateAssumeFirstIteration();
    while (true) {
        const e = it.next(io) catch break orelse break;
        if (e.kind != .directory) continue;
        const p = std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions_dir, e.name }) catch continue;
        dirs.append(p) catch continue;
    }
    for (dirs.items) |d| {
        var fdir = std.Io.Dir.openDirAbsolute(io, d, .{ .iterate = true }) catch continue;
        defer fdir.close(io);
        var fit = fdir.iterateAssumeFirstIteration();
        while (true) {
            const fe = fit.next(io) catch break orelse break;
            if (fe.kind != .file or !std.mem.endsWith(u8, fe.name, ".jsonl")) continue;
            // filename: <ts>_<uuid>.jsonl → uuid part
            const base = fe.name[0 .. fe.name.len - 6];
            const underscore = std.mem.lastIndexOfScalar(u8, base, '_') orelse continue;
            const uuid = base[underscore + 1 ..];
            if (std.mem.indexOf(u8, uuid, id_ref) == null) continue;
            return std.fmt.allocPrint(alloc, "{s}/{s}", .{ d, fe.name }) catch null;
        }
    }
    return null;
}

/// One synthetic user message per summary text (pi convertToLlm).
fn pushSummaryMsg(out: *std.array_list.Managed(msg.Message), ids: *std.array_list.Managed(?[]const u8), alloc: std.mem.Allocator, entry_id: ?[]const u8, text: []const u8) !void {
    var sm = msg.Message.init(alloc);
    errdefer sm.deinit();
    sm.role = .user;
    const owned = try alloc.dupe(u8, text);
    errdefer alloc.free(owned);
    try sm.blocks.append(.{ .text = owned });
    try out.append(sm);
    try ids.append(entry_id);
}

/// Append one leaf-path entry (message or branch_summary; other kinds
/// skipped) to the branch context.
fn pushEntryMsg(out: *std.array_list.Managed(msg.Message), ids: *std.array_list.Managed(?[]const u8), alloc: std.mem.Allocator, e: EntryRef) !void {
    if (e.kind == .branch_summary) {
        if (jsonStringField(alloc, e.line, "summary")) |bs| {
            defer alloc.free(bs);
            const wrapped = std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ compact.BRANCH_SUMMARY_PREFIX, bs, compact.BRANCH_SUMMARY_SUFFIX }) catch return;
            defer alloc.free(wrapped);
            return pushSummaryMsg(out, ids, alloc, e.id, wrapped);
        }
        return;
    }
    if (e.kind != .message) return;
    if (Store.parseMessageEntry(alloc, e.line)) |m| {
        try out.append(m);
        try ids.append(e.id);
    }
}

test "writeJsonStr escapes invalid UTF-8 instead of emitting it" {
    const alloc = std.testing.allocator;
    // The observed corruption: `file` output with Mach-O magic (CF FA ED FE)
    // landed in the session JSONL raw and the whole line failed to parse on
    // reload. Every byte of that output must be sanitized to valid UTF-8.
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    try writeJsonStr(&out, "before\xcf\xfa\xed\xfe\xff\x80after\n\x01\"q\"");
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.items));
    // The line must round-trip through a JSON parser.
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("before\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}\u{fffd}after\n\u{01}\"q\"", parsed.value.string);
}

test "writeJsonStr passes valid UTF-8 through byte-identical" {
    const alloc = std.testing.allocator;
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    try writeJsonStr(&out, "中文 emoji 🎉 \"quote\" \\ back");
    try std.testing.expectEqualStrings("\"中文 emoji 🎉 \\\"quote\\\" \\\\ back\"", out.items);
}

test "sanitizeUtf8 keeps valid sequences intact" {
    const alloc = std.testing.allocator;
    const clean = try sanitizeUtf8(alloc, "ab\xc3\xa9\xf0\x9f\x8e\x89");
    defer alloc.free(clean);
    try std.testing.expectEqualStrings("abé🎉", clean);
}

