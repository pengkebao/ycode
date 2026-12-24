//! Windows console input → terminal byte stream.
//!
//! The POSIX path reads raw tty bytes (termios raw mode) and `parseKey`
//! decodes them. On Windows there is no tty byte stream: the console input
//! queue holds structured `INPUT_RECORD`s, read with `ReadConsoleInputW`
//! (NOT `ReadConsoleA` — that function takes a character buffer, not an
//! INPUT_RECORD array). This bridge converts each record into the SAME byte
//! encodings a terminal would have produced (CSI arrows, SGR mouse, \r for
//! Enter, ESC for Alt, raw UTF-8 for text), so `parseKey` is unchanged.
//!
//! Characters are taken from `KeyEvent.uChar.UnicodeChar` (UTF-16) and
//! encoded to UTF-8 here, which makes the input path independent of the
//! console code page (IME input for CJK/emoji works without CP tricks;
//! terminal.zig still forces CP 65001 for the output side and consistency).
//!
//! Input modes: raw console mode (no line buffering/echo) is set by
//! terminal.zig before reads; `ENABLE_VIRTUAL_TERMINAL_INPUT` is NOT set,
//! so we get classic KEY/MOUSE/WINDOW_BUFFER_SIZE events.
//!
//! Record shapes follow wincon.h exactly (see wincontypes.h): the mouse
//! event flags are MOUSE_MOVED/DOUBLE_CLICK/MOUSE_WHEELED/MOUSE_HWHEELED,
//! presses/releases arrive with dwEventFlags == 0 and are recognized by
//! diffing dwButtonState, and the wheel delta is the signed high word of
//! dwButtonState (ConPTY) — with dwEventFlags' high word as the fallback.
//! Modifier bits: RIGHT_ALT 0x1, LEFT_ALT 0x2, RIGHT_CTRL 0x4, LEFT_CTRL 0x8,
//! SHIFT 0x10.

const std = @import("std");
const windows = std.os.windows;
const keys = @import("keys.zig");

// 0.17's std.os.windows has no INPUT_RECORD; define the minimum (wincon.h
// layout, Unicode variant for ReadConsoleInputW).
const COORD = extern struct {
    X: i16,
    Y: i16,
};
const CHAR_INFO = extern struct {
    UnicodeChar: u16,
    Attributes: u16,
};
const KEY_EVENT = extern struct {
    bKeyDown: c_int,
    wRepeatCount: u16,
    wVirtualKeyCode: u16,
    wVirtualScanCode: u16,
    uChar: extern union {
        AsciiChar: u8,
        UnicodeChar: u16,
    },
    dwControlKeyState: u32,
};
const MOUSE_EVENT = extern struct {
    dwMousePosition: COORD,
    dwButtonState: u32,
    dwControlKeyState: u32,
    dwEventFlags: u32,
};
const WINDOW_BUFFER_SIZE_EVENT = extern struct {
    dwSizeX: u16,
    dwSizeY: u16,
};
const SMALL_RECT = extern struct {
    Left: i16,
    Top: i16,
    Right: i16,
    Bottom: i16,
};
const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
    dwSize: COORD,
    dwCursorPosition: COORD,
    wAttributes: u16,
    srWindow: SMALL_RECT,
    dwMaximumWindowSize: COORD,
};
const INPUT_RECORD = extern struct {
    EventType: u16,
    Event: extern union {
        KeyEvent: KEY_EVENT,
        MouseEvent: MOUSE_EVENT,
        WindowBufferSizeEvent: WINDOW_BUFFER_SIZE_EVENT,
        MenuEvent: extern struct {
            dwCommandId: u32,
        },
        FocusEvent: extern struct {
            bSetFocus: c_int,
        },
    },
};

extern "kernel32" fn GetStdHandle(nStdHandle: u32) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn GetNumberOfConsoleInputEvents(hInputHandle: windows.HANDLE, lpNumberOfEvents: *u32) callconv(.winapi) c_int;
extern "kernel32" fn ReadConsoleInputW(hConsoleInput: windows.HANDLE, lpBuffer: ?*INPUT_RECORD, nNumberOfElementsToRead: u32, lpNumberOfElementsRead: *u32) callconv(.winapi) c_int;
extern "kernel32" fn GetConsoleScreenBufferInfo(hConsoleOutput: windows.HANDLE, lpConsoleScreenBufferInfo: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) c_int;
extern "kernel32" fn WaitForSingleObject(hHandle: windows.HANDLE, dwMilliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn CreateFileW(lpFileName: [*]const u16, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: ?*const anyopaque, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: ?*anyopaque) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn WriteFile(hFile: windows.HANDLE, lpBuffer: *const anyopaque, nNumberOfBytesToWrite: u32, lpNumberOfBytesWritten: *u32, lpOverlapped: ?*const anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn CloseHandle(hObject: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GetEnvironmentVariableA(lpEnvName: [*:0]const u8, lpEnvBuffer: ?*u8, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn GetTempPathA(nBufferLength: u32, lpBuffer: [*]u8) callconv(.winapi) u32;

// ---- debug input log (YCODE_INPUT_LOG=<path>) ----
// Appends every console INPUT_RECORD (plus the bytes it produced) so a
// doubling/dropping terminal or IME can be diagnosed from the log. Opened
// once, truncated per run; raw Win32 so no Io handle is needed.
const GENERIC_WRITE: u32 = 0x40000000; // NOTE: 0x80000000 is GENERIC_READ!
const FILE_SHARE_RW: u32 = 0x00000003;
const CREATE_ALWAYS: u32 = 2;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
const INVALID_HANDLE: windows.HANDLE = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));

var dbg_handle: windows.HANDLE = INVALID_HANDLE;
var dbg_opened: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Open the log at an explicit path (CREATE_ALWAYS truncates per run).
/// Split out so tests can exercise the Win32 write path without setting an
/// environment variable.
fn dbgOpenPath(path: []const u8) void {
    var w: [520]u16 = undefined;
    const used = std.unicode.utf8ToUtf16Le(w[0..], path) catch return;
    if (used + 1 > w.len) return;
    w[used] = 0;
    const h = CreateFileW(@ptrCast(@constCast(&w[0])), GENERIC_WRITE, FILE_SHARE_RW, null, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
    if (h != INVALID_HANDLE) dbg_handle = h;
}

fn dbgOpen() void {
    // Off unless YCODE_INPUT_LOG=<path> is set (diagnosing console/IME input
    // quirks); the per-keystroke WriteFile is not something to pay in normal
    // use.
    var pbuf: [512]u8 = undefined;
    const size = GetEnvironmentVariableA("YCODE_INPUT_LOG", &pbuf[0], pbuf.len);
    if (size == 0 or size >= pbuf.len) return;
    dbgOpenPath(pbuf[0..size]);
}

fn appendBytes(dst: []u8, start: usize, s: []const u8) usize {
    if (start + s.len > dst.len) return start;
    @memcpy(dst[start..][0..s.len], s);
    return start + s.len;
}

fn dbgWrite(rec: *const INPUT_RECORD, tag: u8, bytes: []const u8) void {
    if (!dbg_opened.swap(true, .acq_rel)) dbgOpen();
    const h = dbg_handle;
    if (h == INVALID_HANDLE) return;
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    // Note: bufPrint writes directly at buf[n..]; just advance n by the
    // returned length (a follow-up appendBytes onto the same region would be
    // an aliasing memcpy — UB, panics in debug).
    const tagged: [4]u8 = .{ '[', tag, ']', ' ' };
    n = appendBytes(&buf, n, tagged[0..]);
    if (rec.EventType == KEY_EVENT_TYPE) {
        const ke = rec.Event.KeyEvent;
        const s = std.fmt.bufPrint(buf[n..], "key vk={X:0>4} uc={X:0>4} down={} rep={} state={X:0>8}", .{ ke.wVirtualKeyCode, ke.uChar.UnicodeChar, ke.bKeyDown, ke.wRepeatCount, ke.dwControlKeyState }) catch return;
        n += s.len;
    } else if (rec.EventType == MOUSE_EVENT_TYPE) {
        const me = rec.Event.MouseEvent;
        const s = std.fmt.bufPrint(buf[n..], "mouse x={} y={} btn={X:0>8} flags={X:0>8}", .{ me.dwMousePosition.X, me.dwMousePosition.Y, me.dwButtonState, me.dwEventFlags }) catch return;
        n += s.len;
    } else {
        const s = std.fmt.bufPrint(buf[n..], "type={d}", .{rec.EventType}) catch return;
        n += s.len;
    }
    n = appendBytes(&buf, n, " -> ");
    for (bytes) |b| {
        const s = std.fmt.bufPrint(buf[n..], "{X:0>2}", .{b}) catch break;
        n += s.len;
    }
    n = appendBytes(&buf, n, "\n");
    var written: u32 = 0;
    _ = WriteFile(h, buf[0..n].ptr, @intCast(n), &written, null);
}

pub fn dbgClose() void {
    if (dbg_handle != INVALID_HANDLE) {
        _ = CloseHandle(dbg_handle);
        dbg_handle = INVALID_HANDLE;
        dbg_opened.store(false, .release); // re-open on TUI re-entry
    }
}

const STD_INPUT_HANDLE: u32 = 0xFFFFFFF6;
const STD_OUTPUT_HANDLE: u32 = 0xFFFFFFF4;
const WAIT_OBJECT_0: u32 = 0x00000000;

// Virtual key codes (winuser.h).
const VK_BACK: u16 = 0x08;
const VK_TAB: u16 = 0x09;
const VK_RETURN: u16 = 0x0D;
const VK_SHIFT: u16 = 0x10;
const VK_CONTROL: u16 = 0x11;
const VK_MENU: u16 = 0x12;
const VK_ESCAPE: u16 = 0x1B;
const VK_SPACE: u16 = 0x20;
const VK_PRIOR: u16 = 0x21; // PgUp
const VK_NEXT: u16 = 0x22; // PgDn
const VK_END: u16 = 0x23;
const VK_HOME: u16 = 0x24;
const VK_LEFT: u16 = 0x25;
const VK_UP: u16 = 0x26;
const VK_RIGHT: u16 = 0x27;
const VK_DOWN: u16 = 0x28;
const VK_INSERT: u16 = 0x2D;
const VK_DELETE: u16 = 0x2E;
const VK_LWIN: u16 = 0x5B;
const VK_APPS: u16 = 0x5D;

const KEY_EVENT_TYPE: u16 = 1;
const MOUSE_EVENT_TYPE: u16 = 2;
const WINDOW_BUFFER_SIZE_EVENT_TYPE: u16 = 4;

// dwControlKeyState (wincontypes.h). NOTE the bit values: 0x10 is SHIFT,
// not right-ctrl — treating it as ctrl turned every Shift+letter into a
// ctrl+letter (uppercase text was untypeable).
const RIGHT_ALT_PRESSED: u32 = 0x0001;
const LEFT_ALT_PRESSED: u32 = 0x0002;
const RIGHT_CTRL_PRESSED: u32 = 0x0004;
const LEFT_CTRL_PRESSED: u32 = 0x0008;
const SHIFT_PRESSED: u32 = 0x0010;
const CTRL_PRESSED: u32 = LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED;
const ALT_PRESSED: u32 = LEFT_ALT_PRESSED | RIGHT_ALT_PRESSED;

// MOUSE_EVENT_RECORD.dwEventFlags (wincontypes.h).
const MOUSE_MOVED: u32 = 0x0001;
const DOUBLE_CLICK: u32 = 0x0002;
const MOUSE_WHEELED: u32 = 0x0004;
const MOUSE_HWHEELED: u32 = 0x0008;

// MOUSE_EVENT_RECORD.dwButtonState (wincontypes.h).
const FROM_LEFT_1ST_BUTTON_PRESSED: u32 = 0x0001;
const RIGHTMOST_BUTTON_PRESSED: u32 = 0x0002;
const FROM_LEFT_2ND_BUTTON_PRESSED: u32 = 0x0004;
const BUTTON_MASK: u32 = FROM_LEFT_1ST_BUTTON_PRESSED | RIGHTMOST_BUTTON_PRESSED | FROM_LEFT_2ND_BUTTON_PRESSED;

/// The console API has no press/release flag: button transitions are
/// inferred by diffing dwButtonState (low bits) against the previous event's.
/// 3 = no button held.
var last_btn: u8 = 3;

/// A supplementary character (U+10000 and above) arrives in the input queue
/// as TWO records: a high surrogate, then a low surrogate. The high half is
/// parked here until its partner arrives (normally in the same batch).
var pending_high: u16 = 0;

/// Convert one INPUT_RECORD into terminal-style bytes. Returns the number of
/// bytes written (0 = event ignored, e.g. focus/menu, key-up, bare modifier).
fn eventToBytes(rec: *const INPUT_RECORD, out: []u8) usize {
    return switch (rec.EventType) {
        KEY_EVENT_TYPE => keyEventToBytes(rec.Event.KeyEvent, out),
        MOUSE_EVENT_TYPE => mouseEventToBytes(rec.Event.MouseEvent, out),
        WINDOW_BUFFER_SIZE_EVENT_TYPE => {
            // The run loop polls the flag; set it via the shared atomic.
            keys.winchFlag().store(true, .release);
            return 0;
        },
        else => 0,
    };
}

fn copyOut(out: []u8, s: []const u8) usize {
    if (s.len > out.len) return 0;
    @memcpy(out[0..s.len], s);
    return s.len;
}

fn keyEventToBytes(ke: KEY_EVENT, out: []u8) usize {
    // Key-up events carry the SAME vk/uChar as the press but bKeyDown==0.
    // They must be dropped: a tty stream has one event per press, and letting
    // the release through doubles every character and every arrow key.
    if (ke.bKeyDown == 0) return 0;
    const vk = ke.wVirtualKeyCode;
    const uc = ke.uChar.UnicodeChar;
    // AltGr on international Windows keyboard layouts sets both LEFT_CTRL and
    // RIGHT_ALT simultaneously; when it produces a printable character (e.g.
    // '@', '{', '[', '\', '€'), treat it as plain UTF-8 text rather than a
    // Ctrl/Alt shortcut.
    const is_altgr = (ke.dwControlKeyState & LEFT_CTRL_PRESSED != 0) and
        (ke.dwControlKeyState & RIGHT_ALT_PRESSED != 0) and
        uc >= 0x20 and vk != VK_RETURN and vk != VK_TAB and vk != VK_BACK;
    const ctrl = !is_altgr and (ke.dwControlKeyState & CTRL_PRESSED != 0);
    const alt = !is_altgr and (ke.dwControlKeyState & ALT_PRESSED != 0);
    const shift = ke.dwControlKeyState & SHIFT_PRESSED != 0;

    // No character: a named key (arrows, F-keys, Delete, ...) or a bare
    // modifier press (Alt alone, vk 0x12). Resolved by virtual key code,
    // with the modifiers in the xterm encoding (CSI 1;5F = ctrl+end).
    if (uc == 0) return namedKeySeq(vk, ctrl, alt, shift, out);

    // Enter/Tab/Backspace arrive as control chars: their modified forms
    // (shift+enter, alt+enter, shift+tab, alt+backspace) have terminal
    // encodings the editor and the follow-up queue rely on.
    switch (vk) {
        VK_RETURN, VK_TAB, VK_BACK => return namedKeySeq(vk, ctrl, alt, shift, out),
        else => {},
    }

    // Surrogate halves (supplementary characters are two UTF-16 units).
    if (uc >= 0xD800 and uc <= 0xDBFF) {
        pending_high = uc; // wait for the low surrogate in the next record
        return 0;
    }
    var cp: u21 = uc;
    if (uc >= 0xDC00 and uc <= 0xDFFF) {
        const hi = pending_high;
        pending_high = 0;
        if (hi == 0) return 0; // orphan low surrogate: drop
        cp = 0x10000 + ((@as(u21, hi) - 0xD800) << 10) + (@as(u21, uc) - 0xDC00);
    } else {
        pending_high = 0; // a normal char cancels a stalled high surrogate
    }

    // Control codes (Enter, Tab, Esc, Backspace, Ctrl+letter): the console
    // already put the tty control byte in UnicodeChar.
    if (cp < 0x20) {
        if (out.len < 1) return 0;
        out[0] = @intCast(cp & 0x1F);
        return 1;
    }
    if (cp == 0x7F) {
        if (out.len < 1) return 0;
        out[0] = 0x7F;
        return 1;
    }

    // Ctrl+letter that arrived as the letter itself (some layouts/IMEs):
    // the tty byte is (letter - 'a' + 1) & 0x1f. Plain Shift+letter is text.
    if (ctrl) {
        var c = cp;
        if (c >= 'A' and c <= 'Z') c += 32;
        if (c >= 'a' and c <= 'z') {
            if (out.len < 1) return 0;
            out[0] = @intCast((c - 'a' + 1) & 0x1F);
            return 1;
        }
    }

    // Alt+ASCII: ESC prefix (tty alt encoding).
    if (alt and !ctrl and cp < 0x7F) {
        if (out.len < 2) return 0;
        out[0] = 0x1B;
        out[1] = @intCast(cp);
        return 2;
    }

    // Plain text: UTF-8 encode the code point (1..4 bytes). This is the path
    // CJK/emoji input takes — the bytes flow into KeyReader.pending where
    // seqLenAt reassembles the full multi-byte character.
    var encoded: [4]u8 = undefined;
    const n = utf8Encode(cp, &encoded);
    if (n == 0 or n > out.len) return 0;
    @memcpy(out[0..n], encoded[0..n]);
    return n;
}

/// xterm's tilde-key numbers for F1..F12 (xterm+function-keys: F1..F4 are
/// 11..14, F5 is 15, F6..F10 are 17..21, F11/F12 are 23/24; 1..4 are
/// find/insert/remove/select, which parseCsi maps to f1/insert/delete).
fn fkeyNumber(vk: u16) u8 {
    return switch (vk) {
        0x70 => 11, // F1
        0x71 => 12,
        0x72 => 13,
        0x73 => 14,
        0x74 => 15,
        0x75 => 17,
        0x76 => 18,
        0x77 => 19,
        0x78 => 20,
        0x79 => 21,
        0x7A => 23,
        0x7B => 24, // F12
        else => 0,
    };
}

/// Terminal bytes for a named (non-character) key with its modifiers, or 0
/// when the vk is not a key this app cares about (bare modifiers, menu keys).
/// Cursor keys encode modifiers as `CSI 1;<mod><final>`, tilde keys as
/// `CSI <n>;<mod>~`, where mod = 1 + shift + 2*alt + 4*ctrl.
fn namedKeySeq(vk: u16, ctrl: bool, alt: bool, shift: bool, out: []u8) usize {
    const mod: u8 = 1 + @as(u8, @intFromBool(shift)) + 2 * @as(u8, @intFromBool(alt)) + 4 * @as(u8, @intFromBool(ctrl));
    const modified = mod != 1;
    const cursor: ?u8 = switch (vk) {
        VK_UP => 'A',
        VK_DOWN => 'B',
        VK_RIGHT => 'C',
        VK_LEFT => 'D',
        VK_HOME => 'H',
        VK_END => 'F',
        else => null,
    };
    if (cursor) |final| {
        if (!modified) return copyOut(out, &[_]u8{ 0x1B, '[', final });
        const s = std.fmt.bufPrint(out, "\x1b[1;{}{c}", .{ mod, final }) catch return 0;
        return s.len;
    }
    const fnum = fkeyNumber(vk);
    const tilde: u8 = switch (vk) {
        VK_INSERT => 2,
        VK_DELETE => 3,
        VK_PRIOR => 5,
        VK_NEXT => 6,
        else => fnum,
    };
    if (tilde != 0) {
        if (!modified) {
            const s = std.fmt.bufPrint(out, "\x1b[{}~", .{tilde}) catch return 0;
            return s.len;
        }
        const s = std.fmt.bufPrint(out, "\x1b[{};{}~", .{ tilde, mod }) catch return 0;
        return s.len;
    }
    return switch (vk) {
        // shift+enter = newline, alt+enter = follow-up submit (the tty
        // encodings: \n and ESC CR; the key reader maps them back).
        VK_RETURN => if (shift and !ctrl and !alt) copyOut(out, "\n") else if (alt and !ctrl) copyOut(out, "\x1b\r") else copyOut(out, "\r"),
        VK_TAB => if (shift and !ctrl and !alt) copyOut(out, "\x1b[Z") else copyOut(out, "\t"),
        VK_BACK => if (alt and !ctrl) copyOut(out, "\x1b\x7f") else copyOut(out, "\x7f"),
        VK_ESCAPE => copyOut(out, "\x1b"),
        VK_SPACE => copyOut(out, " "),
        // Bare modifiers and the Windows/application keys produce nothing.
        VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_APPS, 0x5C, 0x5E => 0,
        else => 0,
    };
}

/// SGR mouse button number from dwButtonState's low bits: left=0, middle=1,
/// right=2, none=3 (left wins when several are held — it is the only button
/// the UI acts on).
fn buttonFromState(dwButtonState: u32) u8 {
    if (dwButtonState & FROM_LEFT_1ST_BUTTON_PRESSED != 0) return 0;
    if (dwButtonState & FROM_LEFT_2ND_BUTTON_PRESSED != 0) return 1;
    if (dwButtonState & RIGHTMOST_BUTTON_PRESSED != 0) return 2;
    return 3;
}

/// Convert buffer-relative console mouse coordinates into 1-based viewport SGR
/// coordinates by subtracting `srWindow.Left`/`Top` (in alt-screen both are 0;
/// in inline/regular mode or a scrolled cmd.exe buffer `srWindow.Top > 0`).
pub fn viewportMouseCoords(pos_x: i16, pos_y: i16, vp_left: i16, vp_top: i16) struct { x: i32, y: i32 } {
    return .{
        .x = (@as(i32, pos_x) - @as(i32, vp_left)) + 1,
        .y = (@as(i32, pos_y) - @as(i32, vp_top)) + 1,
    };
}

fn mouseEventToBytes(me: MOUSE_EVENT, out: []u8) usize {
    const flags = me.dwEventFlags;
    // SGR: the number is the button (0..2; 3 = none) plus 32 for motion and
    // 64 for the wheel. A release is the same number with an 'm' terminator —
    // there is no release bit (an ORed-in 1 made it "button 1", which the
    // parser rejects, so releases never reached the UI).
    var code: u8 = 0;
    var btn: u8 = 3;
    var release = false;
    if (flags & MOUSE_HWHEELED != 0) {
        return 0; // horizontal wheel: the parser has no h-wheel
    } else if (flags & MOUSE_WHEELED != 0) {
        // Vertical wheel: the signed delta is the HIGH word of dwButtonState
        // (negative = down). Some hosts put it in dwEventFlags' high word
        // instead; a zero there means "not this convention".
        const hi_btn: i16 = @truncate(@as(i32, @bitCast(me.dwButtonState)) >> 16);
        const hi_flags: i16 = @truncate(@as(i32, @bitCast(flags)) >> 16);
        const delta: i16 = if (hi_btn != 0) hi_btn else hi_flags;
        code = if (delta < 0) 65 else 64; // 64 = wheel up, 65 = wheel down
        btn = 0;
    } else if (flags & MOUSE_MOVED != 0) {
        // Pointer motion: a drag with the left button held (SGR button 0),
        // a hover with none (button 3); the motion bit is 32.
        btn = buttonFromState(me.dwButtonState);
        code = 32;
        last_btn = btn;
    } else {
        // dwEventFlags == 0 (press/release) or DOUBLE_CLICK (the second
        // press of a double-click): a button transition.
        const now = buttonFromState(me.dwButtonState);
        const before = last_btn;
        last_btn = now;
        if (flags & DOUBLE_CLICK != 0 and now != 3) {
            code = 0;
            btn = now;
        } else if (now != before) {
            if (now != 3) {
                code = 0; // press
                btn = now;
            } else {
                release = true;
                btn = before;
            }
        } else return 0;
    }
    // SGR mouse coordinates are 1-based viewport cells; the console reports
    // 0-based screen-buffer cells, so subtract the visible window origin
    // (srWindow.Left/Top). 'M' = press/motion/wheel, 'm' = release.
    const term: u8 = if (release) 'm' else 'M';
    var vp_left: i16 = 0;
    var vp_top: i16 = 0;
    var info: CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE), &info) != 0) {
        vp_left = info.srWindow.Left;
        vp_top = info.srWindow.Top;
    }
    const xy = viewportMouseCoords(me.dwMousePosition.X, me.dwMousePosition.Y, vp_left, vp_top);
    const s = std.fmt.bufPrint(out, "\x1b[<{};{};{}{c}", .{ code | btn, xy.x, xy.y, term }) catch return 0;
    return s.len;
}

/// Encode a code point as UTF-8. Returns the byte count (0 = invalid).
fn utf8Encode(cp: u21, buf: *[4]u8) usize {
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
        buf[0] = @intCast(0xF0 | (cp >> 18));
        buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        buf[3] = @intCast(0x80 | (cp & 0x3F));
        return 4;
    }
    return 0;
}

/// Wait for console input up to `poll_ms` via `WaitForSingleObject` (wakes
/// immediately when a key/mouse/resize record arrives instead of sleeping a
/// fixed interval), then convert records into terminal bytes in `buf`. If a
/// batch contains only ignored records (e.g. key-up events), keeps draining
/// already-queued records so real input right behind them is returned without
/// stalling. `tag` labels the reader in YCODE_INPUT_LOG ('f', 'p', 'w', 'd').
pub fn readInputBytes(buf: []u8, poll_ms: u32, tag: u8) usize {
    if (buf.len == 0) return 0;
    const h = GetStdHandle(STD_INPUT_HANDLE);
    var out_len: usize = 0;
    var waited = false;
    while (out_len < buf.len) {
        var count: u32 = 0;
        if (GetNumberOfConsoleInputEvents(h, &count) == 0) break;
        if (count == 0) {
            if (out_len > 0 or waited) break;
            waited = true;
            if (poll_ms > 0) {
                if (WaitForSingleObject(h, poll_ms) != WAIT_OBJECT_0) break;
                continue;
            }
            break;
        }
        // Read only as many records as `buf` can hold (the longest sequence a
        // record produces is an SGR mouse report, ~20 bytes).
        const max_recs: u32 = @max(1, @as(u32, @intCast((buf.len - out_len) / 20)));
        var records: [64]INPUT_RECORD = undefined;
        const want = @min(count, @min(@as(u32, 64), max_recs));
        var got: u32 = 0;
        if (ReadConsoleInputW(h, &records[0], want, &got) == 0 or got == 0) break;
        for (records[0..got]) |*rec| {
            const before = out_len;
            if (out_len >= buf.len) break;
            out_len += eventToBytes(rec, buf[out_len..]);
            dbgWrite(rec, tag, buf[before..out_len]);
        }
        if (out_len > 0) break;
    }
    return out_len;
}

/// Timed read for the input watcher (the POSIX VMIN=0/VTIME=1 equivalent):
/// wait up to `timeout_ms` via WaitForSingleObject, 0 bytes on timeout.
pub fn timedRead(buf: []u8, timeout_ms: u32) usize {
    return readInputBytes(buf, timeout_ms, 'w');
}

/// Blocking-ish drain used by teardown: read whatever is pending (no sleep).
pub fn drainInput(buf: []u8) usize {
    const h = GetStdHandle(STD_INPUT_HANDLE);
    var count: u32 = 0;
    if (GetNumberOfConsoleInputEvents(h, &count) == 0) return 0;
    if (count == 0) return 0;
    var records: [64]INPUT_RECORD = undefined;
    var got: u32 = 0;
    if (ReadConsoleInputW(h, &records[0], @min(count, 64), &got) == 0) return 0;
    var out_len: usize = 0;
    for (records[0..got]) |*rec| {
        const before = out_len;
        if (out_len >= buf.len) break;
        out_len += eventToBytes(rec, buf[out_len..]);
        dbgWrite(rec, 'd', buf[before..out_len]);
    }
    return out_len;
}

// ---- tests ----
// eventToBytes is pure (INPUT_RECORD → terminal bytes), so the whole input
// bridge is testable without a console.

const t = std.testing;

fn keyRec(uc: u16, vk: u16, state: u32) INPUT_RECORD {
    return .{
        .EventType = KEY_EVENT_TYPE,
        .Event = .{
            .KeyEvent = .{
                .bKeyDown = 1,
                .wRepeatCount = 1,
                .wVirtualKeyCode = vk,
                .wVirtualScanCode = 0,
                .uChar = .{ .UnicodeChar = uc },
                .dwControlKeyState = state,
            },
        },
    };
}

fn expectSeq(rec: INPUT_RECORD, expected: []const u8) !void {
    var out: [32]u8 = undefined;
    const n = eventToBytes(&rec, &out);
    try t.expectEqualSlices(u8, expected, out[0..n]);
}

fn mouseRec(x: i16, y: i16, button: u32, flags: u32) INPUT_RECORD {
    return .{
        .EventType = MOUSE_EVENT_TYPE,
        .Event = .{
            .MouseEvent = .{
                .dwMousePosition = .{ .X = x, .Y = y },
                .dwButtonState = button,
                .dwControlKeyState = 0,
                .dwEventFlags = flags,
            },
        },
    };
}

test "ascii char" {
    var out: [16]u8 = undefined;
    var rec = keyRec('a', 'a', 0);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 1), n);
    try t.expectEqualSlices(u8, &[_]u8{'a'}, out[0..n]);
}

test "shift+letter is uppercase text, not ctrl" {
    // Regression: SHIFT_PRESSED (0x10) was taken for right-ctrl, so 'A' came
    // out as ctrl+a (0x01) and uppercase was untypeable.
    try expectSeq(keyRec('A', 'A', SHIFT_PRESSED), "A");
    try expectSeq(keyRec('Z', 'Z', SHIFT_PRESSED | LEFT_ALT_PRESSED), "\x1bZ"); // alt+shift+z
    try expectSeq(keyRec('A', 'A', SHIFT_PRESSED | LEFT_CTRL_PRESSED), "\x01"); // ctrl+shift+a = ctrl+a
    try expectSeq(keyRec('c', 'c', RIGHT_CTRL_PRESSED), "\x03"); // right ctrl counts
}

test "cjk char encodes to utf-8" {
    // 中 = U+4E2D → E4 B8 AD
    var out: [16]u8 = undefined;
    var rec = keyRec(0x4E2D, 0, 0);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 3), n);
    try t.expectEqualSlices(u8, &[_]u8{0xE4, 0xB8, 0xAD}, out[0..n]);
}

test "supplementary char (surrogate pair)" {
    // 😀 = U+1F600 → high D83D + low DE00 → F0 9F 98 80
    var out: [16]u8 = undefined;
    var hi = keyRec(0xD83D, 0, 0);
    try t.expectEqual(@as(usize, 0), eventToBytes(&hi, &out));
    var lo = keyRec(0xDE00, 0, 0);
    const n = eventToBytes(&lo, &out);
    try t.expectEqual(@as(usize, 4), n);
    try t.expectEqualSlices(u8, &[_]u8{0xF0, 0x9F, 0x98, 0x80}, out[0..n]);
}

test "orphan low surrogate is dropped" {
    pending_high = 0;
    var out: [16]u8 = undefined;
    var rec = keyRec(0xDE00, 0, 0);
    try t.expectEqual(@as(usize, 0), eventToBytes(&rec, &out));
}

test "stalled high surrogate cancelled by normal char" {
    pending_high = 0xD83D;
    var out: [16]u8 = undefined;
    var rec = keyRec('x', 'x', 0);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 1), n);
    try t.expectEqual('x', out[0]);
    try t.expectEqual(@as(u16, 0), pending_high);
}

test "ctrl+letter arrives as control code" {
    // Console delivers Ctrl+C as UnicodeChar 3.
    try expectSeq(keyRec(3, 3, LEFT_CTRL_PRESSED), "\x03");
}

test "ctrl+letter arriving as the letter" {
    // Some layouts/IMEs deliver the letter with the ctrl flag.
    try expectSeq(keyRec('c', 'c', LEFT_CTRL_PRESSED), "\x03");
    try expectSeq(keyRec('C', 'C', LEFT_CTRL_PRESSED), "\x03");
}

test "ctrl+v is 0x16 (the paste_clipboard binding's byte)" {
    // Ctrl+V must reach the editor as byte 0x16: keys.zig parseSingleByte
    // maps 1..26 -> ctrl+letter, which keybindings.zig binds to
    // paste_clipboard (both ctrl+v and alt+v on Windows). The Windows console
    // reader does NOT set ENABLE_VIRTUAL_TERMINAL_INPUT, so Ctrl+V arrives
    // either as UnicodeChar 0x16 or as 'v' with the ctrl flag — both paths
    // must encode to 0x16.
    try expectSeq(keyRec(0x16, 0x56, LEFT_CTRL_PRESSED), "\x16");
    try expectSeq(keyRec('v', 'v', LEFT_CTRL_PRESSED), "\x16");
    try expectSeq(keyRec('V', 'V', LEFT_CTRL_PRESSED), "\x16");
    try expectSeq(keyRec('v', 'v', RIGHT_CTRL_PRESSED), "\x16");
}

test "alt+letter is esc-prefixed" {
    try expectSeq(keyRec('a', 'a', LEFT_ALT_PRESSED), "\x1ba");
    try expectSeq(keyRec('a', 'a', RIGHT_ALT_PRESSED), "\x1ba");
}

test "enter / backspace / tab / escape" {
    try expectSeq(keyRec(0x0D, VK_RETURN, 0), "\r");
    try expectSeq(keyRec(0x08, VK_BACK, 0), "\x7f");
    try expectSeq(keyRec(0x09, VK_TAB, 0), "\t");
    try expectSeq(keyRec(0x1B, VK_ESCAPE, 0), "\x1b");
    // With no vk (some hosts): the control byte itself.
    try expectSeq(keyRec(0x0D, 0, 0), "\r");
    try expectSeq(keyRec(0x08, 0, 0), "\x08");
}

test "shift+enter / alt+enter / shift+tab / alt+backspace" {
    // The editor's newline, the follow-up submit, reverse-tab and the
    // alt+backspace word delete all arrive through these tty encodings.
    try expectSeq(keyRec(0x0D, VK_RETURN, SHIFT_PRESSED), "\n");
    try expectSeq(keyRec(0x0D, VK_RETURN, 0), "\r");
    try expectSeq(keyRec(0x0D, VK_RETURN, LEFT_ALT_PRESSED), "\x1b\r");
    try expectSeq(keyRec(0x09, VK_TAB, SHIFT_PRESSED), "\x1b[Z");
    try expectSeq(keyRec(0x08, VK_BACK, LEFT_ALT_PRESSED), "\x1b\x7f");
    try expectSeq(keyRec(0x08, VK_BACK, LEFT_CTRL_PRESSED), "\x7f");
}

test "key-up is ignored" {
    // The console reports key-up as bKeyDown==0 with the SAME vk/uChar and
    // state==0 (regression: a dwControlKeyState-based keyup test never fired
    // and every press+release pair doubled the input).
    var out: [16]u8 = undefined;
    var rec = keyRec('a', 'a', 0);
    rec.Event.KeyEvent.bKeyDown = 0;
    try t.expectEqual(@as(usize, 0), eventToBytes(&rec, &out));
    // Named keys must not double either (this was the menu fast-scroll).
    var up = keyRec(0, VK_DOWN, 0);
    up.Event.KeyEvent.bKeyDown = 0;
    try t.expectEqual(@as(usize, 0), eventToBytes(&up, &out));
}

test "bare modifier presses are ignored" {
    try expectSeq(keyRec(0, 0x12, LEFT_ALT_PRESSED), "");
    try expectSeq(keyRec(0, VK_SHIFT, SHIFT_PRESSED), "");
    try expectSeq(keyRec(0, VK_CONTROL, LEFT_CTRL_PRESSED), "");
    try expectSeq(keyRec(0, VK_LWIN, 0), "");
}

test "arrow / home / end / pgup / pgdn / delete" {
    try expectSeq(keyRec(0, VK_UP, 0), "\x1b[A");
    try expectSeq(keyRec(0, VK_DOWN, 0), "\x1b[B");
    try expectSeq(keyRec(0, VK_RIGHT, 0), "\x1b[C");
    try expectSeq(keyRec(0, VK_LEFT, 0), "\x1b[D");
    try expectSeq(keyRec(0, VK_HOME, 0), "\x1b[H");
    try expectSeq(keyRec(0, VK_END, 0), "\x1b[F");
    try expectSeq(keyRec(0, VK_PRIOR, 0), "\x1b[5~");
    try expectSeq(keyRec(0, VK_NEXT, 0), "\x1b[6~");
    try expectSeq(keyRec(0, VK_DELETE, 0), "\x1b[3~");
    try expectSeq(keyRec(0, VK_INSERT, 0), "\x1b[2~");
}

test "modified named keys use the xterm modifier encoding" {
    // ctrl+end (jump to latest), ctrl+home, ctrl+up/down (jump between user
    // messages), ctrl+shift+down, alt+up (dequeue follow-up).
    try expectSeq(keyRec(0, VK_END, LEFT_CTRL_PRESSED), "\x1b[1;5F");
    try expectSeq(keyRec(0, VK_END, RIGHT_CTRL_PRESSED), "\x1b[1;5F");
    try expectSeq(keyRec(0, VK_HOME, LEFT_CTRL_PRESSED), "\x1b[1;5H");
    try expectSeq(keyRec(0, VK_UP, LEFT_CTRL_PRESSED), "\x1b[1;5A");
    try expectSeq(keyRec(0, VK_DOWN, LEFT_CTRL_PRESSED), "\x1b[1;5B");
    try expectSeq(keyRec(0, VK_DOWN, LEFT_CTRL_PRESSED | SHIFT_PRESSED), "\x1b[1;6B");
    try expectSeq(keyRec(0, VK_UP, LEFT_ALT_PRESSED), "\x1b[1;3A");
    try expectSeq(keyRec(0, VK_DOWN, SHIFT_PRESSED), "\x1b[1;2B");
    // Tilde keys: CSI n;mod~ (unmodified keeps the bare form).
    try expectSeq(keyRec(0, VK_PRIOR, LEFT_CTRL_PRESSED), "\x1b[5;5~");
    try expectSeq(keyRec(0, VK_DELETE, LEFT_CTRL_PRESSED), "\x1b[3;5~");
    try expectSeq(keyRec(0, VK_NEXT, LEFT_CTRL_PRESSED), "\x1b[6;5~");
}

test "modified keys parse back to the TUI's named keys" {
    // End to end through the shared parser: the reason the bridge encodes
    // modifiers at all.
    var out: [32]u8 = undefined;
    const cases = [_]struct { rec: INPUT_RECORD, key: keys.Key }{
        .{ .rec = keyRec(0, VK_END, LEFT_CTRL_PRESSED), .key = .ctrl_end },
        .{ .rec = keyRec(0, VK_HOME, LEFT_CTRL_PRESSED), .key = .ctrl_home },
        .{ .rec = keyRec(0, VK_UP, LEFT_CTRL_PRESSED), .key = .ctrl_up },
        .{ .rec = keyRec(0, VK_DOWN, LEFT_CTRL_PRESSED | SHIFT_PRESSED), .key = .ctrl_shift_down },
        .{ .rec = keyRec(0, VK_UP, LEFT_ALT_PRESSED), .key = .alt_up },
        .{ .rec = keyRec(0, VK_DOWN, SHIFT_PRESSED), .key = .down },
        .{ .rec = keyRec(0, VK_END, 0), .key = .end },
        .{ .rec = keyRec(0, VK_DELETE, LEFT_CTRL_PRESSED), .key = .delete },
        .{ .rec = keyRec(0, VK_PRIOR, LEFT_CTRL_PRESSED), .key = .page_up },
        .{ .rec = keyRec(0, VK_NEXT, LEFT_CTRL_PRESSED), .key = .page_down },
        .{ .rec = keyRec(0x0D, VK_RETURN, SHIFT_PRESSED), .key = .shift_enter },
        .{ .rec = keyRec(0x09, VK_TAB, SHIFT_PRESSED), .key = .shift_tab },
        .{ .rec = keyRec(0x0D, VK_RETURN, LEFT_ALT_PRESSED), .key = .{ .char = .{ .c = '\r', .ctrl = false, .alt = true } } },
    };
    for (cases) |c| {
        const n = eventToBytes(&c.rec, &out);
        try t.expect(n > 0);
        const k = keys.parseSequence(out[0..n], false);
        try t.expectEqual(c.key, k.?);
    }
}

test "altgr produces printable text rather than ctrl/alt codes" {
    // European AltGr sets LEFT_CTRL_PRESSED | RIGHT_ALT_PRESSED.
    try expectSeq(keyRec('@', 'Q', LEFT_CTRL_PRESSED | RIGHT_ALT_PRESSED), "@");
    try expectSeq(keyRec('\\', 0, LEFT_CTRL_PRESSED | RIGHT_ALT_PRESSED), "\\");
    // Ctrl+LeftAlt (US chord, not AltGr) still produces ctrl+letter.
    try expectSeq(keyRec('c', 'C', LEFT_CTRL_PRESSED | LEFT_ALT_PRESSED), "\x03");
}

test "viewportMouseCoords subtracts srWindow origin" {
    const alt = viewportMouseCoords(9, 4, 0, 0);
    try t.expectEqual(@as(i32, 10), alt.x);
    try t.expectEqual(@as(i32, 5), alt.y);

    // Scrolled cmd.exe buffer: visible row 5 in a window starting at buffer row 250.
    const scrolled = viewportMouseCoords(12, 255, 0, 250);
    try t.expectEqual(@as(i32, 13), scrolled.x);
    try t.expectEqual(@as(i32, 6), scrolled.y);
}

test "f-keys use xterm numbers" {
    // xterm: F1..F4 = 11..14, F5 = 15, F6..F10 = 17..21, F11/F12 = 23/24.
    // (2~ and 3~ are insert/delete — the old mapping made F2 insert and F3
    // delete.)
    try expectSeq(keyRec(0, 0x70, 0), "\x1b[11~"); // F1
    try expectSeq(keyRec(0, 0x71, 0), "\x1b[12~"); // F2
    try expectSeq(keyRec(0, 0x72, 0), "\x1b[13~"); // F3
    try expectSeq(keyRec(0, 0x73, 0), "\x1b[14~"); // F4
    try expectSeq(keyRec(0, 0x74, 0), "\x1b[15~"); // F5
    try expectSeq(keyRec(0, 0x75, 0), "\x1b[17~"); // F6
    try expectSeq(keyRec(0, 0x79, 0), "\x1b[21~"); // F10
    try expectSeq(keyRec(0, 0x7A, 0), "\x1b[23~"); // F11
    try expectSeq(keyRec(0, 0x7B, 0), "\x1b[24~"); // F12
    var out: [32]u8 = undefined;
    var f3 = keyRec(0, 0x72, 0);
    const n = eventToBytes(&f3, &out);
    try t.expectEqual(keys.Key.f3, keys.parseKey(out[0..n]).?);
    var f12 = keyRec(0, 0x7B, 0);
    const n12 = eventToBytes(&f12, &out);
    try t.expectEqual(keys.Key.f12, keys.parseKey(out[0..n12]).?);
}

test "mouse press is 1-based SGR" {
    last_btn = 3;
    // A press has dwEventFlags == 0 and the button bit set in dwButtonState.
    try expectSeq(mouseRec(9, 4, FROM_LEFT_1ST_BUTTON_PRESSED, 0), "\x1b[<0;10;5M");
}

test "mouse release is 1-based SGR m" {
    last_btn = 0;
    try expectSeq(mouseRec(9, 4, 0, 0), "\x1b[<0;10;5m");
}

test "press + drag + release sequence" {
    last_btn = 3;
    try expectSeq(mouseRec(3, 3, FROM_LEFT_1ST_BUTTON_PRESSED, 0), "\x1b[<0;4;4M");
    // Motion with the button held = drag (SGR 32|0), hover = 32|3.
    try expectSeq(mouseRec(4, 3, FROM_LEFT_1ST_BUTTON_PRESSED, MOUSE_MOVED), "\x1b[<32;5;4M");
    try expectSeq(mouseRec(4, 3, 0, 0), "\x1b[<0;5;4m");
    try expectSeq(mouseRec(5, 3, 0, MOUSE_MOVED), "\x1b[<35;6;4M");
    // A release with nothing held before it is noise.
    try expectSeq(mouseRec(5, 3, 0, 0), "");
}

test "press / drag / release / wheel parse back to the UI's mouse keys" {
    last_btn = 3;
    var out: [32]u8 = undefined;
    const cases = [_]struct { rec: INPUT_RECORD, key: keys.Key }{
        .{ .rec = mouseRec(9, 4, FROM_LEFT_1ST_BUTTON_PRESSED, 0), .key = .{ .mouse_click = .{ .cell = .{ .col = 9, .row = 4 } } } },
        .{ .rec = mouseRec(10, 4, FROM_LEFT_1ST_BUTTON_PRESSED, MOUSE_MOVED), .key = .{ .mouse_drag = .{ .col = 10, .row = 4 } } },
        .{ .rec = mouseRec(10, 4, 0, 0), .key = .{ .mouse_release = .{ .col = 10, .row = 4 } } },
        .{ .rec = mouseRec(10, 4, 0, MOUSE_MOVED), .key = .{ .mouse_move = .{ .col = 10, .row = 4 } } },
        .{ .rec = mouseRec(10, 4, @as(u32, 120) << 16, MOUSE_WHEELED), .key = .{ .wheel = .{ .down = false, .alt = false, .col = 10, .row = 4 } } },
        .{ .rec = mouseRec(10, 4, @as(u32, 0xFF88) << 16, MOUSE_WHEELED), .key = .{ .wheel = .{ .down = true, .alt = false, .col = 10, .row = 4 } } },
    };
    for (cases) |c| {
        const n = eventToBytes(&c.rec, &out);
        try t.expect(n > 0);
        try t.expectEqual(c.key, keys.parseKey(out[0..n]).?);
    }
}

test "double click is a press" {
    last_btn = 3;
    try expectSeq(mouseRec(9, 4, FROM_LEFT_1ST_BUTTON_PRESSED, DOUBLE_CLICK), "\x1b[<0;10;5M");
}

test "middle and right buttons map to SGR 1 and 2" {
    last_btn = 3;
    // FROM_LEFT_2ND is the middle button; RIGHTMOST is the right one.
    try expectSeq(mouseRec(0, 0, FROM_LEFT_2ND_BUTTON_PRESSED, 0), "\x1b[<1;1;1M");
    last_btn = 3;
    try expectSeq(mouseRec(0, 0, RIGHTMOST_BUTTON_PRESSED, 0), "\x1b[<2;1;1M");
}

test "wheel up / down by delta sign (dwButtonState high word)" {
    var out: [32]u8 = undefined;
    var rec = mouseRec(0, 0, @as(u32, 120) << 16, MOUSE_WHEELED);
    const n = eventToBytes(&rec, &out);
    try t.expectEqualSlices(u8, "\x1b[<64;1;1M", out[0..n]);
    // delta -120 → down.
    rec.Event.MouseEvent.dwButtonState = @as(u32, @as(u16, @bitCast(@as(i16, -120)))) << 16;
    const n2 = eventToBytes(&rec, &out);
    try t.expectEqualSlices(u8, "\x1b[<65;1;1M", out[0..n2]);
    // Regression: with the delta in dwButtonState and dwEventFlags == 0x4,
    // reading dwEventFlags' high word gave 0 for BOTH directions → every
    // wheel notch scrolled up.
    var down = mouseRec(0, 0, @as(u32, 0xFF88) << 16, MOUSE_WHEELED);
    const nd = eventToBytes(&down, &out);
    try t.expectEqual(keys.Key{ .wheel = .{ .down = true, .alt = false, .col = 0, .row = 0 } }, keys.parseKey(out[0..nd]).?);
}

test "wheel delta in dwEventFlags high word is the fallback" {
    var rec = mouseRec(0, 0, 0, MOUSE_WHEELED | (@as(u32, 120) << 16));
    try expectSeq(rec, "\x1b[<64;1;1M");
    rec.Event.MouseEvent.dwEventFlags = MOUSE_WHEELED | (@as(u32, 0xFF88) << 16);
    try expectSeq(rec, "\x1b[<65;1;1M");
}

test "horizontal wheel is dropped" {
    try expectSeq(mouseRec(0, 0, 0, MOUSE_HWHEELED | (@as(u32, 120) << 16)), "");
}

test "coordinates are clamped, never overflow" {
    last_btn = 3;
    try expectSeq(mouseRec(32767, -1, FROM_LEFT_1ST_BUTTON_PRESSED, 0), "\x1b[<0;32768;0M");
}

test "dbg log opens and writes a line" {
    // Exercises the real Win32 path: open a log file and write one line.
    // Catches access-flag regressions (the 0x80000000-is-READ bug) at test
    // time, not user time.
    var pbuf: [300]u8 = undefined;
    const tlen = GetTempPathA(260, @ptrCast(&pbuf[0]));
    try t.expect(tlen != 0);
    var base = tlen - 1; // exclude the null
    if (base > 0 and pbuf[base - 1] != 0x5C) {
        pbuf[base] = 0x5C;
        base += 1;
    }
    const suffix: []const u8 = "ycode-test-in.log";
    @memcpy(pbuf[base..][0..suffix.len], suffix);
    dbg_opened.store(false, .release);
    dbgOpenPath(pbuf[0..base + suffix.len]);
    try t.expect(dbg_handle != INVALID_HANDLE);
    var rec = keyRec('a', 'a', 0);
    dbgWrite(&rec, 'f', &[_]u8{'a'});
    dbgClose();
    dbg_opened.store(false, .release);
}

test "window buffer size event sets the winch flag" {
    keys.winchFlag().store(false, .release);
    var rec: INPUT_RECORD = .{
        .EventType = WINDOW_BUFFER_SIZE_EVENT_TYPE,
        .Event = .{
            .WindowBufferSizeEvent = .{ .dwSizeX = 120, .dwSizeY = 40 },
        },
    };
    var out: [4]u8 = undefined;
    try t.expectEqual(@as(usize, 0), eventToBytes(&rec, &out));
    try t.expect(keys.winchFlag().load(.acquire));
    keys.winchFlag().store(false, .release);
}
