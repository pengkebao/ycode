//! Display sanitizer for Windows conhost.
//!
//! The console's default CJK font (SimSun/NSimSun on zh-CN) has NO emoji,
//! NO supplementary-plane glyphs, and NO dingbat glyphs — they render as
//! .notdef boxes (the "乱码" the user sees when a model reply uses 🔍🛠️✏️🐛
//! bullets). Strip those codepoints from displayed transcript text. The
//! model's own context (session history) is untouched: this is a display
//! layer only.
//!
//! Coverage was verified against the installed font's cmap table, not
//! guessed: SimSun/NSimSun/DengXian all lack U+2800-U+28FF (braille),
//! U+2580 (▀), U+2700-U+27BF (dingbats), and everything above U+FFFF.

const std = @import("std");
const builtin = @import("builtin");

/// True when `cp` has no glyph in the Windows console's CJK font and must
/// be dropped from displayed text.
fn unrenderable(cp: u21) bool {
    if (cp > 0xFFFF) return true; // supplementary plane: emoji, CJK ext B
    if (cp >= 0x2600 and cp <= 0x27BF and cp != 0x2605 and cp != 0x2606) return true; // ★☆ stay
    if (cp >= 0x2B00 and cp <= 0x2BFF) return true; // ⭐ and friends
    if (cp >= 0xFE00 and cp <= 0xFE0F) return true; // variation selectors
    if (cp == 0x200D) return true; // ZWJ (emoji sequences)
    if (cp >= 0xE000 and cp <= 0xF8FF) return true; // private use area
    return false;
}

/// Whether displayed transcript text should drop codepoints missing from
/// classic Windows conhost's CJK font (SimSun/NSimSun). Defaults to true on
/// Windows; TUI.init clears this on Windows Terminal / VS Code / ConEmu where
/// the font renders emoji, dingbats, and supplementary-plane glyphs natively.
pub var strip_unrenderable: bool = (builtin.os.tag == .windows);

/// Append `src` to `out`, dropping the codepoints the Windows console font
/// cannot render when `strip_unrenderable` is active. On non-Windows platforms
/// (and Windows Terminal) this is a verbatim copy.
///
/// Streaming-safe: a trailing INCOMPLETE UTF-8 sequence (a delta may end
/// mid-character) is copied through so the next chunk completes it.
pub fn appendSanitized(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), src: []const u8) !void {
    appendSanitizedImpl(alloc, out, src, strip_unrenderable) catch return;
}

fn appendSanitizedImpl(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), src: []const u8, active: bool) !void {
    if (!active) {
        out.appendSlice(alloc, src) catch return;
        return;
    }
    var rest = src;
    while (rest.len > 0) {
        const lead = rest[0];
        const want: u3 = switch (lead) {
            0x00...0x7F => 1,
            0xC2...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF4 => 4,
            else => 1, // invalid lead byte (0x80-0xC1, 0xF5-0xFF)
        };
        if (rest.len < want) {
            // Trailing partial sequence: keep it, the next chunk completes
            // it.
            out.appendSlice(alloc, rest) catch return;
            return;
        }
        const cp: u21 = switch (want) {
            1 => if (lead >= 0x80) {
                // Invalid lead byte: the console would show a box for it
                // anyway — drop it and resync on the next boundary.
                rest = rest[1..];
                continue;
            } else lead,
            2 => std.unicode.utf8Decode2(rest[0..2].*) catch {
                rest = rest[1..]; // corrupt: drop lead byte, resync
                continue;
            },
            3 => std.unicode.utf8Decode3(rest[0..3].*) catch {
                rest = rest[1..];
                continue;
            },
            4 => std.unicode.utf8Decode4(rest[0..4].*) catch {
                rest = rest[1..];
                continue;
            },
            else => unreachable,
        };
        if (!unrenderable(cp)) out.appendSlice(alloc, rest[0..want]) catch return;
        rest = rest[want..];
    }
}

test "keeps ascii and CJK" {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendSanitizedImpl(std.testing.allocator, &out, "hello 世界\n", true);
    try std.testing.expectEqualStrings("hello 世界\n", out.items);
}

test "drops emoji and dingbats, keeps star" {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    // 🔍 U+1F50D, 🛠 U+1F6E0, ✏ U+270F, 🐛 U+1F41B, ✗ U+2717, ★ U+2605
    try appendSanitizedImpl(std.testing.allocator, &out, "\xF0\x9F\x94\x8D \xF0\x9F\x9B\xA0\xEF\xB8\x8F \xE2\x9C\x8F \xF0\x9F\x90\x9B \xE2\x9C\x97 \xE2\x98\x85", true);
    // Expect: the 5 spaces, every emoji/dingbat dropped, ★ kept.
    try std.testing.expectEqualStrings("     \xE2\x98\x85", out.items);
}

test "keeps trailing partial sequence" {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    // "a" + first two bytes of 世 (E4 B8 96)
    try appendSanitizedImpl(std.testing.allocator, &out, "a\xE4\xB8", true);
    try std.testing.expectEqualStrings("a\xE4\xB8", out.items);
}

test "drops lone invalid byte" {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendSanitizedImpl(std.testing.allocator, &out, "a\xFFb", true);
    try std.testing.expectEqualStrings("ab", out.items);
}

test "inactive is verbatim" {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendSanitizedImpl(std.testing.allocator, &out, "🔍 ok", false);
    try std.testing.expectEqualStrings("🔍 ok", out.items);
}
