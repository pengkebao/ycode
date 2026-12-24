const std = @import("std");
const nfkc = @import("nfkc.zig");

/// One targeted replacement. `old` is matched against the original file
/// (LF-normalized), `new` is the replacement. Both are owned by the caller.
pub const Error = error{
    NoEdits,
    EmptyOldText,
    NotFound,
    Duplicate,
    Overlap,
    NoChange,
    OutOfMemory,
};

/// Diagnostic metadata when `applyEditsDetailed` fails, mirroring Node pi's
/// `edit-diff.js` error messages (failing edit index, occurrence count, etc.).
pub const ErrorDetail = struct {
    edit_index: usize = 0,
    total_edits: usize = 0,
    occurrences: usize = 0,
    other_edit_index: usize = 0,
};

pub const Edit = struct {
    old: []const u8,
    new: []const u8,
};

/// A matched edit region in the base (match) content.
pub const Match = struct {
    edit_index: usize,
    /// Byte offset of the match in `ApplyResult.base_content`.
    match_index: usize,
    /// Byte length of the matched old text.
    match_length: usize,
    /// The replacement text (LF-normalized).
    new_text: []const u8,
};

/// Result of applying edits. `base_content` is the content the edits were
/// matched against; `new_content` is the result. Both are owned (heap).
pub const ApplyResult = struct {
    base_content: []const u8,
    new_content: []const u8,
    /// Matched regions sorted by position (used for diff rendering).
    matches: []const Match,
};

/// Strip a leading UTF-8 BOM (EF BB BF). The model never includes the invisible
/// BOM in oldText, so it must be removed before matching and restored after.
pub fn splitBom(text: []const u8) struct { bom: []const u8, text: []const u8 } {
    if (text.len >= 3 and text[0] == 0xEF and text[1] == 0xBB and text[2] == 0xBF) {
        return .{ .bom = text[0..3], .text = text[3..] };
    }
    return .{ .bom = &[_]u8{}, .text = text };
}

/// Detect the dominant line ending. Returns "\r\n" if CRLF appears before the
/// first bare LF, otherwise "\n".
pub fn detectLineEnding(content: []const u8) []const u8 {
    const crlf = std.mem.indexOf(u8, content, "\r\n");
    const lf = std.mem.indexOfScalar(u8, content, '\n');
    if (lf == null) return "\n";
    if (crlf == null) return "\n";
    return if (crlf.? < lf.?) "\r\n" else "\n";
}

/// Replace CRLF and bare CR with LF.
pub fn normalizeToLF(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\r') {
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            out.append('\n') catch return error.OutOfMemory;
        } else {
            out.append(c) catch return error.OutOfMemory;
        }
    }
    return try out.toOwnedSlice();
}

/// If `ending` is CRLF, convert LF back to CRLF; otherwise return a copy.
pub fn restoreLineEndings(alloc: std.mem.Allocator, text: []const u8, ending: []const u8) ![]u8 {
    if (std.mem.eql(u8, ending, "\n")) return try alloc.dupe(u8, text);
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    for (text) |c| {
        if (c == '\n') {
            out.append('\r') catch return error.OutOfMemory;
            out.append('\n') catch return error.OutOfMemory;
        } else {
            out.append(c) catch return error.OutOfMemory;
        }
    }
    return try out.toOwnedSlice();
}

/// Normalize text for fuzzy matching, preserving the line count (exact parity
/// with Node pi's `normalizeForFuzzyMatch` in `edit-diff.js`):
/// 1. Full Unicode NFKC normalization (fullwidth Chinese punctuation
///    `，：；（）！？－＇＂．～［］｛｝＜＞…`, fullwidth alphanumerics, CJK
///    compatibility ideographs, small form variants, etc.)
/// 2. Strip trailing Unicode whitespace per line (including fullwidth space
///    U+3000 `　`, NBSP U+00A0, inline BOM U+FEFF)
/// 3. Smart quotes / Unicode dashes / special spaces → ASCII equivalents
/// 4. Drop invisible zero-width artifacts (U+200B ZWSP, U+FEFF inline BOM)
pub fn normalizeForFuzzyMatch(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const compat = try nfkc.normalize(alloc, text);
    defer alloc.free(compat);

    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    var line_start: usize = 0;
    while (line_start <= compat.len) {
        var line_end = line_start;
        while (line_end < compat.len and compat[line_end] != '\n') line_end += 1;
        const at_end = line_end == compat.len;

        // Find where trailing Unicode whitespace begins (matches JS String.trimEnd).
        var content_end = line_start;
        var k: usize = line_start;
        while (k < line_end) {
            const cp_len = std.unicode.utf8ByteSequenceLength(compat[k]) catch 1;
            if (k + cp_len > line_end) {
                content_end = k + 1;
                k += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(compat[k .. k + cp_len]) catch {
                content_end = k + 1;
                k += 1;
                continue;
            };
            if (!isFuzzyWs(cp)) content_end = k + cp_len;
            k += cp_len;
        }

        // Emit normalized content for [line_start, content_end).
        var j: usize = line_start;
        while (j < content_end) {
            const cp_len = std.unicode.utf8ByteSequenceLength(compat[j]) catch 1;
            if (j + cp_len > content_end) {
                out.appendSlice(compat[j .. j + 1]) catch return error.OutOfMemory;
                j += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(compat[j .. j + cp_len]) catch {
                out.appendSlice(compat[j .. j + 1]) catch return error.OutOfMemory;
                j += 1;
                continue;
            };
            const mapped = mapFuzzyChar(cp) orelse compat[j .. j + cp_len];
            out.appendSlice(mapped) catch return error.OutOfMemory;
            j += cp_len;
        }
        if (!at_end) out.append('\n') catch return error.OutOfMemory;
        if (at_end) break;
        line_start = line_end + 1;
    }
    return try out.toOwnedSlice();
}

/// ECMAScript WhiteSpace + LineTerminator (minus '\n', which splits lines above).
/// Matches JS `line.trimEnd()` in Node pi's `normalizeForFuzzyMatch`.
fn isFuzzyWs(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\r', 0x000B, 0x000C, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

/// Map a codepoint to its ASCII fuzzy equivalent (or "" for invisible
/// zero-width copy-paste artifacts), or null if unchanged.
fn mapFuzzyChar(cp: u21) ?[]const u8 {
    return switch (cp) {
        // Smart single quotes → '
        0x2018, 0x2019, 0x201A, 0x201B => "'",
        // Smart double quotes → "
        0x201C, 0x201D, 0x201E, 0x201F => "\"",
        // Dashes / hyphens / minus → -
        0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2212 => "-",
        // Special spaces → space
        0x00A0, 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x202F, 0x205F, 0x3000 => " ",
        // Invisible zero-width artifacts (copy-pasted from web / Feishu / Word)
        0x200B, 0xFEFF => "",
        else => null,
    };
}

pub const FindResult = struct {
    found: bool,
    index: usize,
    match_length: usize,
    used_fuzzy: bool,
};

/// Find `old_text` in `content`: exact match first, then fuzzy. Returned
/// offsets are in `content` when `!used_fuzzy`, or in `normalizeForFuzzyMatch(content)`
/// when `used_fuzzy`.
pub fn fuzzyFindText(alloc: std.mem.Allocator, content: []const u8, old_text: []const u8) !FindResult {
    if (std.mem.indexOf(u8, content, old_text)) |idx| {
        return .{ .found = true, .index = idx, .match_length = old_text.len, .used_fuzzy = false };
    }
    const fuzzy_content = try normalizeForFuzzyMatch(alloc, content);
    defer alloc.free(fuzzy_content);
    const fuzzy_old = try normalizeForFuzzyMatch(alloc, old_text);
    defer alloc.free(fuzzy_old);
    if (std.mem.indexOf(u8, fuzzy_content, fuzzy_old)) |idx| {
        return .{ .found = true, .index = idx, .match_length = fuzzy_old.len, .used_fuzzy = true };
    }
    return .{ .found = false, .index = 0, .match_length = 0, .used_fuzzy = false };
}

/// Count occurrences of `old_text` in `content` (in fuzzy-normalized space, so
/// duplicate detection is whitespace/char-insensitive).
pub fn countOccurrences(alloc: std.mem.Allocator, content: []const u8, old_text: []const u8) !usize {
    const fuzzy_content = try normalizeForFuzzyMatch(alloc, content);
    defer alloc.free(fuzzy_content);
    const fuzzy_old = try normalizeForFuzzyMatch(alloc, old_text);
    defer alloc.free(fuzzy_old);
    if (fuzzy_old.len == 0) return 0;
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, fuzzy_content, pos, fuzzy_old)) |p| {
        count += 1;
        pos = p + fuzzy_old.len;
    }
    return count;
}

/// Apply one or more edits to LF-normalized content.
pub fn applyEdits(alloc: std.mem.Allocator, normalized_content: []const u8, edits: []const Edit) Error!ApplyResult {
    return applyEditsDetailed(alloc, normalized_content, edits, null);
}

/// Like `applyEdits`, also populating `detail` when an error occurs so callers
/// can produce actionable Node-pi-style diagnostics (`edits[i]`, occurrence count).
pub fn applyEditsDetailed(
    alloc: std.mem.Allocator,
    normalized_content: []const u8,
    edits: []const Edit,
    detail: ?*ErrorDetail,
) Error!ApplyResult {
    if (detail) |d| d.* = .{ .total_edits = edits.len };
    if (edits.len == 0) return error.NoEdits;
    // Normalize each edit's text to LF. norm_edits owns these strings; they are
    // freed after the match loop (matches keep their own new_text copies).
    var norm_edits = std.array_list.Managed(Edit).init(alloc);
    defer {
        for (norm_edits.items) |e| {
            alloc.free(e.old);
            alloc.free(e.new);
        }
        norm_edits.deinit();
    }
    for (edits, 0..) |e, i| {
        if (detail) |d| d.edit_index = i;
        // `o`/`n` are owned here; on error the errdefers free them. Once
        // appended, norm_edits owns them and the errdefers (scoped to this
        // iteration) lapse — never free them by hand before `return error`:
        // returning an error runs the errdefers too (double free).
        const o = try normalizeToLF(alloc, e.old);
        errdefer alloc.free(o);
        const n = try normalizeToLF(alloc, e.new);
        errdefer alloc.free(n);
        if (o.len == 0) return error.EmptyOldText;
        if (!appendOwnedEdit(&norm_edits, o, n)) return error.OutOfMemory;
    }
    // Determine whether any edit needs fuzzy matching.
    var any_fuzzy = false;
    for (norm_edits.items) |e| {
        if (std.mem.indexOf(u8, normalized_content, e.old) == null) {
            any_fuzzy = true;
            break;
        }
    }
    // The base content for matching.
    const base = if (any_fuzzy) blk: {
        const f = try normalizeForFuzzyMatch(alloc, normalized_content);
        break :blk f;
    } else normalized_content;
    const base_owned = any_fuzzy; // we own `base` only in the fuzzy case
    defer if (base_owned) alloc.free(base);

    // Match every edit against `base`. Each match owns a copy of new_text so it
    // outlives this function (used by the caller for diff rendering).
    //
    // Ownership: while this function runs, the errdefer below owns `matches`
    // (buffer + every new_text) and an errdefer further down owns `new_content`.
    // Both are released ONLY by those errdefers, on any `return error`; the
    // success path transfers both to the caller with toOwnedSlice. Manual
    // frees before a `return error` are a double free (errdefers still run).
    var matches = std.array_list.Managed(Match).init(alloc);
    errdefer {
        for (matches.items) |m| alloc.free(m.new_text);
        matches.deinit();
    }
    for (norm_edits.items, 0..) |e, i| {
        if (detail) |d| d.edit_index = i;
        const fr = try fuzzyFindText(alloc, base, e.old);
        if (!fr.found) return error.NotFound;
        const occ = try countOccurrences(alloc, base, e.old);
        if (occ > 1) {
            if (detail) |d| d.occurrences = occ;
            return error.Duplicate;
        }
        const new_dup = try alloc.dupe(u8, e.new);
        errdefer alloc.free(new_dup);
        matches.append(.{ .edit_index = i, .match_index = fr.index, .match_length = fr.match_length, .new_text = new_dup }) catch return error.OutOfMemory;
    }
    // Sort by position and check for overlaps.
    std.mem.sort(Match, matches.items, {}, matchLessThan);
    for (matches.items, 0..) |m, i| {
        if (i == 0) continue;
        const prev = matches.items[i - 1];
        if (prev.match_index + prev.match_length > m.match_index) {
            if (detail) |d| {
                d.edit_index = prev.edit_index;
                d.other_edit_index = m.edit_index;
            }
            return error.Overlap;
        }
    }

    // Apply.
    //
    // `new_content` is built first and only then comes under an errdefer
    // (registering one earlier would free `undefined` if the build failed).
    // The NoChange check and toOwnedSlice both return an error on failure,
    // which runs this errdefer AND the `matches` one above: one free each.
    const new_content: []u8 = blk: {
        if (any_fuzzy) {
            // Overlay changed line-groups from the fuzzy base onto the original.
            break :blk applyPreservingUnchanged(alloc, normalized_content, base, matches.items) catch |e| {
                // LineCountMismatch is an internal invariant (normalization is
                // line-preserving); surface it as a generic failure.
                return switch (e) {
                    error.LineCountMismatch => error.NoChange,
                    error.OutOfMemory => error.OutOfMemory,
                };
            };
        }
        // Direct byte replacement in reverse order.
        break :blk try applyDirect(alloc, base, matches.items);
    };
    errdefer alloc.free(new_content);
    if (std.mem.eql(u8, normalized_content, new_content)) return error.NoChange;
    const matches_owned = try matches.toOwnedSlice();
    return .{ .base_content = normalized_content, .new_content = new_content, .matches = matches_owned };
}

fn matchLessThan(_: void, a: Match, b: Match) bool {
    return a.match_index < b.match_index;
}

fn appendOwnedEdit(al: *std.array_list.Managed(Edit), o: []const u8, n: []const u8) bool {
    al.append(.{ .old = o, .new = n }) catch return false;
    return true;
}

/// Apply replacements directly (byte ranges) in reverse order so offsets stay stable.
fn applyDirect(alloc: std.mem.Allocator, base: []const u8, matches: []const Match) ![]u8 {
    var result = try alloc.dupe(u8, base);
    var i = matches.len;
    while (i > 0) {
        i -= 1;
        const m = matches[i];
        var new_buf = std.array_list.Managed(u8).init(alloc);
        errdefer new_buf.deinit();
        new_buf.appendSlice(result[0..m.match_index]) catch return error.OutOfMemory;
        new_buf.appendSlice(m.new_text) catch return error.OutOfMemory;
        new_buf.appendSlice(result[m.match_index + m.match_length ..]) catch return error.OutOfMemory;
        alloc.free(result);
        result = try new_buf.toOwnedSlice();
    }
    return result;
}

/// Line spans for a piece of content.
const LineSpan = struct { start: usize, end: usize };

fn lineSpans(content: []const u8) []LineSpan {
    var count: usize = if (content.len == 0) 0 else 1;
    for (content) |c| {
        if (c == '\n') count += 1;
    }
    var spans = std.heap.page_allocator.alloc(LineSpan, count) catch @panic("oom");
    var offset: usize = 0;
    var idx: usize = 0;
    for (content, 0..) |c, i| {
        if (c == '\n') {
            spans[idx] = .{ .start = offset, .end = i + 1 };
            offset = i + 1;
            idx += 1;
        }
    }
    // Last line (no trailing newline).
    if (offset < content.len) {
        spans[idx] = .{ .start = offset, .end = content.len };
        idx += 1;
    }
    return spans[0..idx];
}

/// Given a byte offset into `spans`, return the line index containing it.
fn lineIndexAt(spans: []const LineSpan, offset: usize) usize {
    for (spans, 0..) |s, i| {
        if (offset >= s.start and offset < s.end) return i;
    }
    return spans.len - 1;
}

/// Apply replacements matched in `base` (fuzzy space) to `original` (LF space),
/// preserving unchanged line bytes from `original`.
fn applyPreservingUnchanged(alloc: std.mem.Allocator, original: []const u8, base: []const u8, matches: []const Match) ![]u8 {
    const base_spans = lineSpans(base);
    defer std.heap.page_allocator.free(base_spans);
    const orig_spans = lineSpans(original);
    defer std.heap.page_allocator.free(orig_spans);
    if (base_spans.len != orig_spans.len) return error.LineCountMismatch;

    // Build groups of line ranges (merge overlapping/adjacent matches).
    var groups = std.array_list.Managed(struct { start_line: usize, end_line: usize }).init(alloc);
    defer groups.deinit();
    for (matches) |m| {
        const start_line = lineIndexAt(base_spans, m.match_index);
        const end_offset = m.match_index + m.match_length;
        var end_line = start_line;
        while (end_line < base_spans.len and base_spans[end_line].end < end_offset) end_line += 1;
        end_line += 1; // exclusive
        const last = groups.items.len;
        if (last > 0 and start_line < groups.items[last - 1].end_line) {
            groups.items[last - 1].end_line = @max(groups.items[last - 1].end_line, end_line);
        } else {
            groups.append(.{ .start_line = start_line, .end_line = end_line }) catch return error.OutOfMemory;
        }
    }

    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    var cursor_line: usize = 0;
    for (groups.items) |g| {
        // Unchanged original lines before this group.
        for (orig_spans[cursor_line..g.start_line]) |s| {
            out.appendSlice(original[s.start..s.end]) catch return error.OutOfMemory;
        }
        // The group's region, taken from the fuzzy base with replacements applied.
        const g_start = base_spans[g.start_line].start;
        const g_end = base_spans[g.end_line - 1].end;
        var replaced: []u8 = try alloc.dupe(u8, base[g_start..g_end]);
        // Apply this group's matches (in reverse), offsets relative to g_start.
        var i = matches.len;
        while (i > 0) {
            i -= 1;
            const m = matches[i];
            if (m.match_index < g_start or m.match_index >= g_end) continue;
            const rel = m.match_index - g_start;
            const nb = buildReplaced(alloc, replaced, rel, m.new_text, m.match_length) catch {
                alloc.free(replaced);
                return error.OutOfMemory;
            };
            alloc.free(replaced);
            replaced = nb;
        }
        out.appendSlice(replaced) catch {
            alloc.free(replaced);
            return error.OutOfMemory;
        };
        alloc.free(replaced);
        cursor_line = g.end_line;
    }
    // Unchanged original lines after the last group.
    for (orig_spans[cursor_line..]) |s| {
        out.appendSlice(original[s.start..s.end]) catch return error.OutOfMemory;
    }
    return try out.toOwnedSlice();
}

/// Return `current` with [rel, rel+match_length) replaced by `new_text`.
fn buildReplaced(alloc: std.mem.Allocator, current: []const u8, rel: usize, new_text: []const u8, match_length: usize) ![]u8 {
    var buf = std.array_list.Managed(u8).init(alloc);
    errdefer buf.deinit();
    buf.appendSlice(current[0..rel]) catch return error.OutOfMemory;
    buf.appendSlice(new_text) catch return error.OutOfMemory;
    buf.appendSlice(current[rel + match_length ..]) catch return error.OutOfMemory;
    return buf.toOwnedSlice();
}

/// Generate a display-oriented diff with line numbers and limited context
/// (4 lines before/after changes; long unchanged runs collapsed with "...").
pub fn generateDiffString(alloc: std.mem.Allocator, base_content: []const u8, new_content: []const u8, matches: []const Match) ![]u8 {
    const base_spans = lineSpans(base_content);
    defer std.heap.page_allocator.free(base_spans);
    const new_lines = splitLines(new_content);
    defer std.heap.page_allocator.free(new_lines);

    const max_num = @max(base_spans.len, new_lines.len);
    const num_width = digitCount(@max(max_num, 1));

    // Build the sequence of new lines aligned with the matches. For each match,
    // the new_text contributes its own lines. We render segment by segment.
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();

    var old_num: usize = 1;
    var new_num: usize = 1;
    var last_was_change = false;

    // Precompute, for each base line, whether it is "touched" by a match, and
    // the new lines that replace each match.
    var cursor_line: usize = 0;
    for (matches) |m| {
        const start_line = lineIndexAt(base_spans, m.match_index);
        const end_offset = m.match_index + m.match_length;
        var end_line = start_line;
        while (end_line < base_spans.len and base_spans[end_line].end < end_offset) end_line += 1;
        end_line += 1;
        // Context before the change (up to 4 lines).
        const ctx_before_start = @max(start_line, if (start_line > 4) start_line - 4 else 0);
        // Only show leading context if there was a preceding change or it's the first.
        if (last_was_change or cursor_line == 0) {
            const from = if (last_was_change) ctx_before_start else @max(0, if (base_spans.len > 4) base_spans.len - 4 else 0);
            _ = from;
        }
        // Render leading context (last 4 lines before the change).
        const lead_from = if (start_line > 4) start_line - 4 else 0;
        const show_lead = last_was_change or cursor_line == 0;
        if (show_lead) {
            const skip = start_line - lead_from - (if (last_was_change) 0 else @min(4, start_line));
            _ = skip;
            for (base_spans[lead_from..start_line]) |s| {
                const ln = base_content[s.start..s.end];
                const trimmed = std.mem.trimEnd(u8, ln, " \t\r\n");
                appendNumLine(&out, " ", old_num, num_width, trimmed) catch return error.OutOfMemory;
                old_num += 1;
                new_num += 1;
            }
        } else if (start_line > lead_from) {
            // Long gap before change: show "..." then 4 context lines.
            const gap = start_line - lead_from;
            if (gap > 4) {
                appendNumLine(&out, " ", 0, num_width, "...") catch return error.OutOfMemory;
                old_num += gap - 4;
                new_num += gap - 4;
            }
            for (base_spans[start_line - 4 .. start_line]) |s| {
                const ln = base_content[s.start..s.end];
                const trimmed = std.mem.trimEnd(u8, ln, " \t\r\n");
                appendNumLine(&out, " ", old_num, num_width, trimmed) catch return error.OutOfMemory;
                old_num += 1;
                new_num += 1;
            }
        }
        // Removed lines.
        for (base_spans[start_line..end_line]) |s| {
            const ln = base_content[s.start..s.end];
            const trimmed = std.mem.trimEnd(u8, ln, " \t\r\n");
            appendNumLine(&out, "-", old_num, num_width, trimmed) catch return error.OutOfMemory;
            old_num += 1;
        }
        // Added lines.
        const added_lines = splitLines(m.new_text);
        defer std.heap.page_allocator.free(added_lines);
        for (added_lines) |nl| {
            appendNumLine(&out, "+", new_num, num_width, nl) catch return error.OutOfMemory;
            new_num += 1;
        }
        last_was_change = true;
        cursor_line = end_line;
    }
    // Trailing context (first 4 lines after the last change).
    if (last_was_change and cursor_line < base_spans.len) {
        const to = @min(base_spans.len, cursor_line + 4);
        for (base_spans[cursor_line..to]) |s| {
            const ln = base_content[s.start..s.end];
            const trimmed = std.mem.trimEnd(u8, ln, " \t\r\n");
            appendNumLine(&out, " ", old_num, num_width, trimmed) catch return error.OutOfMemory;
            old_num += 1;
            new_num += 1;
        }
        if (to < base_spans.len) appendNumLine(&out, " ", 0, num_width, "...") catch return error.OutOfMemory;
    }
    return try out.toOwnedSlice();
}

fn digitCount(n: usize) usize {
    if (n == 0) return 1;
    var c: usize = 0;
    var x = n;
    while (x > 0) {
        c += 1;
        x /= 10;
    }
    return c;
}

fn appendNumLine(out: *std.array_list.Managed(u8), marker: []const u8, num: usize, width: usize, line: []const u8) !void {
    out.appendSlice(marker) catch return error.OutOfMemory;
    const num_str = std.fmt.allocPrint(std.heap.page_allocator, "{d}", .{num}) catch return error.OutOfMemory;
    defer std.heap.page_allocator.free(num_str);
    // Pad to width.
    var pad: usize = width - num_str.len;
    while (pad > 0) {
        out.append(' ') catch return error.OutOfMemory;
        pad -= 1;
    }
    out.appendSlice(num_str) catch return error.OutOfMemory;
    out.append(' ') catch return error.OutOfMemory;
    out.appendSlice(line) catch return error.OutOfMemory;
    out.append('\n') catch return error.OutOfMemory;
}

fn splitLines(content: []const u8) [][]const u8 {
    // Count lines.
    var count: usize = if (content.len == 0) 0 else 1;
    for (content) |c| {
        if (c == '\n') count += 1;
    }
    var arr = std.heap.page_allocator.alloc([]const u8, count) catch @panic("oom");
    var idx: usize = 0;
    var start: usize = 0;
    for (content, 0..) |c, i| {
        if (c == '\n') {
            arr[idx] = content[start..i];
            idx += 1;
            start = i + 1;
        }
    }
    if (start < content.len) {
        arr[idx] = content[start..];
        idx += 1;
    }
    return arr[0..idx];
}

test "splitBom" {
    const r = splitBom("\xEF\xBB\xBFhello");
    try std.testing.expectEqualStrings("hello", r.text);
    try std.testing.expectEqual(@as(usize, 3), r.bom.len);
    const r2 = splitBom("hello");
    try std.testing.expectEqualStrings("hello", r2.text);
}

test "normalizeToLF" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const r = try normalizeToLF(alloc, "a\r\nb\rc\nd");
    try std.testing.expectEqualStrings("a\nb\nc\nd", r);
}

test "fuzzyMatch" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Trailing whitespace difference.
    const content = try normalizeToLF(alloc, "foo   \nbar\nbaz");
    const r = try fuzzyFindText(alloc, content, "foo\nbar");
    try std.testing.expect(r.found);
    try std.testing.expect(r.used_fuzzy);
    // Smart quote difference.
    const content2 = try normalizeToLF(alloc, "say \u{201C}hi\u{201D}");
    const r2 = try fuzzyFindText(alloc, content2, "say \"hi\"");
    try std.testing.expect(r2.found);
}

test "applyEditsExact" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content = "line1\nline2\nline3\n";
    const edits = [_]Edit{.{ .old = "line2", .new = "LINE-TWO" }};
    const r = try applyEdits(alloc, content, &edits);
    try std.testing.expectEqualStrings("line1\nLINE-TWO\nline3\n", r.new_content);
    alloc.free(r.new_content);
    alloc.free(r.matches);
}

test "applyEditsDuplicate" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content = "x\nx\n";
    const edits = [_]Edit{.{ .old = "x", .new = "y" }};
    try std.testing.expectError(error.Duplicate, applyEdits(alloc, content, &edits));
}

test "diffString" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const base = "a\nb\nc\nd\n";
    const edits = [_]Edit{.{ .old = "b", .new = "B2\nB3" }};
    const r = try applyEdits(alloc, base, &edits);
    const diff = try generateDiffString(alloc, r.base_content, r.new_content, r.matches);
    // The rows are '\n'-joined: a leading context row, the removal, the two
    // additions, then trailing context. No blank rows between them (line spans
    // include their newline; the renderer and the model both see one row each).
    try std.testing.expectEqualStrings(" 1 a\n-2 b\n+2 B2\n+3 B3\n 3 c\n 4 d\n", diff);
    alloc.free(r.new_content);
    alloc.free(r.matches);
    alloc.free(diff);
}

test "applyEditsFuzzySmartQuotes" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // File has smart quotes; oldText uses straight quotes. Exact fails, fuzzy succeeds.
    const content = "alpha\nsay \u{201C}hi\u{201D}\ngamma\n";
    const edits = [_]Edit{.{ .old = "say \"hi\"", .new = "say BYE" }};
    const r = try applyEdits(alloc, content, &edits);
    // Changed line is rewritten; untouched lines keep original bytes.
    try std.testing.expectEqualStrings("alpha\nsay BYE\ngamma\n", r.new_content);
    alloc.free(r.new_content);
    alloc.free(r.matches);
}

test "applyEditsMultiple" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content = "one\ntwo\nthree\nfour\n";
    const edits = [_]Edit{
        .{ .old = "one", .new = "ONE" },
        .{ .old = "four", .new = "FOUR" },
    };
    const r = try applyEdits(alloc, content, &edits);
    try std.testing.expectEqualStrings("ONE\ntwo\nthree\nFOUR\n", r.new_content);
    alloc.free(r.new_content);
    alloc.free(r.matches);
}

test "crlfRoundTrip" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const crlf = "a\r\nb\r\nc\r\n";
    try std.testing.expectEqualStrings("\r\n", detectLineEnding(crlf));
    const lf = try normalizeToLF(alloc, crlf);
    try std.testing.expectEqualStrings("a\nb\nc\n", lf);
    const restored = try restoreLineEndings(alloc, lf, "\r\n");
    try std.testing.expectEqualStrings("a\r\nb\r\nc\r\n", restored);
    alloc.free(lf);
    alloc.free(restored);
}

test "applyEditsNotFound" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const content = "a\nb\n";
    const edits = [_]Edit{.{ .old = "zzz", .new = "y" }};
    try std.testing.expectError(error.NotFound, applyEdits(alloc, content, &edits));
}

test "applyEdits Chinese NFKC fullwidth punctuation, trailing fullwidth space, ZWSP & untouched preservation" {
    const alloc = std.testing.allocator;

    // 1. File uses Chinese fullwidth punctuation (：（），！…); model sends ASCII equivalents.
    //    Untouched lines MUST keep their original fullwidth Chinese bytes.
    {
        const content = "第一行：保持原样（勿动）\n注意：这里（测试），不要修改…完成\n第三行：保持原样！\n";
        const edits = [_]Edit{.{ .old = "注意:这里(测试),不要修改...完成", .new = "注意：已修改（完成）" }};
        const r = try applyEdits(alloc, content, &edits);
        defer {
            for (r.matches) |m| alloc.free(m.new_text);
            alloc.free(r.matches);
            alloc.free(r.new_content);
        }
        try std.testing.expectEqualStrings(
            "第一行：保持原样（勿动）\n注意：已修改（完成）\n第三行：保持原样！\n",
            r.new_content,
        );
    }

    // 2. Reverse direction: file uses ASCII punctuation; model sends fullwidth Chinese punctuation.
    {
        const content = "标题:测试(1),完成!\n其它行\n";
        const edits = [_]Edit{.{ .old = "标题：测试（1），完成！", .new = "标题：测试（2），完成！" }};
        const r = try applyEdits(alloc, content, &edits);
        defer {
            for (r.matches) |m| alloc.free(m.new_text);
            alloc.free(r.matches);
            alloc.free(r.new_content);
        }
        try std.testing.expectEqualStrings("标题：测试（2），完成！\n其它行\n", r.new_content);
    }

    // 3. Trailing fullwidth ideographic space (U+3000) + NBSP (U+00A0) + inline ZWSP/BOM.
    {
        const content = "你好\u{200B}世界\u{3000}\u{00A0}\n保持\u{FEFF}不变\n";
        const edits = [_]Edit{.{ .old = "你好世界", .new = "你好新世界" }};
        const r = try applyEdits(alloc, content, &edits);
        defer {
            for (r.matches) |m| alloc.free(m.new_text);
            alloc.free(r.matches);
            alloc.free(r.new_content);
        }
        try std.testing.expectEqualStrings("你好新世界\n保持\u{FEFF}不变\n", r.new_content);
    }

    // 4. Error paths in applyEditsDetailed must not leak and must fill ErrorDetail.
    {
        var detail: ErrorDetail = .{};
        const dup_content = "重复中文\n重复中文\n";
        const dup_edits = [_]Edit{.{ .old = "重复中文", .new = "改" }};
        try std.testing.expectError(error.Duplicate, applyEditsDetailed(alloc, dup_content, &dup_edits, &detail));
        try std.testing.expectEqual(@as(usize, 2), detail.occurrences);
    }
    {
        var detail: ErrorDetail = .{};
        const ov_content = "一二三四五\n";
        const ov_edits = [_]Edit{
            .{ .old = "一二三", .new = "A" },
            .{ .old = "二三四", .new = "B" },
        };
        try std.testing.expectError(error.Overlap, applyEditsDetailed(alloc, ov_content, &ov_edits, &detail));
        try std.testing.expectEqual(@as(usize, 0), detail.edit_index);
        try std.testing.expectEqual(@as(usize, 1), detail.other_edit_index);
    }
}

// ---- ownership on the error paths (regression) -------------------------------
//
// These run on `std.testing.allocator`, which checks every free: a double free
// aborts, a leak fails the test. The older tests above use an arena, whose
// free is a no-op, so they could not see any of this.
//
// Background (v0.5.5 crash): `applyEditsDetailed` cleaned up by hand and then
// did `return error.X` — but a `return error` also runs every `errdefer`, so
// the same memory was freed twice. Any `oldText == newText` edit (NoChange)
// or an empty `oldText` crashed the TUI with
// "malloc: pointer being freed was not allocated".

/// Free an ApplyResult the way the tool does (registry.executeEdit).
fn freeResult(alloc: std.mem.Allocator, r: ApplyResult) void {
    for (r.matches) |m| alloc.free(m.new_text);
    alloc.free(r.matches);
    alloc.free(r.new_content);
}

fn expectErrorClean(alloc: std.mem.Allocator, content: []const u8, edits: []const Edit, expected: Error) !void {
    var detail: ErrorDetail = .{};
    try std.testing.expectError(expected, applyEditsDetailed(alloc, content, edits, &detail));
}

test "ownership: every error path frees exactly once (no double free, no leak)" {
    const alloc = std.testing.allocator;

    try expectErrorClean(alloc, "abc", &.{}, error.NoEdits);

    // EmptyOldText on the first edit: both normalised strings are released by
    // their errdefers alone. (This one crashed v0.5.5 as well.)
    try expectErrorClean(alloc, "abc", &.{ .{ .old = "", .new = "x" } }, error.EmptyOldText);
    // ...and on a later edit, after earlier strings were appended to norm_edits.
    try expectErrorClean(alloc, "abc", &.{ .{ .old = "a", .new = "X" }, .{ .old = "", .new = "y" } }, error.EmptyOldText);
    // A whitespace-only oldText is NOT empty after normalisation ("\r\n" -> "\n"),
    // so it is a NotFound; it still exercises the release of both strings.
    try expectErrorClean(alloc, "abc", &.{.{ .old = "\r\n", .new = "x" }}, error.NotFound);

    try expectErrorClean(alloc, "abc", &.{.{ .old = "zzz", .new = "x" }}, error.NotFound);
    try expectErrorClean(alloc, "aXaXa", &.{.{ .old = "X", .new = "y" }}, error.Duplicate);
    try expectErrorClean(alloc, "abcdef", &.{ .{ .old = "abcd", .new = "1" }, .{ .old = "cdef", .new = "2" } }, error.Overlap);

    // The reported crash: the result equals the input after a new_text copy was
    // already appended to `matches` (freed by hand, then again by the errdefer).
    try expectErrorClean(alloc, "say hello world", &.{.{ .old = "hello", .new = "hello" }}, error.NoChange);
    // Multi-edit, all no-ops (what a model sends when it "edits" a file back
    // to the same text).
    try expectErrorClean(alloc, "package main\n\nfunc main() {}\n", &.{
        .{ .old = "package main", .new = "package main" },
        .{ .old = "func main() {}", .new = "func main() {}" },
    }, error.NoChange);

    // A failure AFTER an earlier edit appended its new_text copy: that copy is
    // released once, by the matches errdefer.
    try expectErrorClean(alloc, "abc def", &.{ .{ .old = "abc", .new = "ABC" }, .{ .old = "zzz", .new = "q" } }, error.NotFound);
    try expectErrorClean(alloc, "abc xxx xxx", &.{ .{ .old = "abc", .new = "ABC" }, .{ .old = "xxx", .new = "q" } }, error.Duplicate);
    try expectErrorClean(alloc, "aXbXc", &.{ .{ .old = "b", .new = "B" }, .{ .old = "X", .new = "q" } }, error.Duplicate);
    try expectErrorClean(alloc, "abcdef", &.{ .{ .old = "b", .new = "B" }, .{ .old = "abcd", .new = "1" }, .{ .old = "cdef", .new = "2" } }, error.Overlap);

    // Same, on the fuzzy base: a fullwidth character elsewhere in the file makes
    // every edit match in normalised space (fullwidth parentheses U+FF08/U+FF09).
    try expectErrorClean(alloc, "abc \u{FF08}note\u{FF09}\n", &.{ .{ .old = "abc", .new = "ABC" }, .{ .old = "zzz", .new = "q" } }, error.NotFound);
    try expectErrorClean(alloc, "x \u{FF08}A\u{FF09} y \u{FF08}A\u{FF09}\n", &.{ .{ .old = "x", .new = "X" }, .{ .old = "(A)", .new = "B" } }, error.Duplicate);
    try expectErrorClean(alloc, "abcdef \u{FF08}cjk\u{FF09}\n", &.{ .{ .old = "b", .new = "B" }, .{ .old = "abcd", .new = "1" }, .{ .old = "cdef", .new = "2" } }, error.Overlap);
}

test "ownership: success paths transfer everything to the caller" {
    const alloc = std.testing.allocator;

    // Single, and several edits in one call (one new_text copy each).
    {
        const edits = [_]Edit{ .{ .old = "line2", .new = "LINE-TWO" }, .{ .old = "line3", .new = "LINE-THREE" } };
        const r = try applyEditsDetailed(alloc, "line1\nline2\nline3\n", &edits, null);
        try std.testing.expectEqual(@as(usize, 2), r.matches.len);
        try std.testing.expectEqualStrings("line1\nLINE-TWO\nLINE-THREE\n", r.new_content);
        try std.testing.expectEqualStrings("LINE-TWO", r.matches[0].new_text);
        try std.testing.expectEqualStrings("LINE-THREE", r.matches[1].new_text);
        freeResult(alloc, r);
    }
    // A no-op next to a real change: the no-op's copy is owned the same way.
    {
        const edits = [_]Edit{ .{ .old = "a", .new = "a" }, .{ .old = "c", .new = "C" } };
        const r = try applyEditsDetailed(alloc, "a b c", &edits, null);
        defer freeResult(alloc, r);
        try std.testing.expectEqualStrings("a b C", r.new_content);
    }
    // Fuzzy base; untouched lines stay byte-identical.
    {
        const edits = [_]Edit{.{ .old = "change me", .new = "changed" }};
        const r = try applyEditsDetailed(alloc, "keep \u{FF08}as is\u{FF09}\nchange me\n", &edits, null);
        defer freeResult(alloc, r);
        try std.testing.expectEqualStrings("keep \u{FF08}as is\u{FF09}\nchanged\n", r.new_content);
    }
    // An empty replacement (the surrounding spaces stay), and a replacement
    // containing CRLF (normalised to LF, like every newText).
    {
        const edits = [_]Edit{ .{ .old = "b", .new = "" }, .{ .old = "d", .new = "D\r\nE" } };
        const r = try applyEditsDetailed(alloc, "a b c d", &edits, null);
        defer freeResult(alloc, r);
        try std.testing.expectEqual(@as(usize, 2), r.matches.len);
        try std.testing.expectEqualStrings("", r.matches[0].new_text);
        try std.testing.expectEqualStrings("D\nE", r.matches[1].new_text);
        try std.testing.expectEqualStrings("a  c D\nE", r.new_content);
    }
}
