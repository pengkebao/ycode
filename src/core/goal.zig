//! Native /goal — a completion condition the session keeps working toward
//! (Claude Code /goal, pi-code goal.ts subset, ycode-native).
//!
//! Loop: `/goal <condition>` sets the goal and kicks off a turn whose
//! directive is the condition itself. After EVERY turn, an evaluator (the
//! session model, one non-tool completion) reads the transcript and rules
//! the condition met / not-met / impossible:
//!   - not-met → the reason becomes the next turn's guidance (auto-continue)
//!   - met → goal cleared with a summary
//!   - impossible → goal cleared with the explanation
//!   - evaluator error → goal stays set, loop pauses until the next prompt
//!   - 4 consecutive not-met verdicts on tool-less turns pause the loop
//!     (stalled-work guard, Claude's block-cap semantics)
//! The goal persists as a session custom entry ("goal") and is restored on
//! resume; evaluation is skipped for turns the user aborted or that errored.
//!
//! The pure half (constants, prompts, verdict parsing) lives here; the
//! lifecycle wiring (TUI submit path, RPC prompt path) calls `evaluate`.

const std = @import("std");
const msgmod = @import("message.zig");

pub const GOAL_ENTRY = "goal";
/// Claude caps a goal condition at 4,000 characters.
pub const CONDITION_MAX_CHARS = 4000;
/// Consecutive not-met verdicts on tool-less turns before the loop pauses.
pub const BLOCK_CAP = 4;
/// Transcript budget for the evaluator: half a 200k window, ~4 chars/token.
pub const TRANSCRIPT_BUDGET_CHARS = 100_000;
pub const BLOCK_MAX_CHARS = 4_000;
/// One evaluator completion, non-streaming semantics via the stream shim.
const EVAL_MAX_TOKENS = 1024;

pub const ClearAction = enum { set, show, clear, invalid };

pub fn classifyCommand(arg: []const u8) ClearAction {
    const t = std.mem.trim(u8, arg, " \t");
    if (t.len == 0) return .show;
    const aliases = [_][]const u8{ "clear", "stop", "off", "reset", "none", "cancel" };
    for (aliases) |a| {
        if (std.ascii.eqlIgnoreCase(t, a)) return .clear;
    }
    if (t.len > CONDITION_MAX_CHARS) return .invalid;
    return .set;
}

pub const Goal = struct {
    condition: []u8,
    /// Turns auto-continued toward the goal since it was set.
    turns: u32 = 0,
    /// Wall-clock start (ss.nowMs), for the status line.
    started_ms: i64 = 0,
    /// Consecutive not-met verdicts on turns that used no tools (stall cap).
    stalled: u32 = 0,
    /// Loop paused (stall cap / evaluator error): next user prompt resumes.
    paused: bool = false,

    pub fn deinit(self: *Goal, alloc: std.mem.Allocator) void {
        alloc.free(self.condition);
    }

    pub fn toJson(self: *const Goal, alloc: std.mem.Allocator) ![]u8 {
        const cond_json = std.json.Stringify.valueAlloc(alloc, self.condition, .{}) catch return error.OutOfMemory;
        defer alloc.free(cond_json);
        return std.fmt.allocPrint(alloc,
            \\{{"condition":{s},"turns":{d},"startedMs":{d},"paused":{}}}
        , .{ cond_json, self.turns, self.started_ms, self.paused });
    }

    pub fn fromJson(alloc: std.mem.Allocator, data: []const u8) ?Goal {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return null;
        defer parsed.deinit();
        const o = switch (parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const cond = switch (o.get("condition") orelse return null) {
            .string => |s| s,
            else => return null,
        };
        return .{
            .condition = alloc.dupe(u8, cond) catch return null,
            .turns = if (o.get("turns")) |v| switch (v) {
                .integer => |n| @intCast(@max(0, n)),
                else => 0,
            } else 0,
            .started_ms = if (o.get("startedMs")) |v| switch (v) {
                .integer => |n| n,
                else => 0,
            } else 0,
            .paused = if (o.get("paused")) |v| switch (v) {
                .bool => |b| b,
                else => false,
            } else false,
        };
    }
};

/// The directive a set goal starts its first turn with (pi kickoffPrompt).
pub fn kickoffPrompt(alloc: std.mem.Allocator, condition: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "A session-scoped stop hook is now active with condition: \"{s}\". Briefly acknowledge the goal, then immediately start (or continue) working toward it: treat the condition itself as your directive and do not pause to ask the user what to do. The hook will block stopping until the condition holds. It auto-clears once the condition is met, so do not tell the user to run `/goal clear` after success; that is only for clearing a goal early.", .{condition});
}

/// Guidance prepended to the next auto-continued turn when the verdict is
/// not-met (pi: the reason becomes the next turn's guidance).
pub fn continuePrompt(alloc: std.mem.Allocator, verdict_reason: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "The session goal is NOT yet met. Evaluator: {s}\nContinue working toward the goal now. Do not ask the user what to do.", .{verdict_reason});
}

const EVALUATOR_SYSTEM =
    "You are evaluating a stop-condition hook for a coding agent session. Read the conversation transcript carefully, then judge whether the user-provided condition is satisfied. " ++
    "Your response must be a JSON object with one of these shapes: " ++
    "{\"ok\": true, \"reason\": \"<quote evidence from the transcript that satisfies the condition>\"} or " ++
    "{\"ok\": false, \"reason\": \"<quote what is missing or what blocks the condition>\"} or " ++
    "{\"ok\": false, \"impossible\": true, \"reason\": \"<explain why the condition can never be satisfied>\"}. " ++
    "Always include a \"reason\" field, quoting specific text from the transcript whenever possible. If the transcript does not contain clear evidence that the condition is satisfied, return {\"ok\": false, \"reason\": \"insufficient evidence in transcript\"}. " ++
    "Only use the impossible shape when the condition is genuinely unachievable in this session. When in doubt, return {\"ok\": false} without impossible. " ++
    "Output the JSON object only, with no text before or after it and no code fence.";

pub const Verdict = struct {
    ok: bool,
    reason: []u8, // owned by the caller's allocator (arena)
    impossible: bool,
};

/// Parse the evaluator's reply: JSON object (tolerating fences), or a
/// yes/no prose lead; null when neither (caller treats it as an error).
pub fn parseVerdict(alloc: std.mem.Allocator, text: []const u8) ?Verdict {
    const start = std.mem.indexOfScalar(u8, text, '{') orelse return proseVerdict(alloc, text);
    const end = std.mem.lastIndexOfScalar(u8, text, '}') orelse return proseVerdict(alloc, text);
    if (end <= start) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, text[start .. end + 1], .{}) catch
        return proseVerdict(alloc, text);
    defer parsed.deinit();
    const o = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const ok = switch (o.get("ok") orelse return null) {
        .bool => |b| b,
        else => return null,
    };
    const reason: []const u8 = if (o.get("reason")) |v| switch (v) {
        .string => |s| s,
        else => "",
    } else "";
    const impossible = !ok and (if (o.get("impossible")) |v| switch (v) {
        .bool => |b| b,
        else => false,
    } else false);
    return .{
        .ok = ok,
        .reason = alloc.dupe(u8, reason) catch return null,
        .impossible = impossible,
    };
}

fn proseVerdict(alloc: std.mem.Allocator, text: []const u8) ?Verdict {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.startsWithIgnoreCase(t, "yes")) return .{ .ok = true, .reason = alloc.dupe(u8, t) catch return null, .impossible = false };
    if (std.ascii.startsWithIgnoreCase(t, "no")) return .{ .ok = false, .reason = alloc.dupe(u8, t) catch return null, .impossible = false };
    return null;
}

/// Render the transcript for the evaluator: per-message text blocks (newest
/// first budget walk, pi renderTranscript). Messages are the session's
/// context; thinking blocks and tool noise are skipped — the condition must
/// be provable from output.
pub fn renderTranscript(alloc: std.mem.Allocator, messages: []const msgmod.Message, budget: usize) []u8 {
    var blocks = std.array_list.Managed([]const u8).init(alloc);
    defer blocks.deinit();
    for (messages) |*m| {
        var buf = std.array_list.Managed(u8).init(alloc);
        switch (m.role) {
            .user => {
                buf.appendSlice("User: ") catch {};
                appendTextBlocks(&buf, m);
            },
            .assistant => {
                buf.appendSlice("Assistant: ") catch {};
                appendTextBlocks(&buf, m);
                // Tool calls appear as names only (evidence lives in results).
                for (m.blocks.items) |b| switch (b) {
                    .tool_call => |tc| {
                        buf.appendSlice(" [called ") catch {};
                        buf.appendSlice(tc.name) catch {};
                        buf.appendSlice("]") catch {};
                    },
                    else => {},
                };
            },
            .tool => {
                buf.appendSlice("Tool result: ") catch {};
                appendTextBlocks(&buf, m);
            },
            else => {
                buf.deinit();
                continue;
            },
        }
        const rendered = buf.toOwnedSlice() catch continue;
        const cut = if (rendered.len > BLOCK_MAX_CHARS)
            rendered[0..BLOCK_MAX_CHARS]
        else
            rendered;
        blocks.append(cut) catch {};
    }
    // Newest-first budget walk.
    var kept = std.array_list.Managed([]const u8).init(alloc);
    defer kept.deinit();
    var used: usize = 0;
    var i = blocks.items.len;
    while (i > 0) {
        i -= 1;
        const b = blocks.items[i];
        const cost = b.len + 2;
        if (used + cost > budget) break;
        kept.append(b) catch {};
        used += cost;
    }
    var out = std.array_list.Managed(u8).init(alloc);
    var j = kept.items.len;
    while (j > 0) {
        j -= 1;
        out.appendSlice(kept.items[j]) catch {};
        if (j > 0) out.appendSlice("\n\n") catch {};
    }
    return out.toOwnedSlice() catch "";
}

fn appendTextBlocks(buf: *std.array_list.Managed(u8), m: *const msgmod.Message) void {
    for (m.blocks.items) |b| switch (b) {
        .text => |t| {
            buf.appendSlice(t) catch {};
            buf.appendSlice(" ") catch {};
        },
        else => {},
    };
}

/// One evaluator wire message: role + one text block (the caller wraps in
/// the provider's ChatMessage shape — goal.zig stays free of AI imports so
/// the pure half stays unit-testable).
pub const EvalMessage = struct {
    role: msgmod.Role,
    text: []const u8,
};

/// The evaluator turns (system instructions + transcript question).
pub fn buildEvaluatorMessages(alloc: std.mem.Allocator, transcript: []const u8, condition: []const u8) ![]EvalMessage {
    var out = std.array_list.Managed(EvalMessage).init(alloc);
    try out.append(.{ .role = .system, .text = EVALUATOR_SYSTEM });
    try out.append(.{ .role = .user, .text = try std.fmt.allocPrint(alloc, "<transcript>\n{s}\n</transcript>\n\nBased on the conversation transcript above, has the following stopping condition been satisfied? Answer based on transcript evidence only.\nCondition: {s}", .{ transcript, condition }) });
    return out.toOwnedSlice();
}

// ---- tests -----------------------------------------------------------------

test "classifyCommand" {
    try std.testing.expectEqual(ClearAction.set, classifyCommand("all tests pass"));
    try std.testing.expectEqual(ClearAction.show, classifyCommand(""));
    try std.testing.expectEqual(ClearAction.show, classifyCommand("   "));
    try std.testing.expectEqual(ClearAction.clear, classifyCommand("clear"));
    try std.testing.expectEqual(ClearAction.clear, classifyCommand("STOP"));
    var long_buf: [4001]u8 = undefined;
    @memset(&long_buf, 'x');
    try std.testing.expectEqual(ClearAction.invalid, classifyCommand(&long_buf));
}

test "parseVerdict: JSON shapes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const v1 = parseVerdict(a, "{\"ok\":true,\"reason\":\"tests pass\"}").?;
    try std.testing.expect(v1.ok);
    try std.testing.expectEqualStrings("tests pass", v1.reason);
    try std.testing.expect(!v1.impossible);

    const v2 = parseVerdict(a, "```json\n{\"ok\":false,\"impossible\":true,\"reason\":\"no compiler\"}\n```").?;
    try std.testing.expect(!v2.ok);
    try std.testing.expect(v2.impossible);

    const v3 = parseVerdict(a, "Yes, the build succeeded.").?;
    try std.testing.expect(v3.ok);

    const v4 = parseVerdict(a, "{\"reason\":\"missing ok\"}");
    try std.testing.expect(v4 == null);
}

test "renderTranscript: budget walk keeps newest" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var msgs = std.array_list.Managed(msgmod.Message).init(a);
    const mk = struct {
        fn user(al: std.mem.Allocator, text: []const u8) !msgmod.Message {
            var m = msgmod.Message.init(al);
            m.role = .user;
            try m.blocks.append(.{ .text = text });
            return m;
        }
    };
    try msgs.append(try mk.user(a, "old message that should be dropped"));
    try msgs.append(try mk.user(a, "recent message"));
    try msgs.append(try mk.user(a, "newest message"));

    // Budget sized so only the two newest blocks fit (each block ~30-45
    // bytes + 2 separator).
    const t = renderTranscript(a, msgs.items, 70);
    try std.testing.expect(std.mem.indexOf(u8, t, "newest message") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "recent message") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, "old message") == null);
}

test "goal json roundtrip" {
    const alloc = std.testing.allocator;
    var g = Goal{ .condition = try alloc.dupe(u8, "tests pass"), .turns = 3, .started_ms = 12345, .paused = true };
    defer g.deinit(alloc);
    const j = try g.toJson(alloc);
    defer alloc.free(j);
    var g2 = Goal.fromJson(alloc, j).?;
    defer g2.deinit(alloc);
    try std.testing.expectEqualStrings("tests pass", g2.condition);
    try std.testing.expectEqual(@as(u32, 3), g2.turns);
    try std.testing.expectEqual(@as(i64, 12345), g2.started_ms);
    try std.testing.expect(g2.paused);
}
