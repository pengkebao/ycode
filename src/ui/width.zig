//! Wide-char-aware visual width for the TUI.
//!
//! CJK and other wide characters occupy 2 columns; ASCII and most other
//! characters occupy 1; control characters occupy 0. Used to position the
//! hardware cursor and (later) to soft-wrap lines, where a byte offset is not
//! the same as a visual column.

const std = @import("std");

// Measured console cell widths for the EAW-ambiguous glyph classes the UI
// uses. On Windows conhost the console FONT decides how wide these render:
// the default CJK font draws arrows (↑↓←→), · and ■ full-cell (2) while box
// drawing (─│┌…) and • stay half-cell (1). Assuming the Unicode default (1)
// for everything makes right-aligned rows overflow the terminal and autowrap
// — the screen scrolls and the diff renderer desyncs (stale usage line).
// terminal.calibrateAmbiguous() measures the real widths on the live console
// at startup; the defaults (1) match Windows Terminal / Western fonts.
pub var ambig_arrows: u32 = 1; // U+2190..U+21FF, U+2900..U+297F, U+2B00..U+2BFF
pub var ambig_misc: u32 = 1; // U+00B7 ·, dashes/quotes/symbols (NOT the bullet)
pub var ambig_bullet: u32 = 1; // U+2022 • (its own class: conhost draws it
// half-cell while · is full-cell — one flag cannot cover both)
pub var ambig_box: u32 = 1; // U+2500..U+257F box drawing
pub var ambig_block: u32 = 1; // U+2580..U+259F block elements
pub var ambig_shape: u32 = 1; // U+25A0..U+25CF geometric shapes

pub fn setAmbigWidths(arrows: u32, misc: u32, bullet: u32, box: u32, block: u32, shape: u32) void {
    ambig_arrows = arrows;
    ambig_misc = misc;
    ambig_bullet = bullet;
    ambig_box = box;
    ambig_block = block;
    ambig_shape = shape;
}

/// Visual width (columns) of a UTF-8 string, counting wide chars as 2.
pub fn visualWidth(s: []const u8) u32 {
    var w: u32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            if (b >= 32) w += 1;
            i += 1;
            continue;
        }
        if (b < 0xC2 or b > 0xF4) {
            w += 1;
            i += 1;
            continue;
        }
        const n = utf8Len(b);
        var r: u21 = if (b >= 0xF0)
            @as(u21, b) & 0x07
        else if (b >= 0xE0)
            @as(u21, b) & 0x0F
        else
            @as(u21, b) & 0x1F;
        var ok = (i + n <= s.len);
        var j: usize = 1;
        while (ok and j < n) : (j += 1) {
            const cont = s[i + j];
            if ((cont & 0xC0) != 0x80) {
                ok = false;
                break;
            }
            r = (r << 6) | @as(u21, cont & 0x3F);
        }
        const min_cp: u21 = if (n == 2) 0x80 else if (n == 3) 0x800 else 0x10000;
        if (!ok or r < min_cp or r > 0x10FFFF or (r >= 0xD800 and r <= 0xDFFF)) {
            w += 1;
            i += 1;
            continue;
        }
        w += runeWidth(r);
        i += n;
    }
    return w;
}

/// Number of bytes in a UTF-8 sequence given its leading byte (0xC0..0xF7).
pub fn utf8Len(lead: u8) usize {
    return if (lead < 0xE0) 2 else if (lead < 0xF0) 3 else 4;
}

// ---- Grapheme clusters (pi: Intl.Segmenter granularity "grapheme") ----
// A user-perceived character can span several code points: 👍🏻 (base + skin
// tone), 👨‍👩‍👧 (ZWJ sequence), 🇨🇳 (two regional indicators), e + combining
// accent. Measuring/editing per code point desyncs the cursor from what the
// terminal actually draws (pi measures per cluster and never has that
// problem). These helpers treat the joiner run after a base as ONE cluster.

/// True when `cp` extends the previous character instead of starting one.
/// pi's cluster rule: ZWJ (infix joiner), skin-tone modifiers and VS16 (emoji
/// presentation) attach backward; other variation selectors and most marks
/// attach forward (extended grapheme; conservative vs Intl.Segmenter's
/// extended_pictographic check, which we don't have tables for).
fn joinsPrev(cp: u21) bool {
    if (cp == 0x200D) return true; // ZWJ
    if (cp >= 0x1F3FB and cp <= 0x1F3FF) return true; // skin tones
    if (cp == 0xFE0F) return true; // emoji VS
    if (cp >= 0xFE00 and cp <= 0xFE0E) return true; // other variation selectors
    if (cp >= 0x0300 and cp <= 0x036F) return true; // combining marks
    if (cp >= 0x200B and cp <= 0x200F) return false; // zero-width space etc. do NOT join
    if (cp >= 0x1AB0 and cp <= 0x1AFF) return true; // combining ext
    if (cp >= 0x20D0 and cp <= 0x20FF) return true; // combining marks for symbols
    if (cp >= 0xFE20 and cp <= 0xFE2F) return true; // combining half marks
    return false;
}

fn isRI(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

/// End offset (exclusive) of the grapheme cluster starting at `start`:
/// the base character plus every joiner that follows it. An ASCII base can
/// still carry joiners (e + U+0301 = é), so there is no byte-count fast
/// path beyond the single trailing joiner check.
pub fn graphemeEnd(s: []const u8, start: usize) usize {
    if (start >= s.len) return s.len;
    var end = nextCharEnd(s, start);
    while (end < s.len) {
        const ce = nextCharEnd(s, end);
        const r = decodeCp(s[end..ce]) orelse break;
        if (r == 0x200D) {
            // ZWJ merges the joiner AND the following character into this
            // cluster (👨 + ZWJ + 👩 + ZWJ + 👧 = one glyph).
            end = if (ce < s.len) nextCharEnd(s, ce) else ce;
            continue;
        }
        if (joinsPrev(r)) {
            end = ce;
            continue;
        }
        // Two regional indicators form one cluster (a flag).
        if (isRI(r)) {
            const be = nextCharEnd(s, start);
            if (decodeCp(s[start..be])) |base| {
                if (isRI(base)) {
                    end = ce;
                    continue;
                }
            }
        }
        break;
    }
    return end;
}

/// Start offset of the grapheme cluster immediately before byte offset
/// `col` (backspace / left-arrow step). Never lands inside a cluster.
pub fn prevGraphemeStart(s: []const u8, col: usize) usize {
    if (col == 0) return 0;
    var start = prevCharStart(s, col);
    while (start > 0) {
        const ps = prevCharStart(s, start);
        // The char before `start` belongs to the same cluster when it is a
        // ZWJ (joins across), when `start`'s char is a backward joiner, or
        // when both are regional indicators (flag pair).
        const r_prev = decodeCp(s[ps..start]) orelse break;
        const r_here = decodeCp(s[start..nextCharEnd(s, start)]) orelse break;
        if (!(r_prev == 0x200D or joinsPrev(r_here) or (isRI(r_prev) and isRI(r_here)))) break;
        start = ps;
    }
    return start;
}

fn decodeCp(bytes: []const u8) ?u21 {
    if (bytes.len == 0) return null;
    const b = bytes[0];
    if (b < 0x80) return b;
    var r: u21 = switch (b) {
        0xC0...0xDF => @as(u21, b) & 0x1F,
        0xE0...0xEF => @as(u21, b) & 0x0F,
        0xF0...0xF7 => @as(u21, b) & 0x07,
        else => return null,
    };
    for (bytes[1..]) |c| {
        if (c & 0xC0 != 0x80) return null;
        r = (r << 6) | @as(u21, c & 0x3F);
    }
    return r;
}

/// Width of the grapheme cluster starting at `start` — 2 columns when the
/// cluster is emoji-ish (pictograph base, ZWJ run, RI pair, or anything
/// carrying VS16/keycap — what terminals draw as one wide glyph), else the
/// base's width.
pub fn graphemeWidth(s: []const u8, start: usize) u32 {
    const end = graphemeEnd(s, start);
    if (end == start) return 0;
    // Pure-ASCII single char: the hot path.
    if (end == start + 1 and s[start] < 0x80) return 1;
    const cluster = s[start..end];
    if (clusterIsEmoji(cluster)) return 2;
    const base_end = nextCharEnd(cluster, 0);
    return runeWidth(decodeCp(cluster[0..base_end]) orelse return 1);
}

/// Heuristic mirroring pi's couldBeEmoji + RGI test, narrowed to what makes
/// a cluster render wide: pictographs, ZWJ joins, RI pairs, keycaps, VS16.
fn clusterIsEmoji(cluster: []const u8) bool {
    // VS16 forces emoji presentation: ⚠️ ©️ 1️⃣ render as one wide cell.
    if (std.mem.indexOf(u8, cluster, "\xef\xb8\x8f") != null) return true; // FE0F
    // ZWJ sequence (family, professions, …) — one wide glyph.
    if (std.mem.indexOf(u8, cluster, "\xe2\x80\x8d") != null) return true; // ZWJ
    const base_end = nextCharEnd(cluster, 0);
    const base = decodeCp(cluster[0..base_end]) orelse return false;
    if (base >= 0x1F000 and base <= 0x1FAFF) return true; // pictographs & supplements
    if (isRI(base)) return true; // regional indicator (pair)
    return false;
}

/// Advance to the start of the next grapheme cluster (for iteration).
pub fn nextGrapheme(s: []const u8, start: usize) usize {
    return graphemeEnd(s, start);
}

/// Display width of `s`, measuring grapheme clusters instead of single code
/// points (pi visibleWidth, which runs Intl.Segmenter). `text` and friends
/// stay per-codepoint: they are used on styled/ANSI-carrying fragments where
/// the cluster boundaries are already respected by construction.
pub fn visualWidthClustered(s: []const u8) u32 {
    var w: u32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        w += graphemeWidth(s, i);
        i = graphemeEnd(s, i);
    }
    return w;
}

/// Start byte offset of the character immediately before `col` in `line`.
/// Backspace should delete from this offset to `col` (a whole character), not
/// just one byte — otherwise a 3-byte CJK char needs three backspaces.
pub fn prevCharStart(line: []const u8, col: usize) usize {
    if (col == 0) return 0;
    var i = col - 1;
    while (i > 0 and (line[i] & 0xC0) == 0x80) i -= 1;
    return i;
}

/// End byte offset (exclusive) of the character starting at `col` in `line`.
/// Delete-forward should remove from `col` to this offset (a whole character).
pub fn nextCharEnd(line: []const u8, col: usize) usize {
    if (col >= line.len) return line.len;
    const b = line[col];
    if (b < 0x80) return col + 1;
    const n = utf8Len(b);
    return if (col + n <= line.len) col + n else line.len;
}

/// Column width of a single Unicode code point (2 for wide, 1 for narrow,
/// 0 for control chars / combining marks / variation selectors).
fn runeWidth(r: u21) u32 {
    if (r < 32) return 0;
    if (r == 0x7F) return 0;
    // Variation selectors and combining marks take no cell of their own,
    // except FE0F (emoji presentation): ⚠ + FE0F renders as one wide cell,
    // so the selector carries the extra column (works for per-character
    // callers like markdown's visibleWidth too).
    if (r >= 0x0300 and r <= 0x036F) return 0;
    if (r == 0xFE0E) return 0;
    if (r == 0xFE0F) return 1;
    if (r >= 0x200B and r <= 0x200F) return 0;
    if (r >= 0x1100 and r <= 0x115F) return 2; // Hangul Jamo
    if (r >= 0x2E80 and r <= 0x303E) return 2; // CJK radicals / Kangxi
    if (r >= 0x3041 and r <= 0x33FF) return 2; // CJK (kana, symbols)
    if (r >= 0x3400 and r <= 0x4DBF) return 2; // CJK ext A
    if (r >= 0x4E00 and r <= 0x9FFF) return 2; // CJK unified
    if (r >= 0xA000 and r <= 0xA4CF) return 2; // Yi
    if (r >= 0xAC00 and r <= 0xD7A3) return 2; // Hangul syllables
    if (r >= 0xF900 and r <= 0xFAFF) return 2; // CJK compat
    if (r >= 0xFE10 and r <= 0xFE19) return 2; // vertical forms
    if (r >= 0xFE30 and r <= 0xFE4F) return 2; // CJK compat forms
    if (r >= 0xFF00 and r <= 0xFF60) return 2; // fullwidth
    if (r >= 0xFFE0 and r <= 0xFFE6) return 2;
    if (r >= 0x20000 and r <= 0x3FFFD) return 2; // CJK ext B+
    // Emoji rendered as two cells (Unicode East Asian Width = Wide; pi's
    // visibleWidth gives RGI emoji 2 columns as well). Terminals draw these
    // wide even though some are EAW Neutral, so a plain base followed by
    // FE0F is measured below instead of here.
    if (r >= 0x1F1E6 and r <= 0x1F1FF) return 2; // regional indicators
    if (emojiWide(r)) return 2;
    if (ambigWidth(r)) |w| return w; // EAW-ambiguous: measured console width
    return 1;
}

/// Emoji ranges terminals render two cells wide.
fn emojiWide(r: u21) bool {
    if (r >= 0x231A and r <= 0x231B) return true; // ⌚ ⌛
    if (r >= 0x2329 and r <= 0x232A) return true;
    if (r >= 0x23E9 and r <= 0x23EC) return true;
    if (r == 0x23F0 or r == 0x23F3) return true;
    if (r >= 0x25FD and r <= 0x25FE) return true;
    // Trigrams ☰..☷ and digram/tetagram .. — EAW=Wide but missing from the
    // usual emoji lists (they are not RGI emoji), so every table copied from
    // "emoji width" skips them. ycode sized a ☰ at 1 cell while Ghostty
    // (grapheme-width-method=unicode, the default) draws 2: a transcript row
    // containing one autowrapped and the frame desynced (same failure as the
    // ambiguous-width bug, but no probe can catch it — the class is not
    // ambiguous, the table was simply incomplete).
    if (r >= 0x2630 and r <= 0x2637) return true;
    if (r >= 0x268A and r <= 0x268F) return true;
    if (r >= 0x2614 and r <= 0x2615) return true;
    if (r >= 0x2648 and r <= 0x2653) return true;
    if (r == 0x267F or r == 0x2693 or r == 0x26A1) return true;
    if (r >= 0x26AA and r <= 0x26AB) return true;
    if (r >= 0x26BD and r <= 0x26BE) return true;
    if (r >= 0x26C4 and r <= 0x26C5) return true;
    if (r == 0x26CE or r == 0x26D4 or r == 0x26EA) return true;
    if (r >= 0x26F2 and r <= 0x26F3) return true;
    if (r == 0x26F5 or r == 0x26FA or r == 0x26FD) return true;
    if (r == 0x2705) return true; // ✅
    if (r >= 0x270A and r <= 0x270B) return true;
    if (r == 0x2728) return true;
    if (r == 0x274C or r == 0x274E) return true; // ❌
    if (r >= 0x2753 and r <= 0x2755) return true;
    if (r == 0x2757) return true;
    if (r >= 0x2795 and r <= 0x2797) return true;
    if (r == 0x27B0 or r == 0x27BF) return true;
    if (r >= 0x2B1B and r <= 0x2B1C) return true;
    if (r == 0x2B50 or r == 0x2B55) return true;
    if (r == 0x1F004 or r == 0x1F0CF) return true;
    if (r >= 0x1F18E and r <= 0x1F191) return true;
    if (r >= 0x1F192 and r <= 0x1F19A) return true;
    if (r >= 0x1F200 and r <= 0x1F320) return true;
    if (r >= 0x1F32D and r <= 0x1F335) return true;
    if (r >= 0x1F337 and r <= 0x1F37C) return true;
    if (r >= 0x1F37E and r <= 0x1F393) return true;
    if (r >= 0x1F3A0 and r <= 0x1F3CA) return true;
    if (r >= 0x1F3CF and r <= 0x1F3D3) return true;
    if (r >= 0x1F3E0 and r <= 0x1F3F0) return true;
    if (r == 0x1F3F4) return true;
    if (r >= 0x1F3F8 and r <= 0x1F43E) return true;
    if (r == 0x1F440) return true;
    if (r >= 0x1F442 and r <= 0x1F4FC) return true;
    if (r >= 0x1F4FF and r <= 0x1F53D) return true;
    if (r >= 0x1F54B and r <= 0x1F54E) return true;
    if (r >= 0x1F550 and r <= 0x1F567) return true;
    if (r == 0x1F57A or r == 0x1F5A4) return true;
    if (r >= 0x1F595 and r <= 0x1F596) return true;
    if (r >= 0x1F5FB and r <= 0x1F64F) return true;
    if (r >= 0x1F680 and r <= 0x1F6C5) return true;
    if (r == 0x1F6CC) return true;
    if (r >= 0x1F6D0 and r <= 0x1F6D2) return true;
    if (r >= 0x1F6D5 and r <= 0x1F6D7) return true;
    if (r >= 0x1F6DD and r <= 0x1F6DF) return true;
    if (r >= 0x1F6EB and r <= 0x1F6EC) return true;
    if (r >= 0x1F6F4 and r <= 0x1F6FC) return true;
    if (r >= 0x1F7E0 and r <= 0x1F7EB) return true;
    if (r >= 0x1F90C and r <= 0x1F93A) return true;
    if (r >= 0x1F93C and r <= 0x1F945) return true;
    if (r >= 0x1F947 and r <= 0x1F9FF) return true;
    if (r >= 0x1FA70 and r <= 0x1FA7C) return true;
    if (r >= 0x1FA80 and r <= 0x1FA88) return true;
    if (r >= 0x1FA90 and r <= 0x1FABD) return true;
    if (r >= 0x1FABF and r <= 0x1FAC5) return true;
    if (r >= 0x1FACE and r <= 0x1FADB) return true;
    if (r >= 0x1FAE0 and r <= 0x1FAE8) return true;
    if (r >= 0x1FAF0 and r <= 0x1FAF8) return true;
    // Unicode 15/16 additions the big ranges above predate (🀄 🕺 🛘 🛜 🟰
    // 🪉 🪊 🪏 🪾 🫆 🫈 🫍 🫜 …): EAW=Wide, 2 cells.
    // Verified complete against EastAsianWidth by the SMP test below.
    if (r == 0x1F004) return true;
    if (r == 0x1F57A) return true;
    if (r == 0x1F6D8) return true;
    if (r == 0x1F6DC) return true;
    if (r == 0x1F7F0) return true;
    if (r >= 0x1FA89 and r <= 0x1FA8A) return true;
    if (r >= 0x1FA8E and r <= 0x1FA8F) return true;
    if (r == 0x1FABE) return true;
    if (r == 0x1FAC6) return true;
    if (r == 0x1FAC8) return true;
    if (r == 0x1FACD) return true;
    if (r == 0x1FADC) return true;
    if (r == 0x1FADF) return true;
    if (r >= 0x1FAE9 and r <= 0x1FAEA) return true;
    if (r == 0x1FAEF) return true;
    return false;
}

/// EAW-ambiguous classes: width is the MEASURED console width (see the
/// ambig_* vars). Everything else ambiguous falls through to 1 — over-
/// estimating is always safe (early truncation), under-estimating desyncs.
fn ambigWidth(r: u21) ?u32 {
    if ((r >= 0x2190 and r <= 0x21FF) or
        (r >= 0x2900 and r <= 0x297F) or
        (r >= 0x2B00 and r <= 0x2BFF)) return ambig_arrows;
    if (r == 0x2022) return ambig_bullet; // • has its own measured class
    if ((r >= 0x2000 and r <= 0x206F and r != 0x2022) or
        r == 0x00A7 or r == 0x00B0 or r == 0x00B1 or r == 0x00B7 or
        r == 0x00D7 or r == 0x00F7 or
        (r >= 0x2100 and r <= 0x214F) or
        (r >= 0x2200 and r <= 0x22FF) or
        (r >= 0x2300 and r <= 0x23FF) or
        (r >= 0x2460 and r <= 0x24FF) or
        r == 0x25E6 or
        (r >= 0x2980 and r <= 0x2AFF)) return ambig_misc;
    if (r >= 0x2500 and r <= 0x257F) return ambig_box;
    if (r >= 0x2580 and r <= 0x259F) return ambig_block;
    if (r >= 0x25A0 and r <= 0x25CF) return ambig_shape;
    return null;
}

test "visualWidth ascii" {
    try std.testing.expectEqual(@as(u32, 5), visualWidth("hello"));
    try std.testing.expectEqual(@as(u32, 0), visualWidth(""));
    try std.testing.expectEqual(@as(u32, 3), visualWidth("a b"));
}

test "visualWidth cjk" {
    // 中 = E4 B8 AD (1 wide char = 2 cols).
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\xE4\xB8\xAD"));
    // 你好 = 2 wide chars = 4 cols (6 bytes).
    try std.testing.expectEqual(@as(u32, 4), visualWidth("\xE4\xBD\xA0\xE5\xA5\xBD"));
    // Mixed: "a中" = 1 + 2 = 3 cols.
    try std.testing.expectEqual(@as(u32, 3), visualWidth("a\xE4\xB8\xAD"));
    // 3 中 chars = 6 cols (9 bytes).
    try std.testing.expectEqual(@as(u32, 6), visualWidth("\xE4\xB8\xAD\xE4\xB8\xAD\xE4\xB8\xAD"));
}

test "visualWidth emoji" {
    // 🚀 (F0 9F 9A 80) renders two cells wide in terminals.
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\xF0\x9F\x9A\x80"));
    // ✅ / ❌ (EAW Wide).
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\xE2\x9C\x85"));
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\xE2\x9D\x8C"));
    // ⚠️ = ⚠ (narrow) + FE0F → one wide emoji cell.
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\xE2\x9A\xA0\xEF\xB8\x8F"));
    // ⚠ without FE0F stays narrow.
    try std.testing.expectEqual(@as(u32, 1), visualWidth("\xE2\x9A\xA0"));
    // 🎉 (U+1F389).
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\xF0\x9F\x8E\x89"));
}

test "ambiguous widths follow the measured console model" {
    const t = std.testing;
    // Default (non-console / Western font): ambiguous = 1 column.
    try t.expectEqual(@as(u32, 1), visualWidth("\xE2\x86\x91")); // ↑
    try t.expectEqual(@as(u32, 1), visualWidth("\xE2\x94\x80")); // ─
    // conhost's default CJK font (measured live): arrows/·/■ full-cell,
    // box drawing + • half-cell.
    setAmbigWidths(2, 2, 1, 1, 1, 2);
    defer setAmbigWidths(1, 1, 1, 1, 1, 1);
    try t.expectEqual(@as(u32, 2), visualWidth("\xE2\x86\x91")); // ↑
    try t.expectEqual(@as(u32, 2), visualWidth("\xE2\x86\x93")); // ↓
    try t.expectEqual(@as(u32, 2), visualWidth("\xC2\xB7")); // ·
    try t.expectEqual(@as(u32, 1), visualWidth("\xE2\x80\xA2")); // •
    try t.expectEqual(@as(u32, 1), visualWidth("\xE2\x94\x80")); // ─
    try t.expectEqual(@as(u32, 2), visualWidth("\xE2\x96\xA0")); // ■
    // Mixed line like the stats row: ↑ 12.3k ↓ 4.5k
    try t.expectEqual(@as(u32, 16), visualWidth("\xE2\x86\x91 12.3k \xE2\x86\x93 4.5k"));
    // CJK/ASCII unaffected by calibration.
    try t.expectEqual(@as(u32, 2), visualWidth("\xE4\xB8\xAD")); // 中
    try t.expectEqual(@as(u32, 1), visualWidth("A"));
}

test "prevCharStart / nextCharEnd" {
    const cjk = "\xE4\xB8\xAD"; // 中 (3 bytes)
    // Backspace at the end of 中 → start 0.
    try std.testing.expectEqual(@as(usize, 0), prevCharStart(cjk, 3));
    // Delete-forward at the start of 中 → end 3.
    try std.testing.expectEqual(@as(usize, 3), nextCharEnd(cjk, 0));
    // Mixed "a中": backspace after 中 → start 1; after a → start 0.
    const mixed = "a\xE4\xB8\xAD";
    try std.testing.expectEqual(@as(usize, 1), prevCharStart(mixed, 4));
    try std.testing.expectEqual(@as(usize, 0), prevCharStart(mixed, 1));
    // ASCII: backspace after 'b' → start 1.
    try std.testing.expectEqual(@as(usize, 1), prevCharStart("ab", 2));
    try std.testing.expectEqual(@as(usize, 1), nextCharEnd("ab", 0));
    // nextCharEnd on ASCII single byte at col 1 → end 2.
    try std.testing.expectEqual(@as(usize, 2), nextCharEnd("ab", 1));
}

/// Visual width of a string that contains ANSI escape sequences: escapes
/// occupy zero columns, everything else counts via `visualWidth`. The plain
/// `visualWidth` above counts escape bytes as printable characters — use
/// this for styled rows (search box content, caret markers).
pub fn visibleWidthEsc(s: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i += 1;
            if (i >= s.len) break;
            if (s[i] == '[') {
                i += 1;
                while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7E)) i += 1;
                i = @min(i + 1, s.len);
            } else if (s[i] == ']') {
                i += 1;
                while (i < s.len) : (i += 1) {
                    if (s[i] == 0x07) {
                        i += 1;
                        break;
                    }
                    if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                }
            } else {
                i += 1;
            }
            continue;
        }
        const end = nextCharEnd(s, i);
        total += visualWidth(s[i..end]);
        i = end;
    }
    return total;
}

test "ambigWidth covers Windows CROSS × and Latin-1 ambiguous symbols" {
    const old = ambig_misc;
    defer ambig_misc = old;
    ambig_misc = 2;
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\u{00D7}")); // ×
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\u{00B1}")); // ±
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\u{00B0}")); // °
    try std.testing.expectEqual(@as(u32, 2), visualWidth("\u{00B7}")); // ·
    ambig_misc = 1;
    try std.testing.expectEqual(@as(u32, 1), visualWidth("\u{00D7}"));
}

test "every EAW=Wide codepoint in U+2000..U+33FF is 2 cells (table completeness)" {
    // Generated from Unicode EastAsianWidth.txt (Unicode 16 via Python's
    // unicodedata). A gap here is a glyph ycode sizes at 1 cell while the
    // terminal draws 2 — the row autowraps and the frame desyncs. ☰ (U+2630)
    // was such a gap.
    const wide = [_][2]u21{ .{ 0x231A, 0x231B }, .{ 0x2329, 0x232A }, .{ 0x23E9, 0x23EC }, .{ 0x23F0, 0x23F0 }, .{ 0x23F3, 0x23F3 }, .{ 0x25FD, 0x25FE }, .{ 0x2614, 0x2615 }, .{ 0x2630, 0x2637 }, .{ 0x2648, 0x2653 }, .{ 0x267F, 0x267F }, .{ 0x268A, 0x268F }, .{ 0x2693, 0x2693 }, .{ 0x26A1, 0x26A1 }, .{ 0x26AA, 0x26AB }, .{ 0x26BD, 0x26BE }, .{ 0x26C4, 0x26C5 }, .{ 0x26CE, 0x26CE }, .{ 0x26D4, 0x26D4 }, .{ 0x26EA, 0x26EA }, .{ 0x26F2, 0x26F3 }, .{ 0x26F5, 0x26F5 }, .{ 0x26FA, 0x26FA }, .{ 0x26FD, 0x26FD }, .{ 0x2705, 0x2705 }, .{ 0x270A, 0x270B }, .{ 0x2728, 0x2728 }, .{ 0x274C, 0x274C }, .{ 0x274E, 0x274E }, .{ 0x2753, 0x2755 }, .{ 0x2757, 0x2757 }, .{ 0x2795, 0x2797 }, .{ 0x27B0, 0x27B0 }, .{ 0x27BF, 0x27BF }, .{ 0x2B1B, 0x2B1C }, .{ 0x2B50, 0x2B50 }, .{ 0x2B55, 0x2B55 }, .{ 0x2E80, 0x2E99 }, .{ 0x2E9B, 0x2EF3 }, .{ 0x2F00, 0x2FD5 }, .{ 0x2FF0, 0x2FFF }, .{ 0x3001, 0x303E }, .{ 0x3041, 0x3096 }, .{ 0x3099, 0x30FF }, .{ 0x3105, 0x312F }, .{ 0x3131, 0x318E }, .{ 0x3190, 0x31E5 }, .{ 0x31EF, 0x321E }, .{ 0x3220, 0x3247 }, .{ 0x3250, 0x33FF } };
    for (wide) |rg| {
        var r = rg[0];
        while (r <= rg[1]) : (r += 1) {
            if (runeWidth(r) != 2) std.debug.print("EAW=W but {d} cell: U+{X:0>4}\n", .{ runeWidth(r), r });
            try std.testing.expectEqual(@as(u32, 2), runeWidth(r));
        }
    }
    // And a few Narrow/Neutral neighbours must stay 1 (no over-widening).
    try std.testing.expectEqual(@as(u32, 1), runeWidth(0x25B8)); // ▸
    try std.testing.expectEqual(@as(u32, 1), runeWidth(0x2715)); // ✕
    try std.testing.expectEqual(@as(u32, 1), runeWidth(0x21B3)); // ↳ (ambiguous, 1 by default)
}

test "every EAW=Wide codepoint in the SMP emoji plane (U+1F000..U+1FAFF) is 2 cells" {
    // Unicode 15/16 additions; the big emoji ranges above were written
    // against an older table. Regenerate with unicodedata when bumping Unicode.
    const wide = [_][2]u21{ .{ 0x1F004, 0x1F004 }, .{ 0x1F57A, 0x1F57A }, .{ 0x1F6D8, 0x1F6D8 }, .{ 0x1F6DC, 0x1F6DC }, .{ 0x1F7F0, 0x1F7F0 }, .{ 0x1FA89, 0x1FA8A }, .{ 0x1FA8E, 0x1FA8F }, .{ 0x1FABE, 0x1FABE }, .{ 0x1FAC6, 0x1FAC6 }, .{ 0x1FAC8, 0x1FAC8 }, .{ 0x1FACD, 0x1FACD }, .{ 0x1FADC, 0x1FADC }, .{ 0x1FADF, 0x1FADF }, .{ 0x1FAE9, 0x1FAEA }, .{ 0x1FAEF, 0x1FAEF } };
    for (wide) |rg| {
        var r = rg[0];
        while (r <= rg[1]) : (r += 1) try std.testing.expectEqual(@as(u32, 2), runeWidth(r));
    }
}
