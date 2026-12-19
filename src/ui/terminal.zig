//! Terminal platform layer: raw mode, window size, input flushing.
//!
//! POSIX: termios (tcgetattr/tcsetattr), TIOCGWINSZ, tcflush.
//! Windows: console mode (SetConsoleMode), GetConsoleScreenBufferInfo,
//! FlushConsoleInputBuffer. The TUI's ANSI output path is unchanged on both
//! — conhost with VT mode enabled (via `enableVirtualTerminal`, which sets
//! ENABLE_VIRTUAL_TERMINAL_PROCESSING on the output handle) and Windows
//! Terminal interpret the same escape sequences.
//!
//! NOTE: Zig 0.14+ has no top-level `if (comptime) { }` blocks — platform
//! selection is `pub const X = if (is_windows) Win else Posix;`.

const std = @import("std");
const builtin = @import("builtin");
const wmod = @import("width.zig");

pub const is_windows = builtin.os.tag == .windows;

/// Size in cells; valid only after a successful `measureSize`.
pub const Size = struct {
    cols: u16 = 0,
    rows: u16 = 0,
};

/// Inclusive console viewport rectangle (mirrors Win32 SMALL_RECT). Shared so
/// `viewportSize` is unit-testable on POSIX hosts too.
pub const SmallRect = struct {
    left: i16,
    top: i16,
    right: i16,
    bottom: i16,
};

/// Visible viewport dimensions from a console `srWindow` rectangle (inclusive
/// coordinates). Returns null when the window is minimized/degenerate or too
/// small for the TUI. Classic cmd.exe defaults to a 120x9001 screen buffer
/// (`dwSize`) while only a ~120x30 window (`srWindow`) is visible — using
/// `dwSize` caused frames to paint 9000 blank rows and stamp the editor onto
/// the last visible row.
pub fn viewportSize(sr: SmallRect) ?Size {
    if (sr.right < sr.left or sr.bottom < sr.top) return null;
    const cols_i32: i32 = @as(i32, sr.right) - @as(i32, sr.left) + 1;
    const rows_i32: i32 = @as(i32, sr.bottom) - @as(i32, sr.top) + 1;
    if (cols_i32 < 2 or rows_i32 < 3 or cols_i32 > std.math.maxInt(u16) or rows_i32 > std.math.maxInt(u16)) return null;
    return .{ .cols = @intCast(cols_i32), .rows = @intCast(rows_i32) };
}

/// Startup diagnostics: what enableVirtualTerminal actually did (a stats row
/// wider than the terminal means the ambiguous widths were never measured).
pub const VtState = enum {
    unknown,
    no_console,
    /// VT was already on when we looked (something else enabled it).
    already_on,
    /// We turned VT on (or it was on) and measured the ambiguous widths.
    calibrated,
    /// SetConsoleMode(ENABLE_VIRTUAL_TERMINAL_PROCESSING) failed — pre-1903
    /// conhost. Escape sequences print literally; the TUI must not use them.
    unavailable,
};
pub var vt_state: VtState = .unknown;
/// Whether SetConsoleOutputCP(65001)/SetConsoleCP(65001) succeeded (Windows);
/// always true on POSIX. Read by `ycode doctor` / the terminal probe.
pub var console_utf8: bool = true;

/// Can the terminal understand VT sequences (colours, cursor addressing,
/// alt screen, mouse)? Windows: false only when the console refused VT.
/// POSIX: always true. Call after `enableVirtualTerminal()`.
pub fn vtAvailable() bool {
    if (!is_windows) return true;
    return vt_state != .unavailable and vt_state != .no_console and vt_state != .unknown;
}
/// Calibration runs once per process (re-entries keep the measurements).
var vt_calibrated: bool = false;

const Windows = struct {
    const windows = std.os.windows;

    // 0.17's std.os.windows has no console structs; define the minimum.
    const COORD = extern struct {
        X: i16,
        Y: i16,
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
    comptime {
        std.debug.assert(@sizeOf(CONSOLE_SCREEN_BUFFER_INFO) == 22);
    }

    extern "kernel32" fn GetStdHandle(nStdHandle: u32) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn GetConsoleMode(hConsoleHandle: windows.HANDLE, lpMode: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleMode(hConsoleHandle: windows.HANDLE, dwMode: u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetConsoleScreenBufferInfo(hConsoleOutput: windows.HANDLE, lpConsoleScreenBufferInfo: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) c_int;
    extern "kernel32" fn FlushConsoleInputBuffer(hConsoleInput: windows.HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleDisplayMode(hConsole: windows.HANDLE, dwMode: u32, size: *COORD) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCP(cp: u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleOutputCP(cp: u32) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(hFile: windows.HANDLE, lpBuffer: *const anyopaque, nNumberOfBytesToWrite: u32, lpNumberOfBytesWritten: *u32, lpOverlapped: ?*const anyopaque) callconv(.winapi) c_int;

    /// UTF-8 (Windows code page 65001). The TUI emits raw UTF-8 bytes; on a
    /// console whose output code page is the system ANSI page (e.g. 936/GBK
    /// on Chinese Windows) those bytes decode as the wrong text (乱码).
    const CP_UTF8: u32 = 65001;

    const STD_INPUT_HANDLE: u32 = 0xFFFFFFF6;
    const STD_OUTPUT_HANDLE: u32 = 0xFFFFFFF4;
    // Input mode flags (wincon.h):
    // - ENABLE_WINDOW_INPUT (0x0008): deliver WINDOW_BUFFER_SIZE_EVENT on resize
    // - ENABLE_MOUSE_INPUT  (0x0010): deliver wheel/click/drag MOUSE_EVENTs
    // - ENABLE_EXTENDED_FLAGS (0x0080) WITHOUT ENABLE_QUICK_EDIT_MODE (0x0040):
    //   explicitly turn off QuickEdit Mode. Without ENABLE_EXTENDED_FLAGS,
    //   Windows preserves QuickEdit Mode, so clicking inside cmd.exe enters text
    //   selection, freezes all TUI stdout, and steals mouse events.
    // Line input, echo, and processed input stay OFF so keys arrive unbuffered
    // and Ctrl+C arrives as 0x03.
    const ENABLE_WINDOW_INPUT: u32 = 0x0008;
    const ENABLE_MOUSE_INPUT: u32 = 0x0010;
    const ENABLE_EXTENDED_FLAGS: u32 = 0x0080;
    /// Output-mode bit that turns on ANSI/VT escape processing (wincon.h).
    const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;

    /// The console input mode before raw mode, for restore.
    var saved_mode: ?u32 = null;

    pub fn enterRawMode() void {
        if (saved_mode != null) return;
        const h = GetStdHandle(STD_INPUT_HANDLE);
        var mode: u32 = 0;
        if (GetConsoleMode(h, &mode) == 0) return;
        saved_mode = mode;
        // No line buffering / echo / processed-input / quick-edit: every key
        // arrives as a KEY_EVENT immediately, Ctrl+C arrives as 0x03, resize
        // delivers WINDOW_BUFFER_SIZE_EVENT, and mouse input stays on while
        // QuickEdit selection is disabled via ENABLE_EXTENDED_FLAGS.
        _ = SetConsoleMode(h, ENABLE_EXTENDED_FLAGS | ENABLE_MOUSE_INPUT | ENABLE_WINDOW_INPUT);
    }

    pub fn leaveRawMode() void {
        if (saved_mode) |m| {
            const h = GetStdHandle(STD_INPUT_HANDLE);
            _ = SetConsoleMode(h, m);
            saved_mode = null;
        }
    }

    pub fn measureSize() ?Size {
        const h = GetStdHandle(STD_OUTPUT_HANDLE);
        var info: CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (GetConsoleScreenBufferInfo(h, &info) == 0) return null;
        // Visible viewport (srWindow), NOT dwSize (scrollback buffer height,
        // 9001 rows by default in cmd.exe).
        return viewportSize(.{
            .left = info.srWindow.Left,
            .top = info.srWindow.Top,
            .right = info.srWindow.Right,
            .bottom = info.srWindow.Bottom,
        });
    }

    pub fn flushInput() void {
        const h = GetStdHandle(STD_INPUT_HANDLE);
        _ = FlushConsoleInputBuffer(h);
    }

    /// Enable VT (ANSI escape) processing on stdout. Idempotent.
    ///
    /// Uses SetConsoleMode(ENABLE_VIRTUAL_TERMINAL_PROCESSING) — the same
    /// call EnableVirtualTerminalProcessing wraps (which is missing from
    /// zig's mingw kernel32 import-lib stubs, so we set the flag directly).
    /// conhost does NOT enable VT by default (garbage output until this is
    /// called); Windows Terminal accepts VT regardless, so the call is a
    /// harmless no-op there.
    ///
    /// NOT SetConsoleDisplayMode(CONSOLE_DISPLAYMODE_EXTENDED): that API
    /// validates the console buffer size and fails with
    /// ERROR_INVALID_PARAMETER on consoles with large scrollback (e.g.
    /// 120x9001), leaving VT off — which prints every escape sequence
    /// literally (garbled output in classic CMD/conhost).
    pub fn enableVirtualTerminal() void {
        // Force UTF-8 for BOTH directions before any I/O: output so the raw
        // UTF-8 bytes the TUI writes decode as the intended text, input so
        // the console driver and any ANSI read path stay consistent with the
        // UTF-8 the rest of the app assumes. Idempotent (no-op if already set).
        console_utf8 = SetConsoleOutputCP(CP_UTF8) != 0 and SetConsoleCP(CP_UTF8) != 0;
        const h = GetStdHandle(STD_OUTPUT_HANDLE);
        var mode: u32 = 0;
        if (GetConsoleMode(h, &mode) == 0) {
            vt_state = .no_console;
            return;
        }
        if (mode & ENABLE_VIRTUAL_TERMINAL_PROCESSING == 0) {
            if (SetConsoleMode(h, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING) == 0) {
                // Refused (old conhost): every escape would print literally.
                // Record it so the probe/doctor can see it and the TUI can
                // fall back to 16-colour / no mouse / no cursor control.
                vt_state = .unavailable;
                return;
            }
            // Some consoles accept the call but silently drop the flag.
            var after: u32 = 0;
            if (GetConsoleMode(h, &after) != 0 and after & ENABLE_VIRTUAL_TERMINAL_PROCESSING == 0) {
                vt_state = .unavailable;
                return;
            }
        }
        // ALWAYS calibrate on the first pass — the old "VT already on →
        // return" shortcut skipped it whenever something else had enabled
        // VT first, and something DOES: the MCP background connect spawns
        // child processes before the TUI sets up, and they turn VT on for
        // the shared console. Calibration then never ran, the ambiguous
        // glyphs (↑ ↓ · ■ …) stayed at the Unicode default of 1 cell while
        // conhost's CJK font draws them 2 cells wide, and every row carrying
        // them (the stats line's ↑↓, the scrolled border's "↑ N more")
        // overflowed the width, autowrapped and shifted the frame — the
        // "stats line becomes two rows / input box squeezed / spinner
        // jitters" reports on classic conhost. Re-entries (Ctrl+G external
        // editor, mode switches) keep the first measurement.
        if (!vt_calibrated) {
            calibrateAmbiguous(h);
            vt_calibrated = true;
            vt_state = .calibrated;
        } else if (vt_state == .unknown) {
            vt_state = .already_on;
        }
    }

    /// Measure how THIS console's font renders the ambiguous-width glyph
    /// classes the UI uses, and feed the results to the width model.
    ///
    /// conhost's default CJK font draws ↑↓←→, · and ■ full-cell (2) while
    /// box drawing and • stay half-cell (1) — verified on a live console.
    /// The layout must use the measured widths: a row right-aligned to the
    /// last column that is actually wider than the terminal autowraps, the
    /// screen scrolls one row, and the diff renderer desyncs (the stale
    /// usage-line bug). Probes run at row 1 (the first frame repaints it)
    /// and each probe clears its line again, so the user sees no flash.
    fn calibrateAmbiguous(h: windows.HANDLE) void {
        const up: []const u8 = "\xE2\x86\x91"; // ↑ U+2191
        const mid: []const u8 = "\xC2\xB7"; // · U+00B7
        const bullet: []const u8 = "\xE2\x80\xA2"; // • U+2022
        const dash: []const u8 = "\xE2\x94\x80"; // ─ U+2500
        const block: []const u8 = "\xE2\x96\x88"; // █ U+2588
        const sq: []const u8 = "\xE2\x96\xA0"; // ■ U+25A0
        wmod.setAmbigWidths(
            probeCharWidth(h, up),
            probeCharWidth(h, mid),
            probeCharWidth(h, bullet),
            probeCharWidth(h, dash),
            probeCharWidth(h, block),
            probeCharWidth(h, sq),
        );
    }

    /// Rendered cell count of one UTF-8 char: save cursor, VT-CUP to (1,1),
    /// read baseline column, write the glyph, read back the new column (0-based
    /// delta = rendered cell width), clear row 1, and restore the cursor so the
    /// user's pre-TUI cmd.exe scrollback and cursor position are preserved.
    /// Falls back to 1 on any failure or unexpected wrap.
    fn probeCharWidth(h: windows.HANDLE, utf8: []const u8) u32 {
        var w: u32 = 0;
        const pre: []const u8 = "\x1b[s\x1b[1;1H";
        if (WriteFile(h, pre.ptr, @intCast(pre.len), &w, null) == 0) return 1;
        var before: CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (GetConsoleScreenBufferInfo(h, &before) == 0) {
            const cleanup: []const u8 = "\x1b[1;1H\x1b[2K\x1b[u";
            _ = WriteFile(h, cleanup.ptr, @intCast(cleanup.len), &w, null);
            return 1;
        }
        if (WriteFile(h, utf8.ptr, @intCast(utf8.len), &w, null) == 0) {
            const cleanup: []const u8 = "\x1b[1;1H\x1b[2K\x1b[u";
            _ = WriteFile(h, cleanup.ptr, @intCast(cleanup.len), &w, null);
            return 1;
        }
        var after: CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (GetConsoleScreenBufferInfo(h, &after) == 0) {
            const cleanup: []const u8 = "\x1b[1;1H\x1b[2K\x1b[u";
            _ = WriteFile(h, cleanup.ptr, @intCast(cleanup.len), &w, null);
            return 1;
        }
        const cleanup: []const u8 = "\x1b[1;1H\x1b[2K\x1b[u";
        _ = WriteFile(h, cleanup.ptr, @intCast(cleanup.len), &w, null);
        if (after.dwCursorPosition.Y != before.dwCursorPosition.Y) return 1;
        const delta: i32 = @as(i32, after.dwCursorPosition.X) - @as(i32, before.dwCursorPosition.X);
        return if (delta >= 2) 2 else 1;
    }
};

const Posix = struct {
    /// libc tcflush is not exposed by Zig 0.17's std.c; flush pending INPUT
    /// (TCIFLUSH) so an in-flight DSR reply cannot leak into the shell.
    extern "c" fn tcflush(fd: std.posix.fd_t, how: c_int) c_int;
    const TIOCGWINSZ: u32 = if (builtin.os.tag == .linux) 0x5413 else 0x40087468;
    const TCIFLUSH: c_int = 0;

    var saved_termios: std.posix.termios = undefined;
    var saved_termios_valid: bool = false;

    pub fn enterRawMode() void {
        if (saved_termios_valid) return;
        const old = std.posix.tcgetattr(0) catch return;
        var raw = old;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        // ISIG off: Ctrl+C arrives as a byte (we handle it via bindings); the
        // SIGINT handler stays installed as a safety net for external kills.
        raw.lflag.ISIG = false;
        // IEXTEN off: otherwise macOS/Linux swallow Ctrl+O as VDISCARD
        // (output discard toggle) and other lnext/flush keys.
        raw.lflag.IEXTEN = false;
        // ICRNL translates input \r -> \n. Must be off so Enter (\r) stays
        // distinct from Ctrl+J (\n) — otherwise Enter is misread as a newline.
        raw.iflag.ICRNL = false;
        // IXON lets Ctrl+S/Ctrl+Q pause/resume output (swallowing the keys).
        // Must be off so rebound submit keys like ctrl+s reach the app.
        raw.iflag.IXON = false;
        // OPOST: no output post-processing (we position the cursor explicitly).
        raw.oflag.OPOST = false;
        raw.cc[3] = 1; // VMIN
        raw.cc[4] = 0; // VTIME
        std.posix.tcsetattr(0, .NOW, raw) catch {};
        saved_termios = old;
        saved_termios_valid = true;
    }

    pub fn leaveRawMode() void {
        if (!saved_termios_valid) return;
        std.posix.tcsetattr(0, .NOW, saved_termios) catch {};
        saved_termios_valid = false;
    }

    pub fn measureSize() ?Size {
        var ws: std.posix.winsize = undefined;
        var rc = std.c.ioctl(1, @as(i32, TIOCGWINSZ), &ws);
        if (rc != 0) rc = std.c.ioctl(0, @as(i32, TIOCGWINSZ), &ws);
        if (rc != 0) return null;
        const size = Size{ .cols = ws.col, .rows = ws.row };
        return if (size.cols >= 2 and size.rows >= 3) size else null;
    }

    pub fn flushInput() void {
        _ = tcflush(0, TCIFLUSH);
    }

    pub fn enableVirtualTerminal() void {}
};

const impl = if (is_windows) Windows else Posix;

pub fn enterRawMode() void {
    impl.enterRawMode();
}
pub fn leaveRawMode() void {
    impl.leaveRawMode();
}
pub fn measureSize() ?Size {
    return impl.measureSize();
}
pub fn flushInput() void {
    impl.flushInput();
}
pub fn enableVirtualTerminal() void {
    impl.enableVirtualTerminal();
}

test "viewportSize computes visible srWindow size, not 9001-row buffer" {
    // Classic cmd.exe: visible 120x30 window scrolled down in a 9001-row buffer.
    const s = viewportSize(.{ .left = 0, .top = 500, .right = 119, .bottom = 529 }).?;
    try std.testing.expectEqual(@as(u16, 120), s.cols);
    try std.testing.expectEqual(@as(u16, 30), s.rows);

    // Narrower window than buffer width (80x25).
    const narrow = viewportSize(.{ .left = 10, .top = 0, .right = 89, .bottom = 24 }).?;
    try std.testing.expectEqual(@as(u16, 80), narrow.cols);
    try std.testing.expectEqual(@as(u16, 25), narrow.rows);

    // Minimized / inverted / too-small viewport returns null (keep previous size).
    try std.testing.expect(viewportSize(.{ .left = 0, .top = 0, .right = -1, .bottom = -1 }) == null);
    try std.testing.expect(viewportSize(.{ .left = 10, .top = 0, .right = 5, .bottom = 24 }) == null);
    try std.testing.expect(viewportSize(.{ .left = 0, .top = 0, .right = 0, .bottom = 1 }) == null);
}
