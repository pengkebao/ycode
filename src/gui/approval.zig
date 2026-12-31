//! Approval mode (spec §5.4): with the switch on, a tool that changes the
//! world (bash / write / edit / …) is held at `pre_tool_call` until the
//! user clicks Allow or Deny in the browser. Read-only tools never pause.
//!
//! This is the second user of the event bus's blocking path (hooks.json
//! was the first): the listener parks the tool's worker thread on a
//! condition variable — nothing in the agent loop changes.
//!
//!   approval_required  {callId, name, argsJson}   → SSE, the UI shows buttons
//!   approve(callId, allow)                        ← POST /api/approve
//!   returns null (allow) or "user denied" (deny) to the agent, which hands
//!   it to the model as the tool result.
//!
//! Turning the switch off releases every pending call (allow) so nothing
//! is left hanging.

const std = @import("std");
const events = @import("../core/events.zig");

/// Tools that never need approval: they only read.
const always_allowed = [_][]const u8{ "read", "grep", "ls", "find", "glob", "web_fetch", "web_search" };

pub fn needsApproval(name: []const u8) bool {
    for (always_allowed) |a| {
        if (std.mem.eql(u8, a, name)) return false;
    }
    return true;
}

pub const Pending = struct {
    call_id: []u8, // owned
    name: []u8, // owned
    args_json: []u8, // owned
    decided: std.atomic.Value(u8) = .init(0), // 0 = waiting, 1 = allow, 2 = deny
    wake: std.Io.Semaphore = .{},
};

pub const Gate = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    enabled: std.atomic.Value(bool) = .init(false),
    /// Optional stop-signal probe, read by the parking worker each poll:
    /// when it returns true (the session's abort flag is set — the stop
    /// button), a pending approval is released as DENIED so the turn can
    /// settle instead of hanging on a dialog nobody will click. The server
    /// wires it to the boot session's isAborted; tabs share the flag with
    /// the boot session's abort_check (same closure, same ctx).
    abort_check: ?*const fn (?*anyopaque) bool = null,
    abort_ctx: ?*anyopaque = null,
    mutex: std.Io.Mutex = .init,
    pending: std.ArrayListUnmanaged(*Pending) = .empty,
    /// Called with the JSON line to broadcast (the approval_required event).
    /// Set by the server to its hub sink.
    notify: ?*const fn (ctx: ?*anyopaque, line: []const u8) void = null,
    notify_ctx: ?*anyopaque = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io) Gate {
        return .{ .alloc = alloc, .io = io };
    }

    pub fn deinit(self: *Gate) void {
        for (self.pending.items) |p| freePending(self.alloc, p);
        self.pending.deinit(self.alloc);
    }

    pub fn listener(self: *Gate) events.Listener {
        return .{ .ctx = self, .onEvent = onEvent };
    }

    pub fn setEnabled(self: *Gate, on: bool) void {
        const was = self.enabled.load(.acquire);
        self.enabled.store(on, .release);
        if (was and !on) self.releaseAll(.allow);
    }

    pub fn isEnabled(self: *Gate) bool {
        return self.enabled.load(.acquire);
    }

    fn onEvent(ctx: *anyopaque, event: events.Event, bus_alloc: std.mem.Allocator) ?[]const u8 {
        const self: *Gate = @alignCast(@ptrCast(ctx));
        switch (event) {
            .pre_tool_call => |p| return self.preToolCall(p, bus_alloc),
            else => return null,
        }
    }

    fn preToolCall(self: *Gate, p: events.PreToolPayload, bus_alloc: std.mem.Allocator) ?[]const u8 {
        // Three passes reach pre_tool_call; only two are the Gate's business:
        //   hooks_only — hooks.json; never prompts.
        //   from_rule   — a permission rule said "ask": ALWAYS prompts.
        //   blanket     — the "审批" switch: prompts only while it is ON.
        if (p.hooks_only) return null;
        if (p.from_rule) {
            // falls through to the prompt below
        } else if (!self.enabled.load(.acquire)) return null;
        if (!needsApproval(p.name)) return null;

        const call_id = self.alloc.dupe(u8, p.call_id) catch return null;
        const name = self.alloc.dupe(u8, p.name) catch {
            self.alloc.free(call_id);
            return null;
        };
        const args = self.alloc.dupe(u8, p.args_json) catch {
            self.alloc.free(call_id);
            self.alloc.free(name);
            return null;
        };
        const item = self.alloc.create(Pending) catch {
            self.alloc.free(call_id);
            self.alloc.free(name);
            self.alloc.free(args);
            return null;
        };
        item.* = .{ .call_id = call_id, .name = name, .args_json = args };

        self.mutex.lock(self.io) catch return null;
        self.pending.append(self.alloc, item) catch {
            self.mutex.unlock(self.io);
            freePending(self.alloc, item);
            return null;
        };
        self.mutex.unlock(self.io);

        self.publish(item);

        // Park until the user decides, the switch is turned off, or the
        // session is aborted. A plain wait() would ignore the stop button:
        // the agent loop's abort checks only fire after tools return, so a
        // parked approval would hold the worker until the user noticed the
        // dialog and clicked Deny. Poll in short slices and re-check the
        // abort flag; a decided item wins over the abort (the user's click
        // is the final word).
        while (item.decided.load(.acquire) == 0) {
            item.wake.waitTimeout(self.io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            };
            if (item.decided.load(.acquire) != 0) break;
            if (self.abort_check) |f| {
                if (f(self.abort_ctx)) {
                    item.decided.store(2, .release); // aborted ⇒ denied
                    break;
                }
            }
        }
        const decision = item.decided.load(.acquire);

        // Remove from the pending list; the item is ours again.
        self.mutex.lock(self.io) catch {};
        for (self.pending.items, 0..) |x, i| {
            if (x == item) {
                _ = self.pending.orderedRemove(i);
                break;
            }
        }
        self.mutex.unlock(self.io);
        freePending(self.alloc, item);

        if (decision == 2) {
            return std.fmt.allocPrint(bus_alloc, "user denied the {s} tool call", .{p.name}) catch "user denied";
        }
        return null;
    }

    /// Record a decision for `call_id`. Returns false when no such pending call.
    pub fn decide(self: *Gate, call_id: []const u8, allow: bool) bool {
        self.mutex.lock(self.io) catch return false;
        defer self.mutex.unlock(self.io);
        for (self.pending.items) |p| {
            if (std.mem.eql(u8, p.call_id, call_id)) {
                p.decided.store(if (allow) 1 else 2, .release);
                p.wake.post(self.io);
                return true;
            }
        }
        return false;
    }

    pub const Release = enum { allow, deny };

    fn releaseAll(self: *Gate, mode: Release) void {
        self.mutex.lock(self.io) catch return;
        defer self.mutex.unlock(self.io);
        for (self.pending.items) |p| {
            p.decided.store(if (mode == .allow) 1 else 2, .release);
            p.wake.post(self.io);
        }
    }

    /// JSON line for the approval_required event.
    fn publish(self: *Gate, p: *Pending) void {
        const notify = self.notify orelse return;
        var esc_id: std.ArrayList(u8) = .empty;
        defer esc_id.deinit(self.alloc);
        var esc_name: std.ArrayList(u8) = .empty;
        defer esc_name.deinit(self.alloc);
        var esc_args: std.ArrayList(u8) = .empty;
        defer esc_args.deinit(self.alloc);
        self.jsonEscape(&esc_id, p.call_id) catch return;
        self.jsonEscape(&esc_name, p.name) catch return;
        self.jsonEscape(&esc_args, p.args_json) catch return;
        const line = std.fmt.allocPrint(
            self.alloc,
            "{{\"type\":\"approval_required\",\"callId\":\"{s}\",\"name\":\"{s}\",\"argsJson\":\"{s}\"}}",
            .{ esc_id.items, esc_name.items, esc_args.items },
        ) catch return;
        defer self.alloc.free(line);
        notify(self.notify_ctx, line);
    }

    pub fn pendingJson(self: *Gate, alloc: std.mem.Allocator) ![]u8 {
        self.mutex.lock(self.io) catch return error.LockFailed;
        defer self.mutex.unlock(self.io);
        var o: std.ArrayList(u8) = .empty;
        errdefer o.deinit(alloc);
        try o.appendSlice(alloc, "[");
        for (self.pending.items, 0..) |p, i| {
            if (i > 0) try o.append(alloc, ',');
            try o.print(alloc, "{{\"callId\":\"{s}\",\"name\":\"{s}\"}}", .{ p.call_id, p.name });
        }
        try o.appendSlice(alloc, "]");
        return o.toOwnedSlice(alloc);
    }

    fn freePending(alloc: std.mem.Allocator, p: *Pending) void {
        alloc.free(p.call_id);
        alloc.free(p.name);
        alloc.free(p.args_json);
        alloc.destroy(p);
    }

    fn jsonEscape(self: *Gate, o: *std.ArrayList(u8), s: []const u8) !void {
        const a = self.alloc;
        for (s) |c| switch (c) {
            '"' => try o.appendSlice(a, "\\\""),
            '\\' => try o.appendSlice(a, "\\\\"),
            '\n' => try o.appendSlice(a, "\\n"),
            '\r' => try o.appendSlice(a, "\\r"),
            '\t' => try o.appendSlice(a, "\\t"),
            else => {
                if (c < 0x20) {
                    try o.print(a, "\\u{x:0>4}", .{c});
                } else {
                    try o.append(a, c);
                }
            },
        };
    }
};
