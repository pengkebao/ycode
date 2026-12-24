//! Shell abstraction layer (Phase E1).
//!
//! Spawns a shell command with piped stdout/stderr, streams output into a shared
//! buffer (and optional callback), and enforces a real timeout and abort.
//!
//! Thread model:
//!   - two reader threads drain stdout/stderr with blocking reads (avoids pipe
//!     deadlock) and set a done flag when each pipe hits EOF
//!   - the main thread polls timeout/abort every 10ms; on trigger it kills the
//!     child (which reaps it and unblocks the readers)
//!   - if the child exits on its own (both pipes hit EOF), the main thread waits
//!     to reap it and capture the exit code
//!
//! Cross-platform: unix uses `/bin/sh -c`, windows uses PowerShell.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const Io = std.Io;
const File = std.Io.File;
const process = std.process;
const Mutex = std.Io.Mutex;

/// Truncation limits (aligned with pi).
pub const MAX_LINES = 2000;
pub const MAX_BYTES = 50 * 1024; // 50KB
pub const GREP_MAX_LINE_LENGTH = 500;

/// Shell configuration. The command is appended as the final argv element.
pub const ShellConfig = struct {
    shell: []const u8,
    args: []const []const u8,
};

/// Default shell for the current platform.
pub fn defaultConfig() ShellConfig {
    return comptime if (builtin.os.tag == .windows)
        .{ .shell = "powershell", .args = &.{"-NoProfile", "-Command"} }
    else
        .{ .shell = "/bin/sh", .args = &.{"-c"} };
}

/// PowerShell-specific shell config (pi `getPowerShellConfig`): pwsh on PATH,
/// falling back to Windows PowerShell 5.1. Used by the dedicated `powershell`
/// tool (registered only on Windows). The exit suffix below only applies to
/// 5.1 (`powershell.exe`), not PowerShell 7 (`pwsh.exe`), because 5.1 turns
/// redirected native stderr into error records that set `$?` false (#8842).
pub fn powershellConfig() ShellConfig {
    return .{ .shell = "powershell", .args = &.{"-NoProfile", "-Command"} };
}

/// Prepend to every PowerShell command so native output is UTF-8 (pi
/// `UTF8_OUTPUT_PREFIX`). Comptime-selected so it's a no-op off Windows.
pub const POWERSHELL_UTF8_PREFIX = if (builtin.os.tag == .windows)
    "try { [Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $OutputEncoding=[System.Text.Encoding]::UTF8 } catch {}\n"
else
    "";

/// Append after a PowerShell command so a non-zero native exit (e.g. a piped
/// `git push 2>&1` under 5.1) doesn't make the whole invocation exit 1 when
/// the last failure is only a `NativeCommandError` record (pi
/// `WINDOWS_POWERSHELL_EXIT_SUFFIX`). Only applied when the shell is
/// `powershell.exe` (5.1) AND the user command doesn't end in a backtick
/// (a trailing backtick would continue the last line into the suffix).
pub const POWERSHELL_EXIT_SUFFIX = "\n;\nif ($?) { exit 0 }\nif (($LASTEXITCODE -eq 0) -and (\"$($Error[0].FullyQualifiedErrorId)\" -like \"NativeCommandError*\")) { exit 0 }\nexit 1";

/// Decide whether the 5.1 exit suffix should be appended to a PowerShell
/// command: only on Windows (where the `powershell` shell is 5.1) and only
/// when the command does not end in a backtick (a trailing backtick would
/// continue the user's last line into the suffix, so such commands are left
/// unchanged — pi does the same). Split out so it's testable off-Windows.
pub fn powershellNeedsSuffix(is_windows: bool, command: []const u8) bool {
    return is_windows and command.len > 0 and !std.mem.endsWith(u8, command, "`");
}

/// Build the full command line for the powershell tool: UTF-8 prefix + the
/// user command + the 5.1 exit suffix (when applicable). Returns an owned
/// `[]u8` (caller frees) on success.
pub fn buildPowerShellCommand(alloc: std.mem.Allocator, command: []const u8) ![]u8 {
    if (powershellNeedsSuffix(builtin.os.tag == .windows, command)) {
        return std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ POWERSHELL_UTF8_PREFIX, command, POWERSHELL_EXIT_SUFFIX });
    }
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ POWERSHELL_UTF8_PREFIX, command });
}

pub const ExecOptions = struct {
    /// Timeout in seconds (null = no timeout).
    timeout: ?f64 = null,
    /// Streaming callback invoked for each output chunk (stdout+stderr, in
    /// arrival order, from a reader thread). `ctx` is passed through.
    on_data: ?*const fn (data: []const u8, ctx: *anyopaque) void = null,
    on_data_ctx: *anyopaque = undefined,
    /// Returns true when the caller wants the command aborted (Ctrl-C).
    abort_check: ?*const fn (?*anyopaque) bool = null,
    /// Closure context for abort_check.
    abort_ctx: ?*anyopaque = null,
    /// Environment map override (null = inherit).
    env_map: ?*const process.Environ.Map = null,
    /// Working directory for the child (null = inherit the process cwd).
    /// The bash/powershell tools pass the SESSION's cwd here: a GUI session
    /// created in another project must run its commands THERE, not in the
    /// directory `ycode gui` was started from (the process cwd never changes
    /// after startup — only exec_ctx.cwd does).
    cwd: ?[]const u8 = null,
};

pub const ExecResult = struct {
    /// Exit code, or null when the child was killed by timeout/abort (or no code).
    exit_code: ?u8,
    timed_out: bool = false,
    aborted: bool = false,
    /// Command ended with `&` (detached): it was spawned, its pipes were cut,
    /// and it keeps running as an orphan. No timeout/abort applies — a
    /// long-lived background job holding the stdout pipe would otherwise pin
    /// the tool call for the whole timeout (and keep feeding the live-output
    /// reader, jittering the TUI).
    detached: bool = false,
};

/// True when the command line (trimmed) ends with a bare `&` — bash's
/// run-in-background operator. A trailing `&` inside quotes is left alone
/// by the trim+suffix check users actually type (`"... " &` patterns are
/// rare; correctness of the DETACH is what matters).
pub fn isDetached(command: []const u8) bool {
    const t = std.mem.trim(u8, command, " \t\r\n;");
    return t.len > 0 and t[t.len - 1] == '&';
}

pub const ExecError = error{ SpawnFailed, NoStdout, NoStderr, OutOfMemory };

/// Env vars injected into every child shell unless the caller's map already
/// sets them: tools must never hang on an interactive credential prompt.
/// Without these, `git push` to an unauthenticated remote (and ssh itself)
/// open /dev/tty DIRECTLY — bypassing our stdin=.ignore — print their
/// "Username for 'https://github.com':" prompt onto the raw terminal
/// (it lands mid-TUI, jumbling the frame) and block forever, because the
/// user's keyboard goes to the TUI, not the child (observed: 6m40s until
/// ESC). With GIT_TERMINAL_PROMPT=0 git fails fast with "could not read
/// Username"; GIT_ASKPASS=echo makes any remaining askpass call produce an
/// empty credential instead of prompting; SSH_ASKPASS_REQUIRE=force +
/// SSH_ASKPASS=echo does the same for ssh. CI systems set exactly these.
const NO_PROMPT_ENV = [_][2][]const u8{
    .{ "GIT_TERMINAL_PROMPT", "0" },
    .{ "GIT_ASKPASS", "echo" },
    .{ "SSH_ASKPASS", "echo" },
    .{ "SSH_ASKPASS_REQUIRE", "force" },
    .{ "SUDO_ASKPASS", "false" },
};

/// Build the child env: inherit the process environment, then apply the
/// caller's overrides (if any), then the no-prompt defaults (only when not
/// already set — an explicit GIT_ASKPASS from settings wins). Also strips
/// GPG_TTY so gpg/pinentry cannot write directly to the TUI's tty device even
/// under setsid(). Returned map lives in `arena`.
fn childEnv(arena: std.mem.Allocator, opts: ExecOptions) !*process.Environ.Map {
    const map = try arena.create(process.Environ.Map);
    map.* = .init(arena);
    platform.copyEnvironToMap(map) catch {};
    _ = map.orderedRemove("GPG_TTY");
    if (opts.env_map) |caller| {
        var it = caller.iterator();
        while (it.next()) |kv| map.put(kv.key_ptr.*, kv.value_ptr.*) catch {};
    }
    for (NO_PROMPT_ENV) |kv| {
        if (map.get(kv[0]) == null) map.put(kv[0], kv[1]) catch {};
    }
    return map;
}

/// Per-exec mutable state shared with the reader threads.
const ExecState = struct {
    stdout_done: std.atomic.Value(bool) = .init(false),
    stderr_done: std.atomic.Value(bool) = .init(false),
};

/// Context passed to a reader thread.
const ReaderCtx = struct {
    file: File,
    io: Io,
    out: *std.array_list.Managed(u8),
    mutex: *Mutex,
    on_data: ?*const fn (data: []const u8, ctx: *anyopaque) void,
    on_data_ctx: *anyopaque,
    done: *std.atomic.Value(bool),
};

fn readerMain(ctx: ReaderCtx) void {
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = ctx.file.readStreaming(ctx.io, &.{ &buf }) catch break;
        if (n == 0) continue;
        ctx.mutex.lock(ctx.io) catch {};
        ctx.out.appendSlice(buf[0..n]) catch {};
        ctx.mutex.unlock(ctx.io);
        if (ctx.on_data) |cb| cb(buf[0..n], ctx.on_data_ctx);
    }
    ctx.done.store(true, .unordered);
}

/// True when `s` is entirely well-formed UTF-8.
pub fn isWellFormedUtf8(s: []const u8) bool {
    return std.unicode.utf8ValidateSlice(s);
}

/// In-place repair of child output encoding. See the call site in exec().
/// No-op when the bytes are already valid UTF-8. On Windows, invalid bytes
/// are re-decoded from the ANSI code page (cp936 practically everywhere a
/// user sees 乱码); bytes invalid in BOTH encodings become U+FFFD so no raw
/// garbage reaches the model or the UI. On POSIX we can't guess a legacy
/// code page reliably, so invalid bytes just become U+FFFD.
fn fixOutputEncoding(alloc: std.mem.Allocator, out: *std.array_list.Managed(u8)) void {
    if (isWellFormedUtf8(out.items)) return;
    if (builtin.os.tag == .windows) {
        const fixed = ansiToUtf8(alloc, out.items) catch null;
        if (fixed) |f| {
            // The ANSI decode yields well-formed UTF-8 by construction
            // (utf16LeToUtf8Alloc), so it always improves on U+FFFD soup.
            out.clearRetainingCapacity();
            out.appendSlice(f) catch {};
            alloc.free(f);
            return;
        }
    }
    // Fallback: replace every invalid byte/sequence with U+FFFD.
    const clean = sanitizeUtf8Lossy(alloc, out.items) catch return;
    out.clearRetainingCapacity();
    out.appendSlice(clean) catch {};
    alloc.free(clean);
}

/// std's Utf16Le-to-Utf8 helpers applied to an ANSI-codepage decode.
fn sanitizeUtf8Lossy(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var o: std.array_list.Managed(u8) = .init(alloc);
    errdefer o.deinit();
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try o.appendSlice("\xEF\xBF\xBD"); // U+FFFD
            i += 1;
            continue;
        };
        if (i + len > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + len])) {
            try o.appendSlice("\xEF\xBF\xBD");
            i += 1;
            continue;
        }
        try o.appendSlice(s[i .. i + len]);
        i += len;
    }
    return o.toOwnedSlice();
}

/// Decode `s` from the Windows ANSI code page (GetACP(), 936/GBK on Chinese
/// Windows) into UTF-8. Uses MultiByteToWideChar with MB_ERR_INVALID_CHARS so
/// truly-binary garbage errors out instead of mapping to '?' silently.
const win32 = struct {
    // std's kernel32 stubs don't import MultiByteToWideChar; declare it
    // directly (same pattern as terminal.zig's SetConsoleOutputCP).
    extern "kernel32" fn MultiByteToWideChar(codePage: u32, dwFlags: u32, lpMultiByteStr: [*]const u8, cbMultiByte: i32, lpWideCharStr: [*]u16, cchWideChar: i32) i32;
};

pub fn ansiToUtf8(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    const CP_ACP: u32 = 0;
    const MB_ERR_INVALID_CHARS: u32 = 8;
    const wlen = win32.MultiByteToWideChar(CP_ACP, MB_ERR_INVALID_CHARS, s.ptr, @intCast(s.len), undefined, 0);
    if (wlen == 0) return error.InvalidAnsi;
    const wbuf = try alloc.alloc(u16, @intCast(wlen));
    defer alloc.free(wbuf);
    if (win32.MultiByteToWideChar(CP_ACP, MB_ERR_INVALID_CHARS, s.ptr, @intCast(s.len), wbuf.ptr, wlen) == 0) return error.InvalidAnsi;
    return std.unicode.utf16LeToUtf8Alloc(alloc, wbuf);
}

fn isAborted(opts: ExecOptions) bool {
    if (opts.abort_check) |f| return f(opts.abort_ctx);
    return false;
}

// kernel32 pieces std.os.windows lacks in 0.17. Comptime-selected so the
// externs are only declared on Windows (same pattern as platform.zig).
const Win = if (builtin.os.tag == .windows) struct {
    const CREATE_NO_WINDOW: u32 = 0x08000000;
    const PROCESS_INFORMATION = extern struct {
        hProcess: std.os.windows.HANDLE,
        hThread: std.os.windows.HANDLE,
        dwProcessId: u32,
        dwThreadId: u32,
    };
    extern "kernel32" fn GetProcessId(hProcess: std.os.windows.HANDLE) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(hObject: std.os.windows.HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn CreateProcessW(
        lpApplicationName: ?[*:0]const u16,
        lpCommandLine: ?[*]u16,
        lpProcessAttributes: ?*std.os.windows.SECURITY_ATTRIBUTES,
        lpThreadAttributes: ?*std.os.windows.SECURITY_ATTRIBUTES,
        bInheritHandles: i32,
        dwCreationFlags: u32,
        lpEnvironment: ?*std.os.windows.LPVOID,
        lpCurrentDirectory: ?[*:0]const u16,
        lpStartupInfo: *std.os.windows.STARTUPINFOW,
        lpProcessInformation: *PROCESS_INFORMATION,
    ) callconv(.winapi) i32;

    fn taskkillTree(pid: u32) void {
        // CreateProcessW needs a mutable, NUL-terminated command line.
        // The command is pure ASCII, so format into u8 and widen to u16.
        var buf8: [64]u8 = undefined;
        const line8 = std.fmt.bufPrint(&buf8, "taskkill /F /T /PID {d}", .{pid}) catch return;
        var cmdline: [65]u16 = undefined;
        for (line8, 0..) |c, i| cmdline[i] = c;
        cmdline[line8.len] = 0;
        // Zero-init STARTUPINFOW so dwFlags / handles are never stack garbage,
        // and use CREATE_NO_WINDOW so taskkill never flashes a console window.
        var si: std.os.windows.STARTUPINFOW = std.mem.zeroes(std.os.windows.STARTUPINFOW);
        si.cb = @sizeOf(std.os.windows.STARTUPINFOW);
        var info: PROCESS_INFORMATION = undefined;
        if (CreateProcessW(null, &cmdline, null, null, 0, CREATE_NO_WINDOW, null, null, &si, &info) != 0) {
            _ = CloseHandle(info.hProcess);
            _ = CloseHandle(info.hThread);
        }
    }
} else struct {};

/// Kill the whole process tree, then reap the shell itself (which unblocks
/// the reader threads on pipe EOF). POSIX: SIGKILL to the child's process
/// group (set up at spawn), with a single-process fallback. Windows:
/// `taskkill /F /T` (pi killProcessTree uses the same).
fn killTree(io: Io, child: *process.Child, group_pid: ?std.posix.pid_t) void {
    if (builtin.os.tag == .windows) {
        if (child.id) |handle| {
            const pid = Win.GetProcessId(handle);
            if (pid != 0) Win.taskkillTree(pid);
        }
        child.kill(io);
        return;
    }
    if (group_pid) |pg| {
        std.posix.kill(-pg, .KILL) catch {
            if (child.id) |pid| std.posix.kill(pid, .KILL) catch {};
        };
    }
    child.kill(io); // reaps child, unblocks readers
}

/// Execute a shell command. Appends combined stdout+stderr to `out` (reset on
/// entry; caller owns and frees). Returns status flags.
pub fn exec(alloc: std.mem.Allocator, io: Io, config: ShellConfig, command: []const u8, opts: ExecOptions, out: *std.array_list.Managed(u8)) ExecError!ExecResult {
    // `cmd &` (run in background): spawn, then CUT our pipe ends and return
    // immediately. The child keeps running as an orphan (it must re-open its
    // own stdout/stderr; the shell redirects `>log 2>&1` forms itself). Wait-
    // ing would pin the tool call for the whole timeout whenever the
    // background job holds the pipe open past the command's own exit.
    const detached = isDetached(command);

    // Build argv: [shell, ...args, command]
    var argv_list = std.array_list.Managed([]const u8).init(alloc);
    defer argv_list.deinit();
    try argv_list.append(config.shell);
    for (config.args) |a| try argv_list.append(a);
    try argv_list.append(command);
    const argv = argv_list.items;

    // POSIX: run the child in its OWN session (setsid() via platform.spawnNoTty)
    // so it has BOTH its own process group (pgid == child_pid, letting abort/
    // timeout kill the whole tree via kill(-pg, SIGKILL)) AND NO controlling
    // terminal (/dev/tty returns ENXIO in all descendants — sudo/ssh/git/go/
    // keychain prompts can never bypass piped stdio to write "Password:" onto
    // the TUI editor box or alter termios raw mode).
    // Windows has no POSIX sessions (taskkill /T handles the tree); spawnNoTty
    // sets create_no_window there.
    // Detached (`cmd &`): no pipes at all — the background job must manage
    // its own output (`>log 2>&1`); whatever it leaves unredirected goes to
    // the null device. With pipes, an orphan holding the write end would
    // (a) pin exec() until timeout and (b) keep feeding the live-output
    // reader after the turn moved on (TUI jitter, the double-Working frame).
    const want_pipe = !detached;
    // The no-prompt env (see NO_PROMPT_ENV): built per-call in an arena that
    // lives across spawn() — the child copies the block during exec, so the
    // map can go away right after.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const env_map: ?*const process.Environ.Map = childEnv(arena_state.allocator(), opts) catch null;
    // Child cwd: the session's project dir when given (".", an empty cwd or
    // a null one all mean inherit). SpawnOptions.cwd takes a path string —
    // POSIX chdir()s after fork, Windows passes it to CreateProcessW.
    const child_cwd: process.Child.Cwd = if (opts.cwd) |c|
        (if (c.len > 0 and !std.mem.eql(u8, c, ".")) .{ .path = c } else .inherit)
    else
        .inherit;
    const spawn_opts: process.SpawnOptions = if (builtin.os.tag == .windows) .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = if (want_pipe) .pipe else .ignore,
        .stderr = if (want_pipe) .pipe else .ignore,
        .environ_map = env_map,
        .cwd = child_cwd,
    } else .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = if (want_pipe) .pipe else .ignore,
        .stderr = if (want_pipe) .pipe else .ignore,
        .environ_map = env_map,
        .cwd = child_cwd,
    };
    var child = platform.spawnNoTty(alloc, io, spawn_opts) catch return error.SpawnFailed;
    // On Windows the process-group concept is unused (taskkill /T handles
    // the tree) and std.posix.pid_t is void, so the whole branch is
    // comptime-selected (same pattern as platform.zig).
    const GroupPid = if (builtin.os.tag == .windows) struct {
        fn get(_: *process.Child) ?std.posix.pid_t { return null; }
    } else struct {
        fn get(c: *process.Child) ?std.posix.pid_t { return c.id; }
    };
    const group_pid = GroupPid.get(&child);

    if (detached) {
        // The shell exits immediately (`&` semantics); the background job
        // runs on as an orphan of init. Nothing to read, nothing to wait on.
        _ = child.wait(io) catch {};
        out.clearRetainingCapacity();
        return .{ .exit_code = 0, .detached = true };
    }
    const stdout_file = child.stdout orelse {
        child.kill(io);
        return error.NoStdout;
    };
    const stderr_file = child.stderr orelse {
        child.kill(io);
        return error.NoStderr;
    };

    var mutex = Mutex.init;
    var state = ExecState{};
    out.* = std.array_list.Managed(u8).init(alloc);

    var killed = false;

    var stdout_thread = std.Thread.spawn(.{}, readerMain, .{
        ReaderCtx{ .file = stdout_file, .io = io, .out = out, .mutex = &mutex, .on_data = opts.on_data, .on_data_ctx = opts.on_data_ctx, .done = &state.stdout_done },
    }) catch {
        child.kill(io);
        return error.SpawnFailed;
    };
    var stderr_thread = std.Thread.spawn(.{}, readerMain, .{
        ReaderCtx{ .file = stderr_file, .io = io, .out = out, .mutex = &mutex, .on_data = opts.on_data, .on_data_ctx = opts.on_data_ctx, .done = &state.stderr_done },
    }) catch {
        stdout_thread.join();
        child.kill(io);
        return error.SpawnFailed;
    };

    // Poll timeout / abort. Sleep in small increments.
    // The deadline comes from a real clock, NOT loop counting: nanosleep on
    // macOS routinely overshoots each 10ms sleep by ~2ms (+20%), so an
    // accumulated counter would fire the timeout ~20-30% late (90s -> ~2min,
    // 900s -> ~20min). Reading the clock makes the deadline accurate to the
    // sleep granularity regardless of per-iteration overhead.
    const poll_interval = std.Io.Duration.fromMilliseconds(10);
    const timeout_ns: ?i96 = if (opts.timeout) |s| blk: {
        const start = std.Io.Timestamp.now(io, .real).nanoseconds;
        break :blk start + @as(i96, @intFromFloat(s * 1e9));
    } else null;

    while (true) {
        std.Io.sleep(io, poll_interval, .real) catch {};

        if (isAborted(opts)) {
            killTree(io, &child, group_pid); // reaps child, unblocks readers
            killed = true;
            break;
        }
        if (timeout_ns != null and std.Io.Timestamp.now(io, .real).nanoseconds >= timeout_ns.?) {
            killTree(io, &child, group_pid);
            killed = true;
            break;
        }
        if (state.stdout_done.load(.unordered) and state.stderr_done.load(.unordered)) {
            break; // child closed both pipes; exited on its own
        }
    }

    // Join reader threads. They finish when the child closes its write ends
    // (EOF) or when kill/wait closes the read ends (BADF -> break).
    stdout_thread.join();
    stderr_thread.join();

    // Encoding repair (Windows): native commands emit the console's ANSI
    // code page (GBK/cp936 on Chinese Windows) despite the PowerShell UTF-8
    // prefix — that prefix only sets PS's own output encoding; a native
    // exe's stdout bytes pass through untouched. Valid UTF-8 is left alone
    // (git/node are UTF-8); anything else is re-decoded as cp936 via
    // MultiByteToWideChar, and bytes that fail BOTH decodings become U+FFFD
    // (the same contract the session JSONL writer applies). Off Windows the
    // output is virtually always UTF-8, so it's a no-op there.
    fixOutputEncoding(alloc, out);

    var result: ExecResult = .{ .exit_code = null };
    if (killed) {
        if (timeout_ns != null and std.Io.Timestamp.now(io, .real).nanoseconds >= timeout_ns.?) result.timed_out = true;
        if (isAborted(opts)) result.aborted = true;
    } else {
        // Child exited on its own; wait to reap and capture exit code.
        const term: process.Child.Term = child.wait(io) catch .{ .unknown = 0 };
        result.exit_code = switch (term) {
            .exited => |c| c,
            else => null,
        };
    }

    return result;
}

test "defaultConfig" {
    const cfg = defaultConfig();
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqualStrings("powershell", cfg.shell);
    } else {
        try std.testing.expectEqualStrings("/bin/sh", cfg.shell);
    }
}

test "powershellNeedsSuffix: windows only, no trailing backtick" {
    // Not on Windows -> never.
    try std.testing.expect(!powershellNeedsSuffix(false, "Get-ChildItem"));
    // On Windows, normal command -> yes.
    try std.testing.expect(powershellNeedsSuffix(true, "Get-ChildItem"));
    // A command ending in a space (not a backtick) still gets the suffix.
    try std.testing.expect(powershellNeedsSuffix(true, "Get-ChildItem |"));
    // Trailing backtick (line continuation) -> no, leave unchanged.
    try std.testing.expect(!powershellNeedsSuffix(true, "foo `"));
    // Empty command -> no.
    try std.testing.expect(!powershellNeedsSuffix(true, ""));
}

test "buildPowerShellCommand: prefix always, suffix per platform" {
    const alloc = std.testing.allocator;
    const is_win = builtin.os.tag == .windows;
    // Normal command.
    const cmd1 = try buildPowerShellCommand(alloc, "Get-ChildItem");
    if (is_win) {
        try std.testing.expect(std.mem.startsWith(u8, cmd1, POWERSHELL_UTF8_PREFIX));
        try std.testing.expect(std.mem.indexOf(u8, cmd1, "Get-ChildItem") != null);
        try std.testing.expect(std.mem.indexOf(u8, cmd1, POWERSHELL_EXIT_SUFFIX) != null);
    } else {
        // Off-Windows: only the prefix (empty) + the command, no suffix.
        try std.testing.expectEqualStrings(cmd1, "Get-ChildItem");
    }
    alloc.free(cmd1);
    // Trailing backtick -> no suffix even on Windows.
    const cmd2 = try buildPowerShellCommand(alloc, "foo `");
    if (is_win) {
        try std.testing.expect(std.mem.indexOf(u8, cmd2, POWERSHELL_EXIT_SUFFIX) == null);
    } else {
        try std.testing.expectEqualStrings(cmd2, "foo `");
    }
    alloc.free(cmd2);
}

const OnDataTest = struct {
    chunks: std.array_list.Managed([]const u8),
    joined: std.array_list.Managed(u8),
};

fn onDataCb(data: []const u8, c: *anyopaque) void {
    const t: *OnDataTest = @alignCast(@ptrCast(c));
    t.chunks.append(data) catch return;
    t.joined.appendSlice(data) catch return;
}

test "on_data callback receives every chunk in order" {
    if (builtin.os.tag == .windows) return; // /bin/sh -c only on posix
    const alloc = std.testing.allocator;
    var t = OnDataTest{
        .chunks = std.array_list.Managed([]const u8).init(alloc),
        .joined = std.array_list.Managed(u8).init(alloc),
    };
    defer t.chunks.deinit();
    defer t.joined.deinit();
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    const res = exec(alloc, std.Io.Threaded.global_single_threaded.io(), defaultConfig(), "seq 1 5", .{
        .on_data = onDataCb,
        .on_data_ctx = &t,
    }, &out) catch |err| switch (err) {
        error.SpawnFailed => return, // sandboxed test env: no child processes
        else => unreachable,
    };
    try std.testing.expectEqual(@as(?u8, 0), res.exit_code);
    // The callback saw the same bytes the buffer collected.
    try std.testing.expectEqualStrings(out.items, t.joined.items);
    try std.testing.expectEqualStrings("1\n2\n3\n4\n5\n", out.items);
    // At least one chunk arrived via the callback.
    try std.testing.expect(t.chunks.items.len >= 1);
}

test "spawnNoTty creates a new session without a controlling tty and killTree kills grandchildren" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();

    // 1. Child runs in its own session (setsid) with pgid == pid and no
    //    controlling tty, so `echo Password: > /dev/tty` fails instead of
    //    leaking onto the TUI editor box; GPG_TTY is stripped and
    //    SUDO_ASKPASS/GIT_TERMINAL_PROMPT are injected.
    const res = exec(
        alloc,
        io,
        defaultConfig(),
        "echo \"pid=$$\"; ps -o pid=,pgid=,tty= -p $$; if echo 'Password:' > /dev/tty 2>/dev/null; then echo LEAKED; else echo NO_TTY; fi; echo \"gpg=${GPG_TTY:-unset} sudo=${SUDO_ASKPASS:-unset}\"",
        .{ .timeout = 5.0 },
        &out,
    ) catch |err| switch (err) {
        error.SpawnFailed => return, // sandboxed test env: no child processes
        else => return err,
    };
    try std.testing.expectEqual(@as(?u8, 0), res.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "NO_TTY") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "LEAKED") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "gpg=unset sudo=false") != null);

    // Verify the child's pid == pgid (setsid makes it a process-group leader
    // so killTree's kill(-pg, SIGKILL) still reaches every grandchild).
    var lines = std.mem.splitScalar(u8, out.items, '\n');
    var checked_ps = false;
    while (lines.next()) |line| {
        var toks = std.mem.tokenizeAny(u8, line, " \t\r");
        const p_s = toks.next() orelse continue;
        const pg_s = toks.next() orelse continue;
        const p = std.fmt.parseInt(i32, p_s, 10) catch continue;
        const pg = std.fmt.parseInt(i32, pg_s, 10) catch continue;
        try std.testing.expectEqual(p, pg);
        checked_ps = true;
        break;
    }
    try std.testing.expect(checked_ps);

    // 2. killTree still kills grandchild processes in the new session promptly.
    const AbortCtx = struct {
        io: Io,
        started: i96,
        fn check(ctx: ?*anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            return std.Io.Timestamp.now(self.io, .real).nanoseconds - self.started >= 80_000_000;
        }
    };
    var actx = AbortCtx{ .io = io, .started = std.Io.Timestamp.now(io, .real).nanoseconds };
    var out2 = std.array_list.Managed(u8).init(alloc);
    defer out2.deinit();
    const res2 = try exec(alloc, io, defaultConfig(), "sleep 30 & sleep 30", .{
        .timeout = 5.0,
        .abort_check = AbortCtx.check,
        .abort_ctx = &actx,
    }, &out2);
    try std.testing.expect(res2.aborted);
}
