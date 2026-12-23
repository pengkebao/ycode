//! Interactive approval for the TUI: a permission rule that says "ask" needs
//! a human, and a terminal has no browser buttons. This is the terminal's
//! answer to the GUI's approval Gate (src/gui/approval.zig) — same shape,
//! different front-end:
//!
//!   worker thread (execTool)          main thread (TUI run loop)
//!   ─────────────────────────         ──────────────────────────
//!   approve.request(name, args)  ──►  approve_pending seen on a poll tick
//!     parks on `wake`                  menu_mode = .approve, dialog painted
//!                                      user presses y / n / Esc
//!   ◄────────────────────────────  decide(allow) → wake.post()
//!   returns the decision
//!
//! The struct is shared between the two threads; `pending` is written by
//! the worker and read/cleared by the main thread, both under `mutex`.
//! `decided` is an atomic so the worker never reads a torn value.

const std = @import("std");

pub const Request = struct {
    name: []const u8, // owned by the Channel's allocator (freed on settle)
    args_json: []const u8, // owned
};

pub const Channel = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    /// Set by the worker right before it parks. The main loop's poll tick
    /// sees it and switches to the dialog.
    pending: ?Request = null,
    /// 0 = waiting, 1 = allow, 2 = deny.
    decided: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    wake: std.Io.Semaphore = .{},

    pub fn init(alloc: std.mem.Allocator, io: std.Io) Channel {
        return .{ .alloc = alloc, .io = io };
    }

    /// Worker side: publish the request, park until the main thread decides.
    /// Owns nothing on entry; the strings are copied. Returns true for allow.
    pub fn request(self: *Channel, name: []const u8, args_json: []const u8) bool {
        const n = self.alloc.dupe(u8, name) catch return true; // no memory → do not block the agent
        const a = self.alloc.dupe(u8, args_json) catch {
            self.alloc.free(n);
            return true;
        };
        self.mutex.lock(self.io) catch {
            self.alloc.free(n);
            self.alloc.free(a);
            return true;
        };
        self.pending = .{ .name = n, .args_json = a };
        self.decided.store(0, .release);
        self.mutex.unlock(self.io);

        while (self.decided.load(.acquire) == 0) {
            self.wake.wait(self.io) catch break;
        }
        const d = self.decided.load(.acquire);
        return d != 2;
    }

    /// Main thread: the pending request to show, if any (borrowed; do not free).
    pub fn peek(self: *Channel) ?Request {
        self.mutex.lock(self.io) catch return null;
        defer self.mutex.unlock(self.io);
        return self.pending;
    }

    /// Main thread: record the decision, wake the worker, drop the request.
    pub fn decide(self: *Channel, allow: bool) void {
        self.mutex.lock(self.io) catch return;
        if (self.pending) |p| {
            self.alloc.free(p.name);
            self.alloc.free(p.args_json);
            self.pending = null;
        }
        self.mutex.unlock(self.io);
        self.decided.store(if (allow) 1 else 2, .release);
        self.wake.post(self.io);
    }

    /// Shutdown: release anything still parked (deny) so no worker hangs.
    pub fn releaseAll(self: *Channel) void {
        if (self.peek() != null) self.decide(false);
    }
};

test "channel: request parks until decide(allow)" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var ch = Channel.init(std.testing.allocator, io);
    const Worker = struct {
        fn run(c: *Channel, out: *bool) void {
            out.* = c.request("bash", "{\"command\":\"ls\"}");
        }
    };
    var got: bool = false;
    const t = std.Thread.spawn(.{}, Worker.run, .{ &ch, &got }) catch return error.SkipZigTest;
    // wait for the request to be published
    var spins: usize = 0;
    while (ch.peek() == null and spins < 10000) : (spins += 1) std.Io.sleep(io, .fromMilliseconds(1), .real) catch {};
    try std.testing.expect(ch.peek() != null);
    try std.testing.expectEqualStrings("bash", ch.peek().?.name);
    ch.decide(true);
    t.join();
    try std.testing.expect(got);
    try std.testing.expect(ch.peek() == null);
}

test "channel: deny and releaseAll" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var ch = Channel.init(std.testing.allocator, io);
    var got: bool = true;
    const Worker = struct {
        fn run(c: *Channel, out: *bool) void {
            out.* = c.request("edit", "{}");
        }
    };
    const t = std.Thread.spawn(.{}, Worker.run, .{ &ch, &got }) catch return error.SkipZigTest;
    var spins: usize = 0;
    while (ch.peek() == null and spins < 10000) : (spins += 1) std.Io.sleep(io, .fromMilliseconds(1), .real) catch {};
    ch.decide(false);
    t.join();
    try std.testing.expect(!got);
}
