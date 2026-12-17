//! Stream watchdog: makes a blocking SSE read interruptible.
//!
//! pi sets an HTTP idle timeout on its fetch dispatcher (core/http-dispatcher.js:
//! bodyTimeout/headersTimeout = httpIdleTimeoutMs, default 300_000): if no bytes
//! arrive for that long, the stream fails and the provider layer retries. ycode's
//! SSE read is a plain blocking `read(2)` on the main thread — with no timeout it
//! blocks forever when a gateway stalls the stream (connected, then silence), and
//! the abort flag is only checked between lines, so ESC cannot interrupt it either.
//!
//! To unblock a blocking read on POSIX the fd must be shut down from ANOTHER
//! thread, so this spawns a watchdog that polls the abort check and the
//! last-data timestamp and calls shutdown(fd, RDWR) when either threshold trips.
//! The blocked read then returns an error (or EOF), the stream loop ends, and the
//! normal retry/abort machinery takes over.
//!
//! `Guard(Sess)` is generic over the session POINTER type (`@TypeOf(session)` at
//! the call site) because Zig 0.17 closures cannot capture `anytype` values; the
//! session pointer is passed as opaque context and cast back here.

const std = @import("std");
const builtin = @import("builtin");

/// Comptime-dispatched so the POSIX body (std.c.shutdown) is never analyzed on
/// Windows. Kept local (no ../platform.zig import) so `zig test` on this
/// module — whose root is src/ai/ — does not pull in a file outside the module
/// path.
const ShutdownImpl = if (builtin.os.tag == .windows) struct {
    pub fn close(h: std.Io.net.Socket.Handle) void {
        // Phase 2: Winsock shutdown; the abort flag still unblocks the read.
        _ = h;
    }
} else struct {
    pub fn close(h: std.Io.net.Socket.Handle) void {
        _ = std.c.shutdown(h, @intCast(std.posix.SHUT.RDWR));
    }
};

/// SSE idle timeout in ms (pi httpIdleTimeoutMs, default 300_000): no bytes for
/// this long → the stream fails and the provider retry loop retries. 0 disables.
/// main.zig reads $YCODE_HTTP_IDLE_TIMEOUT_MS into this (pi: the setting is
/// user-configurable; we keep it env-driven for now).
pub var idle_timeout_ms: i64 = 300_000;

/// DATA-line timeout in ms: no `data:` SSE line for this long → the stream
/// fails and the provider retry loop retries. 0 disables.
///
/// Why this exists alongside idle_timeout_ms: a proxy that stalls UPSTREAM
/// (model stopped generating) often keeps the TCP connection alive with
/// keep-alive bytes (blank lines / SSE comments). pi's undici bodyTimeout —
/// and this guard's any-byte idle window — reset on EVERY byte, so such a
/// stall is invisible to byte-level timeouts and the reader hangs forever
/// (observed: an intranet proxy heartbeating ~1/s while the model output was
/// dead; pi sat stuck for 4.5h with no error and no UI state change).
/// Data-line tracking only resets on real `data:` payload lines, so a
/// heartbeat-only stream trips this timeout and the retry loop takes over.
pub var data_timeout_ms: i64 = 300_000;

/// Build the guard type bound to the concrete session pointer type.
pub fn Guard(Sess: type) type {
    return struct {
        const Self = @This();
        ctx: Sess = undefined,
        /// The open socket to shut down on abort/stall. null = no connection
        /// yet (the guard starts before the socket opens; the fd is patched in
        /// once the connection is established). Cross-platform handle type.
        fd: ?std.Io.net.Socket.Handle = null,
        io: std.Io = undefined,
        idle_ms: i64 = 0,
        data_ms: i64 = 0,
        /// Last time ANY bytes arrived (epoch ms, LOW 32 bits); the stream
        /// loop refreshes it on every read (keep-alive heartbeats count).
        /// u32 because 32-bit x86 has no lock-free 64-bit atomics: the low
        /// 32 bits wrap every ~49.7 days and deltas are recovered exactly
        /// (for differences < 24.8 days) with wrapping subtraction — the
        /// stall windows are minutes, so wrap-around never lies.
        last_any_ms: std.atomic.Value(u32) = .init(0),
        /// Last time a real `data:` line arrived (epoch ms, LOW 32 bits);
        /// heartbeats do NOT refresh this — that is the point of the
        /// two-tier window.
        last_data_ms: std.atomic.Value(u32) = .init(0),
        /// Why the watchdog shut the socket down (set by the watchdog thread
        /// BEFORE shutdown, read by the stream thread after its blocking I/O
        /// returns). `.none` = the watchdog never tripped: the I/O failed on
        /// its own. Lets the connect/send/receiveHead failure paths — which
        /// have no SSE line to inspect — name the real cause instead of a
        /// bare "send failed: BrokenPipe".
        verdict: std.atomic.Value(TimerVerdict) = .init(.none),
        done: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,

        /// Start the watchdog. `session` is the concrete session pointer; `fd`
        /// must stay open until `stop` is called (null = no socket yet).
        pub fn start(self: *Self, session: Sess, fd: ?std.Io.net.Socket.Handle, io: std.Io, idle_ms: i64, data_ms: i64) void {
            self.* = .{ .ctx = session, .fd = fd, .io = io, .idle_ms = idle_ms, .data_ms = data_ms };
            self.done.store(false, .release);
            self.thread = std.Thread.spawn(.{}, guardMain, .{self, session}) catch return;
        }

        /// Why the watchdog shut the socket down, if it did. `.none` when the
        /// blocking I/O failed on its own (real network error) or the watchdog
        /// never ran. Called on the stream thread AFTER the unblocked I/O
        /// returns; the watchdog stores the verdict before calling shutdown,
        /// so a shutdown-induced failure always sees its cause.
        pub fn tripped(self: *Self) TimerVerdict {
            return self.verdict.load(.acquire);
        }

        /// Join the watchdog. The fd must still be open (the caller owns the
        /// request/connection until after this call).
        pub fn stop(self: *Self) void {
            self.done.store(true, .release);
            if (self.thread) |t| {
                t.join();
                self.thread = null;
            }
        }

        /// Call on the stream thread whenever ANY bytes arrive (every read):
        /// resets the any-byte idle window. Cheap (one atomic store).
        pub fn noteAny(self: *Self) void {
            self.last_any_ms.store(ms32(nowMs(self.io)), .release);
        }

        /// Call on the stream thread when a real `data:` payload line is
        /// parsed: resets the data-line window. SSE comments / blank lines /
        /// keep-alive bytes must NOT call this.
        pub fn noteData(self: *Self) void {
            self.last_data_ms.store(ms32(nowMs(self.io)), .release);
        }

        fn guardMain(self: *Self, s: Sess) void {
            const POLL_MS: i64 = 250;
            const t0 = nowMs(self.io);
            self.last_any_ms.store(ms32(t0), .release);
            self.last_data_ms.store(ms32(t0), .release);
            while (!self.done.load(.acquire)) {
                std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(POLL_MS), .real) catch return;
                if (s.*.isAborted()) {
                    // ESC while the main thread is inside read(): unblock it.
                    // The stream loop then sees isAborted() and returns.
                    // Record the verdict so the caller can distinguish
                    // "the user aborted" from a network stall (web tools
                    // use this to skip their retry).
                    self.verdict.store(.aborted, .release);
                    shutdownFd(self.fd);
                    return;
                }
                const now = nowMs(self.io);
                // Reconstruct true i64 timestamps from the wrapped u32 lows
                // (checkTimers keeps its i64 contract and tests).
                const now_lo = ms32(now);
                const d_any: i64 = @as(i64, @as(i32, @bitCast(now_lo -% self.last_any_ms.load(.acquire))));
                const d_data: i64 = @as(i64, @as(i32, @bitCast(now_lo -% self.last_data_ms.load(.acquire))));
                switch (checkTimers(now, self.idle_ms, self.data_ms, now - d_any, now - d_data)) {
                    .none => {},
                    // checkTimers never returns .aborted (only the isAborted
                    // branch above sets it); exhaustiveness only.
                    .aborted => {},
                    // Diagnostics are printed by the STREAM thread when its
                    // unblocked I/O returns and it reads `tripped()` — one
                    // message per failure, on the thread that owns the error
                    // path, with the provider's context. The watchdog only
                    // records the verdict and shuts the socket down.
                    .stalled => {
                        self.verdict.store(.stalled, .release);
                        shutdownFd(self.fd);
                        return;
                    },
                    .idle => {
                        self.verdict.store(.idle, .release);
                        shutdownFd(self.fd);
                        return;
                    },
                }
            }
        }

        fn nowMs(io: std.Io) i64 {
            const ns = std.Io.Timestamp.now(io, .real).nanoseconds;
            return @intCast(std.math.divTrunc(i96, ns, 1_000_000) catch 0);
        }

        /// Low 32 bits of an epoch-ms timestamp (see the field docs).
        inline fn ms32(ms: i64) u32 {
            return @truncate(@as(u64, @bitCast(ms)));
        }

        fn shutdownFd(fd: ?std.Io.net.Socket.Handle) void {
            // null = "no socket yet" (the guard starts before the connection
            // opens, the fd is patched in later).
            const h = fd orelse return;
            shutdownHandle(h);
        }

        /// Close the socket's read/write path so a blocked read() unblocks.
        /// POSIX: shutdown(SHUT_RDWR). Windows: the socket handle is a Winsock
        /// SOCKET; shutdown is deferred to Phase 2 (the abort flag still
        /// unblocks the read on the next loop iteration).
        fn shutdownHandle(h: std.Io.net.Socket.Handle) void {
            ShutdownImpl.close(h);
        }
    };
}

/// Which timeout (if any) has tripped, given the current time and the two
/// last-activity timestamps. Pure — the watchdog thread polls this each tick.
/// Explicit u8 tag: std.atomic.Value requires an extern-compatible type.
pub const TimerVerdict = enum(u8) { none, stalled, idle, aborted };
pub fn checkTimers(
    now_ms: i64,
    idle_ms: i64,
    data_ms: i64,
    last_any_ms: i64,
    last_data_ms: i64,
) TimerVerdict {
    // Tier 1: no real `data:` lines for data_ms. This is the one a keep-alive
    // proxy cannot hide: heartbeats refresh last_any_ms but NOT last_data_ms,
    // so a stalled upstream (bytes flowing, no payload) still trips here.
    if (data_ms > 0 and now_ms - last_data_ms >= data_ms) return .stalled;
    // Tier 2: no bytes at all for idle_ms (pi bodyTimeout parity).
    if (idle_ms > 0 and now_ms - last_any_ms >= idle_ms) return .idle;
    return .none;
}

test "checkTimers: fresh stream trips nothing" {
    try std.testing.expectEqual(
        @as(TimerVerdict, .none),
        checkTimers(1000, 300_000, 300_000, 900, 900),
    );
}

test "checkTimers: heartbeat-only stall trips the DATA tier" {
    // The reported failure mode: a proxy heartbeats ~1/s (blank lines / SSE
    // comments) while the upstream model is dead. noteAny keeps last_any_ms
    // current, so the byte-idle tier never fires — but last_data_ms is frozen
    // and the data tier must trip regardless of the heartbeats.
    const now: i64 = 300_000; // 5 min in
    // last_any_ms = now (a heartbeat JUST arrived), last_data_ms = start.
    try std.testing.expectEqual(
        @as(TimerVerdict, .stalled),
        checkTimers(now, 300_000, 300_000, now, 0),
    );
    // Same shape with heartbeats every second: last_any 1s old, data 5min old.
    try std.testing.expectEqual(
        @as(TimerVerdict, .stalled),
        checkTimers(now, 300_000, 300_000, now - 1000, 0),
    );
}

test "checkTimers: full silence trips (data tier reported first)" {
    // No bytes at all: both tiers are overdue. The data tier is checked first
    // and reported (it is the stricter, more specific diagnosis).
    try std.testing.expectEqual(
        @as(TimerVerdict, .stalled),
        checkTimers(400_000, 300_000, 300_000, 0, 0),
    );
}

test "checkTimers: data tier disabled falls back to byte-idle" {
    // data_ms == 0 disables tier 1 (operator opt-out); a heartbeat-only stall
    // then only trips once byte-idle also expires — documented degradation.
    const now: i64 = 400_000;
    try std.testing.expectEqual(
        @as(TimerVerdict, .none),
        checkTimers(now, 300_000, 0, now, 0),
    );
    // ...and once the bytes themselves stop, the idle tier catches it.
    try std.testing.expectEqual(
        @as(TimerVerdict, .idle),
        checkTimers(now, 300_000, 0, 0, 0),
    );
}

test "checkTimers: steady data keeps both tiers alive" {
    // A healthy stream: data lines every ~1s, bytes every ~1s. Nothing trips.
    const now: i64 = 300_000;
    try std.testing.expectEqual(
        @as(TimerVerdict, .none),
        checkTimers(now, 300_000, 300_000, now - 500, now - 500),
    );
}

// ---- verdict plumbing (openai.zig tryStream reads it after send/receiveHead) ----

/// Minimal session double: the guard only calls isAborted().
const FakeSession = struct {
    aborted: bool = false,
    pub fn isAborted(self: *FakeSession) bool {
        return self.aborted;
    }
};

test "Guard: a fresh guard reports no verdict, and start() resets a previous one" {
    var sess = FakeSession{};
    const G = Guard(*FakeSession);
    var g: G = .{};
    // Pre-seed a stale verdict the way a previous watchdog would have left it.
    g.verdict.store(.idle, .release);
    // start() with null fd: the watchdog runs, finds no socket, and is joined
    // by stop() without ever shutting anything down (fd == null → no-op).
    g.start(&sess, null, std.Io.Threaded.global_single_threaded.io(), 300_000, 300_000);
    try std.testing.expectEqual(@as(TimerVerdict, .none), g.tripped());
    g.stop();
    // A watchdog that never tripped leaves the verdict at .none after exit.
    try std.testing.expectEqual(@as(TimerVerdict, .none), g.tripped());
}

test "Guard: stop() joins the watchdog even when it was never tripped" {
    var sess = FakeSession{};
    const G = Guard(*FakeSession);
    var g: G = .{};
    g.start(&sess, null, std.Io.Threaded.global_single_threaded.io(), 300_000, 300_000);
    // Thread spawned (unless the system refused — then thread stays null).
    if (g.thread != null) {
        try std.testing.expect(g.thread != null);
    }
    g.stop();
    try std.testing.expect(g.thread == null);
    // stop() is idempotent: a second call must not double-join.
    g.stop();
    try std.testing.expect(g.thread == null);
}
