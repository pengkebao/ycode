//! Connect-phase watchdog: makes `std.http.Client.request()` interruptible.
//!
//! `client.request()` opens the connection itself: DNS lookup → TCP connect →
//! (TLS) → optional pooled reuse. Every one of those is a plain blocking
//! syscall on a socket whose fd the caller only sees AFTER `request()` returns
//! — exactly the window the stream guard cannot cover (its `shutdown(fd)` has
//! no fd to shut down). A network black hole in that window (SYN dropped, TLS
//! handshake never answered, a gateway that accepts and stalls) hangs the
//! whole turn with no timeout and no way for ESC to unblock it. Zig 0.17's
//! Threaded Io even `@panic`s on `ConnectOptions.timeout != .none`, so std
//! offers no timeout hook either.
//!
//! Fix: run the whole `request()` call on a worker thread via `Io.Select` and
//! race it against a poll task that watches the abort flag and a wall-clock
//! connect budget. On either trigger `Select.cancelDiscard()` propagates a
//! cancelation request to the worker; Threaded's cancel machinery signals the
//! blocked thread (SIGIO / pthread_kill), the in-flight connect/recv syscall
//! returns EINTR, `Syscall.checkCancel()` converts that to `error.Canceled`,
//! and the entire `request()` unwinds cleanly. `cancelDiscard()` blocks until
//! the worker finishes, so after `run()` returns the request is fully
//! concluded — success, failure, or canceled. No dangling threads or sockets.
//!
//! connect_budget_ms caps one request()'s connect phase (default 30 s:
//! generous for slow resolvers, tight enough that a dead gateway costs one
//! retry cycle, not minutes). 0 disables the budget (abort-only).

const std = @import("std");
const builtin = @import("builtin");

/// Wall-clock budget for the connect phase of one request(). The poll task
/// returns `.timeout` once this much time passes without `request()`
/// returning. 0 = no budget (abort-only).
pub var connect_budget_ms: i64 = 30_000;

/// What ended the race.
pub const Verdict = enum(u8) {
    /// request() completed on its own (inspect the error, if any, as a normal
    /// connect failure). The poll task was cancelled underneath it.
    done,
    /// The session's abort check tripped (ESC) and request() was canceled.
    aborted,
    /// connect_budget_ms elapsed without request() finishing; it was
    /// canceled.
    timeout,
};

/// Race state shared with the worker/poll tasks. `Io.Select` copies its
/// context BY VALUE into the task, so the poll task cannot hold a pointer back
/// into a stack struct unless it lives on the heap — hence the small
/// allocation. Everything inside is owned by `run()` (same thread that called
/// it), so plain (non-atomic) fields suffice except `verdict`, which the poll
/// task writes and `run()` reads after `cancelDiscard()` (a full barrier: the
/// worker/poll threads are joined before the read).
const Race = struct {
    /// Where the poll task records why it fired (valid only after the poll
    /// task was joined by cancelDiscard).
    poll_verdict: Verdict = .aborted,
    abort_check: *const fn (ctx: ?*anyopaque) bool,
    abort_ctx: ?*anyopaque,
    io: std.Io,
    budget_ms: i64,
};

/// Run `client.request(method, uri, options)` cancellably.
///
/// Returns the request result and what ended the race. `.done` → the result
/// is the real outcome (a connect error there is normal; retry as usual).
/// `.aborted`/`.timeout` → the result is always `error.Canceled`.
pub fn run(
    io: std.Io,
    client: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
    /// Reads the session abort flag (ESC). Called from the poll task only.
    abort_check: *const fn (ctx: ?*anyopaque) bool,
    abort_ctx: ?*anyopaque,
) struct { request: std.http.Client.RequestError!std.http.Client.Request, verdict: Verdict } {
    if (builtin.single_threaded) {
        // No worker threads exist: a synchronous call cannot be interrupted.
        return .{ .request = client.request(method, uri, options), .verdict = .done };
    }

    const race = std.heap.page_allocator.create(Race) catch {
        // Out of memory: degrade to the uncancellable path rather than fail.
        return .{ .request = client.request(method, uri, options), .verdict = .done };
    };
    race.* = .{
        .poll_verdict = .aborted,
        .abort_check = abort_check,
        .abort_ctx = abort_ctx,
        .io = io,
        .budget_ms = connect_budget_ms,
    };
    defer std.heap.page_allocator.destroy(race);

    // Two result slots: one per raced task. A zero-length buffer makes the
    // second task's putOne block forever when it wins the race behind the
    // first (the getter-channel fast path only exists while a getter is
    // actually parked in await).
    const U = union(enum) {
        req: std.http.Client.RequestError!std.http.Client.Request,
        poll: Verdict,
    };
    const Worker = struct {
        fn request(client_: *std.http.Client, method_: std.http.Method, uri_: std.Uri, options_: std.http.Client.RequestOptions) std.http.Client.RequestError!std.http.Client.Request {
            return client_.request(method_, uri_, options_);
        }
        fn poll(r: *Race, budget_ms: i64) Verdict {
            const start = std.Io.Timestamp.now(r.io, .real).nanoseconds;
            const budget_ns: ?i96 = if (budget_ms > 0) @as(i96, budget_ms) * std.time.ns_per_ms else null;
            while (true) {
                if (r.abort_check(r.abort_ctx)) {
                    r.poll_verdict = .aborted;
                    return .aborted;
                }
                if (budget_ns) |b| {
                    const elapsed = std.Io.Timestamp.now(r.io, .real).nanoseconds - start;
                    if (elapsed >= b) {
                        r.poll_verdict = .timeout;
                        return .timeout;
                    }
                }
                std.Io.sleep(r.io, std.Io.Duration.fromMilliseconds(50), .real) catch {
                    // Main-thread Io canceled our sleep (rare): treat as
                    // abort so the caller unwinds.
                    r.poll_verdict = .aborted;
                    return .aborted;
                };
            }
        }
    };

    var result_slots: [2]U = undefined;
    var sel: std.Io.Select(U) = .init(io, &result_slots);
    sel.async(.req, Worker.request, .{ client, method, uri, options });
    sel.async(.poll, Worker.poll, .{ race, race.budget_ms });

    while (sel.await()) |u| switch (u) {
        .req => |r| {
            // request() finished first; stop the (still-running) poll task.
            // Its join is our happens-before edge for race destruction, and
            // the deferred page_allocator.destroy(race) stays safe.
            sel.cancelDiscard();
            return .{ .request = r, .verdict = .done };
        },
        .poll => {
            // Abort tripped or budget elapsed: cancel the request task. The
            // blocked connect/send/recv syscall gets EINTR → error.Canceled,
            // request() unwinds (its own defer chain closes any socket it
            // managed to open), and cancelDiscard JOINS the worker — so by
            // the time we return here, nothing touches client/socket anymore.
            sel.cancelDiscard();
            return .{ .request = error.Canceled, .verdict = race.poll_verdict };
        },
    } else |_| {
        // The caller's own Io delivered a cancelation to THIS thread while it
        // waited in `sel.await` (RPC/gui shutdown paths). Tear everything
        // down and surface it as an abort so every caller's existing abort
        // handling kicks in.
        sel.cancelDiscard();
        return .{ .request = error.Canceled, .verdict = .aborted };
    }
}
