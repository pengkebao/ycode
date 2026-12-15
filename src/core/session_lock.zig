//! Session lock — one writer per session file across front-ends (TUI, stdio
//! RPC, GUI). A lock file beside the session jsonl:
//!
//!   <session-id>.lock
//!   {"pid":12345,"frontend":"gui","host":"dev-mac","acquired_at":"2026-…","takeover_generation":1}
//!
//! Semantics (spec §5.3):
//!   acquire   O_EXCL create; if it exists, read pid → processAlive? →
//!             dead: delete + retry once; alive: return .locked(holder)
//!   takeover  rewrite the file with generation+1; the previous owner notices
//!             on its next write (checkOwnGeneration → .lost) and goes read-only
//!   release   delete the file
//!   check     re-read; generation mismatch → .lost
//!
//! Best-effort throughout: a missing/unwritable directory yields
//! `.no_lock_dir` and the caller treats the session as unlocked (with a
//! warning) — a lock must never make ycode unusable.

const std = @import("std");
const builtin = @import("builtin");

pub const Frontend = enum {
    tui,
    rpc,
    gui,

    pub fn name(self: Frontend) []const u8 {
        return switch (self) {
            .tui => "tui",
            .rpc => "rpc",
            .gui => "gui",
        };
    }

    pub fn parse(s: []const u8) ?Frontend {
        if (std.mem.eql(u8, s, "tui")) return .tui;
        if (std.mem.eql(u8, s, "rpc")) return .rpc;
        if (std.mem.eql(u8, s, "gui")) return .gui;
        return null;
    }
};

/// Who holds the lock. `host` / `acquired_at` are owned by the allocator that
/// produced them; release with `freeHolder`.
pub const Holder = struct {
    pid: i64 = 0,
    frontend: Frontend = .tui,
    generation: u64 = 1,
    host: []const u8 = "",
    acquired_at: []const u8 = "",
};

pub fn freeHolder(alloc: std.mem.Allocator, h: Holder) void {
    if (h.host.len > 0) alloc.free(h.host);
    if (h.acquired_at.len > 0) alloc.free(h.acquired_at);
}

pub const OwnState = enum { ok, lost, gone };

/// An owned lock. Releases on `deinit` if still held.
pub const Lock = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []u8,
    generation: u64,
    held: bool = true,

    pub fn deinit(self: *Lock) void {
        if (self.held) self.release();
        self.alloc.free(self.path);
    }

    /// Delete the lock file. Idempotent.
    pub fn release(self: *Lock) void {
        if (!self.held) return;
        std.Io.Dir.cwd().deleteFile(self.io, self.path) catch {};
        self.held = false;
    }

    /// `.ok` while we are still the owner, `.lost` when the generation moved
    /// (someone took over), `.gone` when the file vanished.
    pub fn checkOwnGeneration(self: *Lock) OwnState {
        const h = readHolder(self.alloc, self.io, self.path) catch return .gone;
        const gen = h.generation;
        freeHolder(self.alloc, h);
        if (gen != self.generation) return .lost;
        return .ok;
    }
};

pub const AcquireResult = union(enum) {
    acquired: Lock,
    locked: Holder,
    /// Sessions dir missing or not writable — proceed unlocked.
    no_lock_dir,
};

pub fn releaseResult(alloc: std.mem.Allocator, r: AcquireResult) void {
    switch (r) {
        .acquired => |*l| @constCast(l).deinit(),
        .locked => |h| freeHolder(alloc, h),
        .no_lock_dir => {},
    }
}

/// `<dir>/<id>.lock` from `<dir>/<id>.jsonl` (or a bare id). Caller frees.
pub fn lockPath(alloc: std.mem.Allocator, session_path: []const u8) ![]u8 {
    const base = std.fs.path.basename(session_path);
    const stem = if (std.mem.endsWith(u8, base, ".jsonl"))
        base[0 .. base.len - ".jsonl".len]
    else
        base;
    const dir = std.fs.path.dirname(session_path) orelse ".";
    return std.fmt.allocPrint(alloc, "{s}/{s}.lock", .{ dir, stem });
}

/// Try to become the session's writer. `pid` is the caller's process id
/// (`platform.pid()`); the module stays free of platform imports so it can
/// be unit-tested as a single file.
pub fn acquire(
    alloc: std.mem.Allocator,
    io: std.Io,
    session_path: []const u8,
    frontend: Frontend,
    host: []const u8,
    pid: i64,
) AcquireResult {
    const path = lockPath(alloc, session_path) catch return .no_lock_dir;
    defer alloc.free(path);
    return acquireWithPid(alloc, io, path, frontend, host, pid);
}

pub fn acquireWithPid(
    alloc: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    frontend: Frontend,
    host: []const u8,
    pid: i64,
) AcquireResult {
    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        switch (tryCreate(alloc, io, path, frontend, host, pid, 1)) {
            .ok => |l| return .{ .acquired = l },
            .exists => {
                const h = readHolder(alloc, io, path) catch {
                    // Unreadable / garbage lock file: treat as stale.
                    std.Io.Dir.cwd().deleteFile(io, path) catch {};
                    continue;
                };
                // Our OWN pid in the file: a handle we dropped earlier (dropLock
                // keeps the file so a rival's generation can't regress). A
                // process can't contend with itself, so treat it as stale and
                // re-create — otherwise re-selecting a session we had open
                // reported "locked" to the very process holding it.
                if (h.pid == pid) {
                    freeHolder(alloc, h);
                    std.Io.Dir.cwd().deleteFile(io, path) catch {};
                    continue;
                }
                if (processAlive(h.pid)) {
                    // h stays owned by the caller (copy fields, keep strings).
                    return .{ .locked = h };
                }
                freeHolder(alloc, h);
                std.Io.Dir.cwd().deleteFile(io, path) catch {};
            },
            .no_dir => return .no_lock_dir,
        }
    }
    return .{ .locked = .{} }; // racing someone; holder unknown
}

pub fn takeoverWithPid(
    alloc: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    frontend: Frontend,
    host: []const u8,
    pid: i64,
) !Lock {
    const prev = readHolder(alloc, io, path) catch Holder{};
    const prev_gen = prev.generation;
    if (prev.host.len > 0 or prev.acquired_at.len > 0) freeHolder(alloc, prev);
    const gen = prev_gen + 1;
    const body = try encodeLock(alloc, io, frontend, host, pid, gen);
    defer alloc.free(body);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = body });
    return .{
        .io = io,
        .alloc = alloc,
        .path = try alloc.dupe(u8, path),
        .generation = gen,
    };
}

const CreateOutcome = union(enum) { ok: Lock, exists, no_dir };

fn tryCreate(
    alloc: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    frontend: Frontend,
    host: []const u8,
    pid: i64,
    gen: u64,
) CreateOutcome {
    const body = encodeLock(alloc, io, frontend, host, pid, gen) catch return .no_dir;
    defer alloc.free(body);
    const f = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |e| switch (e) {
        error.PathAlreadyExists => return .exists,
        error.FileNotFound => return .no_dir,
        else => return .no_dir,
    };
    defer f.close(io);
    f.writeStreamingAll(io, body) catch {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        return .no_dir;
    };
    const owned = alloc.dupe(u8, path) catch {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        return .no_dir;
    };
    return .{ .ok = .{ .io = io, .alloc = alloc, .path = owned, .generation = gen } };
}

fn encodeLock(
    alloc: std.mem.Allocator,
    io: std.Io,
    frontend: Frontend,
    host: []const u8,
    pid: i64,
    gen: u64,
) ![]u8 {
    var ts_buf: [40]u8 = undefined;
    const ts = formatIso(nowMs(io), &ts_buf);
    return std.fmt.allocPrint(
        alloc,
        "{{\"pid\":{d},\"frontend\":\"{s}\",\"host\":\"{s}\",\"acquired_at\":\"{s}\",\"takeover_generation\":{d}}}",
        .{ pid, frontend.name(), host, ts, gen },
    );
}

/// Parse the lock file. Strings are duped into `alloc`.
/// Public read of a lock file's holder (used by Rpc.delete_session to
/// refuse deleting a session another live process is writing).
pub fn readHolderPub(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !Holder {
    return readHolder(alloc, io, path);
}

fn readHolder(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !Holder {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4096));
    defer alloc.free(data);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return error.InvalidLockFile;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidLockFile;
    const obj = parsed.value.object;
    var h = Holder{};
    if (obj.get("pid")) |v| {
        if (v == .integer) h.pid = v.integer;
    }
    if (obj.get("frontend")) |v| {
        if (v == .string) h.frontend = Frontend.parse(v.string) orelse .tui;
    }
    if (obj.get("host")) |v| {
        if (v == .string) h.host = try alloc.dupe(u8, v.string);
    }
    if (obj.get("acquired_at")) |v| {
        if (v == .string) h.acquired_at = try alloc.dupe(u8, v.string);
    }
    if (obj.get("takeover_generation")) |v| {
        if (v == .integer and v.integer > 0) h.generation = @intCast(v.integer);
    }
    return h;
}

// ---- process liveness ------------------------------------------------------

/// Is `pid` a live process? POSIX: signal 0. Windows: OpenProcess + exit code.
pub fn processAlive(pid: i64) bool {
    if (pid <= 0) return false;
    if (builtin.os.tag == .windows) return windowsProcessAlive(pid);
    // Signal 0 is the POSIX "does it exist" probe; 0.17's SIG enum has no
    // named zero member on macOS, so build it from the integer.
    const sig_zero: std.posix.SIG = @enumFromInt(0);
    std.posix.kill(@intCast(pid), sig_zero) catch |e| switch (e) {
        error.PermissionDenied => return true, // exists, just not ours
        else => return false,
    };
    return true;
}

fn windowsProcessAlive(pid: i64) bool {
    const k = struct {
        const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
        const STILL_ACTIVE: u32 = 259;
        extern "kernel32" fn OpenProcess(dwDesiredAccess: u32, bInheritHandle: i32, dwProcessId: u32) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn GetExitCodeProcess(hProcess: *anyopaque, lpExitCode: *u32) callconv(.winapi) i32;
        extern "kernel32" fn CloseHandle(hObj: *anyopaque) callconv(.winapi) i32;
    };
    const h = k.OpenProcess(k.PROCESS_QUERY_LIMITED_INFORMATION, 0, @intCast(pid)) orelse return false;
    defer _ = k.CloseHandle(h);
    var code: u32 = 0;
    if (k.GetExitCodeProcess(h, &code) == 0) return false;
    return code == k.STILL_ACTIVE;
}

// ---- time (local copies of session_store's helpers, so this module has no
// import fan-out and stays unit-testable in isolation) ----------------------

fn nowMs(io: std.Io) i64 {
    const ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    return @intCast(@divTrunc(ns, 1_000_000));
}

/// `YYYY-MM-DDTHH:MM:SS.mmmZ` from unix ms.
pub fn formatIso(ms: i64, buf: []u8) []const u8 {
    const secs = @divFloor(ms, 1000);
    const millis: u32 = @intCast(@mod(ms, 1000));
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(0, secs)) };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const ds = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
        millis,
    }) catch buf[0..0];
}
