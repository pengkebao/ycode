//! Theme system for the TUI, aligned with pi 1.5.0's JSON themes.
//!
//! pi ships built-in themes as JSON (modes/interactive/theme/{dark,light}.json)
//! and lets users drop custom themes in `~/.ycode/themes/*.json`. Each theme
//! names 53 color tokens whose values are one of:
//!   - ""            terminal default
//!   - "#RGB"/"#RRGGBB"   sRGB hex
//!   - "okhsl(h s% l%)"   OKHSL (gamut-relative saturation)
//!   - "oklch(l c h)"     OKLCH
//!   - 0-255 (int)   256-color palette index
//!   - "varName"       a reference into the theme's `vars` map
//!
//! We resolve every token to a concrete value at load time (var references and
//! the 5 fallback tokens) and expose pre-computed sRGB so the hot render path
//! never re-parses. Color conversion lives in oklab.zig (a byte-exact port of
//! pi-tui's oklab.js).

const std = @import("std");
const oklab = @import("oklab.zig");

/// One of the 53 pi theme tokens (order matches THEME_TOKENS).
pub const Token = enum {
    accent,
    border,
    borderAccent,
    borderMuted,
    success,
    @"error",
    warning,
    muted,
    dim,
    text,
    thinkingText,
    scrollbarTrack,
    scrollbarThumb,
    selectedBg,
    searchMatchBg,
    searchMatchText,
    userMessageBg,
    userMessageText,
    customMessageBg,
    customMessageText,
    customMessageLabel,
    toolPendingBg,
    toolSuccessBg,
    toolErrorBg,
    toolTitle,
    toolOutput,
    mdHeading,
    mdLink,
    mdLinkUrl,
    mdCode,
    mdCodeBlock,
    mdCodeBlockBorder,
    mdQuote,
    mdQuoteBorder,
    mdHr,
    mdListBullet,
    toolDiffAdded,
    toolDiffRemoved,
    toolDiffContext,
    syntaxComment,
    syntaxKeyword,
    syntaxFunction,
    syntaxVariable,
    syntaxString,
    syntaxNumber,
    syntaxType,
    syntaxOperator,
    syntaxPunctuation,
    thinkingOff,
    thinkingMinimal,
    thinkingLow,
    thinkingMedium,
    thinkingHigh,
    thinkingXhigh,
    thinkingMax,
    bashMode,

    pub fn fromStr(s: []const u8) ?Token {
        const names = @typeInfo(Token).@"enum".field_names;
        var i: usize = 0;
        while (i < names.len) : (i += 1) {
            if (std.mem.eql(u8, names[i], s)) return @enumFromInt(i);
        }
        return null;
    }
};

/// A resolved theme color value.
pub const Value = union(enum) {
    terminal: void,
    rgb: oklab.Rgb,
    indexed: u8,
};

/// A fully-resolved theme: every token mapped to a concrete color.
pub const Theme = struct {
    name: []const u8,
    values: [@typeInfo(Token).@"enum".field_names.len]Value,
    /// "dark" or "light" — used by the GUI to derive tokens pi does not
    /// define (e.g. the page background). Defaults to dark so a custom
    /// theme without the key still gets a sane background.
    appearance: []const u8 = "dark",

    pub fn get(self: *const Theme, t: Token) Value {
        return self.values[@intFromEnum(t)];
    }

    /// Foreground SGR prefix, e.g. "\x1b[38;2;r;g;bm". Terminal default returns
    /// "\x1b[39m". Built with manual digit assembly (no std.fmt) so it is cheap
    /// at comptime (used to seed the global SgrSet).
    pub fn fgSgr(self: *const Theme, t: Token, buf: *[48]u8) []const u8 {
        return sgrPrefix(buf, 38, self.get(t));
    }

    /// Background SGR prefix, e.g. "\x1b[48;2;r;g;bm".
    pub fn bgSgr(self: *const Theme, t: Token, buf: *[48]u8) []const u8 {
        return sgrPrefix(buf, 48, self.get(t));
    }

    pub const RESET = "\x1b[0m";

    /// Serialize the theme for the GUI: `{"name":..., "appearance":...,
    /// "tokens":{...}}`. Only tokens that resolve to a concrete colour are
    /// emitted; the rest are omitted so the frontend keeps its CSS defaults.
    /// `bg` is derived from `appearance` (dark → #0f1113, light → #f5f5f5).
    pub fn guiJson(self: *const Theme, alloc: std.mem.Allocator) ![]u8 {
        var o = std.array_list.Managed(u8).init(alloc);
        errdefer o.deinit();
        try o.appendSlice("{\"name\":");
        try jsonEscape(&o, self.name);
        try o.appendSlice(",\"appearance\":");
        try o.appendSlice(if (std.mem.eql(u8, self.appearance, "light")) "\"light\"" else "\"dark\"");
        try o.appendSlice(",\"tokens\":{");
        var first = true;
        for (guiTokenKeys) |pair| {
            const v = self.get(pair.tok);
            if (!hasCssColor(v)) continue;
            if (!first) try o.append(',');
            first = false;
            try o.appendSlice("\"");
            try o.appendSlice(pair.key);
            try o.appendSlice("\":\"");
            _ = try appendCssColor(&o, v);
            try o.append('"');
        }
        // bg: derived from appearance (pi has no page-background token).
        if (!first) try o.append(',');
        const bgc = if (std.mem.eql(u8, self.appearance, "light")) "#f5f5f5" else "#0f1113";
        try o.appendSlice("\"bg\":\"");
        try o.appendSlice(bgc);
        try o.appendSlice("\"}}");
        return o.toOwnedSlice();
    }
};

/// Append a decimal value (0-255) to buf at position `pos`, returning the new
/// length. Manual digit assembly (comptime-cheap, no std.fmt).
fn appendDec(buf: []u8, start: usize, val: u8) usize {
    var pos = start;
    var v = val;
    if (v >= 100) {
        buf[pos] = v / 100 + '0';
        pos += 1;
        v = v % 100;
        buf[pos] = v / 10 + '0';
        pos += 1;
        v = v % 10;
    } else if (v >= 10) {
        buf[pos] = v / 10 + '0';
        pos += 1;
        v = v % 10;
    }
    buf[pos] = v + '0';
    return pos + 1;
}

/// Build an SGR color prefix into `buf` for `mode` (38 = foreground, 48 =
/// background) and a resolved color value. Returns the written slice.
fn sgrPrefix(buf: *[48]u8, mode: u8, v: Value) []const u8 {
    var s: [48]u8 = undefined;
    var n: usize = 0;
    s[n] = 0x1b;
    n += 1;
    s[n] = '[';
    n += 1;
    switch (v) {
        .terminal => {
            // default fg = 39, default bg = 49
            s[n] = @as(u8, mode + 1) + '0';
            n += 1;
            s[n] = 'm';
            n += 1;
        },
        .indexed => |i| {
            n = appendDec(s[0..], n, mode);
            s[n] = ';';
            n += 1;
            s[n] = '5';
            n += 1;
            s[n] = ';';
            n += 1;
            n = appendDec(s[0..], n, @intCast(i));
            s[n] = 'm';
            n += 1;
        },
        .rgb => |c| {
            n = appendDec(s[0..], n, mode);
            s[n] = ';';
            n += 1;
            s[n] = '2';
            n += 1;
            s[n] = ';';
            n += 1;
            n = appendDec(s[0..], n, c.r);
            s[n] = ';';
            n += 1;
            n = appendDec(s[0..], n, c.g);
            s[n] = ';';
            n += 1;
            n = appendDec(s[0..], n, c.b);
            s[n] = 'm';
            n += 1;
        },
    }
    @memcpy(buf[0..n], s[0..n]);
    return buf[0..n];
}

// ---------------------------------------------------------------------------
// Color value parsing (a single scalar: "" / hex / okhsl / oklch / int)
// ---------------------------------------------------------------------------

/// Parse one concrete color scalar (not a var reference). Returns null on a
/// malformed value.
pub fn parseScalar(s: []const u8) ?Value {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (t.len == 0) return .{ .terminal = {} };
    if (t[0] == '#') return parseHex(t) orelse return null;
    if (std.mem.startsWith(u8, t, "okhsl(") or std.mem.startsWith(u8, t, "oklch(")) {
        return parseOklab(t) orelse return null;
    }
    if (std.ascii.isDigit(t[0])) {
        const n = std.fmt.parseInt(u16, t, 10) catch return null;
        if (n > 255) return null;
        return .{ .indexed = @intCast(n) };
    }
    return null;
}

fn parseHex(s: []const u8) ?Value {
    const h = s[1..];
    var r: u8 = 0;
    var g: u8 = 0;
    var b: u8 = 0;
    if (h.len == 3) {
        r = hexNibble(h[0]) orelse return null;
        g = hexNibble(h[1]) orelse return null;
        b = hexNibble(h[2]) orelse return null;
        r = @as(u8, @intCast(r * 17));
        g = @as(u8, @intCast(g * 17));
        b = @as(u8, @intCast(b * 17));
    } else if (h.len == 6) {
        r = hexByte(h[0..2]) orelse return null;
        g = hexByte(h[2..4]) orelse return null;
        b = hexByte(h[4..6]) orelse return null;
    } else return null;
    return .{ .rgb = .{ .r = r, .g = g, .b = b } };
}

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn hexByte(s: []const u8) ?u8 {
    const hi = hexNibble(s[0]) orelse return null;
    const lo = hexNibble(s[1]) orelse return null;
    return @as(u8, @intCast(hi * 16 + lo));
}

/// Parse "okhsl(h s% l%)" or "oklch(l% c h)". Percent on s/l is optional.
fn parseOklab(s: []const u8) ?Value {
    // Find the opening paren and closing paren.
    const open = std.mem.indexOfScalar(u8, s, '(') orelse return null;
    const close = std.mem.lastIndexOf(u8, s, ")") orelse return null;
    if (close <= open) return null;
    const inner = s[open + 1 .. close];
    const nums = splitWhitespace(inner);
    if (std.mem.startsWith(u8, s, "okhsl(")) {
        if (nums.count != 3) return null;
        const h = parseNum(nums.fields[0]) orelse return null;
        const sat = parsePct(nums.fields[1]) orelse return null;
        const lit = parsePct(nums.fields[2]) orelse return null;
        return .{ .rgb = oklab.okhslToRgb(h, sat, lit) };
    } else {
        if (nums.count != 3) return null;
        const l = parsePct(nums.fields[0]) orelse return null;
        const c = parseNum(nums.fields[1]) orelse return null;
        const h = parseNum(nums.fields[2]) orelse return null;
        return .{ .rgb = oklab.oklchToRgb(l, c, h) };
    }
}

/// Split `s` on spaces/tabs into at most 4 fields. Returns the array and
/// count; the caller owns the storage (the fields alias `s`).
pub const SplitResult = struct {
    fields: [4][]const u8,
    count: usize,
};

fn splitWhitespace(s: []const u8) SplitResult {
    var out: [4][]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
        if (i >= s.len) break;
        const start = i;
        while (i < s.len and s[i] != ' ' and s[i] != '\t') i += 1;
        if (n < 4) out[n] = s[start..i];
        n += 1;
    }
    return .{ .fields = out, .count = n };
}

fn parseNum(s: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, s) catch null;
}

fn parsePct(s: []const u8) ?f64 {
    const is_pct = s.len > 0 and s[s.len - 1] == '%';
    const t = if (is_pct) s[0 .. s.len - 1] else s;
    const v = std.fmt.parseFloat(f64, t) catch return null;
    return if (is_pct) v / 100.0 else v;
}

// ---------------------------------------------------------------------------
// Theme resolution: vars + fallbacks
// ---------------------------------------------------------------------------

/// A var map entry (name → scalar string). Bounded by a simple open array.
const VarMap = std.StringHashMapUnmanaged([]const u8);

/// Bounded stack of var names on the current resolution path (cycle guard).
const VarStack = struct {
    items: [16][]const u8 = undefined,
    len: usize = 0,

    fn contains(self: *const VarStack, v: []const u8) bool {
        for (self.items[0..self.len]) |x| {
            if (std.mem.eql(u8, x, v)) return true;
        }
        return false;
    }

    fn push(self: *VarStack, v: []const u8) void {
        if (self.len < 16) self.items[self.len] = v;
        self.len += 1;
    }

    fn pop(self: *VarStack) void {
        self.len -= 1;
    }
};

/// Resolve a possibly-var-referencing value against `vars`, with cycle
/// detection. Returns null on a missing var, cycle, or bad scalar.
fn resolveVar(value: []const u8, vars: *const VarMap, visited: *VarStack) ?Value {
    const t = std.mem.trim(u8, value, " \t\r\n");
    if (t.len == 0 or t[0] == '#' or std.mem.startsWith(u8, t, "okhsl(") or std.mem.startsWith(u8, t, "oklch(") or std.ascii.isDigit(t[0])) {
        return parseScalar(t);
    }
    if (visited.contains(t)) return null; // cycle
    visited.push(t);
    const target = vars.get(t) orelse return null;
    const r = resolveVar(target, vars, visited);
    visited.pop();
    return r;
}

/// The 5 tokens with a fallback to another token (pi THEME_TOKENS `fallback`).
const FALLBACKS: []const struct { token: Token, to: Token } = &.{
    .{ .token = .scrollbarTrack, .to = .muted },
    .{ .token = .scrollbarThumb, .to = .text },
    .{ .token = .searchMatchBg, .to = .selectedBg },
    .{ .token = .searchMatchText, .to = .text },
    .{ .token = .thinkingMax, .to = .thinkingXhigh },
};

/// Apply fallback tokens: any token left unset (null) copies its fallback's
/// resolved value.
fn applyFallbacks(values: *[@typeInfo(Token).@"enum".field_names.len]Value, set: *[@typeInfo(Token).@"enum".field_names.len]bool) void {
    for (FALLBACKS) |f| {
        const ti = @intFromEnum(f.token);
        const fi = @intFromEnum(f.to);
        if (!set[ti] and set[fi]) {
            values[ti] = values[fi];
            set[ti] = true;
        }
    }
}

/// Build a Theme from a parsed JSON object. `alloc` owns `name` and (for
/// custom themes) nothing else — values are value-typed. Returns null with an
/// error set when required tokens are missing or unparseable.
pub fn fromJson(alloc: std.mem.Allocator, json: std.json.Value) !*Theme {
    const obj = switch (json) {
        .object => |o| o,
        else => return error.ThemeInvalid,
    };

    const name_v = obj.get("name") orelse return error.ThemeInvalid;
    const name = switch (name_v) {
        .string => |s| s,
        else => return error.ThemeInvalid,
    };
    if (std.mem.indexOfScalar(u8, name, '/') != null) return error.ThemeInvalid;

    // vars
    var vars: VarMap = .{};
    var vars_done = false;
    defer {
        if (!vars_done) vars.deinit(alloc);
    }
    if (obj.get("vars")) |v| {
        const vmap = switch (v) {
            .object => |o| o,
            else => return error.ThemeInvalid,
        };
        for (vmap.keys()) |k| {
            const val = switch (vmap.get(k).?) {
                .string => |s| s,
                else => return error.ThemeInvalid,
            };
            vars.put(alloc, k, val) catch return error.OutOfMemory;
        }
    }

    const colors = obj.get("colors") orelse return error.ThemeInvalid;
    const cmap = switch (colors) {
        .object => |o| o,
        else => return error.ThemeInvalid,
    };

    var values: [@typeInfo(Token).@"enum".field_names.len]Value = undefined;
    var set: [@typeInfo(Token).@"enum".field_names.len]bool = undefined;
    @memset(&set, false);
    var visited = VarStack{};

    for (cmap.keys()) |k| {
        const tok = Token.fromStr(k) orelse continue; // unknown token: ignore
        const raw = switch (cmap.get(k).?) {
            .string => |s| s,
            .integer => |n| blk: {
                var tb: [8]u8 = undefined;
                break :blk std.fmt.bufPrint(&tb, "{d}", .{n}) catch return error.ThemeInvalid;
            },
            else => return error.ThemeInvalid,
        };
        const val = resolveVar(raw, &vars, &visited) orelse return error.ThemeInvalid;
        values[@intFromEnum(tok)] = val;
        set[@intFromEnum(tok)] = true;
    }
    vars.deinit(alloc);
    vars_done = true;

    // A theme must define at least `text`; missing tokens fall back or stay
    // terminal-default.
    if (!set[@intFromEnum(Token.text)]) return error.ThemeInvalid;
    applyFallbacks(&values, &set);
    for (0..@typeInfo(Token).@"enum".field_names.len) |i| {
        if (!set[i]) values[i] = .{ .terminal = {} };
    }

    const owned_name = try alloc.dupe(u8, name);
    var appearance: []const u8 = "dark";
    if (obj.get("appearance")) |a| {
        switch (a) {
            .string => |s| appearance = s,
            else => {},
        }
    }
    const owned_appearance = try alloc.dupe(u8, appearance);
    const t = try alloc.create(Theme);
    t.* = .{ .name = owned_name, .values = values, .appearance = owned_appearance };
    return t;
}

pub fn deinit(self: *Theme, alloc: std.mem.Allocator) void {
    alloc.free(self.name);
    // Only heap-allocated (fromJson) themes are deinit'd; the builtin consts
    // are global and never freed. fromJson always dupes `appearance`, so it
    // is always owned here.
    alloc.free(self.appearance);
    alloc.destroy(self);
}

/// The 10 tokens the GUI maps onto CSS variables, in (token, css-key) order.
/// The GUI derives `bg` from `appearance` (pi has no page-background token),
/// so it is NOT in this list — see `guiTokens` below.
const guiTokenKeys = [_]struct { tok: Token, key: []const u8 } {
    .{ .tok = .accent, .key = "accent" },
    .{ .tok = .text, .key = "text" },
    .{ .tok = .userMessageBg, .key = "userMessageBg" },
    .{ .tok = .border, .key = "border" },
    .{ .tok = .success, .key = "success" },
    .{ .tok = .@"error", .key = "error" },
    .{ .tok = .warning, .key = "warning" },
    .{ .tok = .muted, .key = "muted" },
    .{ .tok = .dim, .key = "dim" },
};

/// The standard 16 ANSI colours, as CSS hex — used when a theme value is
/// `.indexed` (a 0-255 palette index in the low-16 range).
const ansi16 = [_][]const u8{
    "#000000", "#cd3131", "#0dbc79", "#e5e510",
    "#2472c8", "#bc3fbc", "#11a8cd", "#e5e5e5",
    "#666666", "#f14c4c", "#23d18b", "#f5f543",
    "#3b8eea", "#d670d6", "#29b8db", "#ffffff",
};

/// True when the value resolves to a concrete CSS colour (rgb or a low-16
/// palette index). `.terminal` and high indices have no CSS equivalent and
/// are omitted so the GUI keeps its default.
fn hasCssColor(v: Value) bool {
    return switch (v) {
        .rgb => true,
        .indexed => |i| i < 16,
        .terminal => false,
    };
}

/// Append a colour value to `o` as a CSS string. Call only after
/// `hasCssColor(v)` is true.
fn appendCssColor(o: *std.array_list.Managed(u8), v: Value) !bool {
    return switch (v) {
        .rgb => |c| {
            var buf: [8]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ c.r, c.g, c.b }) catch return false;
            try o.appendSlice(s);
            return true;
        },
        .indexed => |i| {
            if (i < 16) {
                try o.appendSlice(ansi16[i]);
                return true;
            }
            return false;
        },
        .terminal => return false,
    };
}

/// Minimal JSON string escaper (quotes, backslash, control chars).
fn jsonEscape(o: *std.array_list.Managed(u8), s: []const u8) !void {
    try o.append('"');
    for (s) |c| {
        switch (c) {
            '"' => try o.appendSlice("\\\""),
            '\\' => try o.appendSlice("\\\\"),
            '\n' => try o.appendSlice("\\n"),
            '\r' => try o.appendSlice("\\r"),
            '\t' => try o.appendSlice("\\t"),
            else => {
                if (c < 0x20) {
                    var buf: [8]u8 = undefined;
                    const e = std.fmt.bufPrint(&buf, "\\u{X:0>4}", .{c}) catch break;
                    try o.appendSlice(e);
                } else {
                    try o.append(c);
                }
            },
        }
    }
    try o.append('"');
}

// ---------------------------------------------------------------------------
// Built-in themes (dark + light), resolved comptime from the same token
// values pi ships. Kept in sync with pi 1.5.0's theme JSON.
// ---------------------------------------------------------------------------

fn builtinDark() Theme {
    // Resolved sRGB for pi's dark.json (verified against pi-tui parseColor).
    const d: [@typeInfo(Token).@"enum".field_names.len]Value = .{
        .{ .rgb = .{ .r = 167, .g = 152, .b = 215 } }, // accent
        .{ .rgb = .{ .r = 95, .g = 168, .b = 204 } }, // border
        .{ .rgb = .{ .r = 160, .g = 142, .b = 213 } }, // borderAccent
        .{ .rgb = .{ .r = 118, .g = 129, .b = 134 } }, // borderMuted
        .{ .rgb = .{ .r = 104, .g = 183, .b = 141 } }, // success
        .{ .rgb = .{ .r = 234, .g = 127, .b = 129 } }, // error
        .{ .rgb = .{ .r = 205, .g = 154, .b = 34 } }, // warning
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // muted
        .{ .rgb = .{ .r = 126, .g = 136, .b = 142 } }, // dim
        .{ .rgb = .{ .r = 222, .g = 224, .b = 225 } }, // text
        .{ .rgb = .{ .r = 150, .g = 160, .b = 164 } }, // thinkingText
        .{ .rgb = .{ .r = 72, .g = 78, .b = 82 } }, // scrollbarTrack
        .{ .rgb = .{ .r = 151, .g = 160, .b = 165 } }, // scrollbarThumb
        .{ .rgb = .{ .r = 33, .g = 59, .b = 73 } }, // selectedBg
        .{ .rgb = .{ .r = 78, .g = 47, .b = 27 } }, // searchMatchBg
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // searchMatchText
        .{ .rgb = .{ .r = 33, .g = 59, .b = 73 } }, // userMessageBg
        .{ .rgb = .{ .r = 222, .g = 224, .b = 225 } }, // userMessageText
        .{ .rgb = .{ .r = 58, .g = 48, .b = 85 } }, // customMessageBg
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // customMessageText
        .{ .rgb = .{ .r = 167, .g = 152, .b = 215 } }, // customMessageLabel
        .{ .rgb = .{ .r = 52, .g = 56, .b = 58 } }, // toolPendingBg
        .{ .rgb = .{ .r = 37, .g = 65, .b = 49 } }, // toolSuccessBg
        .{ .rgb = .{ .r = 91, .g = 40, .b = 42 } }, // toolErrorBg
        .{ .rgb = .{ .r = 222, .g = 224, .b = 225 } }, // toolTitle
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // toolOutput
        .{ .rgb = .{ .r = 205, .g = 154, .b = 34 } }, // mdHeading
        .{ .rgb = .{ .r = 105, .g = 173, .b = 208 } }, // mdLink
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // mdLinkUrl
        .{ .rgb = .{ .r = 167, .g = 152, .b = 215 } }, // mdCode
        .{ .rgb = .{ .r = 104, .g = 183, .b = 141 } }, // mdCodeBlock
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // mdCodeBlockBorder
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // mdQuote
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // mdQuoteBorder
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // mdHr
        .{ .rgb = .{ .r = 167, .g = 152, .b = 215 } }, // mdListBullet
        .{ .rgb = .{ .r = 104, .g = 183, .b = 141 } }, // toolDiffAdded
        .{ .rgb = .{ .r = 234, .g = 127, .b = 129 } }, // toolDiffRemoved
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // toolDiffContext
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // syntaxComment
        .{ .rgb = .{ .r = 105, .g = 173, .b = 208 } }, // syntaxKeyword
        .{ .rgb = .{ .r = 205, .g = 154, .b = 34 } }, // syntaxFunction
        .{ .rgb = .{ .r = 93, .g = 179, .b = 186 } }, // syntaxVariable
        .{ .rgb = .{ .r = 222, .g = 141, .b = 90 } }, // syntaxString
        .{ .rgb = .{ .r = 104, .g = 183, .b = 141 } }, // syntaxNumber
        .{ .rgb = .{ .r = 167, .g = 152, .b = 215 } }, // syntaxType
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // syntaxOperator
        .{ .rgb = .{ .r = 157, .g = 165, .b = 169 } }, // syntaxPunctuation
        .{ .rgb = .{ .r = 108, .g = 118, .b = 123 } }, // thinkingOff
        .{ .rgb = .{ .r = 104, .g = 128, .b = 141 } }, // thinkingMinimal
        .{ .rgb = .{ .r = 84, .g = 137, .b = 164 } }, // thinkingLow
        .{ .rgb = .{ .r = 97, .g = 133, .b = 204 } }, // thinkingMedium
        .{ .rgb = .{ .r = 151, .g = 118, .b = 229 } }, // thinkingHigh
        .{ .rgb = .{ .r = 222, .g = 84, .b = 193 } }, // thinkingXhigh
        .{ .rgb = .{ .r = 254, .g = 84, .b = 98 } }, // thinkingMax
        .{ .rgb = .{ .r = 94, .g = 178, .b = 134 } }, // bashMode
    };
    return .{ .name = "dark", .values = d, .appearance = "dark" };
}

fn builtinLight() Theme {
    const l: [@typeInfo(Token).@"enum".field_names.len]Value = .{
        .{ .rgb = .{ .r = 116, .g = 89, .b = 180 } }, // accent
        .{ .rgb = .{ .r = 61, .g = 142, .b = 179 } }, // border
        .{ .rgb = .{ .r = 138, .g = 114, .b = 203 } }, // borderAccent
        .{ .rgb = .{ .r = 154, .g = 162, .b = 167 } }, // borderMuted
        .{ .rgb = .{ .r = 51, .g = 126, .b = 88 } }, // success
        .{ .rgb = .{ .r = 200, .g = 37, .b = 61 } }, // error
        .{ .rgb = .{ .r = 143, .g = 104, .b = 2 } }, // warning
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // muted
        .{ .rgb = .{ .r = 135, .g = 144, .b = 149 } }, // dim
        .{ .rgb = .{ .r = 59, .g = 63, .b = 65 } }, // text
        .{ .rgb = .{ .r = 124, .g = 134, .b = 140 } }, // thinkingText
        .{ .rgb = .{ .r = 225, .g = 227, .b = 228 } }, // scrollbarTrack
        .{ .rgb = .{ .r = 150, .g = 160, .b = 164 } }, // scrollbarThumb
        .{ .rgb = .{ .r = 223, .g = 231, .b = 236 } }, // selectedBg
        .{ .rgb = .{ .r = 237, .g = 227, .b = 221 } }, // searchMatchBg
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // searchMatchText
        .{ .rgb = .{ .r = 223, .g = 231, .b = 236 } }, // userMessageBg
        .{ .rgb = .{ .r = 59, .g = 63, .b = 65 } }, // userMessageText
        .{ .rgb = .{ .r = 230, .g = 228, .b = 238 } }, // customMessageBg
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // customMessageText
        .{ .rgb = .{ .r = 116, .g = 89, .b = 180 } }, // customMessageLabel
        .{ .rgb = .{ .r = 228, .g = 229, .b = 230 } }, // toolPendingBg
        .{ .rgb = .{ .r = 222, .g = 233, .b = 225 } }, // toolSuccessBg
        .{ .rgb = .{ .r = 238, .g = 226, .b = 225 } }, // toolErrorBg
        .{ .rgb = .{ .r = 59, .g = 63, .b = 65 } }, // toolTitle
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // toolOutput
        .{ .rgb = .{ .r = 143, .g = 104, .b = 2 } }, // mdHeading
        .{ .rgb = .{ .r = 47, .g = 120, .b = 153 } }, // mdLink
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // mdLinkUrl
        .{ .rgb = .{ .r = 116, .g = 89, .b = 180 } }, // mdCode
        .{ .rgb = .{ .r = 51, .g = 126, .b = 88 } }, // mdCodeBlock
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // mdCodeBlockBorder
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // mdQuote
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // mdQuoteBorder
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // mdHr
        .{ .rgb = .{ .r = 116, .g = 89, .b = 180 } }, // mdListBullet
        .{ .rgb = .{ .r = 51, .g = 126, .b = 88 } }, // toolDiffAdded
        .{ .rgb = .{ .r = 200, .g = 37, .b = 61 } }, // toolDiffRemoved
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // toolDiffContext
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // syntaxComment
        .{ .rgb = .{ .r = 47, .g = 120, .b = 153 } }, // syntaxKeyword
        .{ .rgb = .{ .r = 143, .g = 104, .b = 2 } }, // syntaxFunction
        .{ .rgb = .{ .r = 40, .g = 122, .b = 129 } }, // syntaxVariable
        .{ .rgb = .{ .r = 164, .g = 84, .b = 23 } }, // syntaxString
        .{ .rgb = .{ .r = 51, .g = 126, .b = 88 } }, // syntaxNumber
        .{ .rgb = .{ .r = 116, .g = 89, .b = 180 } }, // syntaxType
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // syntaxOperator
        .{ .rgb = .{ .r = 103, .g = 113, .b = 118 } }, // syntaxPunctuation
        .{ .rgb = .{ .r = 194, .g = 200, .b = 202 } }, // thinkingOff
        .{ .rgb = .{ .r = 181, .g = 196, .b = 203 } }, // thinkingMinimal
        .{ .rgb = .{ .r = 159, .g = 194, .b = 213 } }, // thinkingLow
        .{ .rgb = .{ .r = 162, .g = 183, .b = 224 } }, // thinkingMedium
        .{ .rgb = .{ .r = 181, .g = 165, .b = 232 } }, // thinkingHigh
        .{ .rgb = .{ .r = 229, .g = 133, .b = 205 } }, // thinkingXhigh
        .{ .rgb = .{ .r = 254, .g = 116, .b = 121 } }, // thinkingMax
        .{ .rgb = .{ .r = 64, .g = 151, .b = 108 } }, // bashMode
    };
    return .{ .name = "light", .values = l, .appearance = "light" };
}

pub const builtin_dark = builtinDark();
pub const builtin_light = builtinLight();

/// How many colours the terminal can actually show. Decided once at
/// startup from the terminal probe; the TUI's render path never checks it
/// directly — `setActive` bakes it into the SGR strings.
pub const ColorDepth = enum { truecolor, @"256", @"16" };

pub var color_depth: ColorDepth = .truecolor;

/// The 16 standard ANSI colours (xterm's palette) for depth reduction.
const ANSI16 = [16][3]u8{
    .{ 0, 0, 0 },       .{ 205, 0, 0 },     .{ 0, 205, 0 },     .{ 205, 205, 0 },
    .{ 0, 0, 238 },     .{ 205, 0, 205 },   .{ 0, 205, 205 },   .{ 229, 229, 229 },
    .{ 127, 127, 127 }, .{ 255, 0, 0 },     .{ 0, 255, 0 },     .{ 255, 255, 0 },
    .{ 92, 92, 255 },   .{ 255, 0, 255 },   .{ 0, 255, 255 },   .{ 255, 255, 255 },
};

/// 6×6×6 colour cube + greyscale ramp (xterm 256). Returns the index whose
/// colour is nearest to `c` in RGB (good enough for theme reduction; the
/// themes are hand-picked hues, not gradients).
pub fn nearestAnsi256(c: oklab.Rgb) u8 {
    var best: u8 = 0;
    var best_d: i64 = std.math.maxInt(i64);
    // 16..231: cube, steps of 51 starting at 0 → levels 0,95,135,175,215,255
    const lv = [6]u8{ 0, 95, 135, 175, 215, 255 };
    var r: usize = 0;
    while (r < 6) : (r += 1) {
        var g: usize = 0;
        while (g < 6) : (g += 1) {
            var b: usize = 0;
            while (b < 6) : (b += 1) {
                const idx: u8 = @intCast(16 + 36 * r + 6 * g + b);
                const d = dist2(c, .{ lv[r], lv[g], lv[b] });
                if (d < best_d) {
                    best_d = d;
                    best = idx;
                }
            }
        }
    }
    // 232..255: greyscale 8..238 step 10
    var i: usize = 0;
    while (i < 24) : (i += 1) {
        const v: u8 = @intCast(8 + 10 * i);
        const d = dist2(c, .{ v, v, v });
        if (d < best_d) {
            best_d = d;
            best = @intCast(232 + i);
        }
    }
    return best;
}

pub fn nearestAnsi16(c: oklab.Rgb) u8 {
    var best: u8 = 0;
    var best_d: i64 = std.math.maxInt(i64);
    for (ANSI16, 0..) |p, i| {
        const d = dist2(c, .{ p[0], p[1], p[2] });
        if (d < best_d) {
            best_d = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn dist2(a: oklab.Rgb, b: [3]u8) i64 {
    const dr: i64 = @as(i64, a.r) - b[0];
    const dg: i64 = @as(i64, a.g) - b[1];
    const db: i64 = @as(i64, a.b) - b[2];
    return dr * dr + dg * dg + db * db;
}

/// Reduce a colour value for the active depth. `terminal` and `indexed`
/// pass through; `rgb` becomes the nearest palette index at 256/16.
fn reduceValue(v: Value) Value {
    return switch (color_depth) {
        .truecolor => v,
        .@"256" => switch (v) {
            .rgb => |c| .{ .indexed = nearestAnsi256(c) },
            else => v,
        },
        .@"16" => switch (v) {
            .rgb => |c| .{ .indexed = nearestAnsi16(c) },
            .indexed => |i| if (i < 16) v else .{ .indexed = nearestAnsi16(ansi256Rgb(i)) },
            else => v,
        },
    };
}

fn ansi256Rgb(i: u8) oklab.Rgb {
    if (i < 16) {
        const p = ANSI16[i];
        return .{ .r = p[0], .g = p[1], .b = p[2] };
    }
    if (i < 232) {
        const n = i - 16;
        const lv = [6]u8{ 0, 95, 135, 175, 215, 255 };
        return .{ .r = lv[n / 36], .g = lv[(n / 6) % 6], .b = lv[n % 6] };
    }
    const v: u8 = @intCast(8 + 10 * (i - 232));
    return .{ .r = v, .g = v, .b = v };
}

/// Pre-computed SGR prefix strings for every token, so the render path takes
/// a `[]const u8` with no scratch buffer. Recomputed when the active theme
/// changes (rare) — rendering is the hot path. Colours are reduced to
/// `color_depth` here, once, so the hot path never branches on it.
pub const SgrSet = struct {
    const N = @typeInfo(Token).@"enum".field_names.len;
    fg: [N][48]u8 = undefined,
    fg_len: [N]usize = undefined,
    bg: [N][48]u8 = undefined,
    bg_len: [N]usize = undefined,

    pub fn compute(theme: *const Theme) SgrSet {
        var s: SgrSet = undefined;
        for (0..N) |i| {
            const tok = @as(Token, @enumFromInt(i));
            const f = sgrPrefix(&s.fg[i], 38, reduceValue(theme.get(tok)));
            s.fg_len[i] = f.len;
            const b = sgrPrefix(&s.bg[i], 48, reduceValue(theme.get(tok)));
            s.bg_len[i] = b.len;
        }
        return s;
    }

    pub fn fgStr(self: *const SgrSet, t: Token) []const u8 {
        const i = @intFromEnum(t);
        return self.fg[i][0..self.fg_len[i]];
    }

    pub fn bgStr(self: *const SgrSet, t: Token) []const u8 {
        const i = @intFromEnum(t);
        return self.bg[i][0..self.bg_len[i]];
    }
};

// ---------------------------------------------------------------------------
// Active theme (runtime). The TUI sets this on load / on /themes switch.
// Rendering files read it via `active()` so a theme change is picked up on
// the next frame without threading a pointer through every render call.
// Defaults to the built-in dark theme (byte-identical to the previous
// hard-coded palette), so un-themed code paths render unchanged.
// ---------------------------------------------------------------------------

var active_ptr: ?*const Theme = null;

/// The currently active theme, or the built-in dark theme when none is set.
pub fn active() *const Theme {
    return active_ptr orelse &builtin_dark;
}

/// Pre-computed SGR strings for the active theme. Recomputed on setActive.
/// Computed lazily on first use so `color_depth` (decided at runtime from
/// the terminal probe) is already set when the strings are baked. The
/// comptime initialiser used to run compute() before main() and would have
/// frozen truecolour regardless of the terminal.
var active_sgr: SgrSet = undefined;
var active_sgr_ready = false;

fn ensureActiveSgr() void {
    if (active_sgr_ready) return;
    active_sgr = SgrSet.compute(active_ptr orelse &builtin_dark);
    active_sgr_ready = true;
}

pub fn setActive(t: *const Theme) void {
    active_ptr = t;
    active_sgr = SgrSet.compute(t);
    active_sgr_ready = true;
}

/// Re-bake the SGR strings after `color_depth` changed at runtime.
pub fn refreshDepth() void {
    active_sgr = SgrSet.compute(active_ptr orelse &builtin_dark);
    active_sgr_ready = true;
}

/// The name of the active theme (for the ✓ marker + the /settings row).
/// The TUI points this at the cfg-owned theme string on load/switch. Defaults
/// to "dark".
pub var active_name: []const u8 = "dark";

pub fn resetActive() void {
    active_ptr = null;
    active_sgr = SgrSet.compute(&builtin_dark);
    active_sgr_ready = true;
}

/// Foreground SGR prefix for a token (no scratch buffer needed).
pub fn fgStr(t: Token) []const u8 {
    ensureActiveSgr();
    return active_sgr.fgStr(t);
}

/// Background SGR prefix for a token (no scratch buffer needed).
pub fn bgStr(t: Token) []const u8 {
    ensureActiveSgr();
    return active_sgr.bgStr(t);
}

/// Foreground SGR prefix for a token from the active theme.
pub fn fg(token: Token, buf: *[48]u8) []const u8 {
    return active().fgSgr(token, buf);
}

/// Background SGR prefix for a token from the active theme.
pub fn bg(token: Token, buf: *[48]u8) []const u8 {
    return active().bgSgr(token, buf);
}

// ---------------------------------------------------------------------------
// Custom theme discovery (~/.ycode/themes/*.json)
// ---------------------------------------------------------------------------

/// List custom theme names in `themes_dir` (files ending in ".json"). Returns
/// an owned slice of owned names.
pub fn listCustomThemes(alloc: std.mem.Allocator, io: std.Io, themes_dir: []const u8) ![][]u8 {
    var out = std.ArrayListUnmanaged([]u8).empty;
    errdefer {
        for (out.items) |n| alloc.free(n);
        alloc.free(out.items);
    }
    const empty: [][]u8 = &[_][]u8{};
    const dir = std.Io.Dir.cwd().openDir(io, themes_dir, .{ .iterate = true }) catch return empty;
    defer dir.close(io);
    var it = std.Io.Dir.iterate(dir);
    while (true) {
        const entry = it.next(io) catch break;
        if (entry == null) break;
        const e = entry.?;
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".json")) continue;
        const stem = e.name[0 .. e.name.len - 5];
        const dup = try alloc.dupe(u8, stem);
        out.append(alloc, dup) catch { alloc.free(dup); return error.OutOfMemory; };
    }
    return try out.toOwnedSlice(alloc);
}

/// Load a custom theme by name from `themes_dir`. Null when absent.
pub fn loadCustomTheme(alloc: std.mem.Allocator, io: std.Io, themes_dir: []const u8, name: []const u8) ?*Theme {
    var path: [512]u8 = undefined;
    const full = std.fmt.bufPrint(&path, "{s}/{s}.json", .{ themes_dir, name }) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, full, alloc, .unlimited) catch return null;
    defer alloc.free(bytes);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return null;
    defer parsed.deinit();
    return fromJson(alloc, parsed.value) catch null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn rgbOf(v: Value) [3]u8 {
    return switch (v) {
        .rgb => |c| .{ c.r, c.g, c.b },
        else => .{ 0, 0, 0 },
    };
}

test "parseScalar hex" {
    const e1 = [_]u8{ 255, 0, 128 };
    try std.testing.expectEqualSlices(u8, &e1, &rgbOf(parseScalar("#ff0080").?));
    const e2 = [_]u8{ 17, 34, 51 };
    try std.testing.expectEqualSlices(u8, &e2, &rgbOf(parseScalar("#123").?));
}

test "parseScalar okhsl matches pi" {
    const e = [_]u8{ 95, 168, 204 };
    try std.testing.expectEqualSlices(u8, &e, &rgbOf(parseScalar("okhsl(231 57% 65%)").?));
}

test "parseScalar 256 index + terminal default" {
    try std.testing.expectEqual(@as(u8, 123), parseScalar("123").?.indexed);
    try std.testing.expect(switch (parseScalar("").?) { .terminal => true, else => false });
}

test "fromJson resolves vars + fallbacks" {
    const alloc = std.testing.allocator;
    const json =
        \\{
        \\  "name": "t",
        \\  "vars": { "base": "#102030" },
        \\  "colors": {
        \\    "text": "base",
        \\    "accent": "base",
        \\    "selectedBg": "#405060",
        \\    "error": "base"
        \\  }
        \\}
    ;
    var tree = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer tree.deinit();
    const t = try fromJson(alloc, tree.value);
    defer deinit(t, alloc);
    const e1 = [_]u8{ 0x10, 0x20, 0x30 };
    try std.testing.expectEqualSlices(u8, &e1, &rgbOf(t.get(.text)));
    const e2 = [_]u8{ 0x40, 0x50, 0x60 };
    try std.testing.expectEqualSlices(u8, &e2, &rgbOf(t.get(.searchMatchBg)));
    try std.testing.expectEqualSlices(u8, &e1, &rgbOf(t.get(.scrollbarThumb)));
}

test "fromJson rejects missing text and bad names" {
    const alloc = std.testing.allocator;
    const bad1 = "{\"name\":\"x\",\"colors\":{\"accent\":\"#fff\"}}";
    var p1 = try std.json.parseFromSlice(std.json.Value, alloc, bad1, .{});
    defer p1.deinit();
    try std.testing.expectError(error.ThemeInvalid, fromJson(alloc, p1.value));
    const bad2 = "{\"name\":\"a/b\",\"colors\":{\"text\":\"#fff\"}}";
    var p2 = try std.json.parseFromSlice(std.json.Value, alloc, bad2, .{});
    defer p2.deinit();
    try std.testing.expectError(error.ThemeInvalid, fromJson(alloc, p2.value));
}

test "builtin dark matches pi reference tokens" {
    const d = builtin_dark;
    const e1 = [_]u8{ 95, 168, 204 };
    try std.testing.expectEqualSlices(u8, &e1, &rgbOf(d.get(.border)));
    const e2 = [_]u8{ 234, 127, 129 };
    const err_tok = @as(Token, @enumFromInt(5));
    try std.testing.expectEqualSlices(u8, &e2, &rgbOf(d.get(err_tok)));
    const e3 = [_]u8{ 222, 224, 225 };
    try std.testing.expectEqualSlices(u8, &e3, &rgbOf(d.get(.text)));
    const e4 = [_]u8{ 33, 59, 73 };
    try std.testing.expectEqualSlices(u8, &e4, &rgbOf(d.get(.userMessageBg)));
}

test "fgSgr/bgSgr produce truecolor escapes" {
    const d = builtin_dark;
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[38;2;95;168;204m", d.fgSgr(.border, &buf));
    try std.testing.expectEqualStrings("\x1b[48;2;33;59;73m", d.bgSgr(.userMessageBg, &buf));
}

// ---- colour-depth reduction --------------------------------------------------

test "nearestAnsi256: exact cube and greyscale hits" {
    try std.testing.expectEqual(@as(u8, 16), nearestAnsi256(.{ .r = 0, .g = 0, .b = 0 }));
    try std.testing.expectEqual(@as(u8, 231), nearestAnsi256(.{ .r = 255, .g = 255, .b = 255 }));
    try std.testing.expectEqual(@as(u8, 196), nearestAnsi256(.{ .r = 255, .g = 0, .b = 0 }));
    try std.testing.expectEqual(@as(u8, 232), nearestAnsi256(.{ .r = 8, .g = 8, .b = 8 }));
    // Grey mid-ramp
    const g = nearestAnsi256(.{ .r = 128, .g = 128, .b = 128 });
    try std.testing.expect(g >= 232 and g <= 255);
}

test "nearestAnsi16: maps to the standard palette" {
    try std.testing.expectEqual(@as(u8, 0), nearestAnsi16(.{ .r = 0, .g = 0, .b = 0 }));
    try std.testing.expectEqual(@as(u8, 15), nearestAnsi16(.{ .r = 255, .g = 255, .b = 255 }));
    try std.testing.expectEqual(@as(u8, 9), nearestAnsi16(.{ .r = 255, .g = 0, .b = 0 }));
    try std.testing.expectEqual(@as(u8, 12), nearestAnsi16(.{ .r = 92, .g = 92, .b = 255 }));
}

test "reduceValue: truecolor passes rgb through; 256 and 16 reduce it to indexed" {
    const purple = Value{ .rgb = .{ .r = 167, .g = 152, .b = 215 } }; // accent
    const old = color_depth;
    defer color_depth = old;

    color_depth = .truecolor;
    try std.testing.expectEqual(std.meta.Tag(Value).rgb, std.meta.activeTag(reduceValue(purple)));

    color_depth = .@"256";
    const r256 = reduceValue(purple);
    try std.testing.expectEqual(std.meta.Tag(Value).indexed, std.meta.activeTag(r256));
    try std.testing.expect(r256.indexed >= 16 and r256.indexed <= 231);

    color_depth = .@"16";
    const r16 = reduceValue(purple);
    try std.testing.expectEqual(std.meta.Tag(Value).indexed, std.meta.activeTag(r16));
    try std.testing.expect(r16.indexed < 16);

    // terminal / indexed values are never rewritten at 256
    color_depth = .@"256";
    try std.testing.expectEqual(std.meta.Tag(Value).terminal, std.meta.activeTag(reduceValue(.terminal)));
    try std.testing.expectEqual(@as(u8, 200), reduceValue(.{ .indexed = 200 }).indexed);
}

test "SgrSet at 16 colours emits 38;5;N with N < 16, never 38;2" {
    const old = color_depth;
    defer color_depth = old;
    color_depth = .@"16";
    const s = SgrSet.compute(&builtin_dark);
    for (0..SgrSet.N) |i| {
        const f = s.fg[i][0..s.fg_len[i]];
        if (std.mem.startsWith(u8, f, "\x1b[38;5;")) {
            const n = std.fmt.parseInt(u8, f[7 .. f.len - 1], 10) catch unreachable;
            try std.testing.expect(n < 16);
        }
        try std.testing.expect(std.mem.indexOf(u8, f, "38;2;") == null);
    }
}
