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
        dwNumberOfSymbolsWritten: u16,
        bWindowOriginX: i16,
        bWindowOriginY: i16,
    };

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
    // Input mode flags (wincon.h): mouse/wheel events are only delivered
    // when ENABLE_MOUSE_INPUT is set — raw mode is NOT zero, it is
    // "mouse on, everything else off" (keys arrive unbuffered without
    // ENABLE_LINE_INPUT either way).
    const ENABLE_MOUSE_INPUT: u32 = 0x0010;
    /// Output-mode bit that turns on ANSI/VT escape processing (wincon.h).
    const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;

    /// The console input mode before raw mode, for restore.
    var saved_mode: ?u32 = null;

    pub fn enterRawMode() void {
        const h = GetStdHandle(STD_INPUT_HANDLE);
        var mode: u32 = 0;
        if (GetConsoleMode(h, &mode) == 0) return;
        saved_mode = mode;
        // No line buffering / echo / window / quick-edit: every key arrives
        // as a KEY_EVENT the app can read immediately. Mouse input STAYS ON
        // (ENABLE_MOUSE_INPUT): the app implements wheel scrolling and text
        // selection from MOUSE_EVENTs, so clearing the mode to 0 would
        // silently kill all wheel/pointer events.
        _ = SetConsoleMode(h, ENABLE_MOUSE_INPUT);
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
        const size = Size{ .cols = @as(u16, @intCast(info.dwSize.X)), .rows = @as(u16, @intCast(info.dwSize.Y)) };
        return if (size.cols >= 2 and size.rows >= 3) size else null;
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

    /// Rendered cell count of one UTF-8 char: VT-CUP to (1,1), write it, read
    /// back the cursor column (1-based, so col-1 is the width). Falls back to
    /// the Unicode default (1) on any failure. SetConsoleCursorPosition is
    /// NOT usable: it fails with ERROR_INVALID_PARAMETER on consoles whose
    /// scrollback buffer is large (9001 rows observed), while VT CUP works.
    fn probeCharWidth(h: windows.HANDLE, utf8: []const u8) u32 {
        var w: u32 = 0;
        const cup: []const u8 = "\x1b[1;1H";
        if (WriteFile(h, cup.ptr, @intCast(cup.len), &w, null) == 0) return 1;
        if (WriteFile(h, utf8.ptr, @intCast(utf8.len), &w, null) == 0) return 1;
        var info: CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (GetConsoleScreenBufferInfo(h, &info) == 0) return 1;
        const col = info.dwCursorPosition.X; // 1-based
        const width: u32 = if (col >= 2) 2 else 1;
        const clr: []const u8 = "\x1b[1;1H\x1b[2K";
        _ = WriteFile(h, clr.ptr, @intCast(clr.len), &w, null);
        return width;
    }
};

const Posix = struct {
    /// libc tcflush is not exposed by Zig 0.17's std.c; flush pending INPUT
    /// (TCIFLUSH) so an in-flight DSR reply cannot leak into the shell.
    extern "c" fn tcflush(fd: std.posix.fd_t, how: c_int) c_int;
    const TIOCGWINSZ: u32 = if (builtin.os.tag == .linux) 0x5413 else 0x40087468;
    const TCIFLUSH: c_int = 0;

    var saved_termios: std.posix.termios = undefined;

    pub fn enterRawMode() void {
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
    }

    pub fn leaveRawMode() void {
        std.posix.tcsetattr(0, .NOW, saved_termios) catch {};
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
