//! Cross-platform seams (Windows support, Phase 1).
//!
//! The TUI talks to the OS through three seams: terminal raw mode + sizing
//! (`terminal.zig`), key input (`keys.zig` poll/read), and process-level
//! utilities here. Everything below has a POSIX implementation (behavior
//! unchanged) and a Windows console-API implementation that compiles for the
//! windows-gnu target. Runtime validation happens on a real Windows console
//! (CI); on macOS/Linux the POSIX paths are the ones that execute.
//!
//! Zero-dependency: only `std` (std.posix on POSIX, extern "kernel32" on
//! Windows — the same kernel32 the OS links automatically).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const is_windows = builtin.os.tag == .windows;

// ---------------------------------------------------------------------------
// Environment variables
// ---------------------------------------------------------------------------

/// Read an environment variable (POSIX name).
///
/// NOTE: `std.process.Environ.getPosix` is broken on Windows in Zig 0.17
/// (it unconditionally calls PosixBlock.view(), but Windows uses
/// GlobalBlock) — so the Windows path goes through `getAlloc`, which is
/// cross-platform (WTF-8 on Windows, plain bytes on POSIX). The value is
/// duped; the caller frees it with `freeEnv`.
pub fn envGetAlloc(
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    name: []const u8,
) ?[]u8 {
    if (is_windows) {
        const v = std.process.Environ.getAlloc(environ, alloc, name) catch return null;
        return v;
    }
    return Posix.envGetAlloc(alloc, environ, name);
}

fn windowsEnvGetAlloc(alloc: std.mem.Allocator, environ: std.process.Environ, name: []const u8) ?[]u8 {
    return std.process.Environ.getAlloc(environ, alloc, name) catch null;
}

/// Free a buffer returned by `envGetAlloc`.
pub fn freeEnv(alloc: std.mem.Allocator, buf: []u8) void {
    alloc.free(buf);
}

/// Is the environment variable set (any value, empty included)? Cross-platform
/// (uses `std.process.Environ.contains`, which is Windows-safe; getPosix is not).
pub fn envContains(environ: std.process.Environ, name: []const u8) bool {
    return std.process.Environ.contains(environ, std.heap.page_allocator, name) catch false;
}

/// Copy every variable in the process environment into `map` (cross-platform).
///
/// Used to build a child process's environment (inherit the parent, then apply
/// overrides). On POSIX this walks `std.c.environ`; on Windows it reads the
/// PEB-backed global block via `std.process.Environ`. Callers own `map`.
pub fn copyEnvironToMap(map: *std.process.Environ.Map) anyerror!void {
    if (is_windows) {
        const global: std.process.Environ = .{ .block = .global };
        var parent = try std.process.Environ.createMap(global, map.allocator);
        defer parent.deinit();
        var it = parent.iterator();
        while (it.next()) |kv| {
            try map.put(kv.key_ptr.*, kv.value_ptr.*);
        }
        return;
    }
    try Posix.copyEnvironToMap(map);
}

/// Process id (for tmp-file names that must not collide across instances).
/// Comptime-dispatched so the POSIX body (std.c.getpid) is never analyzed on
/// Windows and vice versa.
const PidImpl = if (is_windows) struct {
    pub fn get() u32 {
        return Windows.pid();
    }
} else struct {
    pub fn get() u32 {
        return Posix.pid();
    }
};

pub fn pid() u32 {
    return PidImpl.get();
}

/// Is a process with this pid alive? (best-effort, signal 0 probe; Windows:
/// OpenProcess). Used to tell a live session-lock holder from a stale file.
pub fn pidAlive(target_pid: i64) bool {
    if (target_pid <= 0) return false;
    return PidAliveImpl.alive(target_pid);
}

const PidAliveImpl = if (is_windows) struct {
    /// std 0.17's kernel32 bindings dropped OpenProcess; declare it here
    /// (PROCESS_QUERY_LIMITED_INFORMATION = 0x1000, the minimal access
    /// right that still answers liveness).
    extern "kernel32" fn OpenProcess(dwDesiredAccess: u32, bInheritHandle: i32, dwProcessId: u32) ?*anyopaque;
    pub fn alive(target_pid: i64) bool {
        if (target_pid > std.math.maxInt(u32)) return false;
        const h = OpenProcess(0x1000, 0, @intCast(target_pid));
        if (h == null) return false;
        std.os.windows.CloseHandle(@ptrCast(h.?));
        return true;
    }
} else struct {
    pub fn alive(target_pid: i64) bool {
        const p: std.posix.pid_t = @intCast(target_pid);
        return std.c.kill(p, @enumFromInt(0)) == 0;
    }
};

/// Borrowed env value (POSIX: pointer into the environ block; Windows: copy
/// into a per-thread stack buffer, valid until the next `envGet` call on this
/// thread). Same usage as `std.process.Environ.getPosix`, which is POSIX-only
/// in 0.17.
pub fn envGet(environ: std.process.Environ, name: []const u8) ?[]const u8 {
    if (is_windows) return windowsEnvGet(environ, name);
    return Posix.envGet(environ, name);
}

var env_scratch_lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
var env_scratch: [8192]u8 = undefined;

fn windowsEnvGet(environ: std.process.Environ, name: []const u8) ?[]const u8 {
    var map = std.process.Environ.createMap(environ, std.heap.page_allocator) catch return null;
    defer map.deinit();
    const val = map.get(name) orelse return null;
    // 0.17 has no thread_local; guard the process-wide scratch buffer with a
    // spinlock so main/spinner/watcher threads cannot race on env_scratch, and
    // size it for long Windows PATH entries (8 KiB).
    while (env_scratch_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    defer env_scratch_lock.store(0, .release);
    if (val.len > env_scratch.len) return null;
    @memcpy(env_scratch[0..val.len], val);
    return env_scratch[0..val.len];
}

// ---------------------------------------------------------------------------
// Per-user PATH (Windows registry only)
// ---------------------------------------------------------------------------
//
// `--install` / `--update` copy the binary to %LOCALAPPDATA%\ycode but must
// ALSO put that directory on the user PATH, or the freshly-installed `ycode`
// is unreachable and the user has to set PATH by hand. On Windows the user
// PATH lives in the registry (HKCU\Environment\Path); on POSIX the installers
// print a shell-line hint instead (there is no single user-wide PATH store),
// so both helpers are no-ops off Windows.

/// Is `dir` already on the per-user PATH? Always false off Windows.
pub fn userPathContains(dir: []const u8) bool {
    if (!is_windows) return false;
    return Windows.userPathContains(dir);
}

/// Add `dir` to the per-user PATH if not already present. Returns true when
/// `dir` is on the PATH after the call (already there, or just written),
/// false on a registry failure. No-op (false) off Windows.
pub fn userPathAdd(dir: []const u8) bool {
    if (!is_windows) return false;
    return Windows.userPathAdd(dir);
}

/// Set a variable in the CALLING process's own environment block (so child
/// processes we spawn inherit it). Does NOT touch the parent shell's env —
/// only new terminals / child processes see it. No-op off Windows (POSIX
/// callers use `setenv` via std where needed).
pub fn setProcessEnvVar(name: []const u8, value: []const u8) void {
    if (!is_windows) return;
    Windows.setProcessEnvVar(name, value);
}

/// Spawn a non-interactive child process detached from the controlling terminal
/// (`setsid()` on POSIX; `CREATE_NO_WINDOW` on Windows).
///
/// `std.process.spawn` with `.pgid = 0` only calls `setpgid(0, 0)` (or
/// `POSIX_SPAWN_SETPGROUP`), leaving the child in the parent's controlling-tty
/// session. Any child or grandchild that opens `/dev/tty` directly (sudo, su,
/// ssh, git credential prompts, python getpass, macOS keychain/security, go
/// toolchains, background daemons) bypasses piped/ignored stdio and writes
/// straight onto the TUI at the hardware cursor (e.g. "Password:" inside the
/// editor input box) and can even alter termios raw mode.
///
/// Calling `setsid()` in the child creates a brand-new session + process group
/// (`pgid == child_pid`) with NO controlling terminal (`/dev/tty` immediately
/// fails with `ENXIO` in all descendants), while `kill(-pg, SIGKILL)` still
/// kills the entire process tree.
pub fn spawnNoTty(
    alloc: std.mem.Allocator,
    io: std.Io,
    options: std.process.SpawnOptions,
) std.process.SpawnError!std.process.Child {
    if (is_windows) {
        var opts = options;
        opts.create_no_window = true;
        return std.process.spawn(io, opts);
    }
    return PosixSpawn.spawnNoTty(alloc, io, options);
}

/// Pure helper: is `dir` one of the `sep`-separated entries of `list`?
/// Entries are compared after trimming surrounding spaces. `ignore_case`
/// mirrors the OS (Windows paths are case-insensitive; POSIX is not). Used by
/// both the Windows registry PATH check and the POSIX shell-line hint, so the
/// entry-matching logic lives in one testable place.
pub fn pathListContains(list: []const u8, sep: u8, dir: []const u8, ignore_case: bool) bool {
    const target = normPathEntry(dir);
    var it = std.mem.tokenizeScalar(u8, list, sep);
    while (it.next()) |entry| {
        const e = normPathEntry(entry);
        const match = if (ignore_case) std.ascii.eqlIgnoreCase(e, target) else std.mem.eql(u8, e, target);
        if (match) return true;
    }
    return false;
}

/// Normalize a single PATH entry for comparison: trim surrounding spaces and
/// trailing path separators. `C:\x\y\` and `C:\x\y` are the same directory
/// (a trailing `\` is how most people hand-edit the registry), so they must
/// compare equal or --install would append a duplicate entry.
fn normPathEntry(entry: []const u8) []const u8 {
    var s = std.mem.trim(u8, entry, " ");
    while (s.len > 1 and (s[s.len - 1] == '/' or s[s.len - 1] == '\\')) {
        // Don't reduce a drive root ("C:\") to the invalid "C:".
        if (s.len - 1 == 2 and s[s.len - 2] == ':') return s;
        s = s[0 .. s.len - 1];
    }
    return s;
}

// ---------------------------------------------------------------------------
// Current working directory
// ---------------------------------------------------------------------------

/// Absolute path of the current working directory (allocated; caller frees).
pub fn getCwdAlloc(alloc: std.mem.Allocator) ![]u8 {
    if (is_windows) return Windows.getCwdAlloc(alloc);
    return Posix.getCwdAlloc(alloc);
}

/// Change the process working directory (resolves `path` against the cwd).
pub fn setCwd(path: []const u8) void {
    if (is_windows) {
        Windows.setCwd(path);
        return;
    }
    Posix.setCwd(path);
}

// ---------------------------------------------------------------------------
// Signals (POSIX only; Windows uses a console control handler)
// ---------------------------------------------------------------------------

/// Install a handler for SIGINT + SIGTERM (safety net for external kills;
/// the TUI handles Ctrl+C itself via key bindings).
pub fn installSignalHandler(handler: *const fn (std.c.SIG) callconv(.c) void) void {
    if (is_windows) return;
    Posix.installSignalHandler(@ptrCast(@alignCast(handler)));
}

/// Suspend the process (Ctrl+Z). No-op on Windows (there is no SIGTSTP;
/// Ctrl+Z in a console is EOF in cooked mode and is not delivered here).
pub fn suspendProcess() void {
    if (is_windows) return;
    Posix.suspendProcess();
}

// ---------------------------------------------------------------------------
// Monotonic-ish wall clock (hooks timestamps)
// ---------------------------------------------------------------------------

pub fn nowMillis(io: std.Io) u64 {
    const ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    return @intCast(std.math.divTrunc(i96, ns, 1_000_000) catch 0);
}

// ---------------------------------------------------------------------------
// POSIX implementation (in a struct so it is only analyzed on POSIX targets)
// ---------------------------------------------------------------------------

// Posix is only referenced from the POSIX branch of the comptime-dispatched
// structs above, so its std.c / std.posix bodies are never analyzed on Windows.
const Posix = struct {
    pub fn envGetAlloc(alloc: std.mem.Allocator, environ: std.process.Environ, name: []const u8) ?[]u8 {
        const v = std.process.Environ.getPosix(environ, name) orelse return null;
        return alloc.dupe(u8, v) catch null;
    }

    pub fn envGet(environ: std.process.Environ, name: []const u8) ?[]const u8 {
        return std.process.Environ.getPosix(environ, name);
    }

    /// Walk `std.c.environ` (null-terminated `[*:0]u8` array) and copy each
    /// KEY=VALUE entry into `map`.
    pub fn copyEnvironToMap(map: *std.process.Environ.Map) Allocator.Error!void {
        const env = std.c.environ;
        var i: usize = 0;
        while (env[i] != null) : (i += 1) {
            const entry = env[i].?;
            const s = std.mem.span(entry);
            if (std.mem.indexOfScalar(u8, s, '=')) |eq| {
                try map.put(s[0..eq], s[eq + 1 ..]);
            }
        }
    }

    pub fn getCwdAlloc(alloc: std.mem.Allocator) ![]u8 {
        var buf: [4096]u8 = undefined;
        const p = std.c.getcwd(&buf, buf.len) orelse return error.CwdTooLong;
        const end = std.mem.indexOfScalar(u8, p[0..buf.len], 0) orelse buf.len;
        return alloc.dupe(u8, p[0..end]);
    }

    pub fn setCwd(path: []const u8) void {
        const z = std.mem.sliceTo(path, 0);
        _ = std.c.chdir(@constCast(@ptrCast(z.ptr)));
    }

    pub fn installSignalHandler(handler: *const fn (std.posix.SIG) callconv(.c) void) void {
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = handler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &act, null);
        std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    }

    pub fn suspendProcess() void {
        std.posix.raise(std.posix.SIG.TSTP) catch {};
    }

    pub fn pid() u32 {
        return @intCast(std.c.getpid());
    }
};

// ---------------------------------------------------------------------------
// Windows implementation
// ---------------------------------------------------------------------------

const Windows = struct {
    const windows = std.os.windows;

    extern "kernel32" fn GetCurrentDirectoryW(
        nBufferLength: u32,
        lpBuffer: [*]u16,
    ) callconv(.winapi) u32;

    extern "kernel32" fn SetCurrentDirectoryW(lpPath: ?[*:0]const u16) callconv(.winapi) c_int;

    /// UTF-8 → null-terminated UTF-16 (0.17's std.unicode has no wtf8
    /// helpers; path strings here are ASCII-dominant, surrogates handled).
    fn utf16FromUtf8(alloc: std.mem.Allocator, s: []const u8) ![:0]const u16 {
        var view = std.unicode.Utf8View.init(s) catch return error.InvalidUtf8;
        var it = view.iterator();
        var units = std.array_list.Managed(u16).init(alloc);
        errdefer units.deinit();
        while (it.nextCodepoint()) |cp| {
            if (cp <= 0xFFFF) {
                try units.append(@as(u16, @intCast(cp)));
            } else {
                const v = cp - 0x10000;
                try units.append(@as(u16, @intCast(0xD800 + ((v >> 10) & 0x3FF))));
                try units.append(@as(u16, @intCast(0xDC00 + (v & 0x3FF))));
            }
        }
        try units.append(0);
        return units.toOwnedSliceSentinel(0);
    }

    pub fn getCwdAlloc(alloc: std.mem.Allocator) ![]u8 {
        var cap: u32 = 8192;
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const buf = alloc.alloc(u16, cap) catch return error.OutOfMemory;
            const n = GetCurrentDirectoryW(cap, buf.ptr);
            if (n > 0 and n <= cap) {
                const utf8 = alloc.alloc(u8, n * 4) catch {
                    alloc.free(buf);
                    return error.OutOfMemory;
                };
                // UTF-16 → UTF-8 (surrogate pairs recombined).
                var m: usize = 0;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    const unit = buf[i];
                    const cp: u21 = blk: {
                        if (unit >= 0xD800 and unit <= 0xDBFF and i + 1 < n) {
                            const lo = buf[i + 1];
                            if (lo >= 0xDC00 and lo <= 0xDFFF) {
                                i += 1;
                                break :blk 0x10000 + ((@as(u21, @intCast(unit - 0xD800)) << 10) | @as(u21, @intCast(lo - 0xDC00)));
                            }
                        }
                        break :blk unit;
                    };
                    const len = std.unicode.utf8Encode(cp, utf8[m..]) catch {
                        alloc.free(utf8);
                        alloc.free(buf);
                        return error.OutOfMemory;
                    };
                    m += len;
                }
                alloc.free(buf);
                return utf8[0..m];
            }
            alloc.free(buf);
            if (attempt > 2) return error.CwdTooLong;
            cap *= 2;
        }
    }

    pub fn setCwd(path: []const u8) void {
        // Best-effort: resolve RELATIVE paths against the current directory.
        // An absolute path (drive/UNC/rooted) is used as-is — the old
        // unconditional join produced C:\old\C:\new nonsense that
        // SetCurrentDirectoryW silently rejected, leaving the process cwd
        // unchanged after `ycode --cwd C:\somewhere`.
        const joined = if (std.fs.path.isAbsoluteWindows(path)) null else blk: {
            const cwd = @This().getCwdAlloc(std.heap.page_allocator) catch return;
            defer std.heap.page_allocator.free(cwd);
            break :blk std.fs.path.join(std.heap.page_allocator, &.{ cwd, path }) catch return;
        };
        defer if (joined) |j| std.heap.page_allocator.free(j);
        const target: []const u8 = joined orelse path;
        const wide = utf16FromUtf8(std.heap.page_allocator, target) catch return;
        defer std.heap.page_allocator.free(wide);
        _ = SetCurrentDirectoryW(wide.ptr);
    }

    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;

    pub fn pid() u32 {
        return GetCurrentProcessId();
    }

    // ---- per-user PATH via the registry -----------------------------------
    // std 0.17 has no advapi32 registry bindings, so declare the four calls
    // we need. All are per-user (HKCU) — no admin rights required.

    const HKEY_LOCAL_MACHINE: u64 = 0x80000002;
    const HKEY_CURRENT_USER: u64 = 0x80000001;
    const KEY_READ: u32 = 0x20019;
    const KEY_SET_VALUE: u32 = 0x2;
    const REG_SZ: u32 = 1;
    const REG_EXPAND_SZ: u32 = 4;
    const ERROR_SUCCESS: u32 = 0;
    const ERROR_FILE_NOT_FOUND: u32 = 2;
    const ERROR_MORE_DATA: u32 = 234;
    const ERROR_BUFFER_OVERFLOW: u32 = 1114;
    const WM_SETTINGCHANGE: u32 = 0x1A;
    const HWND_BROADCAST: u64 = 0xffff;

    extern "advapi32" fn RegOpenKeyExW(
        hKey: std.os.windows.HKEY,
        lpSubKey: [*]const u16,
        ulOptions: u32,
        samDesired: u32,
        phkResult: ?*std.os.windows.HKEY,
    ) callconv(.winapi) u32;
    extern "advapi32" fn RegQueryValueExW(
        hKey: std.os.windows.HKEY,
        lpValueName: [*]const u16,
        lpReserved: ?*u32,
        lpType: ?*u32,
        lpData: ?[*]u8,
        lpcbData: ?*u32,
    ) callconv(.winapi) u32;
    extern "advapi32" fn RegSetValueExW(
        hKey: std.os.windows.HKEY,
        lpValueName: [*]const u16,
        Reserved: u32,
        dwType: u32,
        lpData: [*]const u8,
        cbData: u32,
    ) callconv(.winapi) u32;
    extern "advapi32" fn RegCloseKey(hKey: std.os.windows.HKEY) callconv(.winapi) u32;
    extern "user32" fn SendMessageTimeoutW(
        hWnd: std.os.windows.HWND,
        Msg: u32,
        wParam: u64,
        lParam: u64,
        fuFlags: u32,
        uTimeout: u32,
        lpdwResult: ?*u64,
    ) callconv(.winapi) u64;
    extern "kernel32" fn SetEnvironmentVariableW(
        lpName: [*]const u16,
        lpValue: ?[*]const u16,
    ) callconv(.winapi) c_int;

    const SMTO_ABORTIFHUNG = 0x2;

    /// Patch the calling process's own environment block (kernel32
    /// SetEnvironmentVariableW). std 0.17's `std.process.Environ` is a
    /// read-only view, so this is the only way to make a freshly-set PATH
    /// visible to children spawned by the running ycode in THIS session.
    pub fn setProcessEnvVar(name: []const u8, value: []const u8) void {
        const name_w = regString(std.heap.page_allocator, name) catch return;
        defer std.heap.page_allocator.free(name_w);
        const value_w = regString(std.heap.page_allocator, value) catch return;
        defer std.heap.page_allocator.free(value_w);
        _ = SetEnvironmentVariableW(name_w.ptr, value_w.ptr);
    }

    /// Null-terminated UTF-16 for a registry string value.
    fn regString(alloc: std.mem.Allocator, s: []const u8) ![:0]const u16 {
        const units = std.unicode.utf8ToUtf16LeAllocZ(alloc, s) catch return error.OutOfMemory;
        return units;
    }

    /// UTF-16LE (as returned by the registry `W` APIs) → UTF-8, dropping the
    /// trailing NUL. The registry stores REG_SZ as UTF-16LE; reading it as
    /// UTF-8 (or writing UTF-8 back) corrupts the value, so every crossing of
    /// the API boundary goes through these two converters.
    fn utf16ToUtf8Alloc(alloc: std.mem.Allocator, utf16le: []const u16) ![]u8 {
        // Trim the trailing NUL unit(s).
        var end: usize = utf16le.len;
        while (end > 0 and utf16le[end - 1] == 0) end -= 1;
        if (end == 0) return alloc.alloc(u8, 0) catch return error.OutOfMemory;
        const out = std.unicode.utf16LeToUtf8Alloc(alloc, utf16le[0..end]) catch return error.OutOfMemory;
        return out;
    }

    /// Raw read of HKCU\Environment\Path. The registry stores REG_SZ as
    /// UTF-16LE, so this returns the raw code units plus the value type; the
    /// caller decides how to decode. `state` distinguishes the three outcomes
    /// that matter for a safe write:
    ///   .absent  – no Path value yet (fresh profile) → safe to create one.
    ///   .present – value read successfully (may be empty) → append to it.
    ///   .error_  – read failed → DO NOT write (we must never clobber a value
    ///              we could not read back intact).
    const RawPath = struct {
        state: enum { absent, present, error_ },
        reg_type: u32,
        units: []const u16,
    };

    fn readUserPathRaw(
        alloc: std.mem.Allocator,
        hKey: std.os.windows.HKEY,
        name: [:0]const u16,
    ) RawPath {
        var reg_type: u32 = 0;
        var size: u32 = 0;
        const first = RegQueryValueExW(hKey, name.ptr, null, &reg_type, null, &size);
        if (first == ERROR_FILE_NOT_FOUND) {
            return .{ .state = .absent, .reg_type = REG_SZ, .units = &.{} };
        }
        if (first != ERROR_SUCCESS and first != ERROR_MORE_DATA and first != ERROR_BUFFER_OVERFLOW) {
            return .{ .state = .error_, .reg_type = REG_SZ, .units = &.{} };
        }
        if (size == 0) {
            return .{ .state = .present, .reg_type = reg_type, .units = &.{} };
        }
        // The value is UTF-16LE: size/2 code units.
        const units = alloc.alloc(u16, size / 2) catch
            return .{ .state = .error_, .reg_type = REG_SZ, .units = &.{} };
        var byte_len: u32 = size;
        const rc = RegQueryValueExW(hKey, name.ptr, null, &reg_type, @ptrCast(units.ptr), &byte_len);
        if (rc != ERROR_SUCCESS) {
            alloc.free(units);
            return .{ .state = .error_, .reg_type = REG_SZ, .units = &.{} };
        }
        const used = @min(units.len, @divFloor(byte_len, 2));
        return .{ .state = .present, .reg_type = reg_type, .units = units[0..used] };
    }

    /// True when `dir` is one of the ';' entries of the current user PATH
    /// (case-insensitive; Windows paths are case-insensitive).
    pub fn userPathContains(dir: []const u8) bool {
        const alloc = std.heap.page_allocator;
        var hKey: std.os.windows.HKEY = undefined;
        const sub = regString(alloc, "Environment") catch return false;
        defer alloc.free(sub);
        const name = regString(alloc, "Path") catch return false;
        defer alloc.free(name);
        if (RegOpenKeyExW(@ptrFromInt(HKEY_CURRENT_USER), sub.ptr, 0, KEY_READ, &hKey) != ERROR_SUCCESS) {
            return false;
        }
        defer _ = RegCloseKey(hKey);
        const raw = readUserPathRaw(alloc, hKey, name);
        defer if (raw.units.len > 0) alloc.free(const_cast_units(raw.units));
        if (raw.state != .present) return false;
        const path = utf16ToUtf8Alloc(alloc, raw.units) catch return false;
        defer alloc.free(path);
        return pathListContains(path, ';', dir, true);
    }

    /// Append `dir` to the user PATH (registry). Returns true when `dir` is on
    /// the PATH after the call. Refuses to write when the existing value could
    /// not be read back intact (state == .error_), so a corrupted or unreadable
    /// PATH is never clobbered. The write preserves the stored type
    /// (REG_SZ / REG_EXPAND_SZ).
    pub fn userPathAdd(dir: []const u8) bool {
        const alloc = std.heap.page_allocator;
        var hKey: std.os.windows.HKEY = undefined;
        const sub = regString(alloc, "Environment") catch return false;
        defer alloc.free(sub);
        const name = regString(alloc, "Path") catch return false;
        defer alloc.free(name);
        if (RegOpenKeyExW(@ptrFromInt(HKEY_CURRENT_USER), sub.ptr, 0, KEY_READ | KEY_SET_VALUE, &hKey) != ERROR_SUCCESS) {
            return false;
        }
        defer _ = RegCloseKey(hKey);

        const raw = readUserPathRaw(alloc, hKey, name);
        if (raw.state == .error_) {
            // We could not read the existing value back — refuse to touch it.
            return false;
        }
        // Decode the existing value into owned UTF-8 ("" when absent or empty).
        var existing: []const u8 = "";
        if (raw.state == .present and raw.units.len > 0) {
            existing = utf16ToUtf8Alloc(alloc, raw.units) catch {
                alloc.free(const_cast_units(raw.units));
                return false;
            };
            alloc.free(const_cast_units(raw.units));
        }
        defer if (existing.len > 0) alloc.free(@constCast(existing));

        // Idempotence: already present (case-insensitive, trailing-separator
        // tolerant) → nothing to do.
        if (pathListContains(existing, ';', dir, true)) return true;

        const sep: []const u8 = if (existing.len == 0 or existing[existing.len - 1] == ';') "" else ";";
        const new_value = alloc.print("{s}{s}{s}", .{ existing, sep, dir }) catch return false;
        defer alloc.free(new_value);

        // Match the stored type: REG_EXPAND_SZ keeps %VAR% expansion working;
        // a fresh value defaults to REG_SZ.
        var reg_type: u32 = if (raw.state == .present) raw.reg_type else REG_SZ;
        if (reg_type != REG_SZ and reg_type != REG_EXPAND_SZ) {
            reg_type = REG_SZ;
        }
        // RegSetValueExW is a `W` (UTF-16LE) API: it must receive UTF-16LE data,
        // NOT the UTF-8 string. Passing UTF-8 here is what corrupted the value.
        const wide = std.unicode.utf8ToUtf16LeAlloc(alloc, new_value) catch return false;
        defer alloc.free(wide);
        const rc = RegSetValueExW(hKey, name.ptr, 0, reg_type, @ptrCast(wide.ptr), @intCast(wide.len * 2));
        if (rc != ERROR_SUCCESS) return false;

        // Ask running processes to re-read their environment so the new PATH
        // is picked up without a logoff. Best-effort.
        _ = SendMessageTimeoutW(@ptrFromInt(HWND_BROADCAST), WM_SETTINGCHANGE, 0, 0, SMTO_ABORTIFHUNG, 500, null);
        return true;
    }

    /// The raw units are allocated as `[]u16`; the struct holds them as
    /// `[]const u16`. Free through the mutable slice.
    fn const_cast_units(units: []const u16) []u16 {
        return @constCast(units);
    }
};

/// YCODE_WEB_DEBUG: web tools print transport-level diagnostics to stderr.
/// Module-level getenv snapshot (read once at startup; tool threads read it
/// without locks).
pub var web_debug: ?bool = null;

pub fn webDebugFrom(environ: std.process.Environ) bool {
    return webDebugImpl(environ);
}

pub fn webDebugImpl(environ: std.process.Environ) bool {
    if (web_debug) |cached| return cached;
    var result = false;
    var map = std.process.Environ.createMap(environ, std.heap.page_allocator) catch {
        web_debug = false;
        return false;
    };
    defer map.deinit();
    if (map.get("YCODE_WEB_DEBUG")) |_| result = true;
    web_debug = result;
    return result;
}

test "pathListContains matches exact entries" {
    const w = "C:\\Windows\\System32;C:\\Users\\me\\.local\\bin;D:\\tools";
    try std.testing.expect(pathListContains(w, ';', "C:\\Users\\me\\.local\\bin", true));
    try std.testing.expect(pathListContains(w, ';', "D:\\tools", true));
    try std.testing.expect(!pathListContains(w, ';', "D:\\tool", true));
    try std.testing.expect(!pathListContains(w, ';', "C:\\Windows\\System32\\x", true));
}

test "pathListContains trims surrounding spaces" {
    const w = "C:\\a; C:\\b ;C:\\c";
    try std.testing.expect(pathListContains(w, ';', "C:\\b", true));
}

test "pathListContains case sensitivity is a parameter" {
    const w = "C:\\Users\\me";
    try std.testing.expect(pathListContains(w, ';', "c:\\users\\me", true)); // ignore_case
    try std.testing.expect(!pathListContains(w, ';', "c:\\users\\me", false)); // exact
    try std.testing.expect(pathListContains(w, ';', "C:\\Users\\me", false));
}

test "pathListContains handles empty and posix separator" {
    try std.testing.expect(!pathListContains("", ';', "C:\\a", true));
    const posix = "/usr/bin:/home/me/.local/bin:/opt";
    try std.testing.expect(pathListContains(posix, ':', "/home/me/.local/bin", false));
    try std.testing.expect(!pathListContains(posix, ':', "/home/me/.local", false));
}

test "pathListContains treats trailing separator as same entry" {
    // The user hand-edits the registry as "...\ycode\\"; --install must see
    // that as already present and not append a duplicate.
    const w = "C:\\Windows;C:\\Users\\me\\AppData\\Local\\ycode\\";
    try std.testing.expect(pathListContains(w, ';', "C:\\Users\\me\\AppData\\Local\\ycode", true));
    try std.testing.expect(pathListContains(w, ';', "C:\\Users\\ME\\AppData\\LOCAL\\ycode\\", true));
    // Drive root is a real entry, not stripped to "C:".
    const root = "C:\\;D:\\tools";
    try std.testing.expect(pathListContains(root, ';', "C:\\", true));
    try std.testing.expect(!pathListContains(root, ';', "C:", true));
}

const PosixSpawn = if (!is_windows) struct {
    fn closeFd(fd: std.posix.fd_t) void {
        if (fd <= 2) return;
        while (true) {
            switch (std.posix.errno(std.c.close(fd))) {
                .SUCCESS => return,
                .INTR => continue,
                else => return,
            }
        }
    }

    fn makeCloexecPipe() std.process.SpawnError![2]std.posix.fd_t {
        var fds: [2]std.posix.fd_t = undefined;
        if (@TypeOf(std.posix.system.pipe2) != void) {
            switch (std.posix.errno(std.posix.system.pipe2(&fds, .{ .CLOEXEC = true }))) {
                .SUCCESS => return fds,
                .NFILE, .MFILE => return error.SystemResources,
                else => return error.Unexpected,
            }
        }
        switch (std.posix.errno(std.posix.system.pipe(&fds))) {
            .SUCCESS => {},
            .NFILE, .MFILE => return error.SystemResources,
            else => return error.Unexpected,
        }
        inline for (fds) |fd| {
            switch (std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(usize, std.posix.FD_CLOEXEC)))) {
                .SUCCESS => {},
                else => {
                    closeFd(fds[0]);
                    closeFd(fds[1]);
                    return error.Unexpected;
                },
            }
        }
        return fds;
    }

    fn errnoToSpawnError(e: std.posix.E) std.process.SpawnError {
        return switch (e) {
            .NOENT => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            .NOTDIR => error.NotDir,
            .NAMETOOLONG => error.NameTooLong,
            .NOMEM, .AGAIN => error.SystemResources,
            .LOOP => error.SymLinkLoop,
            .ISDIR => error.IsDir,
            .NOEXEC => error.InvalidExe,
            .TXTBSY => error.FileBusy,
            .@"2BIG" => error.InvalidExe,
            else => error.Unexpected,
        };
    }

    fn forkBail(err_fd: std.posix.fd_t, err: std.posix.E) noreturn {
        const code: u64 = @intFromEnum(err);
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, code, .little);
        var off: usize = 0;
        while (off < buf.len) {
            const n = std.c.write(err_fd, buf[off..].ptr, buf.len - off);
            if (n <= 0) break;
            off += @intCast(n);
        }
        std.c._exit(1);
    }

    fn resolveExe(
        io: std.Io,
        arena: std.mem.Allocator,
        argv0: []const u8,
        environ_map: ?*const std.process.Environ.Map,
    ) std.process.SpawnError![:0]const u8 {
        if (std.mem.indexOfScalar(u8, argv0, '/') != null) {
            return arena.dupeSentinel(u8, argv0, 0) catch return error.OutOfMemory;
        }
        const path_val: []const u8 = blk: {
            if (environ_map) |m| {
                if (m.get("PATH")) |p| break :blk p;
            }
            if (std.c.getenv("PATH")) |p| break :blk std.mem.span(p);
            break :blk "/usr/local/bin:/usr/bin:/bin";
        };
        var it = std.mem.splitScalar(u8, path_val, ':');
        var saw_eacces = false;
        while (it.next()) |dir_raw| {
            const dir = if (dir_raw.len == 0) "." else dir_raw;
            const cand = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, argv0 }, 0) catch return error.OutOfMemory;
            const st = std.Io.Dir.cwd().statFile(io, cand, .{}) catch continue;
            if (st.kind != .file) continue;
            if (std.c.access(cand.ptr, std.posix.X_OK) == 0) {
                return cand;
            }
            saw_eacces = true;
        }
        return if (saw_eacces) error.AccessDenied else error.FileNotFound;
    }

    fn spawnNoTty(
        alloc: std.mem.Allocator,
        io: std.Io,
        options: std.process.SpawnOptions,
    ) std.process.SpawnError!std.process.Child {
        if (options.argv.len == 0) return error.FileNotFound;

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Prepare ALL buffers before fork() so the child runs strictly
        // async-signal-safe syscalls with zero allocations or mutex locks.
        const argv_buf = arena.allocSentinel(?[*:0]const u8, options.argv.len, null) catch return error.OutOfMemory;
        for (options.argv, 0..) |arg, i| {
            argv_buf[i] = (arena.dupeSentinel(u8, arg, 0) catch return error.OutOfMemory).ptr;
        }
        const exe_z = try resolveExe(io, arena, options.argv[0], options.environ_map);

        var env_map_fallback: std.process.Environ.Map = .init(arena);
        const env_map_ptr: *const std.process.Environ.Map = if (options.environ_map) |m| m else blk: {
            copyEnvironToMap(&env_map_fallback) catch {};
            break :blk &env_map_fallback;
        };
        const env_block = env_map_ptr.createPosixBlock(arena, .{ .zig_progress_fd = -1 }) catch return error.OutOfMemory;

        const cwd_z: ?[:0]const u8 = switch (options.cwd) {
            .inherit, .dir => null,
            .path => |p| arena.dupeSentinel(u8, p, 0) catch return error.OutOfMemory,
        };

        const stdin_pipe = if (options.stdin == .pipe) try makeCloexecPipe() else [2]std.posix.fd_t{ -1, -1 };
        errdefer if (options.stdin == .pipe) {
            closeFd(stdin_pipe[0]);
            closeFd(stdin_pipe[1]);
        };

        const stdout_pipe = if (options.stdout == .pipe) try makeCloexecPipe() else [2]std.posix.fd_t{ -1, -1 };
        errdefer if (options.stdout == .pipe) {
            closeFd(stdout_pipe[0]);
            closeFd(stdout_pipe[1]);
        };

        const stderr_pipe = if (options.stderr == .pipe) try makeCloexecPipe() else [2]std.posix.fd_t{ -1, -1 };
        errdefer if (options.stderr == .pipe) {
            closeFd(stderr_pipe[0]);
            closeFd(stderr_pipe[1]);
        };

        const err_pipe = try makeCloexecPipe();
        errdefer {
            closeFd(err_pipe[0]);
            closeFd(err_pipe[1]);
        }

        const any_ignore = (options.stdin == .ignore or options.stdout == .ignore or options.stderr == .ignore);
        var dev_null_file: ?std.Io.File = if (any_ignore)
            std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write }) catch return error.SystemResources
        else
            null;
        errdefer if (dev_null_file) |f| f.close(io);
        const dev_null_fd: std.posix.fd_t = if (dev_null_file) |f| f.handle else -1;

        const fork_rc = std.c.fork();
        switch (std.posix.errno(fork_rc)) {
            .SUCCESS => {},
            .AGAIN, .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }

        const child_pid: std.posix.pid_t = @intCast(fork_rc);
        if (child_pid == 0) {
            // ── Child (strictly async-signal-safe syscalls only) ─────────
            const ep1 = err_pipe[1];

            // Detach controlling terminal: create a new session + process
            // group (pgid == child_pid) with NO controlling tty so `/dev/tty`
            // returns ENXIO in all descendants.
            const sid_rc = std.c.setsid();
            if (sid_rc == -1) {
                forkBail(ep1, std.posix.errno(sid_rc));
            }

            switch (options.cwd) {
                .inherit => {},
                .path => {
                    const rc = std.c.chdir(cwd_z.?.ptr);
                    if (rc != 0) forkBail(ep1, std.posix.errno(rc));
                },
                .dir => |d| {
                    const rc = std.c.fchdir(d.handle);
                    if (rc != 0) forkBail(ep1, std.posix.errno(rc));
                },
            }

            const stdios = [_]std.process.SpawnOptions.StdIo{ options.stdin, options.stdout, options.stderr };
            const child_fds = [_]std.posix.fd_t{ stdin_pipe[0], stdout_pipe[1], stderr_pipe[1] };
            const target_fds = [_]std.posix.fd_t{ std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO, std.posix.STDERR_FILENO };
            for (stdios, child_fds, target_fds) |stdio, pfd, tfd| {
                switch (stdio) {
                    .pipe => {
                        const rc = std.c.dup2(pfd, tfd);
                        if (rc == -1) forkBail(ep1, std.posix.errno(rc));
                    },
                    .ignore => {
                        const rc = std.c.dup2(dev_null_fd, tfd);
                        if (rc == -1) forkBail(ep1, std.posix.errno(rc));
                    },
                    .file => |f| {
                        const rc = std.c.dup2(f.handle, tfd);
                        if (rc == -1) forkBail(ep1, std.posix.errno(rc));
                    },
                    .close => _ = std.c.close(tfd),
                    .inherit => {},
                }
            }

            // Close our local pipe/null fds (keep ep1 open with O_CLOEXEC so
            // execve automatically closes it on success).
            const close_list = [_]std.posix.fd_t{
                stdin_pipe[0],  stdin_pipe[1],
                stdout_pipe[0], stdout_pipe[1],
                stderr_pipe[0], stderr_pipe[1],
                dev_null_fd,
            };
            for (close_list) |fd| {
                if (fd > 2 and fd != ep1) closeFd(fd);
            }

            _ = std.c.execve(exe_z.ptr, argv_buf.ptr, env_block.slice.ptr);
            forkBail(ep1, std.posix.errno(@as(c_int, -1)));
        }

        // ── Parent ───────────────────────────────────────────────────────
        if (options.stdin == .pipe) closeFd(stdin_pipe[0]);
        if (options.stdout == .pipe) closeFd(stdout_pipe[1]);
        if (options.stderr == .pipe) closeFd(stderr_pipe[1]);
        closeFd(err_pipe[1]);
        if (dev_null_file) |f| {
            f.close(io);
            dev_null_file = null;
        }

        // Read exec status from err_pipe[0]; EOF (0 bytes) means execve succeeded.
        var err_buf: [8]u8 = undefined;
        var got: usize = 0;
        while (got < err_buf.len) {
            const n = std.c.read(err_pipe[0], err_buf[got..].ptr, err_buf.len - got);
            if (n == 0) break;
            if (n < 0) {
                if (std.posix.errno(@as(c_int, -1)) == .INTR) continue;
                break;
            }
            got += @intCast(n);
        }
        closeFd(err_pipe[0]);

        if (got > 0) {
            if (options.stdin == .pipe) closeFd(stdin_pipe[1]);
            if (options.stdout == .pipe) closeFd(stdout_pipe[0]);
            if (options.stderr == .pipe) closeFd(stderr_pipe[0]);
            var status: c_int = 0;
            while (std.c.waitpid(child_pid, &status, 0) < 0) {
                if (std.posix.errno(@as(c_int, -1)) != .INTR) break;
            }
            const code = std.mem.readInt(u64, &err_buf, .little);
            const err_e: std.posix.E = @enumFromInt(@as(u16, @truncate(code)));
            return errnoToSpawnError(err_e);
        }

        return .{
            .id = child_pid,
            .thread_handle = {},
            .stdin = if (options.stdin == .pipe) .{ .handle = stdin_pipe[1], .flags = .{ .nonblocking = false } } else null,
            .stdout = if (options.stdout == .pipe) .{ .handle = stdout_pipe[0], .flags = .{ .nonblocking = false } } else null,
            .stderr = if (options.stderr == .pipe) .{ .handle = stderr_pipe[0], .flags = .{ .nonblocking = false } } else null,
            .request_resource_usage_statistics = options.request_resource_usage_statistics,
        };
    }
} else struct {};

/// Enumerate this machine's LAN IPv4 addresses (site-local / private ranges
/// only: 10.x, 172.16-31.x, 192.168.x), skipping loopback. Used by
/// `ycode gui --host 0.0.0.0` to print ready-to-open `http://<lan-ip>:port`
/// URLs next to the loopback one, so the user does not have to dig the IP
/// out of `ifconfig`. Returns dotted quads written into `buf` slices; count
/// capped at `out.len`. Best-effort: errors → empty (the loopback URL still
/// works; the list is a convenience).
pub fn lanIPv4s(alloc: std.mem.Allocator, out: [][16]u8) usize {
    if (builtin.os.tag == .windows) return lanIPv4sWindows(out);
    return lanIPv4sPosix(alloc, out);
}

fn isPrivateV4(bytes: [4]u8) bool {
    return bytes[0] == 10 or
        (bytes[0] == 172 and bytes[1] >= 16 and bytes[1] <= 31) or
        (bytes[0] == 192 and bytes[1] == 168);
}

fn lanIPv4sPosix(alloc: std.mem.Allocator, out: [][16]u8) usize {
    const ifaddrs_c = struct {
        // ifaddrs.h, linked via libc (build.zig link_libc = true).
        // sockaddr layout DIFFERS: macOS/BSD prefix sa_len (u8) before
        // family; Linux has family first as u16. Parse by OS.
        const SockAddr = extern struct {
            bytes: [16]u8,
        };
        extern "c" fn getifaddrs(ifap: *?*IfaRec) c_int;
        extern "c" fn freeifaddrs(ifap: *IfaRec) void;
        const IfaRec = extern struct {
            next: ?*IfaRec,
            name: ?[*:0]u8,
            flags: c_uint,
            addr: ?*SockAddr,
            netmask: ?*SockAddr,
        };
    };
    var head: ?*ifaddrs_c.IfaRec = null;
    if (ifaddrs_c.getifaddrs(&head) != 0) return 0;
    defer if (head) |h| ifaddrs_c.freeifaddrs(h);
    var n: usize = 0;
    var seen: [8][4]u8 = undefined;
    var seen_n: usize = 0;
    var cur: ?*ifaddrs_c.IfaRec = head;
    const is_mac = builtin.os.tag == .macos;
    while (cur) |rec| : (cur = rec.next) {
        if (n >= out.len) break;
        const sa = rec.addr orelse continue;
        // AF_INET = 2. macOS: sa_len byte 0, sa_family byte 1. Linux:
        // sa_family u16 at bytes 0..1.
        const family: u16 = if (is_mac) sa.bytes[1] else std.mem.readInt(u16, sa.bytes[0..2], .little);
        // sockaddr_in: sin_port (2 bytes) then sin_addr (4 bytes). macOS
        // sa_len + sa_family = 2 bytes total, Linux sa_family = 2 bytes —
        // BOTH put sin_addr at offset 4 (the earlier 5 was a miscount).
        const off: usize = 4;
        if (family != 2) continue;
        // sockaddr_in: sin_port (2 bytes), sin_addr (4 bytes). macOS offset
        // shifts by the sa_len prefix byte.
        const b: [4]u8 = .{ sa.bytes[off], sa.bytes[off + 1], sa.bytes[off + 2], sa.bytes[off + 3] };
        // Loopback (127.x) and non-private ranges are not what this list is
        // for: the loopback URL is already printed separately.
        if (b[0] == 127) continue;
        if (!isPrivateV4(b)) continue;
        var dup = false;
        for (seen[0..seen_n]) |s| {
            if (std.mem.eql(u8, &s, &b)) dup = true;
        }
        if (dup) continue;
        if (seen_n < seen.len) {
            seen[seen_n] = b;
            seen_n += 1;
        }
        const quad = std.fmt.bufPrint(&out[n], "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }) catch continue;
        _ = quad;
        n += 1;
    }
    _ = alloc;
    return n;
}

fn lanIPv4sWindows(out: [][16]u8) usize {
    // GetAdaptersAddresses via winsock2 (ws2_32 linked for networking).
    const k = struct {
        const AF_INET: u16 = 2;
        const SIZE: usize = 16 * 1024;
        const SockAddrIn = extern struct {
            family: u16,
            port: u16,
            addr: [4]u8,
            zero: [8]u8,
        };
        const IpAdapterUnicastAddress = extern struct {
            length: u32,
            if_index: u32,
            next: ?*IpAdapterUnicastAddress,
            addr: ?*SockAddrIn,
            // Remaining fields unused — declared to keep the layout honest.
            prefix_origin: u32,
            suffix_origin: u32,
            dad_state: u32,
            valid_lifetime: u32,
            preferred_lifetime: u32,
            lease_lifetime: u32,
            on_link_prefix_length: u8,
            unused: [3]u8,
        };
        const IpAdapterAddresses = extern struct {
            next: ?*IpAdapterAddresses,
            adapter_name: [*:0]u8,
            // Platform-dependent union we do not use; pad generously and
            // rely on `next` chain walking only.
            friendly_name: ?[*:0]u16,
            physical_address: ?[*:0]u8,
            physical_address_length: u32,
            flags: u32,
            mtu: u32,
            if_type: u32,
            oper_status: u32,
            ipv6_if_index: u32,
            zone_indices: [16]u32,
            first_unicast: ?*IpAdapterUnicastAddress,
        };
        extern "iphlpapi" fn GetAdaptersAddresses(
            family: u32,
            flags: u32,
            reserved: ?*anyopaque,
            adapter_addresses: ?*anyopaque,
            out_buf_len: *u32,
        ) c_int; // long on Windows, but c_int matches the ABI here
    };
    const gpa = std.heap.page_allocator;
    const buf = gpa.alloc(u8, k.SIZE) catch return 0;
    defer gpa.free(buf);
    var len: u32 = @intCast(buf.len);
    // AF_INET (2) + GAA_FLAG_SKIP_ANYCAST|SKIP_MULTICAST|SKIP_DNS_SERVER (0x38)
    const rc = k.GetAdaptersAddresses(2, 0x38, null, buf.ptr, &len);
    if (rc != 0) return 0;
    var adapter: ?*k.IpAdapterAddresses = @ptrCast(@alignCast(buf.ptr));
    var n: usize = 0;
    var seen: [8][4]u8 = undefined;
    var seen_n: usize = 0;
    while (adapter) |aa| : (adapter = aa.next) {
        if (n >= out.len) break;
        // OperStatus 1 = IfOperStatusUp.
        if (aa.oper_status != 1) continue;
        var ua: ?*k.IpAdapterUnicastAddress = aa.first_unicast;
        while (ua) |u| : (ua = u.next) {
            if (n >= out.len) break;
            const sa = u.addr orelse continue;
            if (sa.family != k.AF_INET) continue;
            const b = sa.addr;
            if (b[0] == 127) continue;
            if (!isPrivateV4(b)) continue;
            var dup = false;
            for (seen[0..seen_n]) |s| {
                if (std.mem.eql(u8, &s, &b)) dup = true;
            }
            if (dup) continue;
            if (seen_n < seen.len) {
                seen[seen_n] = b;
                seen_n += 1;
            }
            _ = std.fmt.bufPrint(&out[n], "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }) catch continue;
            n += 1;
        }
    }
    return n;
}
