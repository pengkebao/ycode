//! Key parsing for the TUI (Phase G).
//!
//! Splits into a pure, testable `parseKey` (bytes → Key) and an I/O `readKey`
//! that collects a full byte sequence from the terminal (handling ESC
//! sequences with a short timeout for standalone Escape).
//!
//! Supports: printable chars, special keys, arrow/home/end/pgup/pgdn, F1-F12,
//! Ctrl/Alt combinations, and both CSI (`ESC [`) and SS3 (`ESC O`) sequences.

const std = @import("std");
const tty_log = @import("tty_log.zig");
const builtin = @import("builtin");
const keys_windows = if (builtin.os.tag == .windows) @import("keys_windows.zig") else struct {};

// termios cc[] indices (differ by platform).
pub const CC_VMIN: usize = if (builtin.os.tag == .linux) 6 else 16;
pub const CC_VTIME: usize = if (builtin.os.tag == .linux) 5 else 17;

/// A 0-based screen cell reported by a mouse event.
pub const MouseCell = struct {
    col: u16,
    row: u16,
};

/// A press with a click count: 1 = single (cursor/click), 2 = double
/// (select word), 3 = triple (select line) — terminal-emulator encoded.
pub const MouseClick = struct {
    cell: MouseCell,
    clicks: u8 = 1,
};


// ---- Terminal resize notification (SIGWINCH on POSIX, WINDOW_BUFFER_SIZE
// events on Windows) ----

/// Set by the resize source (one atomic store), consumed by KeyReader.fill
/// after every poll. Module-level because signal handlers carry no context.
var sigwinch_flag = std.atomic.Value(bool).init(false);

const WinchWindows = struct {
    /// No SIGWINCH on Windows: the console delivers WINDOW_BUFFER_SIZE
    /// events, which keys_windows converts to a sigwinch flag.
    pub fn installWinchHandler() void {}
    pub fn restoreWinchHandler() void {
        sigwinch_flag.store(false, .release);
    }
    /// Windows resize flag accessor (keys_windows writes it directly).
    pub fn winchFlag() *std.atomic.Value(bool) {
        return &sigwinch_flag;
    }
};

const WinchPosix = struct {
    /// The disposition SIGWINCH had before installWinchHandler, for restore.
    var old_winch_action: ?std.posix.Sigaction = null;

    fn onWinchSignal(_: std.posix.SIG) callconv(.c) void {
        sigwinch_flag.store(true, .release);
    }

    /// Deliver SIGWINCH to `onWinchSignal` (pi: process.stdout.on("resize")).
    /// Idempotent: setupTerminal runs again after the external editor.
    pub fn installWinchHandler() void {
        if (old_winch_action != null) return;
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = onWinchSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.WINCH, &act, &old);
        old_winch_action = old;
    }

    /// Put SIGWINCH back the way the process found it.
    pub fn restoreWinchHandler() void {
        const old = old_winch_action orelse return;
        std.posix.sigaction(std.posix.SIG.WINCH, &old, null);
        old_winch_action = null;
        sigwinch_flag.store(false, .release);
    }
};

const winch = if (builtin.os.tag == .windows) WinchWindows else WinchPosix;

pub fn installWinchHandler() void {
    winch.installWinchHandler();
}
pub fn restoreWinchHandler() void {
    winch.restoreWinchHandler();
}

/// Windows resize flag accessor (keys_windows writes it directly).
pub fn winchFlag() *std.atomic.Value(bool) {
    return &sigwinch_flag;
}

/// A parsed key event.
pub const Key = union(enum) {
    escape,
    enter,
    shift_enter,
    tab,
    shift_tab,
    space,
    backspace,
    insert,
    delete,
    home,
    end,
    page_up,
    page_down,
    up,
    down,
    left,
    right,
    /// The terminal was resized (SIGWINCH); the caller re-measures and does
    /// a full repaint. Never produced by parseKey, only by nextKey.
    resize,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    /// Terminal mouse wheel (SGR encoding, button bit 64; low bits 0=up,
    /// 1=down). `alt` scrolls faster (pi: ALT_WHEEL_SCROLL_MULTIPLIER).
    /// `col`/`row` are the 0-based cell under the wheel so the editor can
    /// claim events landing on its own rows.
    wheel: struct {
        down: bool,
        alt: bool,
        col: u16,
        row: u16,
    },
    /// A bracketed paste chunk: up to 16 KiB of literal clipboard bytes.
    /// Owned by the key_reader's paste allocator — the consumer frees.
    paste: struct {
        bytes: [*]const u8,
        len: u16,
    },
    /// A left-button mouse press at a 0-based screen cell (SGR encoding):
    /// the "Jump to latest message" label, the scrollbar, the search buttons.
    mouse_click: MouseClick,
    /// Pointer motion with the left button held (scrollbar dragging).
    mouse_drag: MouseCell,
    /// Pointer motion with no button held (hover; needs all-motion tracking).
    mouse_move: MouseCell,
    /// The left button was released.
    mouse_release: MouseCell,
    /// The terminal window gained / lost focus (mode 1004).
    focus_in,
    focus_out,
    /// Ctrl+End (jump to latest message) / Ctrl+Home.
    ctrl_end,
    ctrl_home,
    /// Ctrl+Up/Down, optionally with Shift (jump between user messages).
    ctrl_up,
    ctrl_down,
    ctrl_shift_up,
    ctrl_shift_down,
    /// Alt+Up / Alt+Down: restore a queued follow-up message (pi:
    /// app.message.dequeue); alt+down is unused but parses for symmetry.
    alt_up,
    alt_down,
    /// A typed character with optional modifiers. For plain letters, ctrl/alt
    /// are false and `c` is the character. For ctrl+letter, ctrl is true and
    /// `c` is the lowercase letter. For alt+letter, alt is true. `shift` is
    /// only reported together with ctrl (ctrl+shift+f), where the terminal's
    /// keyboard protocol can tell the two apart.
    char: struct {
        c: u8,
        ctrl: bool,
        alt: bool,
        shift: bool = false,
    },
    /// A multi-byte UTF-8 character (CJK, emoji, etc.). `bytes` holds up to 4
    /// bytes, `len` is the number of valid bytes. Carries the raw UTF-8 so the
    /// editor can insert it byte-for-byte.
    text: struct {
        bytes: [4]u8,
        len: u8,
    },
    unknown,
};

/// Number of bytes in a UTF-8 sequence given its leading byte (0xC0..0xF7).
fn utf8Len(lead: u8) usize {
    return if (lead < 0xE0) 2
    else if (lead < 0xF0) 3
    else 4;
}

/// Canonical string for a key (for keybinding matching + display).
/// Writes into `buf`; returns the used slice, or null if it doesn't fit.
pub fn keyToString(key: Key, buf: []u8) ?[]const u8 {
    if (key == .text) {
        const t = key.text;
        if (buf.len < t.len) return null;
        @memcpy(buf[0..t.len], t.bytes[0..t.len]);
        return buf[0..t.len];
    }
    if (key != .char) {
        const name = @tagName(key);
        if (buf.len < name.len) return null;
        @memcpy(buf[0..name.len], name);
        return buf[0..name.len];
    }
    const ch = key.char;
    if (ch.ctrl and ch.alt) {
        const s = std.fmt.bufPrint(buf, "ctrl+alt+{c}", .{ch.c}) catch return null;
        return s;
    }
    if (ch.ctrl) {
        const s = std.fmt.bufPrint(buf, "ctrl+{c}", .{ch.c}) catch return null;
        return s;
    }
    if (ch.alt) {
        const s = std.fmt.bufPrint(buf, "alt+{c}", .{ch.c}) catch return null;
        return s;
    }
    if (buf.len < 1) return null;
    buf[0] = ch.c;
    return buf[0..1];
}

/// A decoded SGR mouse event (`ESC [ < button ; col ; row M|m`). `col`/`row`
/// are 0-based screen cells (the terminal sends them 1-based).
pub const SgrMouse = struct {
    button: usize,
    col: u16,
    row: u16,
    release: bool,
    /// 1 = single, 2 = double, 3 = triple click (terminal emulators encode
    /// quick successive presses this way; everything else stays 1).
    clicks: u8 = 1,
};

/// Parse one complete SGR mouse sequence. Returns null for anything that is
/// not exactly `ESC [ < <button> ; <col> ; <row> M|m`.
pub fn parseSgrMouse(data: []const u8) ?SgrMouse {
    if (data.len < 9 or !std.mem.startsWith(u8, data, "\x1b[<")) return null;
    const last = data[data.len - 1];
    if (last != 'M' and last != 'm') return null;
    var body = data[3 .. data.len - 1];
    // Multi-click suffix (xterm): ";32;32" appended for double, ";3;3" for
    // triple. Strip it before the standard fields are parsed.
    var clicks: u8 = 1;
    // The multi-click suffix adds a 4th+5th field, so it can only be
    // present when the body has four semicolons — coordinates never
    // collide with it.
    const semis = std.mem.count(u8, body, ";");
    if (semis == 4) {
        if (std.mem.endsWith(u8, body, ";32;32")) {
            body = body[0 .. body.len - ";32;32".len];
            clicks = 2;
        } else if (std.mem.endsWith(u8, body, ";3;3")) {
            body = body[0 .. body.len - ";3;3".len];
            clicks = 3;
        }
    }
    var it = std.mem.splitScalar(u8, body, ';');
    const button = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return null;
    const col = std.fmt.parseInt(u16, it.next() orelse "", 10) catch return null;
    const row = std.fmt.parseInt(u16, it.next() orelse "", 10) catch return null;
    if (it.next() != null) return null; // extra fields: not an SGR mouse event
    return .{
        .button = button,
        .col = col -| 1,
        .row = row -| 1,
        .release = last == 'm',
        .clicks = clicks,
    };
}

/// Parse a complete key byte sequence into a Key. Returns null if unrecognized.
pub fn parseKey(data: []const u8) ?Key {
    if (data.len == 0) return null;
    const b = data[0];
    if (b != 27) {
        // Multi-byte UTF-8 leading byte: consume the full sequence.
        if (b >= 0xC0) {
            const expected = utf8Len(b);
            if (data.len < expected) return null;
            var t: [4]u8 = undefined;
            @memcpy(t[0..expected], data[0..expected]);
            return .{ .text = .{ .bytes = t, .len = @intCast(expected) } };
        }
        return parseSingleByte(b);
    }

    // SGR mouse: ESC [ < button ; col ; row M|m (0-based cells are returned).
    // Button bits: the low two are the button (3 = none), 4 shift, 8 alt,
    // 16 ctrl, 32 motion, 64 wheel.
    if (std.mem.startsWith(u8, data, "\x1b[<")) {
        const m = parseSgrMouse(data) orelse return null;
        const cell: MouseCell = .{ .col = m.col, .row = m.row };
        if (m.button & 64 != 0) {
            // Wheel: the low bits give the direction (0=up, 1=down).
            const alt = m.button & 8 != 0;
            return switch (m.button & 3) {
                0 => .{ .wheel = .{ .down = false, .alt = alt, .col = cell.col, .row = cell.row } },
                1 => .{ .wheel = .{ .down = true, .alt = alt, .col = cell.col, .row = cell.row } },
                else => null,
            };
        }
        const button = m.button & 3;
        // pi: release wins over motion, motion over press.
        if (m.release) return if (button == 0) .{ .mouse_release = cell } else null;
        if (m.button & 32 != 0) {
            // Motion: a drag with the left button held, a hover with none.
            if (button == 0) return .{ .mouse_drag = cell };
            if (button == 3) return .{ .mouse_move = cell };
            return null;
        }
        if (button != 0) return null; // middle/right buttons are not used
        return .{ .mouse_click = .{ .cell = cell, .clicks = m.clicks } };
    }
    if (data.len == 1) return .escape;
    const b1 = data[1];
    if (b1 == '[') return parseCsi(data[2..], false);
    if (b1 == 'O') return parseCsi(data[2..], true);
    // ESC ESC
    if (b1 == 27) return .{ .char = .{ .c = '[', .ctrl = true, .alt = true } };
    // Specific keys first (before the ctrl range, which would swallow them).
    if (b1 == 13) return .{ .char = .{ .c = '\r', .ctrl = false, .alt = true } }; // alt+enter
    if (b1 == 127 or b1 == 8) return .{ .char = .{ .c = ' ', .ctrl = false, .alt = true } }; // alt+backspace
    // ESC + ctrl+letter (1..=26) = ctrl+alt+letter.
    if (b1 >= 1 and b1 <= 26) return .{ .char = .{ .c = b1 + 96, .ctrl = true, .alt = true } };
    // ESC + printable = alt+letter.
    if (b1 >= 32 and b1 < 127) return .{ .char = .{ .c = b1, .ctrl = false, .alt = true } };
    return .escape;
}

fn parseSingleByte(b: u8) ?Key {
    switch (b) {
        9 => return .tab,
        13 => return .enter, // \r = Enter (submit)
        10 => return .shift_enter, // \n = Ctrl+J / Shift+Enter (newline)
        127, 8 => return .backspace,
        32 => return .space,
        else => {},
    }
    // Ctrl+letter: bytes 1..=26 map to a..z (checked after the named keys above,
    // which overlap the range — e.g. \r=13 is enter, not ctrl+m).
    if (b >= 1 and b <= 26) return .{ .char = .{ .c = b + 96, .ctrl = true, .alt = false } };
    if (b >= 32 and b < 127) return .{ .char = .{ .c = b, .ctrl = false, .alt = false } };
    return null;
}

/// Kitty CSI-u body: `<codepoint>[:<shifted>[:<base>]];<mod>[:<event>]`.
const KittyU = struct {
    codepoint: usize,
    shifted: ?usize,
    mod: usize, // 1-indexed bitmask: 1=none, 2=shift, 3=shift+alt, 4=alt, 5=shift+ctrl, ...
    event: u8, // 1=press, 2=repeat, 3=release (1 when absent)
};

/// Parse the body of a Kitty keyboard-protocol CSI-u sequence (without the
/// leading `ESC [` and trailing `u`).
fn parseKittyU(body: []const u8) ?KittyU {
    const semi = std.mem.lastIndexOfScalar(u8, body, ';') orelse {
        const cp = std.fmt.parseInt(usize, body, 10) catch return null;
        return .{ .codepoint = cp, .shifted = null, .mod = 1, .event = 1 };
    };
    const cp_part = body[0..semi];
    const mod_part = body[semi + 1 ..];
    // mod: digits before the first ':'; the digits after it are the event type.
    const colon_mod = std.mem.indexOfScalar(u8, mod_part, ':') orelse mod_part.len;
    const mod = std.fmt.parseInt(usize, mod_part[0..colon_mod], 10) catch 1;
    var event: u8 = 1;
    if (colon_mod < mod_part.len) {
        const ev = std.fmt.parseInt(u8, mod_part[colon_mod + 1 ..], 10) catch 1;
        if (ev >= 1 and ev <= 3) event = ev;
    }
    // codepoint: digits before the first ':' in cp_part.
    const colon_cp = std.mem.indexOfScalar(u8, cp_part, ':') orelse cp_part.len;
    const codepoint = std.fmt.parseInt(usize, cp_part[0..colon_cp], 10) catch return null;
    // shifted: digits after the first ':' up to the next ':' (or end).
    var shifted: ?usize = null;
    if (colon_cp < cp_part.len) {
        const rest = cp_part[colon_cp + 1 ..];
        const colon2 = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        if (colon2 > 0) shifted = std.fmt.parseInt(usize, rest[0..colon2], 10) catch null;
    }
    return .{ .codepoint = codepoint, .shifted = shifted, .mod = mod, .event = event };
}

/// Encode a Unicode codepoint into UTF-8. Returns the byte count, or 0 if invalid.
fn encodeUtf8(cp: usize, buf: *[4]u8) usize {
    if (cp < 0x80) {
        buf[0] = @intCast(cp);
        return 1;
    } else if (cp < 0x800) {
        buf[0] = @intCast(0xC0 | (cp >> 6));
        buf[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        buf[0] = @intCast(0xE0 | (cp >> 12));
        buf[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        buf[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    } else if (cp < 0x110000) {
        // Surrogates (D800-DFFF) and non-characters must not be encoded —
        // a Kitty CSI-u sequence with such a codepoint would poison the
        // buffer: every later decode step treats the bytes as invalid and
        // miscounts columns.
        if (cp >= 0xD800 and cp <= 0xDFFF) return 0;
        buf[0] = @intCast(0xF0 | (cp >> 18));
        buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        buf[3] = @intCast(0x80 | (cp & 0x3F));
        return 4;
    }
    return 0;
}

/// Up/Down with Ctrl (and optionally Shift) are their own keys (jump between
/// user messages); every other modifier combination is the plain arrow.
fn verticalArrow(up: bool, ctrl: bool, shift: bool, alt: bool) Key {
    if (alt and !ctrl) return if (up) .alt_up else .alt_down;
    if (ctrl) {
        if (up) return if (shift) .ctrl_shift_up else .ctrl_up;
        return if (shift) .ctrl_shift_down else .ctrl_down;
    }
    return if (up) .up else .down;
}

/// Parse the body of a CSI (`ESC [`) or SS3 (`ESC O`) sequence.
fn parseCsi(params: []const u8, ss3: bool) ?Key {
    if (params.len == 0) return null;
    const final = params[params.len - 1];

    if (ss3) {
        // SS3: a single final byte.
        return switch (params[0]) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            else => null,
        };
    }

    // Kitty keyboard protocol: CSI <codepoint>[:<shifted>[:<base>]];<mod>[:<event>] u.
    // With flag 2 (report event types) every reported key also has a release
    // event (event=3), which must be dropped (pi filters these in the TUI loop).
    if (final == 'u') {
        const body = params[0 .. params.len - 1];
        const k = parseKittyU(body) orelse return null;
        if (k.event == 3) return null; // key release
        // modifier is 0-indexed: shift=1, alt=2, ctrl=4, super=8 (k.mod is 1-indexed).
        const modifier = k.mod - 1;
        const is_shift = modifier & 1 != 0;
        const is_alt = modifier & 2 != 0;
        const is_ctrl = modifier & 4 != 0;
        // Enter (13) / KP_Enter (57414): shift → newline, else submit.
        // alt → alt+enter (steering follow-up submit; pi: app.message.followUp).
        if (k.codepoint == 13 or k.codepoint == 57414) {
            if (is_alt) return .{ .char = .{ .c = '\r', .ctrl = false, .alt = true } };
            return if (is_shift) .shift_enter else .enter;
        }
        if (k.codepoint == 27) return .escape;
        // Kitty functional keys (PUA): pi's KITTY_FUNCTIONAL_KEY_EQUIVALENTS.
        switch (k.codepoint) {
            57417 => return .left,
            57418 => return .right,
            57419 => return verticalArrow(true, is_ctrl, is_shift, is_alt),
            57420 => return verticalArrow(false, is_ctrl, is_shift, is_alt),
            57421 => return .page_up,
            57422 => return .page_down,
            57423 => return if (is_ctrl) .ctrl_home else .home,
            57424 => return if (is_ctrl) .ctrl_end else .end,
            57425 => return .insert,
            57426 => return .delete,
            else => {},
        }
        if (k.codepoint == 9) return .tab;
        if (k.codepoint == 32) return .space;
        if (k.codepoint == 127) return .backspace;
        // Ctrl+letter reported as a control-char codepoint (1..26) with ctrl.
        if (is_ctrl and k.codepoint >= 1 and k.codepoint <= 26) {
            return .{ .char = .{ .c = @intCast(k.codepoint + 96), .ctrl = true, .alt = is_alt, .shift = is_shift } };
        }
        // Printable character (>= 32, outside the functional PUA range 57344-63743).
        var cp = k.codepoint;
        if (is_shift) {
            if (k.shifted) |s| cp = s;
        }
        // Ctrl/Alt combos for ASCII keys (pi: formatKeyNameWithModifiers).
        if ((is_ctrl or is_alt) and cp < 128) {
            const c: u8 = @intCast(cp);
            if (is_ctrl) {
                if (c >= 'a' and c <= 'z') return .{ .char = .{ .c = c, .ctrl = true, .alt = is_alt, .shift = is_shift } };
                if (c >= 'A' and c <= 'Z') return .{ .char = .{ .c = c + 32, .ctrl = true, .alt = is_alt, .shift = is_shift } };
            }
            if (is_alt) return .{ .char = .{ .c = c, .ctrl = false, .alt = true } };
        }
        if (cp >= 32 and cp < 57344) {
            var t: [4]u8 = undefined;
            const n = encodeUtf8(cp, &t);
            if (n == 0) return null;
            return .{ .text = .{ .bytes = t, .len = @intCast(n) } };
        }
        return null;
    }

    // CSI with a `~` terminator: numeric code + ~.
    if (final == '~') {
        const body = params[0 .. params.len - 1];
        // xterm modifyOtherKeys: CSI 27 ; <mods> ; <keycode> ~
        if (std.mem.startsWith(u8, body, "27;")) {
            var it = std.mem.splitScalar(u8, body, ';');
            _ = it.next(); // 27
            const mods = std.fmt.parseInt(usize, it.next() orelse "1", 10) catch 1;
            const key = std.fmt.parseInt(usize, it.next() orelse "0", 10) catch 0;
            if (key == 13) return if (mods & 2 != 0) .shift_enter else .enter;
            // Backspace (127): unmodified and shifted alike — pi maps the
            // keycode to backspace regardless of modifiers.
            if (key == 127) return .backspace;
            // Ctrl+letter: the only way a legacy terminal can tell ctrl+f
            // from ctrl+shift+f. `mods` is 1 + (shift=1 | alt=2 | ctrl=4).
            const modifier = mods -| 1;
            if (modifier & 4 != 0 and key < 128) {
                const c: u8 = @intCast(key);
                const shift = modifier & 1 != 0;
                const alt = modifier & 2 != 0;
                if (c >= 'a' and c <= 'z') return .{ .char = .{ .c = c, .ctrl = true, .alt = alt, .shift = shift } };
                if (c >= 'A' and c <= 'Z') return .{ .char = .{ .c = c + 32, .ctrl = true, .alt = alt, .shift = shift } };
            }
            return null;
        }
        // Tilde keys may carry a modifier suffix (`CSI 3;5~` = Ctrl+Delete,
        // `CSI 5;5~` = Ctrl+PgUp, as emitted by keys_windows.zig). Strip the
        // modifier before parsing the numeric keycode.
        const code_body = if (std.mem.indexOfScalar(u8, body, ';')) |semi| body[0..semi] else body;
        const code = std.fmt.parseInt(usize, code_body, 10) catch return null;
        return switch (code) {
            1 => .home,
            2 => .insert,
            3 => .delete,
            4 => .end,
            5 => .page_up,
            6 => .page_down,
            11 => .f1,
            12 => .f2,
            13 => .f3,
            14 => .f4,
            15 => .f5,
            17 => .f6,
            18 => .f7,
            19 => .f8,
            20 => .f9,
            21 => .f10,
            23 => .f11,
            24 => .f12,
            else => null,
        };
    }

    // Cursor keys with a modifier: CSI 1 ; <mod>[:<event>] <final>
    // (e.g. Ctrl+End = ESC [ 1 ; 5 F). The modifier is 1-indexed:
    // shift=1, alt=2, ctrl=4. Kitty release events (`:3`) are dropped.
    if (params.len >= 3 and std.mem.startsWith(u8, params, "1;")) {
        const mod_part = params[2 .. params.len - 1];
        const colon = std.mem.indexOfScalar(u8, mod_part, ':') orelse mod_part.len;
        if (colon + 1 < mod_part.len and mod_part[colon + 1] == '3') return null;
        const mod = std.fmt.parseInt(usize, mod_part[0..colon], 10) catch 1;
        const modifier = mod -| 1;
        const is_ctrl = modifier & 4 != 0;
        const is_alt = modifier & 2 != 0;
        const is_shift = modifier & 1 != 0;
        // macOS terminals (Ghostty, iTerm2 with "Option as Meta" off, kitty
        // protocol) send Option+arrows as CSI 1;<mod> A/B with the alt bit —
        // dropping it made alt+up (dequeue) unreachable.
        return switch (final) {
            'A' => verticalArrow(true, is_ctrl, is_shift, is_alt),
            'B' => verticalArrow(false, is_ctrl, is_shift, is_alt),
            'C' => .right,
            'D' => .left,
            'H' => if (is_ctrl) .ctrl_home else .home,
            'F' => if (is_ctrl) .ctrl_end else .end,
            else => null,
        };
    }

    // Simple CSI: a single final letter (no intermediate params).
    if (params.len == 1) {
        return switch (params[0]) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            'I' => .focus_in, // mode 1004: the terminal window gained focus
            'O' => .focus_out,
            'Z' => .shift_tab,
            else => null,
        };
    }
    return null;
}

/// Length of the first complete input sequence in `buf`, or null if more bytes
/// are needed. A sequence is one keypress: a single byte, one complete UTF-8
/// character, or one ESC-prefixed escape sequence. Lone ESC needs a timeout
/// (handled by KeyReader).
pub fn seqLenAt(buf: []const u8) ?usize {
    if (buf.len == 0) return null;
    const b = buf[0];
    if (b != 27) {
        if (b >= 0xC0) {
            const need = utf8Len(b);
            return if (buf.len >= need) need else null;
        }
        return 1;
    }
    if (buf.len < 2) return null; // lone ESC so far
    const b1 = buf[1];
    if (b1 == 'O') return if (buf.len >= 3) 3 else null; // SS3
    if (b1 == '[') {
        // Bracketed paste markers: complete only with their final '~'.
        if (buf.len >= 5 and std.mem.eql(u8, buf[0..5], "\x1b[200")) return if (buf.len >= 6) 6 else null;
        if (buf.len >= 5 and std.mem.eql(u8, buf[0..5], "\x1b[201")) return if (buf.len >= 6) 6 else null;
        // CSI: scan for the final byte (0x40..0x7E); params are all < 0x40.
        // A second ESC mid-sequence means the head is a truncated fragment
        // (conhost feeds DA replies as individual key events; a burst can
        // straddle the stall window) and a NEW sequence has started — resync
        // at the second ESC instead of swallowing it as CSI payload (alt+v
        // arriving mid-DA-reply used to vanish as "ESC[?31;0 ESC v").
        var i: usize = 2;
        while (i < buf.len) : (i += 1) {
            const c = buf[i];
            if (c == 27 and i > 2) return i; // resync: garbage head, new seq at i
            if (c >= 0x40 and c <= 0x7E) return i + 1;
        }
        return null;
    }
    return 2; // ESC ESC or alt+byte
}

/// Does this raw sequence look like a Kitty key-release event (event type 3)?
/// Mirrors pi's isKeyRelease. With event types enabled every reported key also
/// produces a release event which must not be processed as a press.
pub fn isReleaseSeq(seq: []const u8) bool {
    const suffixes = [_][]const u8{ ":3u", ":3~", ":3A", ":3B", ":3C", ":3D", ":3H", ":3F", ":3P", ":3Q", ":3S" };
    for (suffixes) |s| {
        if (std.mem.indexOf(u8, seq, s) != null) return true;
    }
    return false;
}

/// If `seq` is a Kitty protocol flags reply (`ESC [ ? <flags> u`), return the
/// flags value. This is the reply to the `ESC [ ? u` query.
pub fn parseKittyFlagsReply(seq: []const u8) ?usize {
    if (seq.len < 5) return null;
    if (seq[0] != 27 or seq[1] != '[' or seq[2] != '?' or seq[seq.len - 1] != 'u') return null;
    const digits = seq[3 .. seq.len - 1];
    if (digits.len == 0) return null;
    for (digits) |d| {
        if (d < '0' or d > '9') return null;
    }
    return std.fmt.parseInt(usize, digits, 10) catch null;
}

/// Is `seq` a device-attributes reply (`ESC [ ? <attrs> c`)? Sent by terminals
/// in response to DA1; a DA reply without a flags reply means no Kitty support.
pub fn isDeviceAttributesReply(seq: []const u8) bool {
    if (seq.len < 5) return false;
    if (seq[0] != 27 or seq[1] != '[' or seq[2] != '?' or seq[seq.len - 1] != 'c') return false;
    for (seq[3 .. seq.len - 1]) |d| {
        if (!((d >= '0' and d <= '9') or d == ';')) return false;
    }
    return true;
}

/// Is this a protocol reply the terminal emits in response to OUR query —
/// a cursor-position report (DSR `ESC[6n` → `ESC[<row>;<col>R`), the Kitty
/// flags reply, or a device-attributes reply? These are not user input and
/// must be dropped by EVERY stdin reader (the main key reader AND the turn
/// watcher): a CPR that slips through the watcher's dispatch lands in the
/// replay-capture buffer and reappears in the editor as literal text
/// ("[47;1R") when the turn ends.
pub fn isNegotiationReply(seq: []const u8) bool {
    return parseCpr(seq) != null or parseKittyFlagsReply(seq) != null or isDeviceAttributesReply(seq);
}

/// Cursor-position report (CPR): the reply to a DSR `ESC [ 6 n` query —
/// `ESC [ <row> ; <col> R`, both 1-based. Requires params (a bare `ESC [ R`
/// or `ESC [ 1 ; 2 R`-style modified function key is not a CPR — those stay
/// keys; worst case a mismatched reply costs one extra full repaint).
pub const Cpr = struct { row: u16, col: u16 };

pub fn parseCpr(seq: []const u8) ?Cpr {
    if (seq.len < 6) return null;
    if (seq[0] != 27 or seq[1] != '[' or seq[2] == '?' or seq[seq.len - 1] != 'R') return null;
    const params = seq[2 .. seq.len - 1];
    const semi = std.mem.indexOfScalar(u8, params, ';') orelse return null;
    const row_s = params[0..semi];
    const col_s = params[semi + 1 ..];
    if (row_s.len == 0 or col_s.len == 0) return null;
    for (params) |d| {
        if (!(d >= '0' and d <= '9') and d != ';') return null;
    }
    const row = std.fmt.parseInt(u16, row_s, 10) catch return null;
    const col = std.fmt.parseInt(u16, col_s, 10) catch return null;
    if (row == 0 or col == 0) return null;
    return .{ .row = row, .col = col };
}

/// Parse one complete raw input sequence, honoring the kitty-protocol state
/// for the ambiguous legacy sequences (pi's `_kittyProtocolActive` checks).
/// NOTE (deliberate pi deviation): `\n` (Ctrl+J) is ALWAYS a newline here —
/// on terminals without Kitty/shift+enter support it is the only way to
/// insert a line break. pi maps `\n` to enter when Kitty is inactive.
pub fn parseSequence(seq: []const u8, kitty_active: bool) ?Key {
    if (seq.len == 1 and seq[0] == '\n') {
        return .shift_enter; // Ctrl+J / terminal shift+enter mapping: newline
    }
    if (seq.len == 2 and seq[0] == 27 and seq[1] == '\r') {
        // Dual-mode: with the kitty protocol negotiated, alt+enter arrives
        // as CSI 13;3u (handled in parseCsi), so a bare ESC CR here is
        // shift+enter (search "previous"); without kitty, terminals send
        // ESC CR for alt+enter and \n / CSI 13;2u for shift+enter.
        if (kitty_active) return .shift_enter;
        return .{ .char = .{ .c = '\r', .ctrl = false, .alt = true } };
    }
    if (std.mem.eql(u8, seq, "\x1bOM")) return .enter; // numpad enter
    return parseKey(seq);
}

/// Stateful key reader for the TUI input loop.
///
/// Terminal input arrives in batches (kitty press+release pairs, IME commits,
/// negotiation replies), so bytes are accumulated in `pending` and split into
/// individual sequences before parsing — mirroring pi's StdinBuffer. Release
/// events and negotiation replies are dropped here, never surfaced as keys.
pub const KeyReader = struct {
    // Large pending: mouse-wheel floods (trackpad inertia) arrive faster than
    // the UI can redraw; overflow would tear sequences mid-stream.
    pending: [16384]u8 = undefined,
    pending_len: usize = 0,
    /// Allocator for paste chunks (set at construction; falls back to the
    /// page allocator for default-initialized readers).
    paste_alloc: std.mem.Allocator = std.heap.page_allocator,
    io: std.Io = .failing,
    /// Whether the Kitty protocol is known-active (flags reply != 0). Legacy
    /// mappings (`\n`, `ESC CR`) depend on this.
    kitty_active: bool = false,
    /// Set when a flags reply was consumed; the TUI polls and clears it to
    /// finish negotiation (enabling modifyOtherKeys when flags == 0).
    flags_reply: ?usize = null,
    /// Set when a DA1 reply was consumed without a flags reply (no Kitty).
    da_reply: bool = false,
    /// The last cursor-position report (DSR 6n reply), consumed from the
    /// input stream. The TUI compares it against where it parked the cursor
    /// after painting the frame: a mismatch means the screen moved behind
    /// the diff model's back (a stray scroll from any source), and the
    /// stale ghost rows would sit forever — the TUI forces a full repaint.
    cpr_reply: ?Cpr = null,
    /// True right after a negotiation reply was consumed; nextKey returns
    /// immediately so the caller can act on flags_reply/da_reply without
    /// waiting for a keypress.
    consumed_reply: bool = false,
    /// When set, the blocking read becomes a 100 ms poll and nextKey returns
    /// `.unknown` while nothing arrived, so the caller can run timers (the
    /// transient scrollbar's hide deadline). Set only while a deadline is
    /// pending; otherwise the loop polls at 100 ms anyway to catch the
    /// SIGWINCH flag (a resize must not wait for a keypress).
    poll: bool = false,
    /// While a bracketed paste (ESC[200~ ... ESC[201~) is being collected,
    /// the paste body accumulated so far; null otherwise. The chunk is
    /// delivered as one `.paste` key once the terminator arrives (or the
    /// stream stalls — a lost terminator must not wedge the input).
    paste_buf: ?std.ArrayListUnmanaged(u8) = null,
    /// Debug: last bytes pulled out of pending by take() (first 8) + length.
    /// Read by the TUI's YCODE_KEY_TRACE to diagnose swallowed keys.
    dbg_last_seq: [8]u8 = undefined,
    dbg_last_seq_len: usize = 0,
    dbg_paste_active: bool = false,
    dbg_pending_head: [16]u8 = undefined,
    dbg_pending_len: usize = 0,
    /// Debug: which take() branch consumed the last seq (0=none, 1=kitty
    /// flags, 2=DA, 3=CPR, 4=release, 5=paste-start, 6=paste-end, 7=in-paste,
    /// 8=parseSequence). Written in take() BEFORE the branch returns.
    dbg_hit: u8 = 0,

    // 33 ms: poll is also the wakeup for timer-ish work (the scrollbar's
    // hide deadline, throttled wheel-render flushes), so the tail frame of a
    // scroll burst lands within one poll instead of three.
    const FILL_POLL_MS: i32 = 33;
    // Quiet window deciding a bare \r: real Enter vs WT's unbracketed paste
    // burst (see disambiguateEnterBurst). 50 ms: a paste burst is a continuous
    // flood (record gaps are sub-ms); the fastest human key repeat is >60 ms,
    // and ConPTY may hand the burst over in a few chunks a few ms apart.
    const enter_burst_window_ms: u32 = 50;
    // A reply can arrive one record per fill() on Windows (ConPTY delivers
    // ESC [ ? 1 ; 0 c as separate key-down records, each followed by its
    // key-up). An incomplete sequence at the head of `pending` is therefore
    // NOT garbage on the first timeout — keep waiting up to this many polls
    // before dropping it (a real fragment survives; a stray ESC still exits
    // through the lone-ESC branch long before this).
    const SEQ_STALL_POLLS: usize = 5;
    const FillResult = enum { data, timeout, eof, signal };

    /// Read the next key from the terminal (raw mode). Blocks until a key is
    /// available. Drops release events and negotiation replies. (Cross-platform:
    /// the read seam lives in `fill`, which dispatches to POSIX poll/read or the
    /// Windows console API.)
    pub fn nextKey(self: *KeyReader) !Key {
        while (true) {
            if (self.pending_len > 0) {
                if (seqLenAt(self.pending[0..self.pending_len])) |len| {
                    // Windows Terminal pastes without bracketing on console
                    // sessions (probed: ESC[200~ absent, one \r KEY_EVENT per
                    // pasted line). An unmodified \r at the head could be a
                    // real Enter OR the first line of a paste burst — hold it
                    // for a 35 ms quiet window before deciding (see
                    // disambiguateEnterBurst). Other keys go straight through.
                    if (!(builtin.os.tag == .windows and
                        self.paste_buf == null and
                        self.isPlainEnterAt(len)))
                    {
                        if (self.take(len)) |k| return k;
                        // Release events are skipped silently; negotiation replies
                        // return immediately so the caller can finish negotiation.
                        if (self.consumed_reply) {
                            self.consumed_reply = false;
                            return .unknown;
                        }
                        continue;
                    }
                    // A plain \r is pending: paste head or real Enter?
                    // Fast path: more bytes ALREADY buffered behind the \r
                    // means a paste flood (ConPTY delivered the burst whole) —
                    // no probe, straight into the paste collector. Otherwise a
                    // 35 ms quiet-window probe decides (see disambiguateEnterBurst).
                    if (self.enterFollowedByBufferedBytes()) {
                        self.beginPasteBurst();
                        continue;
                    }
                    if (try self.disambiguateEnterBurst()) |k| return k;
                    continue; // burst collected into paste_buf (or enter consumed)
                }
                // Incomplete sequence at head: read more. Reply sequences can
                // trickle in one record per poll (ConPTY splits an SGR reply
                // into single-key records with key-ups interleaved), so a
                // single empty poll is not evidence of a dead fragment —
                // retry a few times before dropping. On Windows, WaitForSingleObject
                // drains complete bursts synchronously, so a short 2×10ms window
                // collects split replies while keeping standalone Escape responsive
                // (~20ms instead of ~500ms).
                const stall_polls: usize = if (builtin.os.tag == .windows) 2 else SEQ_STALL_POLLS;
                const stall_ms: u32 = if (builtin.os.tag == .windows) 10 else @intCast(FILL_POLL_MS);
                var stall: usize = 0;
                while (true) {
                    switch (self.fill(true, stall_ms)) {
                        .data => break, // loop re-checks the head
                        .timeout => {
                            stall += 1;
                            if (stall < stall_polls) continue;
                            if (self.pending_len == 1 and self.pending[0] == 27) {
                                self.pending_len = 0;
                                if (self.paste_buf != null) {
                                    // Lone ESC inside a stalled paste: literal.
                                    self.appendPaste(&[_]u8{27});
                                    break;
                                }
                                return .escape; // standalone Escape
                            }
                            if (self.paste_buf != null) return self.flushPaste();
                            self.pending_len = 0; // corrupt fragment: drop
                            return .unknown;
                        },
                        .eof => return error.EndOfStream,
                        .signal => return .resize,
                    }
                }
                continue;
            }
            switch (self.fill(if (self.paste_buf != null) true else self.poll, @intCast(FILL_POLL_MS))) {
                .data => {},
                .eof => return error.EndOfStream,
                .timeout => {
                    if (self.paste_buf != null) return self.flushPaste();
                    // Only surface timeouts when the caller wants to run
                    // timers; otherwise keep waiting (the SIGWINCH flag is
                    // checked inside fill).
                    if (self.poll) return .unknown;
                    continue;
                },
                .signal => return .resize,
            }
        }
    }

    /// Extract the first `len` bytes as one sequence and parse it. Returns null
    /// when the sequence should be silently skipped (release/reply).
    fn take(self: *KeyReader, len: usize) ?Key {
        const data = self.pending[0..len];
        self.dbg_last_seq_len = @min(len, self.dbg_last_seq.len);
        @memcpy(self.dbg_last_seq[0..self.dbg_last_seq_len], data[0..self.dbg_last_seq_len]);
        self.dbg_paste_active = self.paste_buf != null;
        defer {
            const rest = self.pending_len - len;
            std.mem.copyForwards(u8, self.pending[0..rest], self.pending[len..self.pending_len]);
            self.pending_len = rest;
        }
        if (parseKittyFlagsReply(data)) |flags| {
            self.dbg_hit = 1;
            self.flags_reply = flags;
            self.kitty_active = flags != 0;
            self.consumed_reply = true;
            return null;
        }
        if (isDeviceAttributesReply(data)) {
            self.dbg_hit = 2;
            self.da_reply = true;
            self.consumed_reply = true;
            return null;
        }
        if (parseCpr(data)) |cpr| {
            self.dbg_hit = 3;
            self.cpr_reply = cpr;
            self.consumed_reply = true;
            return null;
        }
        if (isReleaseSeq(data)) {
            self.dbg_hit = 4;
            return null;
        }
        // Bracketed paste: collect the body across reads, return the whole
        // chunk as one key.
        if (data.len >= 6 and std.mem.eql(u8, data[0..6], "\x1b[200~")) {
            self.dbg_hit = 5;
            if (self.paste_buf == null) self.paste_buf = .empty;
            self.appendPaste(data[6..]);
            return null;
        }
        if (std.mem.eql(u8, data, "\x1b[201~")) {
            self.dbg_hit = 6;
            // Terminator: deliver whatever was collected (empty → skip).
            if (self.paste_buf) |*pb| {
                const text = pb.toOwnedSlice(self.paste_alloc) catch {
                    pb.deinit(self.paste_alloc);
                    self.paste_buf = null;
                    return null;
                };
                self.paste_buf = null;
                return .{ .paste = .{ .bytes = text.ptr, .len = @intCast(text.len) } };
            }
            return null;
        }
        // Inside a paste, EVERYTHING is literal payload (ESC sequences from
        // the clipboard too — the terminal only brackets, never escapes).
        if (self.paste_buf != null) {
            self.dbg_hit = 7;
            // WT console pastes are NOT bracketed: each pasted line ends in a
            // bare \r KEY_EVENT (probed live). Rewrite \r to \n so the editor
            // paste path splits lines correctly (a lone \r would survive into
            // insertBytes, which rejects it — the whole paste would drop).
            if (data.len == 1 and data[0] == '\r') {
                self.appendPaste("\n");
            } else {
                self.appendPaste(data);
            }
            return null;
        }
        self.dbg_hit = 8;
        return parseSequence(data, self.kitty_active) orelse .unknown;
    }

    fn appendPaste(self: *KeyReader, bytes: []const u8) void {
        const pb = &(self.paste_buf orelse return);
        pb.appendSlice(self.paste_alloc, bytes) catch {};
    }

    /// Is the first complete sequence in `pending` exactly one bare \r
    /// (an unmodified Enter)? `len` comes from seqLenAt. Shift+enter (\n),
    /// alt+enter (ESC CR) and everything else are not candidate paste heads —
    /// only a bare \r is ambiguous on Windows (WT paste emits one per line).
    fn isPlainEnterAt(self: *KeyReader, len: usize) bool {
        return len == 1 and self.pending[0] == '\r';
    }

    /// Is the bare \r at the head of `pending` already followed by more
    /// BUFFERED bytes? A Windows Terminal paste arrives as one flood: ConPTY
    /// hands the whole burst (or a large chunk) to a single fill, so the \r
    /// sits in front of the next line's text inside `pending`. That alone
    /// proves a paste — no timing probe needed (and a probe would WRONGLY
    /// time out here: nothing new arrives because everything is already
    /// buffered, and the \r would be misread as Enter → first line submitted).
    fn enterFollowedByBufferedBytes(self: *KeyReader) bool {
        return self.pending_len > 1;
    }

    /// Disambiguate a pending bare \r: real Enter vs the first line break of
    /// a Windows Terminal paste burst (WT does NOT bracket pastes on console
    /// sessions — probed live: ESC[200~ absent, \r per line). Waits up to
    /// ENTER_BURST_WINDOW_MS for more input:
    /// - more bytes arrive  → the \r was a paste line break. Rewrite it to \n
    ///   and start collecting a paste chunk (every later byte is literal
    ///   payload, same as a bracketed paste body); when the stream goes quiet
    ///   for the window, flush the whole chunk as one .paste key. A human
    ///   cannot re-press Enter (or any key) within 35 ms of the previous
    ///   press; a paste burst IS a continuous flood, so the decision is
    ///   reliable. Multiline Enter bursts from IME/autorepeat are slower
    ///   than the window too.
    /// - nothing arrives    → genuine Enter: consume the \r and return .enter.
    /// Returns null only when a burst was collected into paste_buf (caller
    /// loops; the flush happens on the next quiet timeout). Errors propagate
    /// from fill via the optional error out-parameter convention: the caller
    /// (nextKey) wraps this call in `try` through a small error-union shim.
    fn disambiguateEnterBurst(self: *KeyReader) !?Key {
        // Peek: does anything land within the quiet window?
        switch (self.fill(true, enter_burst_window_ms)) {
            .data => {},
            .timeout => {
                // Quiet: a real Enter press.
                self.pending_len -= 1; // consume the \r
                std.mem.copyForwards(u8, self.pending[0..self.pending_len], self.pending[1..self.pending_len + 1]);
                return .enter;
            },
            .eof => return error.EndOfStream,
            .signal => return .resize,
        }
        // More input followed the \r: paste burst.
        self.beginPasteBurst();
        return null;
    }

    /// Consume the bare \r at the head of `pending` and open a paste chunk
    /// with it rewritten to \n (the editor paste path splits on \n). Every
    /// later byte is collected literally by take() branch 7; the chunk is
    /// flushed as one .paste key once the stream goes quiet.
    fn beginPasteBurst(self: *KeyReader) void {
        self.paste_buf = .empty;
        self.appendPaste("\n");
        self.pending_len -= 1;
        std.mem.copyForwards(u8, self.pending[0..self.pending_len], self.pending[1.. self.pending_len + 1]);
    }

    /// A bracketed paste stalled without its terminator (sandboxed clients,
    /// lost bytes): flush what arrived instead of wedging input forever.
    fn flushPaste(self: *KeyReader) Key {
        if (self.paste_buf) |*pb| {
            const text = pb.toOwnedSlice(self.paste_alloc) catch {
                pb.deinit(self.paste_alloc);
                self.paste_buf = null;
                return .unknown;
            };
            self.paste_buf = null;
            if (text.len == 0) return .unknown;
            return .{ .paste = .{ .bytes = text.ptr, .len = @intCast(text.len) } };
        }
        return .unknown;
    }

    /// Wait for input on `fd`, never blocking longer than FILL_POLL_MS. The
    /// old VMIN=0/VTIME=1 tcsetattr dance is replaced by poll(): it cannot
    /// miss the SIGWINCH flag and doesn't touch the shared termios while a
    /// timed read is in flight. A set SIGWINCH flag wins over input so the
    /// next frame uses the new size (pi: the resize handler requestRender()s,
    /// and the render reads the live size).
    fn fill(self: *KeyReader, timed: bool, timeout_ms: u32) FillResult {
        _ = timed;
        if (sigwinch_flag.swap(false, .acq_rel)) return .signal;
        if (builtin.os.tag == .windows) {
            // Console input: keys_windows waits via WaitForSingleObject for up
            // to `timeout_ms`, then we immediately drain any additional records
            // already queued (poll_ms = 0) so multi-record replies and wheel
            // bursts land whole without extra sleeps.
            var buf: [128]u8 = undefined;
            var got_total: usize = 0;
            while (got_total < self.pending.len -| self.pending_len) {
                const wait_ms: u32 = if (got_total == 0) timeout_ms else 0;
                const got = keys_windows.readInputBytes(buf[0..], wait_ms, 'f');
                if (got == 0) break;
                if (self.pending_len + got_total + got > self.pending.len) break; // overflow guard
                @memcpy(self.pending[self.pending_len..][got_total..][0..got], buf[0..got]);
                got_total += got;
                // Debug: snapshot the head of pending after each fill.
                self.dbg_pending_len = self.pending_len + got_total;
                const head = @min(self.dbg_pending_len, self.dbg_pending_head.len);
                @memcpy(self.dbg_pending_head[0..head], self.pending[0..head]);
            }
            if (got_total == 0) {
                if (sigwinch_flag.swap(false, .acq_rel)) return .signal;
                return .timeout;
            }
            self.pending_len += got_total;
            return .data;
        }
        var fds: [1]std.posix.pollfd = .{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, @intCast(timeout_ms)) catch return .eof;
        if (ready == 0) {
            // The handler may have fired while poll was sleeping.
            if (sigwinch_flag.swap(false, .acq_rel)) return .signal;
            return .timeout;
        }
        if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
            // Read once so a real EOF is distinguished from a transient error.
            var buf: [128]u8 = undefined;
            const got = std.posix.read(0, &buf) catch return .eof;
            if (got == 0) return .eof;
            if (self.pending_len + got > self.pending.len) return .timeout;
            @memcpy(self.pending[self.pending_len..][0..got], buf[0..got]);
            self.pending_len += got;
            return .data;
        }
        if (fds[0].revents & std.posix.POLL.IN == 0) return .timeout;
        var buf: [128]u8 = undefined;
        const got = std.posix.read(0, &buf) catch return .eof;
        if (got == 0) return .eof;
        tty_log.log(self.io, "READ", buf[0..got]);
        if (self.pending_len + got > self.pending.len) return .timeout; // overflow guard
        @memcpy(self.pending[self.pending_len..][0..got], buf[0..got]);
        self.pending_len += got;
        return .data;
    }
};

fn expectKey(actual: ?Key, expected: Key) !void {
    try std.testing.expectEqual(expected, actual.?);
}

test "isNegotiationReply: only our query replies, never user keys" {
    // DSR cursor reports (the "[47;1R" leak source).
    try std.testing.expect(isNegotiationReply("\x1b[47;1R"));
    try std.testing.expect(isNegotiationReply("\x1b[24;80R"));
    // Kitty flags + DA1 replies.
    try std.testing.expect(isNegotiationReply("\x1b[?1u"));
    try std.testing.expect(isNegotiationReply("\x1b[?62;c"));
    // NOT replies: bare CSI R (F3 on some terminals), a mouse event, a
    // kitty key, plain text, and the DSR query itself (outbound, but must
    // not be misread as an inbound reply either).
    try std.testing.expect(!isNegotiationReply("\x1b[R"));
    try std.testing.expect(!isNegotiationReply("\x1b[<0;10;5M"));
    try std.testing.expect(!isNegotiationReply("\x1b[13;2u"));
    try std.testing.expect(!isNegotiationReply("[47;1R"));
    try std.testing.expect(!isNegotiationReply("\x1b[6n"));
    try std.testing.expect(!isNegotiationReply("a"));
}

test "parseKey single byte" {
    const a: Key = .{ .char = .{ .c = 'a', .ctrl = false, .alt = false } };
    try expectKey(parseKey("a"), a);
    try expectKey(parseKey(" "), .space);
    try expectKey(parseKey("\r"), .enter);
    try expectKey(parseKey("\n"), .shift_enter); // Ctrl+J / Shift+Enter
    try expectKey(parseKey("\x1b[13u"), .enter); // Kitty Enter
    try expectKey(parseKey("\x1b[13;2u"), .shift_enter); // Kitty Shift+Enter
    try expectKey(parseKey("\x1b[27;2;13~"), .shift_enter); // modifyOtherKeys Shift+Enter
    try expectKey(parseKey("\x1b[27;1;13~"), .enter); // modifyOtherKeys Enter
    try expectKey(parseKey("\t"), .tab);
    try expectKey(parseKey("\x7f"), .backspace);
    try expectKey(parseKey("\x1b"), .escape);
    const cc: Key = .{ .char = .{ .c = 'c', .ctrl = true, .alt = false } };
    const cd: Key = .{ .char = .{ .c = 'd', .ctrl = true, .alt = false } };
    const cz: Key = .{ .char = .{ .c = 'z', .ctrl = true, .alt = false } };
    try expectKey(parseKey("\x03"), cc);
    try expectKey(parseKey("\x04"), cd);
    try expectKey(parseKey("\x1a"), cz);
}

test "parseKey arrow and navigation" {
    try std.testing.expect(parseKey("\x1b[A").? == .up);
    try std.testing.expect(parseKey("\x1b[B").? == .down);
    try std.testing.expect(parseKey("\x1b[C").? == .right);
    try std.testing.expect(parseKey("\x1b[D").? == .left);
    try std.testing.expect(parseKey("\x1b[H").? == .home);
    try std.testing.expect(parseKey("\x1b[F").? == .end);
    try std.testing.expect(parseKey("\x1b[3~").? == .delete);
    try std.testing.expect(parseKey("\x1b[3;5~").? == .delete);
    try std.testing.expect(parseKey("\x1b[5~").? == .page_up);
    try std.testing.expect(parseKey("\x1b[5;5~").? == .page_up);
    try std.testing.expect(parseKey("\x1b[6~").? == .page_down);
    try std.testing.expect(parseKey("\x1b[6;5~").? == .page_down);
    try std.testing.expect(parseKey("\x1b[Z").? == .shift_tab);
    // SS3 variants.
    try std.testing.expect(parseKey("\x1bOH").? == .home);
    try std.testing.expect(parseKey("\x1bOF").? == .end);
}

test "parseKey function keys" {
    try std.testing.expect(parseKey("\x1b[11~").? == .f1);
    try std.testing.expect(parseKey("\x1b[12~").? == .f2);
    try std.testing.expect(parseKey("\x1b[24~").? == .f12);
}

test "parseKey alt combinations" {
    const alt_a: Key = .{ .char = .{ .c = 'a', .ctrl = false, .alt = true } };
    const alt_bs: Key = .{ .char = .{ .c = ' ', .ctrl = false, .alt = true } };
    const alt_enter: Key = .{ .char = .{ .c = '\r', .ctrl = false, .alt = true } };
    try expectKey(parseKey("\x1ba"), alt_a);
    try expectKey(parseKey("\x1b\x7f"), alt_bs);
    try expectKey(parseKey("\x1b\r"), alt_enter);
}

test "bracketed paste chunk is one key; stall flushes" {
    // Simulated pipes for stdin/stdout of the reader under test are overkill
    // here; exercise seqLenAt + take() through a reader with injected bytes.
    var kr: KeyReader = .{};
    defer if (kr.paste_buf) |*pb| pb.deinit(std.heap.page_allocator);
    const payload = "\x1b[200~hi\nthere\x1b[201~";
    @memcpy(kr.pending[0..payload.len], payload);
    kr.pending_len = payload.len;
    var got: ?Key = null;
    var spins: usize = 0;
    while (spins < 100) : (spins += 1) {
        const len = seqLenAt(kr.pending[0..kr.pending_len]) orelse break;
        if (kr.take(len)) |k| {
            got = k;
            break;
        }
    }
    const k = got orelse return error.TestUnexpectedResult;
    try std.testing.expect(k == .paste);
    const text = k.paste.bytes[0..k.paste.len];
    defer std.heap.page_allocator.free(text);
    try std.testing.expectEqualStrings("hi\nthere", text);
}

test "parseKey SGR multi-click suffix" {
    try expectKey(parseKey("\x1b[<0;10;5;32;32M"), .{ .mouse_click = .{ .cell = .{ .col = 9, .row = 4 }, .clicks = 2 } });
    try expectKey(parseKey("\x1b[<0;10;5;3;3M"), .{ .mouse_click = .{ .cell = .{ .col = 9, .row = 4 }, .clicks = 3 } });
    try expectKey(parseKey("\x1b[<0;10;5M"), .{ .mouse_click = .{ .cell = .{ .col = 9, .row = 4 }, .clicks = 1 } });
}

test "parseKey SGR mouse wheel and buttons" {
    // Wheel: bit 64, low bits 0 (up) / 1 (down); bit 8 is the Alt modifier.
    try expectKey(parseKey("\x1b[<64;10;5M"), .{ .wheel = .{ .down = false, .alt = false, .col = 9, .row = 4 } });
    try expectKey(parseKey("\x1b[<65;1;1M"), .{ .wheel = .{ .down = true, .alt = false, .col = 0, .row = 0 } });
    try expectKey(parseKey("\x1b[<72;3;3M"), .{ .wheel = .{ .down = false, .alt = true, .col = 2, .row = 2 } });
    try expectKey(parseKey("\x1b[<68;3;3M"), .{ .wheel = .{ .down = false, .alt = false, .col = 2, .row = 2 } }); // shift+wheel
    try std.testing.expect(parseKey("\x1b[<66;3;3M") == null); // horizontal wheel
    // Left-button press → click with 0-based coordinates.
    try expectKey(parseKey("\x1b[<0;32;12M"), .{ .mouse_click = .{ .cell = .{ .col = 31, .row = 11 } } });
    // Its release, a drag (motion with the button held), a hover (no button).
    try expectKey(parseKey("\x1b[<0;32;12m"), .{ .mouse_release = .{ .col = 31, .row = 11 } });
    try expectKey(parseKey("\x1b[<32;40;9M"), .{ .mouse_drag = .{ .col = 39, .row = 8 } });
    try expectKey(parseKey("\x1b[<35;7;2M"), .{ .mouse_move = .{ .col = 6, .row = 1 } });
    // Other buttons are not keys, pressed, dragged or released.
    try std.testing.expect(parseKey("\x1b[<1;32;12M") == null);
    try std.testing.expect(parseKey("\x1b[<2;32;12M") == null);
    try std.testing.expect(parseKey("\x1b[<34;32;12M") == null);
    try std.testing.expect(parseKey("\x1b[<2;32;12m") == null);
    // Coordinates clamp at the origin instead of wrapping.
    try expectKey(parseKey("\x1b[<0;1;1M"), .{ .mouse_click = .{ .cell = .{ .col = 0, .row = 0 } } });
}

test "parseKey ctrl+shift letters and ctrl arrows" {
    const csf: Key = .{ .char = .{ .c = 'f', .ctrl = true, .alt = false, .shift = true } };
    const cf: Key = .{ .char = .{ .c = 'f', .ctrl = true, .alt = false } };
    // Kitty: ctrl+shift+f, with and without the shifted codepoint.
    try expectKey(parseKey("\x1b[102;6u"), csf);
    try expectKey(parseKey("\x1b[102:70;6u"), csf);
    try expectKey(parseKey("\x1b[102;5u"), cf); // plain ctrl+f stays distinct
    // xterm modifyOtherKeys.
    try expectKey(parseKey("\x1b[27;6;70~"), csf);
    try expectKey(parseKey("\x1b[27;6;102~"), csf);
    try expectKey(parseKey("\x1b[27;5;102~"), cf);
    // Legacy ctrl+f carries no shift information.
    try expectKey(parseKey("\x06"), cf);

    // Ctrl (and Ctrl+Shift) with Up/Down are their own keys.
    try expectKey(parseKey("\x1b[1;5A"), .ctrl_up);
    try expectKey(parseKey("\x1b[1;5B"), .ctrl_down);
    try expectKey(parseKey("\x1b[1;6A"), .ctrl_shift_up);
    try expectKey(parseKey("\x1b[1;6B"), .ctrl_shift_down);
    try expectKey(parseKey("\x1b[57419;5u"), .ctrl_up);
    try expectKey(parseKey("\x1b[57420;6u"), .ctrl_shift_down);
    // Shift-only stays the plain arrow; alt is preserved (dequeue). Left/right
    // ignore modifiers.
    try expectKey(parseKey("\x1b[1;2A"), .up);
    try expectKey(parseKey("\x1b[1;3B"), .alt_down);
    try expectKey(parseKey("\x1b[1;4A"), .alt_up);
    try expectKey(parseKey("\x1b[1;5C"), .right);
    try expectKey(parseKey("\x1b[1;5D"), .left);
    // Ctrl+Home/End, also with Shift held.
    try expectKey(parseKey("\x1b[1;5H"), .ctrl_home);
    try expectKey(parseKey("\x1b[1;5F"), .ctrl_end);
    try expectKey(parseKey("\x1b[1;6F"), .ctrl_end);
    try expectKey(parseKey("\x1b[1;2H"), .home);
    // Kitty release events of these keys are dropped.
    try std.testing.expect(parseKey("\x1b[1;5:3A") == null);
}

test "parseKey Kitty shifted/functional keys and modifyOtherKeys backspace" {
    // Kitty Shift+Delete (PUA 57426) and Shift+Backspace (127) are the
    // plain keys — pi maps the keycode regardless of modifiers.
    try expectKey(parseKey("\x1b[57426;2u"), .delete);
    try expectKey(parseKey("\x1b[127;2u"), .backspace);
    try expectKey(parseKey("\x1b[57426u"), .delete); // unmodified Delete (PUA)
    try expectKey(parseKey("\x1b[127u"), .backspace); // unmodified Backspace
    // xterm modifyOtherKeys: Backspace with and without Shift.
    try expectKey(parseKey("\x1b[27;1;127~"), .backspace);
    try expectKey(parseKey("\x1b[27;2;127~"), .backspace);
    // Shifted letters arrive as the produced (shifted) codepoint text — the
    // dialog search filters must accept them (pi: decodePrintableKey).
    const A = parseKey("\x1b[97:65;2u") orelse return error.Failed;
    if (A != .text) return error.Failed;
    try std.testing.expectEqualStrings("A", A.text.bytes[0..A.text.len]);
    const a = parseKey("\x1b[97u") orelse return error.Failed;
    if (a != .text) return error.Failed;
    try std.testing.expectEqualStrings("a", a.text.bytes[0..a.text.len]);
}

test "parseKey focus events" {
    try expectKey(parseKey("\x1b[I"), .focus_in);
    try expectKey(parseKey("\x1b[O"), .focus_out);
    try std.testing.expectEqual(@as(?usize, 3), seqLenAt("\x1b[O\x1b[I"));
}

test "parseKey CJK multi-byte" {
    // 中 = E4 B8 AD (3 bytes).
    const k = parseKey("\xE4\xB8\xAD") orelse return error.Failed;
    if (k != .text) return error.Failed;
    const t = k.text;
    try std.testing.expectEqual(@as(u8, 3), t.len);
    try std.testing.expectEqual(@as(u8, 0xE4), t.bytes[0]);
    try std.testing.expectEqual(@as(u8, 0xB8), t.bytes[1]);
    try std.testing.expectEqual(@as(u8, 0xAD), t.bytes[2]);
    // Incomplete sequence → null.
    try std.testing.expect(parseKey("\xE4\xB8") == null);
    // 4-byte emoji 🚀 = F0 9F 9A 80.
    const e = parseKey("\xF0\x9F\x9A\x80") orelse return error.Failed;
    if (e != .text) return error.Failed;
    try std.testing.expectEqual(@as(u8, 4), e.text.len);
}

test "keyToString" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("up", keyToString(.up, &buf).?);
    try std.testing.expectEqualStrings("ctrl+c", keyToString(.{ .char = .{ .c = 'c', .ctrl = true, .alt = false } }, &buf).?);
    try std.testing.expectEqualStrings("a", keyToString(.{ .char = .{ .c = 'a', .ctrl = false, .alt = false } }, &buf).?);
    try std.testing.expectEqualStrings("alt+a", keyToString(.{ .char = .{ .c = 'a', .ctrl = false, .alt = true } }, &buf).?);
    try std.testing.expectEqualStrings("escape", keyToString(.escape, &buf).?);
}

test "kitty release events are dropped" {
    // Press + release pair: only the press parses; release → null.
    try std.testing.expect(parseKey("\x1b[13;2:1u") != null); // press
    try std.testing.expect(parseKey("\x1b[13;2:3u") == null); // release
    try std.testing.expect(parseKey("\x1b[97;1:3u") == null); // release of 'a'
    try std.testing.expect(isReleaseSeq("\x1b[13;2:3u"));
    try std.testing.expect(isReleaseSeq("\x1b[1;1:3A"));
    try std.testing.expect(!isReleaseSeq("\x1b[13;2:1u"));
    try std.testing.expect(!isReleaseSeq("hello"));
}

test "kitty repeat events parse as presses" {
    // Plain letter repeat (no modifiers) is text.
    const k = parseKey("\x1b[97;1:2u") orelse return error.Failed;
    if (k != .text) return error.Failed;
    try std.testing.expectEqual(@as(u8, 1), k.text.len);
    try std.testing.expectEqual(@as(u8, 'a'), k.text.bytes[0]);
}

test "kitty CSI-u escape key" {
    try expectKey(parseKey("\x1b[27u"), .escape);
}

test "kitty alt+letter via CSI-u" {
    const alt_a: Key = .{ .char = .{ .c = 'a', .ctrl = false, .alt = true } };
    try expectKey(parseKey("\x1b[97;3u"), alt_a);
}

test "parseSequence legacy mappings depend on kitty state" {
    // \n (Ctrl+J) is ALWAYS a newline (deliberate pi deviation: on terminals
    // without shift+enter support it is the only newline key).
    try expectKey(parseSequence("\n", true), .shift_enter);
    try expectKey(parseSequence("\n", false), .shift_enter);
    // ESC CR: shift+enter when kitty active (alt+enter comes as CSI 13;3u
    // then), alt+enter otherwise (steering follow-up submit).
    try expectKey(parseSequence("\x1b\r", true), .shift_enter);
    const alt_enter: Key = .{ .char = .{ .c = '\r', .ctrl = false, .alt = true } };
    try expectKey(parseSequence("\x1b\r", false), alt_enter);
    // Kitty shift+enter (CSI 13;2u) and alt+enter (CSI 13;3u): plain CSI
    // routes through parseKey — but parseSequence's ESC CR check does not
    // see these (they carry the full CSI form, not the legacy pair).
    try expectKey(parseSequence("\x1b[13;2u", true), .shift_enter);
    try expectKey(parseSequence("\x1b[13;3u", true), alt_enter);
    // Numpad enter is always enter.
    try expectKey(parseSequence("\x1bOM", true), .enter);
    try expectKey(parseSequence("\x1bOM", false), .enter);
}

test "negotiation reply detection" {
    try std.testing.expectEqual(@as(?usize, 7), parseKittyFlagsReply("\x1b[?7u"));
    try std.testing.expectEqual(@as(?usize, 0), parseKittyFlagsReply("\x1b[?0u"));
    try std.testing.expect(parseKittyFlagsReply("\x1b[13u") == null);
    try std.testing.expect(parseKittyFlagsReply("\x1b[?abcu") == null);
    try std.testing.expect(isDeviceAttributesReply("\x1b[?62;1;6c"));
    try std.testing.expect(isDeviceAttributesReply("\x1b[?64;1;2;6;9;15;18;21;22c"));
    try std.testing.expect(!isDeviceAttributesReply("\x1b[13u"));
    try std.testing.expect(!isDeviceAttributesReply("\x1b[?7u"));
}

test "seqLenAt splits batched sequences" {
    try std.testing.expectEqual(@as(?usize, 1), seqLenAt("a\x1b[B"));
    try std.testing.expectEqual(@as(?usize, 3), seqLenAt("\x1b[B你好"));
    try std.testing.expectEqual(@as(?usize, 3), seqLenAt("你好"));
    try std.testing.expectEqual(@as(?usize, 9), seqLenAt("\x1b[13;2:1u\x1b[13;2:3u"));
    try std.testing.expectEqual(@as(?usize, 7), seqLenAt("\x1b[13;2u"));
    try std.testing.expect(seqLenAt("\x1b") == null); // lone ESC: timeout path
    try std.testing.expect(seqLenAt("\x1b[13;2") == null); // incomplete CSI
    try std.testing.expect(seqLenAt("\xE4\xB8") == null); // incomplete UTF-8
    try std.testing.expectEqual(@as(?usize, 2), seqLenAt("\x1ba rest"));
}

test "seqLenAt resyncs at a second ESC inside a truncated CSI" {
    // conhost feeds the DA1 reply as individual key events; if a stall window
    // splits it and an alt+letter (ESC + byte) arrives mid-reply, the two
    // streams used to concatenate into a bogus CSI that swallowed the key.
    // The parser must resync at the second ESC and hand back the new seq.
    const da_prefix = "\x1b[?31;0"; // truncated DA1: no final byte yet
    try std.testing.expectEqual(@as(?usize, da_prefix.len), seqLenAt(da_prefix ++ "\x1bv"));
    // A complete DA reply followed by alt+v still splits DA-first (final 'c'
    // terminates the CSI before the second ESC is even considered).
    try std.testing.expectEqual(@as(?usize, 7), seqLenAt("\x1b[?1;0c\x1bv"));
}

test "enter burst: lone CR within window stays enter, CR followed by more bytes becomes a paste" {
    // The reader is driven directly through pending + the quiet-window path.
    // We cannot easily fake fill() timings here, so this test targets the two
    // pure helpers: isPlainEnterAt and the in-paste CR rewrite in take()
    // (branch 7). The window timing itself is covered by the real-terminal
    // harness (tools/_conhost_diff_test.py).
    var kr = KeyReader{ .io = std.Io.Threaded.global_single_threaded.io() };
    kr.pending[0] = '\r';
    kr.pending_len = 1;
    try std.testing.expect(kr.isPlainEnterAt(1));
    kr.pending[0] = '\n';
    try std.testing.expect(!kr.isPlainEnterAt(1));
    kr.pending[0] = 27;
    kr.pending[1] = '\r';
    kr.pending_len = 2;
    try std.testing.expect(!kr.isPlainEnterAt(2)); // alt+enter: not a paste head
}

test "in-paste CR is rewritten to LF so the editor splits lines" {
    var kr = KeyReader{ .io = std.Io.Threaded.global_single_threaded.io(), .paste_alloc = std.testing.allocator };
    kr.paste_buf = .empty;
    defer {
        if (kr.paste_buf) |*pb| pb.deinit(std.testing.allocator);
        kr.paste_buf = null;
    }
    // Simulate the WT console paste stream: "l1" \r "l2" \r
    const seqs = [_][]const u8{ "l1", "\r", "l2", "\r" };
    for (seqs) |sq| {
        @memcpy(kr.pending[0..sq.len], sq);
        kr.pending_len = sq.len;
        const k = kr.take(sq.len);
        try std.testing.expect(k == null); // branch 7: collected, no key delivered
    }
    const pb = kr.paste_buf orelse return std.testing.expect(false);
    try std.testing.expectEqualStrings("l1\nl2\n", pb.items);
}

test "cpr: cursor position report parses and does not swallow keys" {
    // The DSR reply: ESC[24;80R
    const cpr = parseCpr("\x1b[24;80R") orelse return error.NoCpr;
    try std.testing.expectEqual(@as(u16, 24), cpr.row);
    try std.testing.expectEqual(@as(u16, 80), cpr.col);
    // 1-based minimums.
    try std.testing.expectEqual(@as(u16, 1), parseCpr("\x1b[1;1R").?.row);
    // Not a CPR: bare CSI R (some terminals' F3), DA reply, SGR mouse, kitty.
    try std.testing.expect(parseCpr("\x1b[R") == null);
    try std.testing.expect(parseCpr("\x1b[?62;c") == null);
    try std.testing.expect(parseCpr("\x1b[<0;10;5M") == null);
    try std.testing.expect(parseCpr("\x1b[?1u") == null);
    try std.testing.expect(parseCpr("\x1b[13;2u") == null);

    // End-to-end: the KeyReader consumes the reply and surfaces it.
    var kr = KeyReader{};
    kr.paste_alloc = std.heap.page_allocator;
    @memcpy(kr.pending[0..8], "\x1b[24;80R");
    kr.pending_len = 8;
    const k = try kr.nextKey();
    // The reply was consumed wholesale (pending drained).
    try std.testing.expectEqual(@as(usize, 0), kr.pending_len);
    _ = k; // consumed_reply path returns .unknown
    const got = kr.cpr_reply orelse return error.NoCprReply;
    try std.testing.expectEqual(@as(u16, 24), got.row);
    try std.testing.expectEqual(@as(u16, 80), got.col);
}
