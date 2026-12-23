//! Internal event bus (Phase I3) — the single mount point shared by the
//! hooks engine (I2), built-in extension modules (I4) and future features.
//!
//! Semantics mirror the tool-execution flow of pi's extension runner:
//! listeners are synchronous; `pre_tool_call` listeners may BLOCK the call
//! by returning a reason (fed back to the model as an error result);
//! every other event is observe-only. Listeners run on the caller's thread
//! — for tools that means the per-tool worker thread, so listeners must be
//! thread-safe (the hooks engine just spawns short-lived subprocesses).

const std = @import("std");

pub const PreToolPayload = struct {
    name: []const u8,
    args_json: []const u8,
    /// The agent's tool-call id (pi toolCallId). Lets a blocking listener
    /// (the GUI's approval gate) correlate its decision with this call.
    /// Empty for callers that have none.
    call_id: []const u8 = "",
    /// True when a permission RULE decided "ask" (as opposed to the GUI's
    /// blanket approval switch). A rule's ask must prompt regardless of the
    /// approval switch — the two used to share one gate, so with the switch
    /// off a rule's ask silently ran, and with it on everything prompted.
    from_rule: bool = false,
    /// True for the hooks pass emitted BEFORE the permission rules; the GUI
    /// approval Gate ignores it.
    hooks_only: bool = false,
    /// True for the blanket "approval switch" pass emitted AFTER the rules;
    /// the Gate prompts on it only while its switch is ON.
    blanket: bool = false,
};

pub const PostToolPayload = struct {
    name: []const u8,
    args_json: []const u8,
    result: []const u8,
    is_error: bool,
    duration_ms: u64,
};

pub const TurnStartPayload = struct {
    /// 0-based turn index within the agent run (pi turnIndex).
    index: u32,
};

pub const TurnEndPayload = struct {
    index: u32,
    /// "completed" | "aborted" | "error" (pi AgentActivityOutcome).
    outcome: []const u8,
};

pub const AgentEndPayload = struct {
    /// "completed" | "aborted" | "error" (pi AgentActivityOutcome).
    outcome: []const u8,
};

pub const MessagePayload = struct {
    /// "assistant" (message events currently only fire for assistant turns).
    role: []const u8,
};

pub const BeforeAgentStartPayload = struct {
    /// The raw user prompt text (pi prompt; after template expansion).
    prompt: []const u8,
};

pub const UserBashPayload = struct {
    command: []const u8,
    /// `!!cmd` (excluded from the LLM context).
    exclude_from_context: bool,
    cwd: []const u8,
};

pub const BeforeCompactPayload = struct {
    /// "manual" | "threshold" | "overflow" (pi reason values).
    reason: []const u8,
};

pub const Event = union(enum) {
    session_start,
    pre_tool_call: PreToolPayload,
    post_tool_call: PostToolPayload,
    /// User submitted a prompt (text; hook scripts receive it on stdin).
    input: []const u8,
    compaction,
    // ---- Q3F: pi extension lifecycle events (observe-only unless noted) ----
    turn_start: TurnStartPayload,
    turn_end: TurnEndPayload,
    agent_start,
    agent_end: AgentEndPayload,
    message_start: MessagePayload,
    message_end: MessagePayload,
    /// A run is about to start from a user prompt. BLOCKING: a handler may
    /// return a system-prompt override (JSON: {"systemPrompt":"..."}) which
    /// replaces the turn's system prompt (pi BeforeAgentStartEventResult
    /// systemPrompt; ycode implements the systemPrompt part only — custom
    /// message drafts are a pi SessionManager concept).
    before_agent_start: BeforeAgentStartPayload,
    /// The user ran `!cmd` / `!!cmd` locally. BLOCKING: returning a reason
    /// (plain text or JSON {"block":true,"reason":...}) prevents execution.
    user_bash: UserBashPayload,
    /// Compaction is about to run. BLOCKING: a handler returning
    /// {"cancel":true} (optionally "reason") cancels it (pi
    /// SessionBeforeCompactResult.cancel).
    before_compact: BeforeCompactPayload,
};

pub const Listener = struct {
    ctx: *anyopaque,
    /// Return a block reason for `pre_tool_call` (caller frees with
    /// `bus_alloc`); null = allow / observe-only for other events.
    onEvent: *const fn (ctx: *anyopaque, event: Event, bus_alloc: std.mem.Allocator) ?[]const u8,
};

pub const Bus = struct {
    alloc: std.mem.Allocator,
    listeners: std.ArrayListUnmanaged(Listener) = .empty,

    pub fn init(alloc: std.mem.Allocator) Bus {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Bus) void {
        self.listeners.deinit(self.alloc);
    }

    pub fn add(self: *Bus, listener: Listener) !void {
        try self.listeners.append(self.alloc, listener);
    }

    /// Remove the first listener with the given ctx pointer (used by
    /// /reload to swap out a stale extension listener). Returns true if a
    /// listener was removed.
    pub fn remove(self: *Bus, ctx: *anyopaque) bool {
        for (self.listeners.items, 0..) |l, i| {
            if (l.ctx == ctx) {
                _ = self.listeners.swapRemove(i);
                return true;
            }
        }
        return false;
    }

    /// Emit an observe-only event (return value is always null).
    pub fn emit(self: *Bus, event: Event) void {
        _ = self.emitBlocking(event);
    }

    /// Emit a blocking-capable event: the first listener returning a reason
    /// blocks (later listeners are skipped, pi's first-error-wins flow).
    /// Returns the reason (allocated with `self.alloc`) or null when every
    /// listener allowed the event. Caller frees the reason.
    pub fn emitBlocking(self: *Bus, event: Event) ?[]const u8 {
        // Extension payloads for the new lifecycle events must reach ALL
        // listeners (observe + act); `emitBlocking` short-circuits after the
        // first non-null return, which for `before_agent_start` means the
        // system-prompt override. That is exactly pi's first-wins semantics,
        // so no special handling is needed here.
        for (self.listeners.items) |l| {
            if (l.onEvent(l.ctx, event, self.alloc)) |reason| {
                return reason;
            }
        }
        return null;
    }
};

/// Global handle (single-process; mirrors mcp.Manager.setGlobal).
var g: ?*Bus = null;

pub fn setGlobal(bus: ?*Bus) void {
    g = bus;
}

pub fn getGlobal() ?*Bus {
    return g;
}

// ---- tests ----

const testing = std.testing;

const TestCtx = struct {
    saw: usize = 0,
    block_on: ?[]const u8 = null,
};

fn testListener(ctx: *anyopaque, event: Event, bus_alloc: std.mem.Allocator) ?[]const u8 {
    const c: *TestCtx = @ptrCast(@alignCast(ctx));
    c.saw += 1;
    if (c.block_on) |b| {
        switch (event) {
            .pre_tool_call => |p| {
                if (std.mem.eql(u8, p.name, b)) {
                    return std.fmt.allocPrint(bus_alloc, "no {s} allowed", .{p.name}) catch null;
                }
            },
            else => {},
        }
    }
    return null;
}

test "bus dispatches and blocks" {
    const alloc = testing.allocator;
    var bus = Bus.init(alloc);
    defer bus.deinit();
    var ctx = TestCtx{ .block_on = "rm" };
    try bus.add(.{ .ctx = &ctx, .onEvent = testListener });

    bus.emit(.session_start);
    bus.emit(.{ .input = "hi" });
    try testing.expectEqual(@as(usize, 2), ctx.saw);

    // allow path
    const r1 = bus.emitBlocking(.{ .pre_tool_call = .{ .name = "read", .args_json = "{}" } });
    try testing.expect(r1 == null);
    // block path
    const r2 = bus.emitBlocking(.{ .pre_tool_call = .{ .name = "rm", .args_json = "{}" } });
    try testing.expect(r2 != null);
    alloc.free(r2.?);
    try testing.expectEqual(@as(usize, 4), ctx.saw);
}
