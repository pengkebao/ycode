const std = @import("std");
const tui = @import("src/ui/tui.zig");
const agent = @import("src/core/agent.zig");
const config = @import("src/core/config.zig");
const tools = @import("src/tools/registry.zig");
const aiprovider = @import("src/ai/provider.zig");

test "pending queue rows render (steering + follow-up labels)" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();
    var t = tui.TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    defer t.deinit();
    t.working = true;

    session.queueSteering("STEER-XYZ");
    session.queueFollowUp("FOLLOW-XYZ");
    try std.testing.expectEqual(@as(usize, 2), t.session.queuedPeekLen());

    var frame: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (frame.items) |l| alloc.free(l);
        frame.deinit(alloc);
    }
    t.renderLiveQueue(&frame);
    try std.testing.expectEqual(@as(usize, 2), frame.items.len);
    try std.testing.expect(std.mem.indexOf(u8, frame.items[0], "Steering: STEER-XYZ") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame.items[1], "Follow-up: FOLLOW-XYZ") != null);
}

test "restoreQueued joins steering+follow-up into the editor" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();
    var t = tui.TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    defer t.deinit();

    session.queueSteering("AAA");
    session.queueFollowUp("BBB");
    t.editor.setText("current text") catch {};
    const text = t.session.restoreQueued() orelse return error.ExpectedSome;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("AAA\n\nBBB", text);
    try std.testing.expectEqual(@as(usize, 0), t.session.queuedPeekLen());
    // empty queues → null
    try std.testing.expect(t.session.restoreQueued() == null);
}

// ---- P1/P2 recovery helpers (empty-retry backoff, isRecoverableLength,
//      all-thinking detection) -------------------------------------------

fn makeSession(alloc: std.mem.Allocator, io: std.Io, model: *config.Config.Model) !agent.Session {
    const provider = try aiprovider.buildFromModel(alloc, io, model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    return agent.Session.init(alloc, io, model, &registry, provider, "test");
}

test "emptyRetryDelayMs is exponential 1s,2s,4s" {
    try std.testing.expectEqual(@as(i64, 1000), agent.Session.emptyRetryDelayMs(1));
    try std.testing.expectEqual(@as(i64, 2000), agent.Session.emptyRetryDelayMs(2));
    try std.testing.expectEqual(@as(i64, 4000), agent.Session.emptyRetryDelayMs(3));
    // attempt 0 is clamped to 1 (never negative exponent)
    try std.testing.expectEqual(@as(i64, 1000), agent.Session.emptyRetryDelayMs(0));
}

test "transportRetryDelayMs is exponential 2s,4s,8s (pi baseDelayMs=2000)" {
    try std.testing.expectEqual(@as(i64, 2000), agent.Session.transportRetryDelayMs(1));
    try std.testing.expectEqual(@as(i64, 4000), agent.Session.transportRetryDelayMs(2));
    try std.testing.expectEqual(@as(i64, 8000), agent.Session.transportRetryDelayMs(3));
    try std.testing.expectEqual(@as(i64, 2000), agent.Session.transportRetryDelayMs(0));
}

test "isRetryableTransportError allowlists transient failures only" {
    // transport-level failures get the second (agent-layer) retry budget.
    // HttpError is judged by the message text (retry_policy): a 5xx /
    // overload body retries, a quota body does not.
    try std.testing.expect(agent.Session.isRetryableTransportError(error.HttpError, "500 Internal Server Error"));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.HttpError, "503 service overloaded"));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.HttpError, "429 quota exceeded, plan limit reached"));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.ConnectionRefused, ""));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.ConnectionResetByPeer, ""));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.EndOfStream, ""));
    try std.testing.expect(agent.Session.isRetryableTransportError(error.TimedOut, ""));
    // deterministic / user-caused errors fail fast (no retry)
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.Aborted, ""));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.OutOfMemory, ""));
    try std.testing.expect(!agent.Session.isRetryableTransportError(error.EmptyResponse, ""));
}

test "blocksAreAllThinking detects thinking-only rounds" {
    const msg = @import("src/core/message.zig");
    const alloc = std.heap.page_allocator;
    const only = [_]msg.ContentBlock{.{ .thinking = "hmm" }};
    try std.testing.expect(msg.blocksAreAllThinking(&only));

    const mixed = [_]msg.ContentBlock{
        .{ .thinking = "hmm" },
        .{ .text = "answer" },
    };
    try std.testing.expect(!msg.blocksAreAllThinking(&mixed));

    const empty = [_]msg.ContentBlock{};
    try std.testing.expect(!msg.blocksAreAllThinking(&empty));

    const tid = try alloc.dupe(u8, "t1");
    defer alloc.free(tid);
    const tname = try alloc.dupe(u8, "bash");
    defer alloc.free(tname);
    const targs = try alloc.dupe(u8, "{}");
    defer alloc.free(targs);
    const tool = [_]msg.ContentBlock{.{ .tool_call = .{ .id = tid, .name = tname, .arguments = targs } }};
    try std.testing.expect(!msg.blocksAreAllThinking(&tool));
}

test "isRecoverableLength matches pi overflow heuristic" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
        .max_tokens = 1000,
    };
    var session = try makeSession(alloc, io, &model);
    defer session.deinit();

    const ai = @import("src/ai/openai.zig");

    // finish != length → not recoverable
    session.stream_finish = .stop;
    session.stream_usage = .{ .output = 10 };
    try std.testing.expect(!session.isRecoverableLength());

    // finish == length, output < max_tokens → recoverable
    session.stream_finish = .length;
    session.stream_usage = .{ .output = 10 };
    try std.testing.expect(session.isRecoverableLength());

    // recoverable only once (flag set)
    session.length_recovered = true;
    try std.testing.expect(!session.isRecoverableLength());

    // output reached max_tokens → NOT recoverable (model used its full budget)
    session.length_recovered = false;
    session.stream_usage = .{ .output = 1000 };
    try std.testing.expect(!session.isRecoverableLength());

    // no usage → treated as 0 output → recoverable under length
    session.stream_usage = null;
    try std.testing.expect(session.isRecoverableLength());
    _ = ai.FinishReason.stop; // keep import referenced
}

test "pending rows wrap long text and budget counts the same wraps" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();
    var t = tui.TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    defer t.deinit();
    t.working = true;
    t.width = 40;

    // A long steering message that must wrap at width 40 (label "Steering: "
    // is 10 cols, so the text wraps at 30).
    const long = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda";
    session.queueSteering(long);

    // The render must produce MORE than one row (it used to be one, clipped).
    var frame: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (frame.items) |l| alloc.free(l);
        frame.deinit(alloc);
    }
    t.renderLiveQueue(&frame);
    try std.testing.expect(frame.items.len > 1);
    // First row carries the label; continuation rows align under the text.
    try std.testing.expect(std.mem.indexOf(u8, frame.items[0], "Steering: alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame.items[1], "Steering:") == null);
    // The whole message survived the wrap (nothing clipped).
    var all: std.ArrayListUnmanaged(u8) = .empty;
    defer all.deinit(alloc);
    for (frame.items) |r| all.appendSlice(alloc, r) catch unreachable;
    try std.testing.expect(std.mem.indexOf(u8, all.items, "lambda") != null);

    // The layout budget matches the rendered row count exactly.
    try std.testing.expectEqual(frame.items.len, session.queuedPeekRows(40));

    // A multi-line message keeps its explicit newlines (fresh session).
    var model2: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    var registry2 = tools.Registry.init(alloc);
    try tools.registerAll(&registry2);
    // Session owns its provider (frees it in deinit) — never share one.
    const provider2 = try aiprovider.buildFromModel(alloc, io, &model2);
    var session2 = try agent.Session.init(alloc, io, &model2, &registry2, provider2, "test");
    defer session2.deinit();
    var t2 = tui.TUI.init(io, alloc, &session2, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    defer t2.deinit();
    t2.working = true;
    t2.width = 40;
    session2.queueSteering("line one\nline two");
    var frame2: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (frame2.items) |l| alloc.free(l);
        frame2.deinit(alloc);
    }
    t2.renderLiveQueue(&frame2);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items[0], "Steering: line one") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2.items[1], "line two") != null);
}

test "steering drain: queued message emits steering_injected at injection, not queue time" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();

    // Queueing alone must NOT surface a turn event (no orphan transcript
    // blocks for messages that may be dequeued with alt+up).
    session.queueSteering("STEER-INJECT");
    try std.testing.expectEqual(@as(usize, 0), session.takeTurnEvents().len);

    // Drain (what runPrompt does before each LLM request) injects the user
    // message into the context AND emits steering_injected exactly once.
    try session.drainSteeringIntoContext();
    const events = session.takeTurnEvents();
    defer session.alloc.free(events);
    try std.testing.expectEqual(@as(usize, 1), events.len);
    try std.testing.expectEqualStrings("STEER-INJECT", events[0].steering_injected);

    // The message really is in the context now.
    const msgs = session.context.messages.items;
    try std.testing.expect(msgs.len >= 1);
    var found = false;
    for (msgs) |m| {
        if (m.role != .user) continue;
        for (m.blocks.items) |b| {
            if (std.mem.indexOf(u8, b.text, "STEER-INJECT") != null) found = true;
        }
    }
    try std.testing.expect(found);
}

test "estimateTextTokens: ASCII stays bytes/4, CJK is NOT under-counted 2x" {
    const compact = @import("src/core/compaction.zig");
    const alloc = std.testing.allocator;
    const ascii = try alloc.alloc(u8, 100);
    defer alloc.free(ascii);
    @memset(ascii, 'a');
    const cjk = try alloc.alloc(u8, 300); // 100 × "中" (3 bytes each)
    defer alloc.free(cjk);
    var i: usize = 0;
    while (i < cjk.len) : (i += 3) @memcpy(cjk[i .. i + 3], "中");
    // 100 ASCII chars → 25 tokens (unchanged behaviour).
    try std.testing.expectEqual(@as(u64, 25), compact.estimateTextTokens(ascii));
    // 100 Chinese chars = 300 bytes. bytes/4 said 75; real tokenizers give
    // ~100–150. Must be well above the old estimate (the under-count let a
    // 242k-token request through a window the estimate thought was fine).
    const c = compact.estimateTextTokens(cjk);
    try std.testing.expect(c >= 100 and c <= 160);
    // Mixed text is additive.
    const mixed = try std.mem.concat(alloc, u8, &.{ ascii, cjk });
    defer alloc.free(mixed);
    try std.testing.expectEqual(@as(u64, 25) + c, compact.estimateTextTokens(mixed));
}

// Regression: `@` file menu in a directory with MORE than FILE_MENU_ROWS
// (16) non-hidden entries. fillFileMenu used `menu_items.len` (64, grown
// for the slash menu) as its cap while the row buffers hold 16 — entries
// 16..63 were written past the stack arrays and smashed the caller's frame
// (crash in nextKey with a FILE NAME as the fault address, e.g.
// 0x2f7370756b636162 = "backups/").
test "@file menu: >16 entries caps at FILE_MENU_ROWS without overflow" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [1024]u8 = undefined;
    const cwd_len = try tmp.dir.realPath(io, &path_buf);
    const cwd = path_buf[0..cwd_len];

    // 40 visible entries — well past 16 and past what a 64-row cap would
    // have "allowed" into the 16-row buffers.
    var name_buf: [64]u8 = undefined;
    for (0..40) |i| {
        const n = try std.fmt.bufPrint(&name_buf, "entry_{d:0>2}", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = n, .data = "x" });
    }

    const cwd_dup = try alloc.dupe(u8, cwd);
    defer alloc.free(cwd_dup);
    var t = tui.TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", cwd_dup, null, null, .empty, null, null);
    defer t.deinit();
    t.cwd_abs = cwd_dup;

    t.fillFileMenu("", 0);
    try std.testing.expectEqual(tui.TUI.MenuMode.files, t.menu_mode);
    try std.testing.expectEqual(@as(usize, tui.TUI.FILE_MENU_ROWS), t.menu_len);
    try std.testing.expect(t.menu_len <= t.file_names.len);
    // Every row must point into the STATIC buffers (not a dead stack frame).
    for (0..t.menu_len) |k| {
        try std.testing.expect(t.menu_items[k].name.len > 0);
        try std.testing.expect(t.menu_items[k].name.len < tui.TUI.FILE_NAME_MAX);
        const inside = @intFromPtr(t.menu_items[k].name.ptr) >= @intFromPtr(&t.file_names) and
            @intFromPtr(t.menu_items[k].name.ptr) < @intFromPtr(&t.file_names) + @sizeOf(@TypeOf(t.file_names));
        try std.testing.expect(inside);
    }
}
