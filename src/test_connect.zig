//! connect_guard regression tests (the "ESC cannot abort a black-holed
//! connect" fix). Uses 10.255.255.1 (TEST-NET-3, not routable) as the SYN
//! black hole — no network needed: the packets are dropped either way.
//! Hermetic: asserts elapsed time + verdict, never connectivity.

const std = @import("std");
const connect_guard = @import("ai/connect_guard.zig");

var g_abort = std.atomic.Value(bool).init(false);

const Shim = struct {
    pub fn abortCheckPub(_: ?*anyopaque) bool {
        return g_abort.load(.acquire);
    }
};

test "abort interrupts a black-holed connect within seconds" {
    g_abort.store(false, .release);
    defer g_abort.store(false, .release);
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();

    const uri = std.Uri.parse("http://10.255.255.1:9999/v1/chat") catch unreachable;

    // Simulate the user pressing ESC 800 ms into the hang.
    const Killer = struct {
        fn kill(io_: std.Io) void {
            std.Io.sleep(io_, std.Io.Duration.fromMilliseconds(800), .real) catch {};
            g_abort.store(true, .release);
        }
    };
    var killer = io.async(Killer.kill, .{io});
    defer killer.cancel(io);

    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    const cg = connect_guard.run(
        io,
        &client,
        .POST,
        uri,
        .{ .headers = .{}, .keep_alive = false },
        Shim.abortCheckPub,
        null,
    );
    const elapsed_ms = @divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds - t0, std.time.ns_per_ms);

    _ = cg.request catch {};
    try std.testing.expectEqual(connect_guard.Verdict.aborted, cg.verdict);
    // The whole point: well under the ~75 s system connect timeout.
    try std.testing.expect(elapsed_ms < 5000);
}

test "connect budget timeout fires on a black hole" {
    g_abort.store(false, .release);
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();

    const old = connect_guard.connect_budget_ms;
    connect_guard.connect_budget_ms = 1500;
    defer connect_guard.connect_budget_ms = old;

    const uri = std.Uri.parse("http://10.255.255.1:9999/v1/chat") catch unreachable;

    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    const cg = connect_guard.run(
        io,
        &client,
        .POST,
        uri,
        .{ .headers = .{}, .keep_alive = false },
        Shim.abortCheckPub,
        null,
    );
    const elapsed_ms = @divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds - t0, std.time.ns_per_ms);

    _ = cg.request catch {};
    try std.testing.expectEqual(connect_guard.Verdict.timeout, cg.verdict);
    try std.testing.expect(elapsed_ms < 6000);
}

test "a fast connection failure passes through as .done" {
    g_abort.store(false, .release);
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();

    // Routable, refused instantly: the normal error path must still work.
    const uri = std.Uri.parse("http://127.0.0.1:1/x") catch unreachable;

    const cg = connect_guard.run(
        io,
        &client,
        .POST,
        uri,
        .{ .headers = .{}, .keep_alive = false },
        Shim.abortCheckPub,
        null,
    );
    const is_err = if (cg.request) |_| false else |_| true;
    try std.testing.expect(is_err);
    try std.testing.expectEqual(connect_guard.Verdict.done, cg.verdict);
}
