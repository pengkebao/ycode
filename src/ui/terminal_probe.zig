//! Terminal capability probe — the shared basis of `ycode doctor` and the
//! TUI's automatic degradation (`tui_mode = auto`, issue #2).
//!
//! Pure function of (environment, platform, console setup result) so the
//! decision table is unit-testable without a real terminal. Windows console
//! facts (VT enabled? UTF-8 code page?) are fed in by the caller from
//! `terminal.enableVirtualTerminal()`'s result; everything else comes from
//! env vars the terminal emulators themselves set.
//!
//! Report shape (also served by the GUI at GET /api/terminal-report):
//!   {"terminal":"conhost|windows-terminal|apple-terminal|iterm|vscode|
//!                tmux|screen|linux-console|xterm-like|unknown",
//!    "color":"truecolor|256|16","utf8":true,"vt":true,"altScreen":false,
//!    "cjkWidth":"calibrated|default",
//!    "degradations":["inline-mode","256-color",...],
//!    "suggestion":"ycode gui"}

const std = @import("std");
const builtin = @import("builtin");

pub const Terminal = enum {
    conhost,
    windows_terminal,
    apple_terminal,
    iterm,
    vscode,
    tmux,
    screen,
    linux_console,
    xterm_like,
    unknown,

    pub fn name(self: Terminal) []const u8 {
        return switch (self) {
            .conhost => "conhost",
            .windows_terminal => "windows-terminal",
            .apple_terminal => "apple-terminal",
            .iterm => "iterm",
            .vscode => "vscode",
            .tmux => "tmux",
            .screen => "screen",
            .linux_console => "linux-console",
            .xterm_like => "xterm-like",
            .unknown => "unknown",
        };
    }

    pub fn displayName(self: Terminal) []const u8 {
        return switch (self) {
            .conhost => "Windows Console (conhost / cmd.exe)",
            .windows_terminal => "Windows Terminal",
            .apple_terminal => "macOS Terminal.app",
            .iterm => "iTerm2",
            .vscode => "VS Code integrated terminal",
            .tmux => "tmux",
            .screen => "GNU screen",
            .linux_console => "Linux console",
            .xterm_like => "xterm-compatible",
            .unknown => "unknown (no TERM)",
        };
    }
};

pub const Color = enum { truecolor, @"256", @"16" };

/// What `terminal.enableVirtualTerminal()` managed to do on Windows. On
/// POSIX these are implied true (any modern pty does VT + UTF-8).
pub const ConsoleSetup = struct {
    utf8_out: bool = true,
    utf8_in: bool = true,
    vt: bool = true,
    /// CJK/ambiguous-glyph width calibration ran (conhost draws some
    /// glyphs 2 cells; the TUI measures once at startup).
    cjk_calibrated: bool = false,
};

pub const Platform = enum { windows, posix };

pub const Report = struct {
    terminal: Terminal,
    color: Color,
    utf8: bool,
    vt: bool,
    /// Would the TUI use the alternate screen? false = inline (regular) mode.
    alt_screen: bool,
    cjk_width_calibrated: bool,
    /// Fixed capacity: there are only 6 degradation kinds, so no allocation.
    degradations_buf: [8]Degradation = undefined,
    degradations_len: u8 = 0,
    /// The conhost-without-VT case (or an explicit YCODE_ALT_SCREEN=0): inline
    /// mode keeps the transcript in the scrollback.
    inline_forced: bool = false,

    pub const Degradation = enum {
        inline_mode,
        no_vt,
        @"16color",
        @"256color",
        no_utf8,
        cjk_default_width,

        pub fn name(self: Degradation) []const u8 {
            return switch (self) {
                .inline_mode => "inline-mode",
                .no_vt => "no-vt",
                .@"16color" => "16-color",
                .@"256color" => "256-color",
                .no_utf8 => "no-utf8",
                .cjk_default_width => "cjk-default-width",
            };
        }
    };

    pub fn degradations(self: *const Report) []const Degradation {
        return self.degradations_buf[0..self.degradations_len];
    }

    fn addDeg(self: *Report, d: Degradation) void {
        if (self.degradations_len >= self.degradations_buf.len) return;
        // idempotent: never list the same degradation twice
        for (self.degradations()) |x| if (x == d) return;
        self.degradations_buf[self.degradations_len] = d;
        self.degradations_len += 1;
    }

    /// `true` when any degradation is active — doctor prints the
    /// "use ycode gui" suggestion and the TUI shows its inline-mode notice.
    pub fn degraded(self: *const Report) bool {
        return self.degradations_len > 0;
    }

    /// Serialize as the JSON object documented at the top of this file.
    /// Caller frees.
    pub fn toJson(self: *const Report, alloc: std.mem.Allocator) ![]u8 {
        var o = std.array_list.Managed(u8).init(alloc);
        errdefer o.deinit();
        try o.print("{{\"terminal\":\"{s}\",\"displayName\":", .{self.terminal.name()});
        try jsonStr(&o, self.terminal.displayName());
        try o.print(",\"color\":\"{s}\",\"utf8\":{},\"vt\":{},\"altScreen\":{},", .{
            switch (self.color) {
                .truecolor => "truecolor",
                .@"256" => "256",
                .@"16" => "16",
            },
            self.utf8,
            self.vt,
            self.alt_screen,
        });
        try o.print("\"cjkWidth\":\"{s}\",\"degradations\":[", .{
            if (self.cjk_width_calibrated) "calibrated" else "default",
        });
        for (self.degradations(), 0..) |d, i| {
            if (i > 0) try o.append(',');
            try o.print("\"{s}\"", .{d.name()});
        }
        try o.print("],\"suggestion\":\"{s}\"}}", .{if (self.degraded()) "ycode gui" else ""});
        return o.toOwnedSlice();
    }
};

fn jsonStr(o: *std.array_list.Managed(u8), s: []const u8) !void {
    try o.append('"');
    for (s) |c| {
        switch (c) {
            '"' => try o.appendSlice("\\\""),
            '\\' => try o.appendSlice("\\\\"),
            '\n' => try o.appendSlice("\\n"),
            else => {
                if (c < 0x20) {
                    try o.print("\\u{x:0>4}", .{c});
                } else {
                    try o.append(c);
                }
            },
        }
    }
    try o.append('"');
}

/// Inputs the decision depends on. `env_get` lets tests inject an env map
/// without touching the process environment.
pub const Inputs = struct {
    platform: Platform,
    setup: ConsoleSetup = .{},
    /// Returns the value for `key` or null. Called for TERM, COLORTERM,
    /// TERM_PROGRAM, WT_SESSION, TMUX, STY, ConEmuANSI, ANSICON, YCODE_ALT_SCREEN.
    env_get: *const fn (ctx: ?*anyopaque, key: []const u8) ?[]const u8,
    ctx: ?*anyopaque = null,

    fn get(self: Inputs, key: []const u8) ?[]const u8 {
        return self.env_get(self.ctx, key);
    }
};

/// Probe from explicit inputs. Pure; allocates nothing.
pub fn probeFrom(in: Inputs) Report {
    var r = Report{
        .terminal = .unknown,
        .color = .@"16",
        .utf8 = in.setup.utf8_out and in.setup.utf8_in,
        .vt = in.setup.vt,
        .alt_screen = true,
        .cjk_width_calibrated = in.setup.cjk_calibrated,
    };

    // ---- which terminal is this? -------------------------------------
    const term = in.get("TERM") orelse "";
    const term_program = in.get("TERM_PROGRAM") orelse "";
    if (in.get("WT_SESSION") != null) {
        r.terminal = .windows_terminal;
    } else if (in.get("TMUX") != null) {
        r.terminal = .tmux;
    } else if (in.get("STY") != null) {
        r.terminal = .screen;
    } else if (std.mem.eql(u8, term_program, "Apple_Terminal")) {
        r.terminal = .apple_terminal;
    } else if (std.mem.eql(u8, term_program, "iTerm.app")) {
        r.terminal = .iterm;
    } else if (std.mem.eql(u8, term_program, "vscode")) {
        r.terminal = .vscode;
    } else if (in.platform == .windows) {
        // Windows without WT_SESSION: conhost unless ConEmu/ANSICON advertise
        // themselves (they set these for child processes).
        if (in.get("ConEmuANSI") != null or in.get("ANSICON") != null) {
            r.terminal = .xterm_like;
        } else {
            r.terminal = .conhost;
        }
    } else if (std.mem.eql(u8, term, "linux")) {
        r.terminal = .linux_console;
    } else if (term.len > 0) {
        r.terminal = .xterm_like;
    } else {
        r.terminal = .unknown;
    }

    // ---- colour depth -------------------------------------------------
    const colorterm = in.get("COLORTERM") orelse "";
    if (std.mem.eql(u8, colorterm, "truecolor") or std.mem.eql(u8, colorterm, "24bit") or
        r.terminal == .windows_terminal or r.terminal == .iterm or r.terminal == .apple_terminal or
        (r.terminal == .conhost and in.setup.vt))
    {
        r.color = .truecolor;
    } else if (std.mem.indexOf(u8, term, "256color") != null) {
        r.color = .@"256";
    } else {
        r.color = .@"16";
    }
    if (in.platform == .windows and !in.setup.vt) {
        // No VT processing → SGR sequences are printed literally; the TUI
        // falls back to no colour at all rather than garbage.
        r.color = .@"16";
    }

    // ---- degradations ------------------------------------------------
    // conhost without VT is the case inline mode exists for: no alt screen
    // (the transcript would vanish on exit) and no reliable cursor control.
    const alt_env = in.get("YCODE_ALT_SCREEN");
    const forced_inline = if (alt_env) |v| std.mem.eql(u8, v, "0") else false;
    const forced_fullscreen = if (alt_env) |v| std.mem.eql(u8, v, "1") else false;
    r.inline_forced = forced_inline;
    if (forced_fullscreen) {
        r.alt_screen = true;
    } else if (forced_inline or (r.terminal == .conhost and !in.setup.vt)) {
        r.alt_screen = false;
        r.addDeg(.inline_mode);
    }
    if (!in.setup.vt) r.addDeg(.no_vt);
    if (in.platform == .windows and r.color == .@"16" and in.setup.vt) r.addDeg(.@"16color");
    if (r.color == .@"256") r.addDeg(.@"256color");
    if (!r.utf8) r.addDeg(.no_utf8);
    if (in.platform == .windows and in.setup.vt and !in.setup.cjk_calibrated) {
        r.addDeg(.cjk_default_width);
    }
    return r;
}

/// Probe the real process. On Windows the caller should run
/// `terminal.enableVirtualTerminal()` first and pass its result via
/// `setup`; `setup` is ignored on POSIX.
pub fn probe(environ: std.process.Environ, env_get: *const fn (std.process.Environ, []const u8) ?[]const u8, setup: ConsoleSetup) Report {
    const Env = struct {
        map: std.process.Environ,
        get_fn: *const fn (std.process.Environ, []const u8) ?[]const u8,
        fn get(ctx: ?*anyopaque, key: []const u8) ?[]const u8 {
            const self: *@This() = @alignCast(@ptrCast(ctx.?));
            return self.get_fn(self.map, key);
        }
    };
    const env = Env{ .map = environ, .get_fn = env_get };
    return probeFrom(.{
        .platform = if (builtin.os.tag == .windows) .windows else .posix,
        .setup = setup,
        .env_get = Env.get,
        .ctx = @constCast(@ptrCast(&env)),
    });
}

test "probeFrom: conhost without VT → inline mode + 16-color + no-vt" {
    const E = TestEnv{ .kv = &.{ .{ "TERM", "" }, .{ "COMSPEC", "C:\\Windows\\system32\\cmd.exe" } } };
    const r = probeFrom(E.inputs(.windows, .{ .vt = false, .cjk_calibrated = false }));
    try std.testing.expectEqual(Terminal.conhost, r.terminal);
    try std.testing.expectEqual(Color.@"16", r.color);
    try std.testing.expect(!r.alt_screen);
    try std.testing.expect(r.degraded());
    try std.testing.expect(hasDeg(r, .inline_mode));
    try std.testing.expect(hasDeg(r, .no_vt));
}

test "probeFrom: conhost WITH VT (Win10 1903+) → truecolor, fullscreen, no degradations" {
    const E = TestEnv{ .kv = &.{.{ "TERM", "" }} };
    const r = probeFrom(E.inputs(.windows, .{ .vt = true, .cjk_calibrated = true }));
    try std.testing.expectEqual(Terminal.conhost, r.terminal);
    try std.testing.expectEqual(Color.truecolor, r.color);
    try std.testing.expect(r.alt_screen);
    try std.testing.expect(!r.degraded());
    try std.testing.expect(!hasDeg(r, .@"16color"));
}

test "probeFrom: Windows Terminal → truecolor, fullscreen" {
    const E = TestEnv{ .kv = &.{ .{ "WT_SESSION", "abc" }, .{ "TERM_PROGRAM", "vscode" } } };
    const r = probeFrom(E.inputs(.windows, .{ .vt = true, .cjk_calibrated = true }));
    try std.testing.expectEqual(Terminal.windows_terminal, r.terminal);
    try std.testing.expectEqual(Color.truecolor, r.color);
    try std.testing.expect(r.alt_screen);
    try std.testing.expect(!r.degraded());
}

test "probeFrom: YCODE_ALT_SCREEN overrides the decision both ways" {
    const conhost_vt = TestEnv{ .kv = &.{ .{ "TERM", "" }, .{ "YCODE_ALT_SCREEN", "0" } } };
    const a = probeFrom(conhost_vt.inputs(.windows, .{ .vt = true, .cjk_calibrated = true }));
    try std.testing.expect(!a.alt_screen);
    try std.testing.expect(a.inline_forced);

    const conhost_novt = TestEnv{ .kv = &.{ .{ "TERM", "" }, .{ "YCODE_ALT_SCREEN", "1" } } };
    const b = probeFrom(conhost_novt.inputs(.windows, .{ .vt = false }));
    try std.testing.expect(b.alt_screen);
    try std.testing.expect(!hasDeg(b, .inline_mode));
}

test "probeFrom: macOS Terminal.app and iTerm2 detected, truecolor" {
    const E = TestEnv{ .kv = &.{ .{ "TERM", "xterm-256color" }, .{ "TERM_PROGRAM", "Apple_Terminal" } } };
    const r = probeFrom(E.inputs(.posix, .{}));
    try std.testing.expectEqual(Terminal.apple_terminal, r.terminal);
    try std.testing.expectEqual(Color.truecolor, r.color);
    try std.testing.expect(r.alt_screen);

    const E2 = TestEnv{ .kv = &.{ .{ "TERM", "xterm-256color" }, .{ "TERM_PROGRAM", "iTerm.app" } } };
    const r2 = probeFrom(E2.inputs(.posix, .{}));
    try std.testing.expectEqual(Terminal.iterm, r2.terminal);
}

test "probeFrom: tmux / screen / vscode / linux console / unknown" {
    const cases = [_]struct { kv: []const [2][]const u8, want: Terminal }{
        .{ .kv = &.{ .{ "TERM", "screen" }, .{ "TMUX", "/tmp/tmux" } }, .want = .tmux },
        .{ .kv = &.{.{ "STY", "1234.pts-0" }}, .want = .screen },
        .{ .kv = &.{ .{ "TERM", "xterm-256color" }, .{ "TERM_PROGRAM", "vscode" } }, .want = .vscode },
        .{ .kv = &.{.{ "TERM", "linux" }}, .want = .linux_console },
        .{ .kv = &.{.{ "TERM", "" }}, .want = .unknown },
    };
    for (cases) |c| {
        const E = TestEnv{ .kv = c.kv };
        const r = probeFrom(E.inputs(.posix, .{}));
        try std.testing.expectEqual(c.want, r.terminal);
    }
}

test "probeFrom: COLORTERM=truecolor forces truecolor; 256color in TERM → 256" {
    const E = TestEnv{ .kv = &.{ .{ "TERM", "xterm-256color" }, .{ "COLORTERM", "truecolor" } } };
    const r = probeFrom(E.inputs(.posix, .{}));
    try std.testing.expectEqual(Color.truecolor, r.color);
    const E2 = TestEnv{ .kv = &.{.{ "TERM", "xterm-256color" }} };
    const r2 = probeFrom(E2.inputs(.posix, .{}));
    try std.testing.expectEqual(Color.@"256", r2.color);
    try std.testing.expect(hasDeg(r2, .@"256color"));
}

test "probeFrom: no UTF-8 code page on Windows → no-utf8 degradation" {
    const E = TestEnv{ .kv = &.{.{ "TERM", "" }} };
    const r = probeFrom(E.inputs(.windows, .{ .vt = true, .utf8_out = false, .utf8_in = false, .cjk_calibrated = true }));
    try std.testing.expect(!r.utf8);
    try std.testing.expect(hasDeg(r, .no_utf8));
}

test "Report.toJson matches the documented shape" {
    const E = TestEnv{ .kv = &.{.{ "TERM", "" }} };
    const r = probeFrom(E.inputs(.windows, .{ .vt = false }));
    const json = try r.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"terminal\":\"conhost\",\"displayName\":\"Windows Console (conhost / cmd.exe)\"," ++
            "\"color\":\"16\",\"utf8\":true,\"vt\":false,\"altScreen\":false," ++
            "\"cjkWidth\":\"default\",\"degradations\":[\"inline-mode\",\"no-vt\"]," ++
            "\"suggestion\":\"ycode gui\"}",
        json,
    );
}

test "Report.toJson: no degradations → empty suggestion" {
    const E = TestEnv{ .kv = &.{ .{ "WT_SESSION", "x" }, .{ "TERM_PROGRAM", "vscode" } } };
    const r = probeFrom(E.inputs(.windows, .{ .vt = true, .cjk_calibrated = true }));
    const json = try r.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"terminal\":\"windows-terminal\",\"displayName\":\"Windows Terminal\"," ++
            "\"color\":\"truecolor\",\"utf8\":true,\"vt\":true,\"altScreen\":true," ++
            "\"cjkWidth\":\"calibrated\",\"degradations\":[],\"suggestion\":\"\"}",
        json,
    );
}

// ---- test helper ------------------------------------------------------

const TestEnv = struct {
    kv: []const [2][]const u8,

    fn get(ctx: ?*anyopaque, key: []const u8) ?[]const u8 {
        const self: *TestEnv = @alignCast(@ptrCast(ctx.?));
        for (self.kv) |pair| {
            if (std.mem.eql(u8, pair[0], key)) return pair[1];
        }
        return null;
    }

    fn inputs(self: *const TestEnv, plat: Platform, setup: ConsoleSetup) Inputs {
        return .{
            .platform = plat,
            .setup = setup,
            .env_get = get,
            .ctx = @constCast(@ptrCast(self)),
        };
    }
};

fn hasDeg(r: Report, d: Report.Degradation) bool {
    for (r.degradations()) |x| {
        if (x == d) return true;
    }
    return false;
}
