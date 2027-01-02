//! Agent session: the core loop (prompt → LLM → tools → LLM → ...).

const std = @import("std");
const builtin = @import("builtin");
const msg = @import("message.zig");
const ai = @import("../ai/openai.zig");
const ai_json = @import("../ai/json.zig");
const aiprovider = @import("../ai/provider.zig");
const stream_guard = @import("../ai/stream_guard.zig");
const sse = @import("../ai/sse.zig");
const events = @import("events.zig");
const tools = @import("../tools/registry.zig");
const tool_search = @import("../tools/tool_search.zig");
const image_resize = @import("../tools/image_resize.zig");
/// The TUI's y/n approval channel (src/ui/approval.zig); sessions hold a
/// pointer so execTool can park a rule's "ask" on a human decision.
pub const ApprovalChannel = @import("../ui/approval.zig").Channel;
const todo_tool = @import("../tools/todo.zig");
const memory_tool = @import("../tools/memory_tool.zig");
const config = @import("config.zig");
const goal_mod = @import("goal.zig");
const checkpoints = @import("checkpoints.zig");
const ss = @import("session_store.zig");
const compact = @import("compaction.zig");
const platform = @import("../platform.zig");
const wmod = @import("../ui/width.zig");
const cw = @import("../ai/cache_warming.zig");

/// Cache-warming mode (settings.json "cacheWarming", pi default "idle").
/// Mirrors config.Config.cache_warming but is a named top-level type so the
/// warmer (and the Session field) can reference it without the inline enum.
pub const CacheWarm = enum { off, streaming, idle };

pub fn cacheWarmFromConfig(c: config.Config) CacheWarm {
    return switch (c.cache_warming) {
        .off => .off,
        .streaming => .streaming,
        .idle => .idle,
    };
}

/// Global abort flag, set by the SIGINT handler (signal handlers cannot
/// reach session state). Checked between stream chunks and around tool calls.
/// Sessions WITHOUT their own flag (see Session.abort_flag) fall back to
/// this; a Session with a flag ignores it — that keeps Ctrl+C as a
/// process-wide "stop everything" while a per-session ■ only stops that
/// one turn (multi-session: session A's abort must not kill B's turn).
var g_abort = std.atomic.Value(bool).init(false);

/// True while an agent turn (prompt round loop) is running. Read cross-thread
/// by the RPC get_state (page reload mid-turn must learn it's streaming) —
/// mirrors pi's agentSession.streaming. Per-session copies live in
/// Session.turn_running; the agent-layer global is kept for callers without
/// a session handle (none today — kept so the API stays honest).
var g_turn_running = std.atomic.Value(bool).init(false);

/// Broadcast-style abort (SIGINT handler, TUI keyboard): every session that
/// has NOT opted into per-session abort gets stopped.
pub fn requestAbort() void {
    g_abort.store(true, .release);
}

pub fn isTurnRunning() bool {
    return g_turn_running.load(.acquire);
}

pub fn clearAbort() void {
    g_abort.store(false, .release);
}

/// Verbose diagnostics to stderr (pi --verbose): retry details, transport
/// diagnostics. Off by default.
pub var verbose = false;

/// Global abort check (for helper sessions that aren't a *Session, e.g.
/// compaction summarization).
pub fn isAbortedGlobal() bool {
    return g_abort.load(.acquire);
}

/// Background cache warmer (M4, pi `cache-warmer.js`). Keeps the prompt cache
/// entry written by the most recent real request alive by re-sending that
/// request with a one-token output cap before the entry's TTL lapses, so the
/// next real request reads the prompt from cache instead of re-paying the
/// (more expensive) cache-write/input rate. The economics of WHETHER it's
/// worth it live in ai/cache_warming.zig; this struct owns the scheduling.
///
/// Threading: `start()` is called on the main thread at the start of each LLM
/// request. It snapshots the conversation (deep clone under the context guard)
/// and spawns a worker thread that builds its own provider + io, re-sends the
/// snapshot with max_tokens=1, and records the (tiny) usage. The worker is
/// fully self-contained — it only reaches out to the thread-safe
/// `store.recordUsage` — so it never touches live session state.
pub const CacheWarmer = struct {
    /// The snapshot the worker re-sends. Owned by the WORKER (c_allocator) so
    /// the worker always frees it on exit — the main thread never frees it,
    /// which removes the free/clone race when a new request replaces a live run.
    const Snapshot = struct {
        sys_prompt: []u8,
        messages: std.array_list.Managed(msg.Message),
        msg_hashes: std.array_list.Managed(u64),
        model: config.Config.Model,
        /// Thinking level of the request being warmed (the cache key includes
        /// the thinking parameters, so the warm request must repeat them).
        thinking: config.ThinkingLevel,
        /// Settings "Block images" captured at snapshot time (the real request
        /// strips images when true; the warm request must match to reuse the
        /// same cache entry).
        block_images: bool,
        /// Tool declarations of the real request (part of the cache key; the
        /// warm request must repeat them exactly, pi getCacheWarmingRequestOptions).
        tools_json: []u8,
        store: ?*ss.Store,

        fn free(self: *Snapshot, alloc: std.mem.Allocator) void {
            // sys_prompt/tools_json are always set before free() is reached
            // (start() only frees after the dupes succeeded; empty has len 0).
            alloc.free(self.sys_prompt);
            alloc.free(self.tools_json);
            for (self.messages.items) |*m| m.deinit();
            self.messages.deinit();
            self.msg_hashes.deinit();
            freeModelStrings(alloc, self.model);
        }
    };

    /// The session that owns the live context the worker validates against
    /// (pi cacheContextIsCurrent). Set by start(); cleared by stop().
    self_session: ?*Session = null,
    /// Prompt size of the most recent real request (pi lastPromptTokens):
    /// input + cacheRead + cacheWrite of the last assistant usage.
    prompt_tokens: std.atomic.Value(u64) = .init(0),
    thread: ?std.Thread = null,
    /// Set when the worker should stop (stop() / replaced / mode off). The
    /// worker checks it between sleep ticks; it never blocks the main thread.
    finished: std.atomic.Value(bool) = .init(true),
    /// Current phase: streaming while the agent run is live, idle after it
    /// settles (pi run.phase). The worker reads it for the economics.
    phase: std.atomic.Value(u8) = .init(0),

    pub fn inactive() CacheWarmer {
        return .{};
    }

    /// True when a worker thread is currently running.
    pub fn isRunning(self: *const CacheWarmer) bool {
        return self.thread != null;
    }

    /// Signal the worker to stop (pi stop) and join it. The worker only reads
    /// `finished`, so stopping is safe mid-request; the join blocks until the
    /// worker frees its snapshot. Idempotent; called from the main thread only.
    pub fn stop(self: *CacheWarmer) void {
        if (self.thread) |t| {
            self.finished.store(true, .release);
            t.join();
            self.thread = null;
            self.self_session = null;
        }
    }

    pub fn lastPromptTokens(self: *const CacheWarmer) u64 {
        return self.prompt_tokens.load(.acquire);
    }

    /// Join the worker if one is running (blocks until it exits) without
    /// signalling stop. Called on session deinit after stop().
    pub fn join(self: *CacheWarmer) void {
        if (self.thread) |t| {
            t.join();
            self.thread = null;
            self.self_session = null;
        }
    }

    /// Snapshot the conversation and spawn the worker (pi CacheWarmer.start).
    /// Called on the main thread just before each session LLM request. No-op
    /// when warming is off, the model has no cache lifetime, the request isn't
    /// replayable, or the economics say it isn't worth it.
    pub fn start(self: *CacheWarmer, self_session: *Session, prompt_tokens: u64, tools_json: []const u8) void {
        const mode = self_session.cache_warm_mode;
        if (mode == .off) {
            self.stop();
            return;
        }
        const model = self_session.model;
        if (model.id.len == 0) return;
        const retention: cw.Retention = .short; // pi default short unless env long
        const ttl_ms = cw.promptCacheTtlMs(model, retention) orelse return;
        const delay_ms = cw.warmingDelayMs(ttl_ms) orelse return;
        if (!cw.isReplayable(model, model.reasoning)) return;
        const eval = cw.evaluate(model, prompt_tokens, .streaming);
        if (eval.action != .warm or !eval.economics_available) return;

        // Replace any live run (pi clearRun): signal the old worker and join
        // it BEFORE overwriting self_session (the old worker still reads it).
        self.stop();
        self.join();

        // Deep-clone the conversation under the context guard so the worker
        // reads a consistent prefix snapshot. The Snapshot is heap-allocated
        // (c_allocator) and owned by the worker, which frees it on exit — the
        // main thread never frees it, removing the free/clone race when a new
        // request replaces a live run.
        const alloc = std.heap.c_allocator;
        const snap = alloc.create(Snapshot) catch return;
        snap.* = .{
            .sys_prompt = undefined,
            .tools_json = undefined,
            .messages = std.array_list.Managed(msg.Message).init(alloc),
            .msg_hashes = std.array_list.Managed(u64).init(alloc),
            .model = undefined,
            .thinking = self_session.thinking_level,
            .block_images = tools.image_policy.block_images,
            .store = self_session.store,
        };
        if (self_session.context_guard) |g| g.lock(self_session.io) catch {
            alloc.destroy(snap);
            return;
        };
        defer if (self_session.context_guard) |g| g.unlock(self_session.io);
        snap.sys_prompt = alloc.dupe(u8, self_session.context.system_prompt) catch {
            alloc.destroy(snap);
            return;
        };
        snap.tools_json = alloc.dupe(u8, tools_json) catch {
            snap.free(alloc);
            alloc.destroy(snap);
            return;
        };
        // Snapshot the full raw context. The warm request rebuilds the wire
        // from it (system + all messages), reproducing the real request's
        // prompt; isCurrent checks the live context still extends this exact
        // prefix (pi cacheContextIsCurrent — a branch/fork invalidates it).
        const n = self_session.context.messages.items.len;
        var ok = true;
        for (0..n) |i| {
            const m = self_session.context.messages.items[i];
            snap.msg_hashes.append(messageHash(&m)) catch {
                ok = false;
                break;
            };
            const cloned = m.clone(alloc) catch {
                ok = false;
                break;
            };
            snap.messages.append(cloned) catch {
                ok = false;
                break;
            };
        }
        if (ok) {
            ok = blk: {
                const dm = dupModel(alloc, model) catch break :blk false;
                snap.model = dm;
                break :blk true;
            };
        }
        if (!ok) {
            snap.free(alloc);
            alloc.destroy(snap);
            return;
        }

        self.self_session = self_session;
        self.prompt_tokens.store(prompt_tokens, .release);
        self.phase.store(0, .release); // streaming
        self.finished.store(false, .release);
        const t = std.Thread.spawn(.{}, CacheWarmer.worker, .{ self, snap, ttl_ms, delay_ms }) catch {
            snap.free(alloc);
            alloc.destroy(snap);
            self.finished.store(true, .release);
            return;
        };
        self.thread = t;
    }

    /// Called when the agent run settles (pi onAgentSettled): in "streaming"
    /// mode the warmer stops; in "idle" mode it keeps warming under the 30-min
    /// idle safety limit.
    pub fn onAgentSettled(self: *CacheWarmer, mode: CacheWarm) void {
        if (!self.isRunning()) return;
        if (mode == .streaming) {
            self.stop();
            return;
        }
        self.phase.store(1, .release); // idle
    }

    /// Reconcile a live run after the warming mode changes (pi onModeChanged).
    pub fn onModeChanged(self: *CacheWarmer, mode: CacheWarm) void {
        if (!self.isRunning()) return;
        if (mode == .off) {
            self.stop();
            return;
        }
        if (mode == .streaming and self.phase.load(.acquire) == 1) {
            self.stop();
        }
    }

    /// The worker: warm every `delay_ms` (first warm after one full delay),
    /// re-evaluating the economics and the conversation prefix each tick,
    /// until a stop signal, a phase/mode stop, a missed refresh deadline, or
    /// the safety limit (1h streaming / 30min idle).
    fn worker(self: *CacheWarmer, snap: *Snapshot, ttl_ms: u64, delay_ms: u64) void {
        const alloc = std.heap.c_allocator;
        defer {
            snap.free(alloc);
            alloc.destroy(snap);
        }
        // `finished` is owned by the main thread (stop/start); the worker only
        // reads it, so a replaced worker's exit never clobbers a new run.
        const io = std.Io.Threaded.global_single_threaded.io();
        const started = platform.nowMillis(io);
        var next_warm = started + delay_ms;
        while (true) {
            if (self.finished.load(.acquire)) return;
            const now = platform.nowMillis(io);
            const phase: cw.Phase = if (self.phase.load(.acquire) == 1) .idle else .streaming;
            // Safety limit (pi schedule): 1h streaming / 30min idle.
            const limit: u64 = if (phase == .idle) cw.MAX_IDLE_AGE_MS else cw.MAX_AGE_MS;
            if (now - started >= limit or next_warm >= started + limit) return;
            if (now < next_warm) {
                // Sleep until the next warm tick (or a stop signal) in small
                // increments so stop() is responsive.
                const remain = next_warm - now;
                var slept: u64 = 0;
                while (slept < remain) {
                    if (self.finished.load(.acquire)) return;
                    const step = if (slept + 250 < remain) 250 else (remain - slept);
                    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(@as(i64, @intCast(step))), .real) catch return;
                    slept += step;
                }
                continue;
            }
            const now2 = platform.nowMillis(io);
            // Refresh deadline (pi): keep half the pre-expiry margin for timer
            // lateness; a late refresh is a full-price write, not a warm.
            const refresh_deadline = next_warm + ((ttl_ms - delay_ms) / 2);
            if (now2 > refresh_deadline) return;
            // pi validateRun: stop when the live context no longer extends
            // this snapshot's prefix, or the mode says to.
            if (!self.isCurrent(snap)) return;
            next_warm = now2 + delay_ms;
            const eval = cw.evaluate(&snap.model, self.lastPromptTokens(), phase);
            if (eval.action == .stop) return;
            sendWarm(self, alloc, snap);
            if (self.finished.load(.acquire) or !self.isCurrent(snap)) return;
        }
    }

    /// pi cacheContextIsCurrent: the live model still matches and the live
    /// context still extends the snapshot's message prefix.
    fn isCurrent(self: *CacheWarmer, snap: *Snapshot) bool {
        const s = self.self_session;
        if (s == null) return false;
        const ses = s.?;
        // Lock the context guard if present (RPC mode); TUI mode is single-
        // threaded and safe to read without a lock.
        const has_guard = ses.context_guard != null;
        if (has_guard) ses.context_guard.?.lock(ses.io) catch return false;
        const live = ses.model;
        const model_ok = std.mem.eql(u8, live.provider, snap.model.provider) and
            std.mem.eql(u8, live.id, snap.model.id);
        if (!model_ok) {
            if (has_guard) ses.context_guard.?.unlock(ses.io);
            return false;
        }
        if (snap.msg_hashes.items.len > ses.context.messages.items.len) {
            if (has_guard) ses.context_guard.?.unlock(ses.io);
            return false;
        }
        for (snap.msg_hashes.items, 0..) |h, idx| {
            if (messageHash(&ses.context.messages.items[idx]) != h) {
                if (has_guard) ses.context_guard.?.unlock(ses.io);
                return false;
            }
        }
        if (has_guard) ses.context_guard.?.unlock(ses.io);
        return true;
    }

    /// Build a self-contained request (own io + provider) and re-send the
    /// snapshot with a one-token output cap, recording the (tiny) usage so the
    /// cost of warming is visible (pi onWarmed → entry_appended).
    fn sendWarm(self: *CacheWarmer, alloc: std.mem.Allocator, snap: *Snapshot) void {
        var threaded = std.Io.Threaded.init(alloc, .{});
        defer threaded.deinit();
        const io = threaded.io();

        var provider = aiprovider.buildFromModel(alloc, io, &snap.model) catch return;
        defer provider.deinit();

        var wire = std.array_list.Managed(ai.OpenAiProvider.ChatMessage).init(alloc);
        defer wire.deinit();
        wire.append(.{ .role = .system, .blocks = &.{.{ .text = snap.sys_prompt }} }) catch return;
        // Mirror Session.buildWireMessages EXACTLY so the warm request reuses
        // the real request's cache entry (the prompt is the cache key).
        const keep_images = snap.model.supports_images and !snap.block_images;
        const note = if (snap.block_images)
            "[Images are blocked by settings. The image will be omitted from this request.]"
        else
            "[Current model does not support images. The image will be omitted from this request.]";
        var skipped_tool_ids = std.StringHashMap(void).init(alloc);
        defer skipped_tool_ids.deinit();
        for (snap.messages.items) |*m| {
            if (Session.isSkippedAssistantTurn(m)) {
                for (m.blocks.items) |b| switch (b) {
                    .tool_call => |tc| skipped_tool_ids.put(tc.id, {}) catch {},
                    else => {},
                };
                continue;
            }
            if (m.role == .tool and skipped_tool_ids.count() > 0) {
                var has_tr = false;
                var any_kept = false;
                for (m.blocks.items) |b| switch (b) {
                    .tool_result => |tr| {
                        has_tr = true;
                        if (!skipped_tool_ids.contains(tr.tool_call_id)) any_kept = true;
                    },
                    else => {},
                };
                if (has_tr and !any_kept) continue;
            }
            if (m.role == .bash_execution) {
                if (m.bash_exclude) continue;
                const text = msg.bashExecutionToText(alloc, m.bash_command orelse "", if (m.blocks.items.len > 0) blk: {
                    for (m.blocks.items) |b| switch (b) {
                        .text => |t| break :blk t,
                        else => {},
                    };
                    break :blk "";
                } else "", m.bash_exit_code, false, null) catch continue;
                var blocks = std.array_list.Managed(msg.ContentBlock).init(alloc);
                blocks.append(.{ .text = text }) catch continue;
                wire.append(.{ .role = .user, .blocks = blocks.toOwnedSlice() catch continue }) catch continue;
                continue;
            }
            if (keep_images) {
                wire.append(.{ .role = m.role, .blocks = m.blocks.items }) catch continue;
                continue;
            }
            var blocks = std.array_list.Managed(msg.ContentBlock).init(alloc);
            defer blocks.deinit();
            for (m.blocks.items) |b| {
                if (!keep_images and b == .image) {
                    blocks.append(.{ .text = note }) catch break;
                } else {
                    blocks.append(b) catch break;
                }
            }
            const owned = blocks.toOwnedSlice() catch continue;
            wire.append(.{ .role = m.role, .blocks = owned }) catch continue;
        }

        var text = std.array_list.Managed(u8).init(alloc);
        defer text.deinit();
        var thinking = std.array_list.Managed(u8).init(alloc);
        defer thinking.deinit();
        var tool_calls = std.array_list.Managed(msg.ToolCall).init(alloc);
        defer tool_calls.deinit();
        var usage: ?msg.Usage = null;
        var shim = WarmShim{
            .stream_text = &text,
            .stream_thinking = &thinking,
            .stream_tools = &tool_calls,
            .usage = &usage,
            .warmer = self,
        };

        _ = aiprovider.streamDispatch(
            provider,
            snap.model.id,
            wire.items,
            snap.tools_json,
            snap.model.supports_images,
            snap.thinking,
            .{ .format = snap.model.thinking_format, .map = &snap.model.thinking_level_map, .reasoning = snap.model.reasoning, .supports_effort = snap.model.supports_reasoning_effort },
            1,
            &shim,
        ) catch return;

        if (usage) |u| {
            if (snap.store) |st| {
                const usage_json = std.fmt.allocPrint(
                    alloc,
                    "{{\"input\":{d},\"output\":{d},\"cacheRead\":{d},\"cacheWrite\":{d},\"total\":{d},\"cost\":{{\"total\":{d:.6}}}}}",
                    .{ u.input, u.output, u.cache_read, u.cache_write, u.total, u.cost },
                ) catch return;
                defer alloc.free(usage_json);
                st.recordUsage("cache_warm", snap.model.provider, snap.model.id, usage_json, null);
            }
        }
    }
};

/// Loop-guard thresholds (pi loop-guard extension #9539 defaults): warn at
/// the 3rd consecutive identical tool call, block from the 6th.
const loop_guard_warn_at: u32 = 3;
const loop_guard_block_at: u32 = 6;

/// FNV-1a over a message's role, block tags and content strings (image data
/// excluded). Used by the cache warmer's isCurrent prefix check.
fn messageHash(m: *const msg.Message) u64 {
    var h: u64 = 0xcbf29ce484222325;
    h ^= @as(u8, @backingInt(m.role));
    h = h *% 0x100000001b3;
    for (m.blocks.items) |b| {
        var tag: u8 = 0;
        var s: []const u8 = "";
        switch (b) {
            .text => |t| {
                tag = 1;
                s = t;
            },
            .thinking => |t| {
                tag = 2;
                s = t;
            },
            .tool_call => |tc| {
                tag = 3;
                h ^= tag;
                h = h *% 0x100000001b3;
                for (tc.id) |c| {
                    h ^= c;
                    h = h *% 0x100000001b3;
                }
                for (tc.name) |c| {
                    h ^= c;
                    h = h *% 0x100000001b3;
                }
                for (tc.arguments) |c| {
                    h ^= c;
                    h = h *% 0x100000001b3;
                }
                continue;
            },
            .tool_result => |tr| {
                tag = 4;
                h ^= tag;
                h = h *% 0x100000001b3;
                for (tr.tool_call_id) |c| {
                    h ^= c;
                    h = h *% 0x100000001b3;
                }
                for (tr.content) |c| {
                    h ^= c;
                    h = h *% 0x100000001b3;
                }
                continue;
            },
            .image => |img| {
                tag = 5;
                s = img.mime;
            },
        }
        h ^= tag;
        h = h *% 0x100000001b3;
        for (s) |c| {
            h ^= c;
            h = h *% 0x100000001b3;
        }
    }
    return h;
}

/// Free the owned string fields of a Model (mirrors config.deinit). Used by the
/// warm worker to release its snapshot model.
fn freeModelStrings(alloc: std.mem.Allocator, m: config.Config.Model) void {
    alloc.free(m.provider);
    alloc.free(m.id);
    alloc.free(m.name);
    alloc.free(m.base_url);
    alloc.free(m.api_key);
    alloc.free(m.api);
    for (m.thinking_level_map) |slot| if (slot) |s| alloc.free(s);
    if (m.image_input_compat) |s| alloc.free(s);
}

/// Deep-copy a Model (all owned string fields). Used by the cache warmer to
/// hand the worker its own copy of the live model.
fn dupModel(alloc: std.mem.Allocator, m: *const config.Config.Model) !config.Config.Model {
    var out = m.*;
    out.provider = try alloc.dupe(u8, m.provider);
    out.id = try alloc.dupe(u8, m.id);
    out.name = try alloc.dupe(u8, m.name);
    out.base_url = try alloc.dupe(u8, m.base_url);
    out.api_key = try alloc.dupe(u8, m.api_key);
    out.api = try alloc.dupe(u8, m.api);
    for (m.thinking_level_map, 0..) |slot, i| {
        if (slot) |s| out.thinking_level_map[i] = try alloc.dupe(u8, s);
    }
    if (m.image_input_compat) |s| out.image_input_compat = try alloc.dupe(u8, s);
    return out;
}

/// Minimal session interface for the warm request. Satisfies the anytype
/// members every provider reads (isAborted, resetStream, emit, onStreamEvent,
/// stream_text/thinking/tools). The (1-token) output is discarded; only the
/// usage is captured.
const WarmShim = struct {
    stream_text: *std.array_list.Managed(u8),
    stream_thinking: *std.array_list.Managed(u8),
    stream_tools: *std.array_list.Managed(msg.ToolCall),
    usage: *?msg.Usage,
    /// The warmer that owns this request; isAborted() reads its stop flag so
    /// an in-flight warm HTTP request is interrupted when stop() is called.
    warmer: *CacheWarmer,

    pub fn isAborted(self: *WarmShim) bool {
        return self.warmer.finished.load(.acquire);
    }
    /// connect_guard poll task entry (see Session.abortCheckPub).
    pub const abortCheckPub = struct {
        fn check(ctx: ?*anyopaque) bool {
            const self: *WarmShim = @ptrCast(@alignCast(ctx.?));
            return self.isAborted();
        }
    }.check;
    pub fn resetStream(self: *WarmShim) void {
        _ = self;
    }
    pub fn emit(self: *WarmShim, kind: OutputKind, text: []const u8) void {
        _ = self;
        _ = kind;
        _ = text;
    }
    pub fn onStreamEvent(self: *WarmShim, event: ai.StreamEvent) void {
        switch (event) {
            .usage => |u| self.usage.* = u,
            .done => {},
            .text_delta => |t| self.stream_text.appendSlice(t) catch {},
            .thinking_delta => |t| self.stream_thinking.appendSlice(t) catch {},
            .tool_call_delta => {},
        }
    }
};

/// Minimal shim for the goal evaluator's one-off completion: collects the
/// text; isAborted reads the session's abort flag (Esc during evaluation).
const EvalShim = struct {
    text: std.array_list.Managed(u8),
    // Providers read these three (hasStreamedOutput); the evaluator output
    // lands in `text` only, so they stay empty.
    stream_text: std.array_list.Managed(u8),
    stream_thinking: std.array_list.Managed(u8),
    stream_tools: std.array_list.Managed(msg.ToolCall),
    session: *Session,

    pub fn isAborted(self: *EvalShim) bool {
        return self.session.isAborted();
    }
    /// connect_guard poll task entry (see Session.abortCheckPub).
    pub const abortCheckPub = struct {
        fn check(ctx: ?*anyopaque) bool {
            const self: *EvalShim = @ptrCast(@alignCast(ctx.?));
            return self.isAborted();
        }
    }.check;
    pub fn resetStream(self: *EvalShim) void {
        _ = self;
    }
    pub fn emit(self: *EvalShim, kind: OutputKind, text: []const u8) void {
        _ = self;
        _ = kind;
        _ = text;
    }
    pub fn onStreamEvent(self: *EvalShim, event: ai.StreamEvent) void {
        switch (event) {
            .text_delta => |t| self.text.appendSlice(t) catch {},
            else => {},
        }
    }
};

/// Codemode mode "only": hide every active direct tool from the LLM request
/// except the codemode tool itself. The `<codemode>` section is then the only
/// place those tools are named (pi prepareCodemodeLoadout hiddenDeclarations).
fn hideDirectInOnlyMode(name: []const u8) bool {
    return !std.mem.eql(u8, name, "codemode");
}

/// Where `--mode json` / `--mode rpc` structured events go. A sink so the
/// same event stream can feed a file (stdio today) or an in-process fan-out
/// (the GUI's SSE hub) without the agent knowing about transports. `line`
/// carries no trailing newline; the sink adds framing if it needs one.
pub const JsonSink = struct {
    ctx: ?*anyopaque = null,
    write: *const fn (ctx: ?*anyopaque, line: []const u8) void,

    /// The original behaviour: write `line` + '\n' to a file, errors ignored
    /// (broken pipe exits via SIGPIPE/EPIPE). `io` is copied into the ctx so
    /// the sink owns everything it needs.
    pub const FileCtx = struct { io: std.Io, file: std.Io.File };

    pub fn toFile(alloc: std.mem.Allocator, io: std.Io, file: std.Io.File) !JsonSink {
        const ctx = try alloc.create(FileCtx);
        ctx.* = .{ .io = io, .file = file };
        return .{ .ctx = ctx, .write = fileSinkWrite };
    }

    /// Free the ctx allocated by `toFile`. Call once the session is done.
    pub fn deinit(self: JsonSink, alloc: std.mem.Allocator) void {
        alloc.destroy(@as(*FileCtx, @ptrCast(@alignCast(self.ctx))));
    }

    fn fileSinkWrite(ctx: ?*anyopaque, line: []const u8) void {
        const c: *FileCtx = @ptrCast(@alignCast(ctx.?));
        c.file.writeStreamingAll(c.io, line) catch {};
        c.file.writeStreamingAll(c.io, "\n") catch {};
    }
};

/// Output channel kinds for session output. `turn_event` carries no text: it
/// tells the callback that `Session.takeTurnEvents` has something new.
pub const OutputKind = enum { text, thinking, tool_info, turn_event };

pub const OutputContext = struct {
    fn_ptr: *const fn (ctx: *anyopaque, kind: OutputKind, text: []const u8) void,
    user_data: *anyopaque,
};

/// One step of a turn, in the order it happened (pi: the agent's message and
/// tool execution events). The loop records these for an interactive front
/// end, which takes them with `Session.takeTurnEvents` to build the transcript.
/// Every payload string is owned by the event.
pub const TurnEvent = union(enum) {
    /// Reasoning of a finished assistant message.
    thinking: []u8,
    /// Text of a finished assistant message.
    text: []u8,
    /// A tool call is about to run.
    tool_start: ToolStart,
    /// A tool call finished.
    tool_result: ToolEnd,
    /// A status line from the loop, such as an auto-compaction.
    note: []u8,
    /// A compaction was recorded (tokens before it + the summarization
    /// request's usage) — the "✂ Context compacted" transcript line.
    compaction: ss.CompactionInfo,
    /// A streaming tool call grew its arguments (pi: the tool block renders
    /// while the model is still writing it — write's path appears first,
    /// then the content preview grows line by line with the "N more lines"
    /// counter). Replaces the pending entry with the same id.
    tool_args: ToolStart,
    /// A running tool produced output (pi: tool_execution_update with
    /// partialResult — the card shows streaming output while the command
    /// runs). `output` is the FULL output so far, not a delta.
    tool_update: ToolUpdate,
    /// A queued steering message was injected into the context (pi: the
    /// steering drain before each LLM request). The TUI renders it as a user
    /// block NOW — while queued it only shows as the dim "Steering:" pending
    /// row, so a dequeued (alt+up) message never leaves an orphan block.
    steering_injected: []u8,

    pub const ToolStart = struct {
        id: []u8,
        name: []u8,
        /// Raw JSON arguments.
        arguments: []u8,
    };

    pub const ToolEnd = struct {
        /// The `id` of the matching `tool_start`.
        id: []u8,
        content: []u8,
        is_error: bool,
        duration_ms: u64,
        /// base64 image bytes from a read-of-image result (owned; null = none).
        image_data: ?[]u8 = null,
        /// MIME type for image_data (owned; null = none).
        image_mime: ?[]u8 = null,
    };

    pub const ToolUpdate = struct {
        /// The `id` of the matching `tool_start`.
        id: []u8,
        /// Full output so far (owned).
        output: []u8,
    };

    pub fn deinit(self: TurnEvent, alloc: std.mem.Allocator) void {
        switch (self) {
            .thinking, .text, .note => |s| alloc.free(s),
            .tool_start => |s| {
                alloc.free(s.id);
                alloc.free(s.name);
                alloc.free(s.arguments);
            },
            .tool_result => |r| {
                alloc.free(r.id);
                alloc.free(r.content);
                if (r.image_data) |d| alloc.free(d);
                if (r.image_mime) |m| alloc.free(m);
            },
            .compaction => {},
            .tool_args => |s| {
                alloc.free(s.id);
                alloc.free(s.name);
                alloc.free(s.arguments);
            },
            .tool_update => |u| {
                alloc.free(u.id);
                alloc.free(u.output);
            },
            .steering_injected => |s| alloc.free(s),
        }
    }
};

pub const Session = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    model: *const config.Config.Model,
    registry: *tools.Registry,
    provider: aiprovider.AnyProvider,
    context: msg.Context,
    exec_ctx: tools.ExecutionContext,
    /// Cache-warming mode (settings.json "cacheWarming"); set after init from
    /// the loaded settings. Drives the background warmer thread.
    cache_warm_mode: CacheWarm = .idle,
    /// Prompt size of the last completed request (pi lastPromptTokens):
    /// input + cacheRead + cacheWrite of the last assistant usage. Feeds the
    /// warmer's economics (stream_usage is cleared at the start of each
    /// round, so the warmer can't read it directly).
    last_prompt_tokens: u64 = 0,
    /// True when `exec_ctx.cwd` points at heap memory owned by `self.alloc`
    /// (set via setCwd). The initial value is the static ".", which must NOT
    /// be freed.
    cwd_owned: bool,
    /// Live output of the running tool (bash streaming, pi: partialResult).
    /// One per parallel call; owned slices, freed on reset. Throttled
    /// tool_update events are pushed from the shell reader threads.
    live_tool_outputs: [4]?std.array_list.Managed(u8) = .{ null, null, null, null },
    live_tool_last_ms: [4]i64 = .{ 0, 0, 0, 0 },
    /// Tool call id per slot (borrowed from the round's assistant message,
    /// valid while the tool runs; reader threads read it).
    live_tool_ids: [4]?[]const u8 = .{ null, null, null, null },
    /// Guards the live_tool_outputs buffers (reader threads vs teardown).
    live_tool_mutex: std.Io.Mutex = std.Io.Mutex.init,
    compaction: compact.Settings = compact.DEFAULT_SETTINGS,
    /// Optional callback for streamed output. If set (TUI mode), all output
    /// kinds go to the callback; otherwise text goes to stdout and everything
    /// else to stderr (print mode).
    output_cb: ?*OutputContext = null,
    /// Print mode (pi -p): suppress streamed output entirely (stdout gets
    /// the final assistant text once the round completes — pi print-mode).
    quiet: bool = false,
    /// Monotonic turn index for --mode json turn_start events.
    turn_counter: u64 = 0,
    /// Last round failure text (print mode reports it on stderr + exit 1,
    /// pi print-mode errorMessage semantics).
    last_error_message: ?[]u8 = null,
    /// Failure detail of the last compaction (provider lastErrorText: HTTP
    /// status + server body, e.g. a 429 quota message with its reset time).
    /// Emitted as `compaction_error` on the JSON event stream before the
    /// `compaction_end` defer fires, so web/TUI clients show WHY the
    /// compaction failed instead of a bare "compaction failed".
    compaction_error_message: ?[]u8 = null,
    /// --mode json: when set, structured session events are written here
    /// as one JSON object per line (pi json-event protocol shape).
    json_sink: ?JsonSink = null,
    /// Cumulative usage over the whole session (A1).
    totals: msg.Usage = .{},
    /// pi getContextUsage: after a compaction the last assistant usage
    /// reflects the PRE-compaction context, so the context token count is
    /// unknown (footer shows `?/window`) until the next assistant response
    /// with usage arrives.
    context_unknown: bool = false,
    /// Set when a resume/cold-start replay put image blocks into the context
    /// (a resumed session can carry dozens of read-tool screenshots). The
    /// NEXT request degrades every image to a text placeholder (image budget
    /// 0) so megabytes of historical base64 are not re-prefilled on the first
    /// turn; the turn after that goes back to the normal budget. Cleared once
    /// consumed.
    degrade_images_first_request: bool = false,
    /// Session persistence (B); null = --no-session.
    store: ?*ss.Store = null,
    /// Background cache warmer (M4); keeps the last prompt's cache entry alive
    /// by re-sending it with a 1-token cap before it expires. Inactive until
    /// a warmable request completes.
    cache_warmer: CacheWarmer = .inactive(),
    /// Current thinking/reasoning effort (drives the border color + the
    /// reasoning parameter sent to the provider). Changeable via /think.
    thinking_level: config.ThinkingLevel = .off,
    /// Record `TurnEvent`s. Set by an interactive front end; off in print
    /// mode, where nothing would take them.
    record_turn_events: bool = false,
    turn_events: std.ArrayListUnmanaged(TurnEvent) = .empty,
    /// Guards turn_events: pushTurnEvent runs on shell reader threads
    /// (live tool output) as well as the provider/agent threads, while the
    /// front end takes the queue from its own thread.
    turn_events_mutex: std.Io.Mutex = std.Io.Mutex.init,

    // Streaming state (shared with provider event handler)
    stream_text: *std.array_list.Managed(u8) = undefined,
    stream_thinking: *std.array_list.Managed(u8) = undefined,
    stream_tools: *std.array_list.Managed(msg.ToolCall) = undefined,
    stream_usage: ?msg.Usage = null,
    /// Finish reason of the round currently streaming (null = none yet).
    stream_finish: ?ai.FinishReason = null,
    /// pi retry budget: auto-retry a round that failed with a transient
    /// provider error (EmptyResponse / stream drop) — exponential backoff.
    retry_attempt: usize = 0,
    /// Streaming tool-call preview throttle (pi: toolCall updates repaint
    /// the block as arguments grow). A turn_event per delta would flood the
    /// queue at token cadence; push at most every `tool_args_throttle_ms`
    /// or when the args length doubled since the last push.
    tool_args_last_ms: i64 = 0,
    tool_args_last_len: usize = 0,
    /// Max auto-retries per round (pi settings.retry.maxRetries default 3).
    /// Agent-layer retry policy (pi settings.retry). Defaults = pi's.
    retry_cfg: config.RetrySettings = .{},
    /// /goal active state (native goal loop). null = no goal. The TUI and
    /// RPC prompt paths call evaluateGoal() after each settled turn; the
    /// goal persists as a session custom entry ("goal") and resumes with
    /// the session (counters/timer reset).
    goal: ?goal_mod.Goal = null,
    /// Turn engine read by the goal loop: last turn used any tool (stall
    /// detection feeds goal.stalled). Set by runPrompt's round loop.
    goal_turn_used_tools: bool = false,
    /// Loop guard (pi issue #9637 / loop-guard extension #9539): fingerprint
    /// of the most recent tool call and how many CONSECUTIVE calls share it.
    /// A degenerate model re-issues the same call forever; warn at 3, block
    /// at 6 (error result the model sees), any differing call resets. Mutex:
    /// execToolTimed runs on parallel tool worker threads. Reset per prompt.
    loop_guard_mutex: std.Io.Mutex = .init,
    loop_fp: u64 = 0,
    loop_count: u32 = 0,
    /// Checkpoints (native /rewind): files the session's write/edit tools
    /// touched this turn (normalized cwd-relative). Mutex-guarded — tool
    /// workers append from parallel threads. Committed to the shadow repo
    /// after the turn and cleared.
    checkpoint_files: std.ArrayListUnmanaged([]u8) = .empty,
    checkpoint_mutex: std.Io.Mutex = .init,
    /// Shadow repo (null: no session id / agent dir yet). Set from main.
    checkpoint_repo: ?*checkpoints.Repo = null,
    /// Plan mode (Claude Code /plan): read-only exploration. Restricts the
    /// wire tools to the read-only set, appends the planning directive to the
    /// system prompt, and gates mutating tool calls. Persisted as a session
    /// entry so it survives resume (pi-code plan-mode parity, native).
    plan_mode: bool = false,
    /// Native permission engine (settings.permission): allow/ask/deny per
    /// tool name and bash command pattern. null = no rules configured;
    /// the session borrows cfg's engine for its lifetime (config outlives
    /// the session in every entry point).
    permission: ?*const config.permissions.Config = null,
    /// When true, "ask" degrades to "deny" (headless/TUI has no interactive
    /// approval channel; --strict-permissions). GUI sessions keep false and
    /// route ask through the approval Gate instead. (Set by --strict-
    /// permissions; the settings "strict" mode is read live from
    /// `permission_mode` on every call.)
    permission_strict_ask: bool = false,
    /// Live view of the settings row (points into the shared cfg). Read at
    /// EVERY tool call, so switching the mode on the settings page reaches
    /// every running session (tab) without a restart:
    ///   .off     → the rule engine is skipped entirely ("不做权限检查")
    ///   .strict  → ask degrades to deny
    ///   .custom  → rules apply; ask prompts where a channel exists
    permission_mode: ?*const config.PermissionMode = null,
    /// YCODE_DEBUG: print the permission decision inputs on every tool call.
    permission_debug: bool = false,
    /// Interactive approval for terminals (the TUI): when a rule says "ask"
    /// and no event-bus listener answers (the GUI's Gate), the call is
    /// routed here and parks until the user presses y / n. Null in headless
    /// mode, where ask falls back to the strict/allow rule below.
    approval: ?*ApprovalChannel = null,
    /// pi setActiveTools: when set, ONLY these tools go out in the wire
    /// request AND execution of anything outside the list is rejected
    /// (pi ToolFilter semantics; plan-mode uses it to hide write/edit).
    /// Owned names; null = every registered tool is active.
    active_tool_override: ?std.ArrayListUnmanaged([]u8) = null,
    /// pi isRecoverableLength: one compact-and-retry when a round is cut by
    /// `finish_reason=length` below the model's output limit (context
    /// pressure / provider-side truncation).
    length_recovered: bool = false,
    /// A pure-thinking round (no text, no tool call) already triggered one
    /// automatic "continue" nudge (P2): avoids a silent stall where the model
    /// burns its output budget on reasoning and ends without acting.
    thinking_nudged: bool = false,

    /// Stable storage for the system message blocks (a pointer to a temporary
    /// would dangle once buildWireMessages returns).
    system_blocks: [1]msg.ContentBlock = undefined,

    /// Messages submitted while a turn is running (pi: steeringQueue —
    /// injected into the context before the next LLM request, steering the
    /// current run). The TUI watcher thread pushes; the agent thread drains
    /// between tool-call rounds.
    /// CLI @file image attachments for the next user message (not owned).
    pending_images: ?[]const msg.ImageBlock = null,
    /// Optional mutex protecting `context` against concurrent READERS (the
    /// RPC read-only bypass runs get_messages on HTTP threads while a turn
    /// is mutating the context). The Rpc layer injects its `read_mutex` at
    /// init; the agent locks it around context mutations (appendAndRecord,
    /// compaction swap) — NOT around the whole turn, so getters stay
    /// responsive mid-stream.
    context_guard: ?*std.Io.Mutex = null,
    /// PER-SESSION abort flag. When set (Rpc sets it with the session
    /// pointer as ctx), this turn stops — WITHOUT touching other sessions'
    /// turns (the global g_abort broadcast would kill every concurrent
    /// turn). `null` = fall back to the global flag (signal-handler
    /// broadcast, TUI's single-session ESC). Used by isAborted(); the
    /// closure pair (abort_ctx, abort_check) is what exec_ctx/tools see.
    abort_flag: ?*std.atomic.Value(bool) = null,
    /// Stable storage for abort_flag when installAbortFlag is used.
    abort_flag_storage: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    abort_ctx: ?*anyopaque = null,
    /// True while this session's turn (prompt round loop) is running; read
    /// cross-thread by RPC get_state for THIS session only.
    turn_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// True while a (manual or automatic) compaction is summarizing. Read
    /// cross-thread by RPC get_state / the GUI's get_running, exactly like
    /// turn_running — the web UI needs it PER SESSION (the sidebar spinner
    /// and the composer status tag are per tab; one global flag made session
    /// B's compaction leak into session A's view).
    compacting: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Wall-clock ms (ss.nowMs) when the current turn started; 0 when idle.
    /// The web GUI derives the `工作中 Xs` timer from it after a session
    /// switch / page reload, instead of restarting the timer at zero.
    turn_started_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    /// Auto-retry in progress (pi `auto_retry_start` / RetryStatusIndicator).
    /// The agent thread publishes (attempt, max, deadline) before sleeping
    /// out the backoff and clears it afterwards; the TUI spinner thread reads
    /// it once a second to render `Retrying (n/m) in Ns... (esc to cancel)`
    /// in the border, so a retry is a visible countdown, never a frozen
    /// "Working". Packed into one u64 so the publish is a single atomic
    /// store: [63..48]=attempt [47..32]=max. 0 = not retrying.
    retry_packed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Epoch ms (ss.nowMs clock) when the current backoff ends. Valid only
    /// while retry_packed != 0 (written BEFORE it, read AFTER it — the
    /// release/acquire pair on retry_packed orders the two).
    retry_deadline_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    /// Why the retry happened (short, static text — no allocation, no
    /// teardown): indexed by the tag packed above. Written by the agent
    /// thread BEFORE retry_packed, read by the spinner thread after.
    retry_reason_buf: [160]u8 = @splat(0),
    retry_reason_len: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Model/provider swap mutex. The agent thread reads (model, provider)
    /// under this lock at the start of every round; another thread (RPC /
    /// TUI) swaps the pair under it. The lock is NOT held across the LLM
    /// call, so the RPC thread stays responsive.
    ///
    /// OWNERSHIP (single rule, no flags): the Session owns every provider it
    /// has ever been given — the active one, the pending swap's and every
    /// retired one — and releases each exactly once in deinit. Callers hand
    /// the provider over at construction / swapModel and never free it.
    model_mutex: std.Io.Mutex = .init,
    /// Model swap staged while a turn is running: the in-flight round keeps
    /// its captured pair; the swap installs at the next round boundary, so a
    /// provider is never deinit'd under a live request. Owned by the swap;
    /// strings are heap copies.
    pending_model_swap: ?struct {
        model: *const config.Config.Model,
        provider: aiprovider.AnyProvider,
        thinking: config.ThinkingLevel,
        provider_name: []u8,
        model_name: []u8,
    } = null,
    /// Providers swapped out while a round was still using them. A round
    /// holds its captured pair only until it returns (before the next round
    /// boundary can run), so this list is only ever released in deinit.
    retired_providers: std.ArrayListUnmanaged(aiprovider.AnyProvider) = .empty,
    steering_queue: std.ArrayListUnmanaged([]u8) = .empty,
    /// pi steeringMode: "all" delivers every queued steering message before
    /// the next LLM request; "one-at-a-time" delivers one and waits for the
    /// response. Default MATCHES config.Config ("one-at-a-time"): the web
    /// settings page saves steeringMode/followUpMode via set_setting, which
    /// reloads cfg but never touched the session — a session left at the old
    /// default `true` ignored the saved "one-at-a-time" and drained the whole
    /// queue at once (two follow-ups went out together).
    steering_mode_all: bool = false,
    /// pi followUpMode: "all" drains follow-ups as consecutive new turns;
    /// "one-at-a-time" starts one follow-up turn per settled round.
    /// Default MATCHES config.Config ("one-at-a-time").
    follow_up_mode_all: bool = false,
    queue_mutex: std.Io.Mutex = std.Io.Mutex.init,
    /// Messages queued to start a NEW turn after the current one ends
    /// (pi: followUpQueue, alt+enter).
    followup_queue: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        model: *const config.Config.Model,
        registry: *tools.Registry,
        provider: aiprovider.AnyProvider,
        system_prompt: []const u8,
    ) !Session {
        const cwd: []const u8 = ".";
        var s = Session{
            .alloc = alloc,
            .io = io,
            .model = model,
            .registry = registry,
            .provider = provider,
            .context = try msg.Context.init(alloc, system_prompt),
            .exec_ctx = .{
                .alloc = alloc,
                .io = io,
                .cwd = cwd,
                .abort_check = abortCheckCtx,
                .registry = registry,
            },
            .cwd_owned = false,
            .thinking_level = model.thinking_level,
        };
        // The exec_ctx abort closure targets THIS session (init returns by
        // value, so ctx can only be wired by the caller after the final
        // address is known — see installAbortFlag).
        s.system_blocks = .{.{ .text = s.context.system_prompt }};
        return s;
    }

    /// Set the cache-warming mode (settings.json "cacheWarming"). Called from
    /// each entry point after Session.init; a later change stops any running
    /// warmer (pi onModeChanged).
    pub fn setCacheWarmMode(self: *Session, mode: CacheWarm) void {
        const changed = self.cache_warm_mode != mode;
        self.cache_warm_mode = mode;
        if (changed) self.cache_warmer.onModeChanged(mode);
    }

    /// True when the session holds a model (id non-empty). The warmer only
    /// runs for a real model.
    pub fn hasModel(self: *const Session) bool {
        return self.model.id.len > 0;
    }

    /// Replace the system prompt (pi: `/reload` section patch). Updates both the
    /// context and the stable system_blocks pointer (which borrows the context
    /// buffer). Takes ownership of `new_prompt`.
    pub fn setSystemPrompt(self: *Session, new_prompt: []const u8) !void {
        try self.context.setSystemPrompt(new_prompt);
        self.system_blocks[0].text = self.context.system_prompt;
    }

    pub fn deinit(self: *Session) void {
        self.cache_warmer.stop();
        self.cache_warmer.join();
        self.resetLiveToolOutputs();
        self.clearTurnEvents();
        self.turn_events.deinit(self.alloc);
        self.context.deinit();
        for (self.steering_queue.items) |t| self.alloc.free(t);
        self.steering_queue.deinit(self.alloc);
        for (self.followup_queue.items) |t| self.alloc.free(t);
        self.followup_queue.deinit(self.alloc);
        if (self.cwd_owned) self.alloc.free(self.exec_ctx.cwd);
        if (self.last_error_message) |m| self.alloc.free(m);
        if (self.compaction_error_message) |m| self.alloc.free(m);
        // Every provider the session was given is released here, exactly once.
        if (self.pending_model_swap) |swap| {
            self.alloc.free(swap.provider_name);
            self.alloc.free(swap.model_name);
            swap.provider.deinit();
        }
        for (self.retired_providers.items) |p| p.deinit();
        self.retired_providers.deinit(self.alloc);
        self.provider.deinit();
    }

    /// Swap the session's (model, provider, thinking level) to a new pair.
    /// Safe to call from another thread while a turn is running:
    /// - Idle: applied immediately (the next round starts with the new pair).
    /// - Mid-turn: the new pair is staged and the current round finishes
    ///   with its captured one; the swap installs at the round boundary.
    /// The session takes ownership of `provider`; the two name strings are
    /// duped. On error nothing has changed and `provider` is still the
    /// caller's. Returns ":immediate" / ":next_round" (RPCs echo it).
    pub fn swapModel(
        self: *Session,
        model: *const config.Config.Model,
        provider: aiprovider.AnyProvider,
        thinking: config.ThinkingLevel,
        provider_name: []const u8,
        model_name: []const u8,
    ) ![]const u8 {
        // Allocate everything that can fail BEFORE touching session state.
        const pname = try self.alloc.dupe(u8, provider_name);
        errdefer self.alloc.free(pname);
        const mname = try self.alloc.dupe(u8, model_name);
        errdefer self.alloc.free(mname);
        self.model_mutex.lock(self.io) catch {
            self.alloc.free(pname);
            self.alloc.free(mname);
            return error.MutexUnavailable;
        };
        defer self.model_mutex.unlock(self.io);
        if (self.turn_running.load(.acquire)) {
            // A round is in flight on the active provider: stage the swap
            // and mark the active pair as retired (released in deinit).
            if (self.pending_model_swap) |old| {
                self.alloc.free(old.provider_name);
                self.alloc.free(old.model_name);
                old.provider.deinit();
            }
            try self.retired_providers.append(self.alloc, self.provider);
            self.pending_model_swap = .{
                .model = model,
                .provider = provider,
                .thinking = thinking,
                .provider_name = pname,
                .model_name = mname,
            };
            return ":next_round";
        }
        // Idle: no round holds the old provider — retire it right here.
        // Nothing below can fail, so there is no half-applied state.
        self.retired_providers.append(self.alloc, self.provider) catch {
            self.alloc.free(pname);
            self.alloc.free(mname);
            return error.OutOfMemory;
        };
        self.model = model;
        self.provider = provider;
        self.thinking_level = thinking;
        self.alloc.free(pname);
        self.alloc.free(mname);
        return ":immediate";
    }

    /// Round-boundary hook: install a swap staged while the previous round
    /// ran. Called from the agent thread only (the one that reads
    /// `pending_model_swap` here). Returns true if a swap was applied.
    pub fn applyPendingModelSwap(self: *Session) bool {
        self.model_mutex.lock(self.io) catch return false;
        defer self.model_mutex.unlock(self.io);
        const swap = self.pending_model_swap orelse return false;
        self.pending_model_swap = null;
        self.model = swap.model;
        self.provider = swap.provider;
        self.thinking_level = swap.thinking;
        self.alloc.free(swap.provider_name);
        self.alloc.free(swap.model_name);
        return true;
    }

    /// Set the thinking level from another thread (GUI <select>). The level
    /// is captured at the start of every round, so a change made mid-turn
    /// takes effect at the NEXT round boundary — never mid-request. A staged
    /// model swap carries the level along, so a later model swap cannot undo
    /// this change; without a pending swap the plain field is written under
    /// the swap mutex (the round loop reads it under the same lock).
    pub fn setThinkingLevel(self: *Session, level: config.ThinkingLevel) void {
        self.model_mutex.lock(self.io) catch {
            // Mutex broken (should not happen): best-effort direct write,
            // same as the pre-mutex behavior.
            self.thinking_level = level;
            return;
        };
        defer self.model_mutex.unlock(self.io);
        if (self.pending_model_swap != null) {
            self.pending_model_swap.?.thinking = level;
            return;
        }
        self.thinking_level = level;
    }

    /// Snapshot of the active (model, thinking level) under the swap mutex —
    /// safe to read from another thread mid-turn. Reports the STAGED model
    /// when a mid-turn swap is pending: from the user's point of view the
    /// switch already happened (it takes effect at the next round boundary),
    /// so get_state / cycle_model must agree with the UI's <select>.
    pub fn modelSnapshot(self: *Session) struct {
        model: *const config.Config.Model,
        thinking: config.ThinkingLevel,
    } {
        self.model_mutex.lock(self.io) catch {};
        defer self.model_mutex.unlock(self.io);
        if (self.pending_model_swap) |swap| {
            return .{ .model = swap.model, .thinking = swap.thinking };
        }
        return .{ .model = self.model, .thinking = self.thinking_level };
    }

    /// pi restoreQueuedMessagesToEditor: take EVERY queued message
    /// (steering first, then follow-up) and return them joined with "\n\n".
    /// The TUI's ESC (while working) and alt+up restore the queues into the
    /// editor instead of losing them.
    pub fn restoreQueued(self: *Session) ?[]u8 {
        self.queue_mutex.lock(self.io) catch return null;
        defer self.queue_mutex.unlock(self.io);
        const total = self.steering_queue.items.len + self.followup_queue.items.len;
        if (total == 0) return null;
        defer {
            for (self.steering_queue.items) |t| self.alloc.free(t);
            self.steering_queue.clearRetainingCapacity();
            for (self.followup_queue.items) |t| self.alloc.free(t);
            self.followup_queue.clearRetainingCapacity();
        }
        var joined = std.ArrayListUnmanaged(u8).empty;
        errdefer joined.deinit(self.alloc);
        var first = true;
        for (self.steering_queue.items) |t| {
            if (!first) joined.appendSlice(self.alloc, "\n\n") catch {
                joined.deinit(self.alloc);
                return null;
            };
            first = false;
            joined.appendSlice(self.alloc, t) catch {
                joined.deinit(self.alloc);
                return null;
            };
        }
        for (self.followup_queue.items) |t| {
            if (!first) joined.appendSlice(self.alloc, "\n\n") catch {
                joined.deinit(self.alloc);
                return null;
            };
            first = false;
            joined.appendSlice(self.alloc, t) catch {
                joined.deinit(self.alloc);
                return null;
            };
        }
        return joined.toOwnedSlice(self.alloc) catch null;
    }

    /// Remove ONE queued message by its position in the peek order
    /// (steering first, then follow-up — the order queuedPeek returns and
    /// the web's pending rows render). Returns the removed text (owned by
    /// the caller) so the client can put it back into the composer; null
    /// when the index is out of range (queue changed under the click).
    pub fn removeQueuedAt(self: *Session, index: usize) ?[]u8 {
        self.queue_mutex.lock(self.io) catch return null;
        defer self.queue_mutex.unlock(self.io);
        if (index < self.steering_queue.items.len) {
            return self.steering_queue.orderedRemove(index);
        }
        const fi = index - self.steering_queue.items.len;
        if (fi < self.followup_queue.items.len) {
            return self.followup_queue.orderedRemove(fi);
        }
        return null;
    }

    /// Queue `text` to steer the running turn (watcher thread; copies).
    pub fn queueSteering(self: *Session, text: []const u8) void {
        const copy = self.alloc.dupe(u8, text) catch return;
        self.queue_mutex.lock(self.io) catch {
            self.alloc.free(copy);
            return;
        };
        defer self.queue_mutex.unlock(self.io);
        self.steering_queue.append(self.alloc, copy) catch {
            self.alloc.free(copy);
            return;
        };
    }

    /// Queue `text` to run as a new turn after the current one (watcher thread).
    pub fn queueFollowUp(self: *Session, text: []const u8) void {
        const copy = self.alloc.dupe(u8, text) catch return;
        self.queue_mutex.lock(self.io) catch {
            self.alloc.free(copy);
            return;
        };
        defer self.queue_mutex.unlock(self.io);
        self.followup_queue.append(self.alloc, copy) catch {
            self.alloc.free(copy);
            return;
        };
    }

    /// One queued message with its queue kind (pi pendingMessage display).
    pub const QueuedMessage = struct {
        text: []u8,
        mode: enum { steer, followUp },
    };

    /// Peek at every queued message (steering first, then follow-up)
    /// WITHOUT draining: the TUI renders the dim "Steering: ..." /
    /// "Follow-up: ..." pending rows (pi updatePendingMessagesDisplay).
    /// Caller owns every text and the slice.
    pub fn queuedPeek(self: *Session) []QueuedMessage {
        self.queue_mutex.lock(self.io) catch return &.{};
        defer self.queue_mutex.unlock(self.io);
        var out = std.ArrayListUnmanaged(QueuedMessage).empty;
        defer out.deinit(self.alloc);
        for (self.steering_queue.items) |t| {
            out.append(self.alloc, .{ .text = self.alloc.dupe(u8, t) catch break, .mode = .steer }) catch break;
        }
        for (self.followup_queue.items) |t| {
            out.append(self.alloc, .{ .text = self.alloc.dupe(u8, t) catch break, .mode = .followUp }) catch break;
        }
        return out.toOwnedSlice(self.alloc) catch &.{};
    }

    /// Drop every queued steering/follow-up message (pi clearQueue, RPC
    /// mode `clear_queue` command). Returns the number removed.
    pub fn clearQueue(self: *Session) usize {
        self.queue_mutex.lock(self.io) catch return 0;
        defer self.queue_mutex.unlock(self.io);
        const n = self.steering_queue.items.len + self.followup_queue.items.len;
        for (self.steering_queue.items) |t| self.alloc.free(t);
        self.steering_queue.clearRetainingCapacity();
        for (self.followup_queue.items) |t| self.alloc.free(t);
        self.followup_queue.clearRetainingCapacity();
        return n;
    }

    /// Total queued message count (steering + follow-up).
    pub fn queuedPeekLen(self: *Session) usize {
        self.queue_mutex.lock(self.io) catch return 0;
        defer self.queue_mutex.unlock(self.io);
        return self.steering_queue.items.len + self.followup_queue.items.len;
    }

    /// Number of DISPLAY rows the queued messages will occupy above the
    /// editor at `width`: each queued text is wrapped to the width, so a
    /// long (or multi-line) message takes more than one row. The TUI
    /// reserves this many layout rows; wrapping to one row would clip the
    /// message and the layout would push the bottom off-screen.
    pub fn queuedPeekRows(self: *Session, width: usize) usize {
        self.queue_mutex.lock(self.io) catch return 0;
        defer self.queue_mutex.unlock(self.io);
        const wrap = struct {
            fn count(s: []const u8, w: usize) usize {
                if (w == 0) return 1;
                var rows: usize = 0;
                var start: usize = 0;
                while (start < s.len) {
                    rows += 1;
                    var end = start;
                    var cw_sum: usize = 0;
                    var last_space: ?usize = null;
                    while (end < s.len) {
                        if (s[end] == '\n') break; // explicit newline always breaks
                        const ce = wmod.nextCharEnd(s, end);
                        const chw = wmod.visualWidth(s[end..ce]);
                        if (cw_sum + chw > w) break;
                        if (s[end] == ' ') last_space = end;
                        cw_sum += chw;
                        end = ce;
                    }
                    var brk: usize = 0;
                    if (end < s.len and s[end] == '\n') {
                        brk = end + 1; // consume the newline
                    } else if (end < s.len and last_space != null and last_space.? > start) {
                        brk = last_space.? + 1;
                    } else {
                        brk = end;
                    }
                    if (brk <= start) brk = wmod.nextCharEnd(s, start);
                    start = brk;
                }
                return if (rows == 0) 1 else rows;
            }
        }.count;
        var total: usize = 0;
        for (self.steering_queue.items) |t| {
            const w: usize = if (width > 10) width - 10 else 1; // "Steering: "
            total += wrap(t, w);
        }
        for (self.followup_queue.items) |t| {
            const w: usize = if (width > 11) width - 11 else 1; // "Follow-up: "
            total += wrap(t, w);
        }
        return total;
    }

    /// Number of queued follow-up messages (steering drains invisibly).
    pub fn followUpCount(self: *Session) usize {
        self.queue_mutex.lock(self.io) catch return 0;
        defer self.queue_mutex.unlock(self.io);
        return self.followup_queue.items.len;
    }

    fn freeTextSlice(self: *Session, texts: [][]u8) void {
        for (texts) |t| self.alloc.free(t);
        if (texts.len > 0) self.alloc.free(texts);
    }

    /// Drain queued steering messages according to `steering_mode_all`
    /// (pi PendingMessageQueue.drain; agent thread owns the returned texts).
    fn drainSteering(self: *Session) ![][]u8 {
        self.queue_mutex.lock(self.io) catch return error.LockFailed;
        defer self.queue_mutex.unlock(self.io);
        if (self.steering_mode_all) {
            return self.steering_queue.toOwnedSlice(self.alloc);
        }
        if (self.steering_queue.items.len == 0) return &.{};
        const one = self.steering_queue.orderedRemove(0);
        const out = self.alloc.alloc([]u8, 1) catch {
            // OOM: put it back so the message is not lost
            self.steering_queue.insert(self.alloc, 0, one) catch self.alloc.free(one);
            return error.OutOfMemory;
        };
        out[0] = one;
        return out;
    }

    /// Take the oldest follow-up message, or null. Public: the TUI's
    /// alt+up "restore queued messages" pulls it back into the editor.
    pub fn drainFollowUp(self: *Session) ?[]u8 {
        self.queue_mutex.lock(self.io) catch return null;
        defer self.queue_mutex.unlock(self.io);
        if (self.followup_queue.items.len == 0) return null;
        return self.followup_queue.orderedRemove(0);
    }

    /// All follow-up messages (mode "all") or just the oldest one
    /// (mode "one-at-a-time" — the rest stay queued).
    fn drainFollowUpAll(self: *Session) ![][]u8 {
        self.queue_mutex.lock(self.io) catch return error.LockFailed;
        defer self.queue_mutex.unlock(self.io);
        if (self.follow_up_mode_all) {
            return self.followup_queue.toOwnedSlice(self.alloc);
        }
        if (self.followup_queue.items.len == 0) return &.{};
        const one = self.followup_queue.orderedRemove(0);
        const out = self.alloc.alloc([]u8, 1) catch {
            // OOM: put it back so the message is not lost
            self.followup_queue.insert(self.alloc, 0, one) catch self.alloc.free(one);
            return error.OutOfMemory;
        };
        out[0] = one;
        return out;
    }

    /// Append already-drained steering texts to the context as user messages
    /// and emit `steering_injected` for each (TUI + Web UI upgrade their
    /// pending row at THIS moment, not at queue time, so a message dequeued
    /// with alt+up before injection never appears in the transcript).
    fn injectSteeringTexts(self: *Session, texts: []const []u8) !usize {
        var injected: usize = 0;
        for (texts) |t| {
            var user_msg = msg.Message.init(self.alloc);
            defer user_msg.deinit();
            user_msg.role = .user;
            user_msg.timestamp_ms = ss.nowMs(self.io);
            try user_msg.blocks.append(.{ .text = try self.alloc.dupe(u8, t) });
            try self.appendAndRecord(&user_msg);
            injected += 1;
            const ev_copy = self.alloc.dupe(u8, t) catch continue;
            self.pushTurnEvent(.{ .steering_injected = ev_copy });
            // Live web clients upgrade their dim "Steering:" pending row to
            // a real user block on this event (the TUI learns it via the
            // recorded turn event instead).
            const esc = self.jsonEscaped(t) catch continue;
            defer self.alloc.free(esc);
            self.jsonEvent("{{\"type\":\"steering_injected\",\"text\":\"{s}\",\"role\":\"user\"}}", .{esc});
        }
        return injected;
    }

    /// Drain and inject queued steering messages into the context as user
    /// messages (pi: the steering drain before each LLM request). Returns the
    /// number of messages injected.
    pub fn drainSteeringIntoContext(self: *Session) !usize {
        const texts = try self.drainSteering();
        defer self.freeTextSlice(texts);
        return self.injectSteeringTexts(texts);
    }

    /// Hand the recorded turn events to the caller, oldest first. The caller
    /// owns the slice and every event in it: `deinit` each event, then free
    /// the slice, both with the session allocator.
    pub fn takeTurnEvents(self: *Session) []TurnEvent {
        self.turn_events_mutex.lock(self.io) catch return &.{};
        defer self.turn_events_mutex.unlock(self.io);
        return self.turn_events.toOwnedSlice(self.alloc) catch {
            // Out of memory: drop the events instead of handing out a part.
            self.clearTurnEvents();
            return &.{};
        };
    }

    fn clearTurnEvents(self: *Session) void {
        self.turn_events_mutex.lock(self.io) catch {};
        defer self.turn_events_mutex.unlock(self.io);
        for (self.turn_events.items) |ev| ev.deinit(self.alloc);
        self.turn_events.clearRetainingCapacity();
    }

    /// Append `ev` (taking ownership) and tell the front end.
    fn pushTurnEvent(self: *Session, ev: TurnEvent) void {
        self.turn_events_mutex.lock(self.io) catch {
            ev.deinit(self.alloc);
            return;
        };
        var ok = true;
        self.turn_events.append(self.alloc, ev) catch {
            ev.deinit(self.alloc);
            ok = false;
        };
        self.turn_events_mutex.unlock(self.io);
        if (!ok) return;
        // Outside the lock: emit runs the front-end callback, which takes
        // the queue again (drainTurnEvents → takeTurnEvents).
        self.emit(.turn_event, "");
    }

    /// Record a text-like turn event with a copy of `s`. Empty text is skipped.
    fn recordText(self: *Session, kind: enum { thinking, text, note }, s: []const u8) void {
        if (!self.record_turn_events or s.len == 0) return;
        const copy = self.alloc.dupe(u8, s) catch return;
        self.pushTurnEvent(switch (kind) {
            .thinking => .{ .thinking = copy },
            .text => .{ .text = copy },
            .note => .{ .note = copy },
        });
    }

    fn recordToolStart(self: *Session, tc: msg.ToolCall) void {
        if (!self.record_turn_events) return;
        const id = self.alloc.dupe(u8, tc.id) catch return;
        const name = self.alloc.dupe(u8, tc.name) catch {
            self.alloc.free(id);
            return;
        };
        const arguments = self.alloc.dupe(u8, tc.arguments) catch {
            self.alloc.free(id);
            self.alloc.free(name);
            return;
        };
        self.pushTurnEvent(.{ .tool_start = .{ .id = id, .name = name, .arguments = arguments } });
    }

    fn recordToolResult(self: *Session, id: []const u8, content: []const u8, is_error: bool, duration_ms: u64, image_data: ?[]const u8, image_mime: ?[]const u8) void {
        if (!self.record_turn_events) return;
        const id_copy = self.alloc.dupe(u8, id) catch return;
        const content_copy = self.alloc.dupe(u8, content) catch {
            self.alloc.free(id_copy);
            return;
        };
        const img_data_dup: ?[]u8 = if (image_data) |d| self.alloc.dupe(u8, d) catch null else null;
        const img_mime_dup: ?[]u8 = if (image_mime) |m| self.alloc.dupe(u8, m) catch null else null;
        self.pushTurnEvent(.{ .tool_result = .{
            .id = id_copy,
            .content = content_copy,
            .is_error = is_error,
            .duration_ms = duration_ms,
            .image_data = img_data_dup,
            .image_mime = img_mime_dup,
        } });
    }

    /// Provider-layer retry hook: discard everything the failed attempt
    /// streamed so the retry starts from a clean slate. Without this, a
    /// mid-stream transport failure followed by a retry would APPEND the
    /// retry's deltas to the truncated attempt's output (duplicated text,
    /// misaligned tool-call argument JSON). The TUI's live preview resets
    /// with the buffers (streamHasContent goes false, the next delta
    /// repaints from zero).
    pub fn resetStream(self: *Session) void {
        // GUI hint: the provider is about to RETRY the round after a
        // mid-stream drop. The buffers above reset silently (TUI repaints
        // from zero), but the web frontend kept the failed attempt's
        // partial thinking/text — the retry's deltas then produced the same
        // sentence twice (fragment above 思考, full text below it). Emit a
        // marker so the frontend can drop its stale partials too.
        self.jsonEvent("{{\"type\":\"stream_reset\"}}", .{});
        self.stream_text.clearRetainingCapacity();
        self.stream_thinking.clearRetainingCapacity();
        for (self.stream_tools.items) |*tc| {
            self.alloc.free(tc.id);
            self.alloc.free(tc.name);
            self.alloc.free(tc.arguments);
        }
        self.stream_tools.clearRetainingCapacity();
        self.stream_usage = null;
        self.stream_finish = null;
        self.tool_args_last_ms = 0;
        self.tool_args_last_len = 0;
    }

    /// Free any live tool output buffers (session teardown).
    pub fn resetLiveToolOutputs(self: *Session) void {
        self.live_tool_mutex.lock(self.io) catch {};
        defer self.live_tool_mutex.unlock(self.io);
        for (&self.live_tool_outputs) |*buf| {
            if (buf.*) |b| {
                b.deinit();
                buf.* = null;
            }
        }
    }

    /// Shell reader-thread callback (pi: tool_execution_update with
    /// partialResult). Appends the chunk to this call's live buffer and,
    /// throttled to 100 ms, pushes a tool_update turn event carrying the
    /// FULL output so far — the TUI paints it into the pending card. The
    /// final result still arrives via tool_result (the card repaints from
    /// the authoritative content).
    /// Carried in the shell callback ctx: which session slot this call's
    /// reader threads belong to (parallel calls share the session, so the
    /// slot cannot live on the session itself).
    const LiveToolCtx = struct {
        session: *Session,
        slot: usize,
    };

    fn onToolOutput(data: []const u8, ctx: *anyopaque) void {
        const ltc: *LiveToolCtx = @ptrCast(@alignCast(ctx));
        const s = ltc.session;
        // Plain print mode: nobody consumes live output; skip accumulation.
        if (!s.record_turn_events and s.json_sink == null) return;
        const i: usize = ltc.slot;
        s.live_tool_mutex.lock(s.io) catch return;
        defer s.live_tool_mutex.unlock(s.io);
        if (s.live_tool_outputs[i] == null) {
            const new_buf = std.array_list.Managed(u8).init(s.alloc);
            s.live_tool_outputs[i] = new_buf;
        }
        s.live_tool_outputs[i].?.appendSlice(data) catch return;
        const now_ms = ss.nowMs(s.io);
        if (now_ms - s.live_tool_last_ms[i] < 100) return;
        const id = s.live_tool_ids[i] orelse return;
        s.live_tool_last_ms[i] = now_ms;
        // --mode json: pi emits tool_execution_update with partialResult.
        if (s.json_sink != null) {
            const esc_id = s.jsonEscaped(id) catch return;
            defer s.alloc.free(esc_id);
            const esc_out = s.jsonEscaped(s.live_tool_outputs[i].?.items) catch return;
            defer s.alloc.free(esc_out);
            s.jsonEvent("{{\"type\":\"tool_execution_update\",\"toolCallId\":\"{s}\",\"partialResult\":\"{s}\"}}", .{ esc_id, esc_out });
        }
        if (!s.record_turn_events) return;
        const id_copy = s.alloc.dupe(u8, id) catch return;
        const out_copy = s.alloc.dupe(u8, s.live_tool_outputs[i].?.items) catch {
            s.alloc.free(id_copy);
            return;
        };
        s.pushTurnEvent(.{ .tool_update = .{ .id = id_copy, .output = out_copy } });
    }

    /// Install the per-session abort flag + wire the exec_ctx closure to it.
    /// MUST be called after the Session has reached its FINAL address (init
    /// returns by value). Rpc.init callers invoke this alongside
    /// installContextGuard. Without a flag the session falls back to the
    /// global broadcast flag (SIGINT semantics) — single-session callers
    /// (TUI, CLI) can skip this entirely and behave exactly as before.
    pub fn installAbortFlag(self: *Session) void {
        self.abort_flag = &self.abort_flag_storage;
        self.abort_ctx = self;
        self.exec_ctx.abort_check = abortCheckCtx;
        self.exec_ctx.abort_ctx = self;
    }

    /// Closure target for exec_ctx.abort_check: reads THIS session's flag
    /// (ctx == self). Concurrent sessions each get their own closure, so a
    /// per-session stop never touches another session's turn.
    /// ctx == null (single-session TUI/CLI that never called
    /// installAbortFlag — init wires abort_check but abort_ctx only gets
    /// set later, and by-value init cannot capture `self`) falls back to
    /// the global SIGINT flag. Without this, the FIRST bash tool call in
    /// any TUI/CLI session dereferenced null and segfaulted the process.
    /// Test seam: execToolTimed is private (the tool round and toolThreadMain
    /// call it internally); test_rpc_gui_sequence exercises the abort gate
    /// through it. Production callers go through executeToolsParallel.
    pub fn execToolTimedPub(self: *Session, slot: usize, name: []const u8, id: []const u8, args_json: []const u8) tools.ToolResult {
        return self.execToolTimed(slot, name, id, args_json);
    }

    pub fn abortCheckCtx(ctx: ?*anyopaque) bool {
        if (ctx == null) return isAbortedGlobal();
        const self: *Session = @ptrCast(@alignCast(ctx.?));
        return self.isAborted();
    }

    /// Same check as abortCheckCtx but exported under a stable name for
    /// generic callers that only have `anytype` session (connect_guard's
    /// poll task): they comptime-reference `@TypeOf(session).abortCheckPub`
    /// and pass the session pointer as the ctx. Shims (WarmShim/EvalShim)
    /// provide their own field of the same name.
    pub const abortCheckPub = abortCheckCtx;

    pub fn isAborted(self: *Session) bool {
        if (self.abort_flag) |f| return f.load(.acquire);
        return g_abort.load(.acquire);
    }

    /// Per-session stop: sets THIS session's flag only (falls back to the
    /// global broadcast when no flag is installed — single-session
    /// embedding). The Rpc layer calls this for the GUI's ■.
    pub fn requestAbort(self: *Session) void {
        if (self.abort_flag) |f| {
            f.store(true, .release);
            return;
        }
        g_abort.store(true, .release);
    }

    pub fn clearAbort(self: *Session) void {
        if (self.abort_flag) |f| {
            f.store(false, .release);
            return;
        }
        g_abort.store(false, .release);
    }

    /// Route session output by kind and mode.
    pub fn emit(self: *Session, kind: OutputKind, text: []const u8) void {
        if (self.output_cb) |oc| {
            oc.fn_ptr(oc.user_data, kind, text);
            return;
        }
        if (self.quiet) return; // print mode: no streamed output at all
        switch (kind) {
            .text => {
                const stdout = std.Io.File.stdout();
                stdout.writeStreamingAll(self.io, text) catch {};
            },
            else => {},
        }
    }

    /// --mode json: write one structured event line to stdout (pi
    /// AgentSessionEvent / assistantMessageEvent shapes). Best-effort:
    /// output errors are ignored (broken pipe exits via SIGPIPE/EPIPE).
    /// memory_tool refresh callback: replace the <memory> block in the
    /// system prompt (or drop a stale one when the block is empty). The
    /// prompt is rebuilt around the SAME base text (the pre-memory prompt
    /// captured at session setup).
    pub fn rebuildMemoryBlock(self: *Session, block: []const u8) void {
        // The base is the current prompt minus any existing <memory> block.
        const cur = self.context.system_prompt;
        var base: []const u8 = cur;
        if (std.mem.lastIndexOf(u8, cur, "\n\n<memory>")) |idx| {
            base = cur[0..idx];
        }
        if (block.len == 0) {
            if (base.len == cur.len) return; // nothing to drop
            self.setSystemPrompt(base) catch {};
            return;
        }
        const joined = std.fmt.allocPrint(self.alloc, "{s}\n\n{s}", .{ base, block }) catch return;
        defer self.alloc.free(joined);
        self.setSystemPrompt(joined) catch {};
    }

    /// One system-note event (frontend status line; the GUI shows it as a
    /// system row). Used by the goal loop outside a turn.
    pub fn noteJson(self: *Session, kind: []const u8, text: []const u8) void {
        const esc = self.jsonEscaped(text) catch return;
        defer self.alloc.free(esc);
        const ek = self.jsonEscaped(kind) catch return;
        defer self.alloc.free(ek);
        self.jsonEvent("{{\"type\":\"system_note\",\"kind\":\"{s}\",\"text\":\"{s}\"}}", .{ ek, esc });
    }

    fn jsonEvent(self: *Session, comptime fmt: []const u8, args: anytype) void {
        if (self.json_sink) |sink| {
            const line = std.fmt.allocPrint(self.alloc, fmt, args) catch return;
            defer self.alloc.free(line);
            sink.write(sink.ctx, line);
        }
    }

    /// Write a pre-built event line to the JSON sink (the caller owns and
    /// frees `line` afterwards). Used by the RPC layer to emit structured
    /// events whose payload it assembles itself (e.g. the idle-steer
    /// promotion announces steering_injected before starting the turn).
    pub fn jsonLine(self: *Session, line: []const u8) void {
        if (self.json_sink) |sink| {
            sink.write(sink.ctx, line);
        }
    }

    fn jsonEscaped(self: *Session, text: []const u8) ![]u8 {
        var out = std.array_list.Managed(u8).init(self.alloc);
        errdefer out.deinit();
        for (text) |c| {
            switch (c) {
                '"' => try out.appendSlice("\\\""),
                '\\' => try out.appendSlice("\\\\"),
                '\n' => try out.appendSlice("\\n"),
                '\r' => try out.appendSlice("\\r"),
                '\t' => try out.appendSlice("\\t"),
                else => {
                    if (c < 0x20) {
                        var buf: [8]u8 = undefined;
                        const w = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable;
                        try out.appendSlice(w);
                    } else {
                        try out.append(c);
                    }
                },
            }
        }
        return out.toOwnedSlice();
    }

    fn jsonUsage(self: *Session) []const u8 {
        const u = self.stream_usage orelse return "null";
        return std.fmt.allocPrint(
            self.alloc,
            "{{\"input\":{d},\"output\":{d},\"cacheRead\":{d},\"cacheWrite\":{d},\"total\":{d},\"context\":{d},\"cost\":{{\"total\":{d:.6}}}}}",
            .{ u.input, u.output, u.cache_read, u.cache_write, u.total, u.context, u.cost },
        ) catch return "null";
    }

    /// Rough context size estimate (chars/4 heuristic, pi-quality is not
    /// required for the watermark display).
    pub fn contextTokens(self: *Session) usize {
        var total: usize = self.context.system_prompt.len / 4;
        for (self.context.messages.items) |m| {
            for (m.blocks.items) |b| {
                switch (b) {
                    .text => |t| total += t.len / 4,
                    .thinking => |t| total += t.len / 4,
                    .tool_call => |tc| total += (tc.name.len + tc.arguments.len) / 4,
                    .tool_result => |tr| total += tr.content.len / 4,
                    .image => |img| total += @min(img.data.len / 4, 2000),
                }
            }
        }
        return total;
    }

    /// Context usage as a fraction of the model window (0.0 - 1.0+).
    pub fn contextPressure(self: *Session) f64 {
        if (self.model.context_window == 0) return 0;
        return @as(f64, @floatFromInt(self.contextTokens())) /
            @as(f64, @floatFromInt(self.model.context_window));
    }

    /// Append to context and record to the session file.
    fn appendAndRecord(self: *Session, m: *msg.Message) !void {
        if (m.timestamp_ms == 0) m.timestamp_ms = ss.nowMs(self.io);
        if (self.context_guard) |g| g.lock(self.io) catch {};
        defer if (self.context_guard) |g| g.unlock(self.io);
        if (self.store) |st| st.recordMessage(m);
        try self.context.append(m.*);
    }

    /// Swap in a (new or reopened) session store: clear the live context and
    /// replay the store's active branch. The previous store, if any, is
    /// deinit'd by the caller (ownership stays with the caller).
    pub fn adoptStore(self: *Session, st: *ss.Store) !void {
        if (self.context_guard) |g| g.lock(self.io) catch {};
        defer if (self.context_guard) |g| g.unlock(self.io);
        for (self.context.messages.items) |*m| m.deinit();
        self.context.messages.clearRetainingCapacity();
        self.store = st;
        const branch = st.branchMessages(self.alloc) catch return;
        defer branch.deinit(self.alloc);
        for (branch.messages) |m| try self.context.append(m);
        // Tools follow the session's project (the store's cwd comes from the
        // session file header) so cross-project switches execute bash/write
        // in the right directory. Dupe: the store keeps ownership of its own.
        if (st.cwd.len > 0) {
            const c = self.alloc.dupe(u8, st.cwd) catch return;
            self.setCwd(c);
        }
    }

    /// Point tool execution at a new working directory (cross-project
    /// session switch). Takes ownership of the dupe.
    pub fn setCwd(self: *Session, cwd: []const u8) void {
        if (self.cwd_owned) self.alloc.free(self.exec_ctx.cwd);
        self.exec_ctx.cwd = cwd;
        self.cwd_owned = true;
    }

    /// Rebuild the live context from the current store's active branch
    /// (compaction-aware). Used after a compaction entry is recorded.
    fn rebuildContextFromStore(self: *Session) !void {
        const st = self.store orelse return;
        if (self.context_guard) |g| g.lock(self.io) catch {};
        defer if (self.context_guard) |g| g.unlock(self.io);
        for (self.context.messages.items) |*m| m.deinit();
        self.context.messages.clearRetainingCapacity();
        const branch = try st.branchMessages(self.alloc);
        defer branch.deinit(self.alloc);
        for (branch.messages) |m| try self.context.append(m);
    }

    /// Find the context index where retained messages begin (pi: findCutPoint).
    /// Walks backward from newest accumulating chars/4 estimates until
    /// keep_recent_tokens is reached, then snaps to the closest valid cut point
    /// (a user/assistant message, never a bare tool result).
    ///
    /// Small-window edge (pi parity): shouldCompact triggers on
    /// `ctx + reserve > window`, but this function cuts on keep_recent_tokens.
    /// When the whole context is smaller than keep_recent_tokens (window <
    /// keep + reserve, i.e. tiny local models or a lowered contextWindow) the
    /// backward walk never reaches the threshold, `cut` stayed at the first cut
    /// point (usually 0), and runCompactionReasoned bailed on `cut <= boundary`
    /// — auto-compaction spun every round without compacting. In that case the
    /// retention budget shrinks to what the window actually affords
    /// (`ctx - reserve`, floored at 1) so the walk terminates at a real cut and
    /// the compaction does its job.
    fn findCutIndex(self: *Session) usize {
        const msgs = self.context.messages.items;
        const L: usize = msgs.len;
        var cut_points = std.array_list.Managed(usize).init(self.alloc);
        defer cut_points.deinit();
        for (msgs, 0..) |m, i| {
            if (m.role == .user or m.role == .assistant) {
                cut_points.append(i) catch {};
            }
        }
        if (cut_points.items.len == 0) return 0;
        // Effective retention target: keep_recent_tokens, but never more than
        // the window affords once compaction has been triggered (see above).
        // The budget must be measured in the SAME unit the backward walk
        // accumulates (estimateTokens = chars/4 per message), not
        // estimateContextTokens (which trusts the last assistant usage.total —
        // a much larger number that includes the system prompt and tool
        // schemas). Mixing the two made the target unreachable in the small
        // -window case, so the walk still ran to the start and returned cut=0.
        var target: u64 = self.compaction.keep_recent_tokens;
        if (target > 1) {
            var walk_total: u64 = 0;
            for (msgs) |m| walk_total += compact.estimateTokens(&m);
            const afford = if (walk_total > self.compaction.reserve_tokens)
                walk_total - self.compaction.reserve_tokens
            else
                1;
            if (afford < target) target = afford;
        }
        var accumulated: u64 = 0;
        var cut: usize = cut_points.items[0];
        var i: usize = L;
        while (i > 0) {
            i -= 1;
            const tok = compact.estimateTokens(&msgs[i]);
            if (tok == 0) continue;
            accumulated += tok;
            if (accumulated >= target) {
                var found = false;
                for (cut_points.items) |cp| {
                    if (cp >= i) {
                        cut = cp;
                        found = true;
                        break;
                    }
                }
                if (!found) cut = cut_points.items[cut_points.items.len - 1];
                break;
            }
        }
        return cut;
    }

    /// Cut point for a MANUAL compaction (pi /compact): ignore
    /// keep_recent_tokens and summarize everything before the last user
    /// turn, so the user's explicit request always does something as long
    /// as there is more than one turn. Returns 0 when there is no earlier
    /// turn to cut at.
    fn findCutIndexManual(self: *Session) usize {
        const msgs = self.context.messages.items;
        // Index of the last user message.
        var last_user: ?usize = null;
        for (msgs, 0..) |m, i| {
            if (m.role == .user) last_user = i;
        }
        const lu = last_user orelse return 0;
        // The earliest user turn at or after... we want the cut AT the last
        // user message — but only if something precedes it that is worth
        // summarizing (an earlier user/assistant turn).
        var has_earlier = false;
        for (msgs[0..lu]) |m| {
            if (m.role == .user or m.role == .assistant) has_earlier = true;
        }
        return if (has_earlier) lu else 0;
    }

    /// Run (or force) a compaction. Returns its display data (tokens before
    /// it + the summarization usage), or null when nothing was compacted.
    /// `custom` optionally focuses the summary.
    pub fn runCompaction(self: *Session, custom: ?[]const u8) !?ss.CompactionInfo {
        return self.runCompactionReasoned(custom, "manual");
    }

    pub fn runCompactionReasoned(self: *Session, custom: ?[]const u8, reason: []const u8) !?ss.CompactionInfo {
        self.compacting.store(true, .release);
        defer self.compacting.store(false, .release);
        // pi session_before_compact: {"cancel":true} aborts the compaction.
        if (events.getGlobal()) |bus| {
            if (bus.emitBlocking(.{ .before_compact = .{ .reason = reason } })) |why| {
                bus.alloc.free(why);
                return error.CompactCancelled;
            }
        }
        self.jsonEvent("{{\"type\":\"compaction_start\",\"reason\":\"{s}\"}}", .{reason});
        defer self.jsonEvent("{{\"type\":\"compaction_end\",\"reason\":\"{s}\"}}", .{reason});
        if (events.getGlobal()) |bus| bus.emit(.compaction);
        const st = self.store orelse return null;
        const msgs = self.context.messages.items;
        const L: usize = msgs.len;
        if (L < 2) return null;

        // Iterative compaction (pi prepareCompaction): if the branch already
        // has a compaction entry, the context starts with its synthetic
        // summary message (index 0). The summary is passed as
        // `previous_summary` so the new one merges with it, and the summary
        // message itself is excluded from what gets re-summarized
        // (pi: boundaryStart = prevCompactionIndex + 1).
        const previous_summary: ?[]u8 = st.lastCompactionSummary(self.alloc);
        defer if (previous_summary) |ps| self.alloc.free(ps);
        const boundary: usize = if (previous_summary != null) 1 else 0;

        // A manual compaction ("manual": the user hit /compact or the GUI
        // button) ignores keep_recent_tokens — otherwise a short conversation
        // answered "nothing to compact" to an explicit request. Threshold /
        // overflow / length triggers keep the token-based cut.
        const manual = std.mem.eql(u8, reason, "manual");
        const cut = if (manual) self.findCutIndexManual() else self.findCutIndex();
        if (cut <= boundary) return null; // nothing to summarize

        // Map the first kept context message to its store entry id. The
        // live context is built from branchMessages in order, so its ids
        // (null for synthetic summary messages) are index-aligned.
        const branch = try st.branchMessages(self.alloc);
        defer branch.deinit(self.alloc);
        const ids = branch.ids;
        const M: usize = ids.len;
        if (M < L or cut > L - 1) return null;
        // Walk back from the cut point to the nearest real entry id (the
        // synthetic summary message has no store entry of its own).
        var first_kept_idx = cut;
        while (first_kept_idx > 0 and ids[first_kept_idx] == null) first_kept_idx -= 1;
        const first_kept_id = ids[first_kept_idx] orelse return null;

        // File tracking across the whole conversation.
        var ops = compact.FileOps.init(self.alloc) catch return null;
        defer ops.deinit();
        for (msgs) |m| compact.extractFileOpsFromMessage(&m, &ops);
        const lists = compact.computeFileLists(self.alloc, &ops) catch return null;
        defer {
            self.alloc.free(lists.read);
            self.alloc.free(lists.modified);
        }

        const tokens_before = compact.estimateContextTokens(msgs);

        // Summarize the prefix that will be dropped (excluding the
        // previous synthetic summary, which is merged instead).
        const summary = compact.generateSummary(
            self.alloc,
            self.io,
            self.provider,
            self.model.id,
            msgs[boundary..cut],
            previous_summary,
            custom,
            abortCheckCtx,
            self,
            self.model.max_tokens,
        ) catch |e| {
            if (e == error.Aborted) return null;
            // Surface the concrete failure (HTTP status + server body, e.g.
            // a 429 quota message with its reset time) to event-stream
            // clients — TUI and web used to reduce this to a bare
            // "compaction failed" while the real reason only appeared on
            // the process's stderr. Emitted BEFORE the compaction_end
            // defer so clients see start → error → end in order; the
            // frontend clears its compacting spinner on compaction_end.
            if (self.compaction_error_message) |old| self.alloc.free(old);
            self.compaction_error_message = null;
            if (self.provider.lastErrorText().len > 0) {
                self.compaction_error_message = self.alloc.dupe(u8, self.provider.lastErrorText()) catch null;
            }
            if (self.compaction_error_message) |cem| {
                var fbuf: [512]u8 = undefined;
                const detail = sse.formatDetail(cem, &fbuf, 300);
                if (detail.len > 0) {
                    const esc = self.jsonEscaped(detail) catch null;
                    if (esc) |e2| {
                        defer self.alloc.free(e2);
                        self.jsonEvent("{{\"type\":\"compaction_error\",\"message\":\"{s}\"}}", .{e2});
                    }
                }
            }
            return e;
        };
        defer self.alloc.free(summary.text);

        var full = std.array_list.Managed(u8).init(self.alloc);
        defer full.deinit();
        try full.appendSlice(summary.text);
        try compact.formatFileOperations(&full, lists.read, lists.modified);
        const summary_owned = try full.toOwnedSlice();
        defer self.alloc.free(summary_owned);

        st.recordCompaction(summary_owned, first_kept_id, tokens_before, lists, summary.usage);
        try self.rebuildContextFromStore();
        // pi getContextUsage: until the next assistant response, the context
        // size is unknown (the footer shows `?/window`).
        self.context_unknown = true;
        const info = ss.CompactionInfo{ .tokens_before = tokens_before, .usage = summary.usage };
        if (self.record_turn_events) self.pushTurnEvent(.{ .compaction = info });
        return info;
    }

    /// pi isRecoverableLength: the round was cut by finish_reason=length while
    /// the model's output budget (max_tokens) still had room — the truncation
    /// came from context pressure or a provider-side cap, not from the model
    /// choosing to stop. True exactly once per turn (the `length_recovered`
    /// flag is set by the caller before re-entering the loop).
    pub fn isRecoverableLength(self: *Session) bool {
        if (self.stream_finish != .length) return false;
        if (self.length_recovered) return false;
        const out_tokens = self.stream_usage orelse msg.Usage{};
        return out_tokens.output < self.model.max_tokens;
    }

    /// Backoff for the Nth empty-response retry (1-indexed): 1s, 2s, 4s.
    /// Exponential, matching pi's retry schedule. Factored out so it is
    /// unit-testable without driving a full runPrompt.
    pub fn emptyRetryDelayMs(attempt: usize) i64 {
        return 1000 * @as(i64, @intCast(std.math.pow(u64, 2, @max(attempt, 1) - 1)));
    }

    /// Backoff for the Nth agent-layer transport retry (pi retryAssistantCall
    /// baseDelayMs=2000): 2s, 4s, 8s. The provider layer has already done its
    /// own short-backoff retries by the time this runs.
    pub fn transportRetryDelayMs(attempt: usize) i64 {
        return (config.RetrySettings{}).agentDelayMs(@max(attempt, 1));
    }

    /// Snapshot of an in-progress auto-retry, for the UI (pi RetryStatusIndicator
    /// reads the same three values off `auto_retry_start`).
    pub const RetryView = struct {
        attempt: u32,
        max: u32,
        /// Epoch ms (ss.nowMs clock) when the backoff ends; the UI renders the
        /// remaining seconds from this.
        deadline_ms: i64,
        /// Short reason text ("HttpError: stream stalled: no data for 5s").
        reason: []const u8,
    };

    /// Publish a retry countdown (agent thread, before the backoff sleep).
    /// `reason` is copied into a fixed buffer: no allocation, so the reader
    /// on another thread never sees a freed slice. attempt is 1-based.
    pub fn retryBegin(self: *Session, attempt: usize, max: usize, deadline_ms: i64, reason: []const u8) void {
        const n = @min(reason.len, self.retry_reason_buf.len);
        @memcpy(self.retry_reason_buf[0..n], reason[0..n]);
        self.retry_reason_len.store(@intCast(n), .release);
        self.retry_deadline_ms.store(deadline_ms, .release);
        const word = (@as(u64, @intCast(attempt)) << 48) | (@as(u64, @intCast(max)) << 32);
        self.retry_packed.store(word, .release);
    }

    /// Clear the countdown (agent thread, after the sleep / on abort).
    pub fn retryEnd(self: *Session) void {
        self.retry_packed.store(0, .release);
    }

    /// Backoff sleep with a published countdown. Publishes (attempt, max,
    /// deadline, reason) so the TUI border can show `Retrying (n/m) in Ns...`,
    /// sleeps in abort-aware 200 ms steps, then clears the countdown.
    /// Returns false when the user aborted during the wait.
    fn retrySleep(self: *Session, attempt: usize, max: usize, delay_ms: i64, reason: []const u8) bool {
        self.retryBegin(attempt, max, ss.nowMs(self.io) + delay_ms, reason);
        defer self.retryEnd();
        var slept: i64 = 0;
        while (slept < delay_ms) {
            if (self.isAborted()) return false;
            const step: i64 = @min(200, delay_ms - slept);
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(step), .real) catch return !self.isAborted();
            slept += step;
        }
        return !self.isAborted();
    }

    /// Read the countdown (any thread). null when no retry is in progress.
    pub fn retryView(self: *Session) ?RetryView {
        const p = self.retry_packed.load(.acquire);
        if (p == 0) return null;
        return .{
            .attempt = @intCast((p >> 48) & 0xffff),
            .max = @intCast((p >> 32) & 0xffff),
            .deadline_ms = self.retry_deadline_ms.load(.acquire),
            .reason = self.retry_reason_buf[0..@min(self.retry_reason_len.load(.acquire), self.retry_reason_buf.len)],
        };
    }

    /// pi isRetryableAssistantError (RETRYABLE_PROVIDER_ERROR_PATTERN):
    /// transport-level round failures worth a second budget at the agent
    /// layer. Zig collapses the whole fetch/connect/stream failure surface
    /// into a handful of errors, so this is an allowlist over those; HTTP
    /// status errors carry no Zig error (the provider retries them itself
    /// and surfaces HttpError only after ITS budget is exhausted — retrying
    /// again here matches pi, where a failed response IS an error message
    /// re-judged by the same pattern list).
    // ---- plan mode: read-only bash filtering (qmx/pi-plan-mode parity) ----
    const SAFE_BASH = [_][]const u8{
        "cat",    "ls",     "grep", "find", "head", "tail",  "wc",   "pwd", "echo",
        "printf", "file",   "stat", "du",   "df",   "which", "type", "env", "printenv",
        "uname",  "whoami", "date",
    };
    const MUTATING_GIT = [_][]const u8{
        "git commit", "git push",        "git pull",      "git merge",     "git rebase",
        "git reset",  "git cherry-pick", "git branch -D", "git branch -d", "git tag -d",
    };

    /// Is this bash command read-only enough for plan mode? Safe iff: no
    /// `;&\`` or newline, no redirects, no unsafe pipe targets, and the
    /// first word is a whitelisted read-only command (or `git <read-only
    /// subcommand>`).
    pub fn planModeBashAllowed(command: []const u8) bool {
        const t = std.mem.trim(u8, command, " \t");
        for (t) |c| {
            if (c == ';' or c == '&' or c == '`' or c == '\n' or c == '>' or c == '<') return false;
        }
        // Unsafe pipe targets (| rm, | sudo, ...) — pipes are allowed for
        // safe chaining, but not into mutating commands.
        const unsafe_pipes = [_][]const u8{ "|rm", "| xargs", "|sudo", "|chmod", "|chown", "|mv", "|cp", "|wget", "|curl" };
        if (std.mem.indexOf(u8, t, "|") != null) {
            var pit = std.mem.splitScalar(u8, t, '|');
            _ = pit.next(); // first segment is the whitelisted command
            while (pit.next()) |seg| {
                const seg_t = std.mem.trim(u8, seg, " \t");
                if (seg_t.len == 0) return false;
                for (unsafe_pipes) |bad| {
                    if (std.mem.startsWith(u8, seg_t, std.mem.trim(u8, bad[1..], " "))) return false;
                }
                // Each pipe segment must itself start with a whitelisted word.
                if (!startsWithWhitelisted(seg_t)) return false;
            }
        }
        return startsWithWhitelisted(t);
    }

    fn startsWithWhitelisted(t: []const u8) bool {
        inline for (SAFE_BASH) |cmd| {
            if (t.len > cmd.len and t[cmd.len] == ' ' and std.mem.startsWith(u8, t, cmd)) return true;
        }
        // git read-only subcommands.
        if (std.mem.startsWith(u8, t, "git ")) {
            const readonly_git = [_][]const u8{ "status", "log", "diff", "show", "branch" };
            const rest = std.mem.trim(u8, t[4..], " \t");
            for (readonly_git) |sub| {
                if (std.mem.eql(u8, rest, sub) or (rest.len > sub.len and rest[sub.len] == ' ' and std.mem.startsWith(u8, rest, sub))) return true;
            }
        }
        return false;
    }

    /// pi setActiveTools(names | null): replace the override (owns copies).
    /// Called from the extension callback; thread-safe enough for its use
    /// (extension commands run between rounds on the main/watcher threads).
    pub fn setActiveToolOverride(self: *Session, names: ?[]const []const u8) void {
        if (names) |list| {
            var out = std.ArrayListUnmanaged([]u8).empty;
            for (list) |n| {
                const copy = self.alloc.dupe(u8, n) catch continue;
                out.append(self.alloc, copy) catch self.alloc.free(copy);
            }
            self.clearActiveToolOverride();
            self.active_tool_override = out;
        } else {
            self.clearActiveToolOverride();
        }
    }

    fn clearActiveToolOverride(self: *Session) void {
        if (self.active_tool_override) |*list| {
            for (list.items) |n| self.alloc.free(n);
            list.deinit(self.alloc);
        }
        self.active_tool_override = null;
    }

    /// Toggle plan mode: sets/clears the read-only tool override and the
    /// flag. The caller persists a session entry (plan-mode entry type) and
    /// renders the UI state.
    pub fn setPlanMode(self: *Session, on: bool) void {
        self.plan_mode = on;
        if (on) {
            const readonly = [_][]const u8{ "read", "bash", "grep", "find", "ls", "fetch_content", "web_search" };
            self.setActiveToolOverride(&readonly);
        } else {
            self.setActiveToolOverride(null);
        }
    }

    /// /goal: set / show / clear (pi-code goal.ts command semantics). The
    /// return text is what the frontend prints; `kickoff` is non-null when
    /// a turn should start with it (the caller runs it like a prompt).
    pub const GoalCommandResult = struct {
        note: []u8, // owned by session alloc; caller frees
        kickoff: ?[]u8 = null, // owned; caller frees
    };

    pub fn goalCommand(self: *Session, arg: []const u8) !GoalCommandResult {
        const action = goal_mod.classifyCommand(arg);
        switch (action) {
            .show => {
                if (self.goal) |*g| {
                    const note = try std.fmt.allocPrint(self.alloc, "◎ goal: {s} (turns continued: {d}{s})", .{ g.condition, g.turns, if (g.paused) ", PAUSED — next prompt resumes" else "" });
                    return .{ .note = note };
                }
                return .{ .note = try self.alloc.dupe(u8, "No goal set. /goal <condition> to set one; /goal clear to remove.") };
            },
            .clear => {
                if (self.goal) |*g| {
                    const note = try std.fmt.allocPrint(self.alloc, "◎ goal cleared: {s}", .{g.condition});
                    g.deinit(self.alloc);
                    self.goal = null;
                    if (self.store) |st| st.appendCustomEntry("goal", "null") catch {};
                    return .{ .note = note };
                }
                return .{ .note = try self.alloc.dupe(u8, "No goal set.") };
            },
            .invalid => {
                return .{ .note = try std.fmt.allocPrint(self.alloc, "Goal condition too long (max {d} chars).", .{goal_mod.CONDITION_MAX_CHARS}) };
            },
            .set => {
                // Replace any existing goal.
                if (self.goal) |*g| g.deinit(self.alloc);
                self.goal = .{
                    .condition = try self.alloc.dupe(u8, std.mem.trim(u8, arg, " \t")),
                    .turns = 0,
                    .started_ms = ss.nowMs(self.io),
                };
                if (self.store) |st| {
                    const j = self.goal.?.toJson(self.alloc) catch null;
                    if (j) |jj| {
                        defer self.alloc.free(jj);
                        st.appendCustomEntry("goal", jj) catch {};
                    }
                }
                const kickoff = try goal_mod.kickoffPrompt(self.alloc, self.goal.?.condition);
                const note = try std.fmt.allocPrint(self.alloc, "◎ goal set: {s}", .{self.goal.?.condition});
                return .{ .note = note, .kickoff = kickoff };
            },
        }
    }

    /// The goal loop's core: run the evaluator against the transcript and
    /// return the next action. Called by the frontend after every settled
    /// (non-aborted, non-errored) turn while a goal is set and not paused.
    pub const GoalEvalOutcome = union(enum) {
        /// Continue the loop: the caller runs this prompt as the next turn.
        continue_turn: []u8, // owned prompt (session alloc)
        /// Condition met / impossible / stalled — the goal is resolved.
        resolved: []const u8, // owned status note (or a static fallback)
        /// Evaluator error or paused: leave the goal as-is, stop the loop.
        keep: []const u8,
    };

    pub fn evaluateGoal(self: *Session) GoalEvalOutcome {
        const g = &(self.goal orelse return .{ .keep = "" });
        // Stall guard: BLOCK_CAP consecutive not-met verdicts on turns that
        // used no tools pause the loop (Claude stop-hook block cap).
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Build the evaluator request. One completion, no tools, low
        // thinking: the condition must be provable from transcript output.
        const transcript = goal_mod.renderTranscript(arena, self.context.messages.items, goal_mod.TRANSCRIPT_BUDGET_CHARS);
        const eval_msgs = goal_mod.buildEvaluatorMessages(arena, transcript, g.condition) catch
            return self.goalKeep(g, "goal evaluator: out of memory");
        var wire = std.array_list.Managed(ai.OpenAiProvider.ChatMessage).init(arena);
        for (eval_msgs) |em| {
            const blocks = arena.alloc(msg.ContentBlock, 1) catch return self.goalKeep(g, "goal evaluator: out of memory");
            blocks[0] = .{ .text = em.text };
            wire.append(.{ .role = em.role, .blocks = blocks }) catch return self.goalKeep(g, "goal evaluator: out of memory");
        }

        var shim = EvalShim{
            .text = .init(arena),
            .stream_text = .init(arena),
            .stream_thinking = .init(arena),
            .stream_tools = .init(arena),
            .session = self,
        };
        const snap = self.modelSnapshot();
        const tinfo = ai.OpenAiProvider.ThinkingInfo{
            .format = snap.model.thinking_format,
            .map = &snap.model.thinking_level_map,
            .reasoning = snap.model.reasoning,
            .supports_effort = snap.model.supports_reasoning_effort,
        };
        // Evaluator with a SHORT watchdog: a stuck evaluator must not hold
        // the whole goal loop for the full 5-minute provider idle timeout.
        const saved_idle = stream_guard.idle_timeout_ms;
        const saved_data = stream_guard.data_timeout_ms;
        stream_guard.idle_timeout_ms = @min(saved_idle, 60_000);
        stream_guard.data_timeout_ms = @min(saved_data, 60_000);
        aiprovider.streamDispatch(self.provider, snap.model.id, wire.items, "", false, .off, tinfo, 1024, &shim) catch {
            stream_guard.idle_timeout_ms = saved_idle;
            stream_guard.data_timeout_ms = saved_data;
            // Transient: goal stays set; the loop pauses until the next prompt.
            return self.goalKeep(g, "goal evaluator failed (transient) — goal stays set; next prompt resumes the loop");
        };
        stream_guard.idle_timeout_ms = saved_idle;
        stream_guard.data_timeout_ms = saved_data;
        const verdict = goal_mod.parseVerdict(arena, shim.text.items) orelse
            return self.goalKeep(g, "goal evaluator gave no verdict — goal stays set; next prompt resumes the loop");

        if (verdict.ok) {
            const note = std.fmt.allocPrint(self.alloc, "◎ goal achieved after {d} continued turn(s): {s}", .{ g.turns, verdict.reason }) catch "◎ goal achieved";
            self.clearGoal();
            return .{ .resolved = note };
        }
        if (verdict.impossible) {
            const note = std.fmt.allocPrint(self.alloc, "◎ goal impossible, cleared: {s}", .{verdict.reason}) catch "◎ goal impossible, cleared";
            self.clearGoal();
            return .{ .resolved = note };
        }
        // Not met.
        if (!self.goal_turn_used_tools) {
            g.stalled += 1;
            if (g.stalled >= goal_mod.BLOCK_CAP) {
                g.paused = true;
                self.persistGoal();
                const note = std.fmt.allocPrint(self.alloc, "◎ goal paused: {d} turns without progress toward \"{s}\". Next prompt resumes the loop.", .{ goal_mod.BLOCK_CAP, g.condition }) catch "◎ goal paused";
                return .{ .resolved = note };
            }
        } else {
            g.stalled = 0;
        }
        g.turns += 1;
        self.persistGoal();
        const prompt = goal_mod.continuePrompt(self.alloc, verdict.reason) catch
            return self.goalKeep(g, "out of memory");
        return .{ .continue_turn = prompt };
    }

    fn goalKeep(self: *Session, g: *goal_mod.Goal, note_text: []const u8) GoalEvalOutcome {
        _ = g;
        const note = self.alloc.dupe(u8, note_text) catch "goal loop paused";
        return .{ .keep = note };
    }

    fn clearGoal(self: *Session) void {
        if (self.goal) |*g| g.deinit(self.alloc);
        self.goal = null;
        if (self.store) |st| st.appendCustomEntry("goal", "null") catch {};
    }

    fn persistGoal(self: *Session) void {
        if (self.store) |st| {
            const j = (self.goal orelse return).toJson(self.alloc) catch return;
            defer self.alloc.free(j);
            st.appendCustomEntry("goal", j) catch {};
        }
    }

    /// Commit this turn's edit set as one checkpoint (pi git-checkpoint:
    /// one per turn; the entry persists so /rewind survives resume).
    /// Skips silently when no repo is wired, no files were touched, or git
    /// is unavailable — checkpoints are best-effort by design.
    fn commitCheckpoint(self: *Session) void {
        const repo = self.checkpoint_repo orelse return;
        self.checkpoint_mutex.lock(self.io) catch {};
        const files = self.checkpoint_files.toOwnedSlice(self.alloc) catch return;
        self.checkpoint_files = .empty;
        self.checkpoint_mutex.unlock(self.io);
        defer {
            for (files) |f| self.alloc.free(f);
            self.alloc.free(files);
        }
        if (files.len == 0) return;
        const sha = repo.commit(files) orelse return;
        defer self.alloc.free(sha);
        // Persist: {type:custom, customType:"git-checkpoint", data:{sha, files}}
        var data = std.array_list.Managed(u8).init(self.alloc);
        defer data.deinit();
        data.appendSlice("{\"sha\":") catch return;
        const sha_j = std.json.Stringify.valueAlloc(self.alloc, sha, .{}) catch return;
        defer self.alloc.free(sha_j);
        data.appendSlice(sha_j) catch return;
        data.appendSlice(",\"files\":[") catch return;
        for (files, 0..) |f, i| {
            if (i > 0) data.append(',') catch return;
            const f_j = std.json.Stringify.valueAlloc(self.alloc, f, .{}) catch return;
            defer self.alloc.free(f_j);
            data.appendSlice(f_j) catch return;
        }
        data.appendSlice("]}") catch return;
        if (self.store) |st| st.appendCustomEntry("git-checkpoint", data.items) catch {};
    }

    /// /rewind [n]: list checkpoints (no arg) or restore the Nth-most-recent
    /// (1 = last turn that edited files). Code-only restore (pi also offers
    /// conversation modes; ycode keeps the session untouched).
    pub const RewindResult = struct {
        note: []u8,
        restored: bool = false,
    };

    pub fn rewind(self: *Session, arg: []const u8) !RewindResult {
        const repo = self.checkpoint_repo orelse {
            return .{ .note = try self.alloc.dupe(u8, "No checkpoint repo (no session id, or git is missing).") };
        };
        const store = self.store orelse {
            return .{ .note = try self.alloc.dupe(u8, "No session store (--no-session disables checkpoints).") };
        };
        var list = std.array_list.Managed(checkpoints.Checkpoint).init(self.alloc);
        defer {
            for (list.items) |*c| c.deinit(self.alloc);
            list.deinit();
        }
        for (store.entries.items) |e| {
            if (e.kind != .custom) continue;
            if (std.mem.indexOf(u8, e.line, "git-checkpoint") == null) continue;
            if (checkpoints.Checkpoint.fromLine(self.alloc, e.line)) |cp_val| {
                var cp_mut = cp_val;
                list.append(cp_mut) catch cp_mut.deinit(self.alloc);
            }
        }
        const arg_t = std.mem.trim(u8, arg, " \t");
        if (arg_t.len == 0) {
            if (list.items.len == 0) {
                return .{ .note = try self.alloc.dupe(u8, "No checkpoints yet. They are taken after turns that edit files.") };
            }
            var out = std.array_list.Managed(u8).init(self.alloc);
            var i = list.items.len;
            var n: usize = 1;
            while (i > 0) {
                i -= 1;
                const c = &list.items[i];
                const line = std.fmt.allocPrint(self.alloc, "{d}. {s} — {d} file(s): ", .{ n, c.sha, c.files.len }) catch break;
                defer self.alloc.free(line);
                out.appendSlice(line) catch break;
                for (c.files, 0..) |f, fi| {
                    if (fi > 0) out.appendSlice(", ") catch break;
                    out.appendSlice(f) catch break;
                }
                out.append('\n') catch break;
                n += 1;
            }
            out.appendSlice("\n/rewind <n> restores code to that checkpoint (newest = 1).") catch {};
            return .{ .note = out.toOwnedSlice() catch try self.alloc.dupe(u8, "(listing failed)") };
        }
        const idx = std.fmt.parseInt(usize, arg_t, 10) catch {
            return .{ .note = try self.alloc.dupe(u8, "Usage: /rewind (list) or /rewind <n> (restore; newest = 1).") };
        };
        if (idx == 0 or idx > list.items.len) {
            return .{ .note = try std.fmt.allocPrint(self.alloc, "No checkpoint #{d} (have {d}).", .{ idx, list.items.len }) };
        }
        const cp = &list.items[list.items.len - idx];
        if (!repo.restore(cp.sha, cp.files)) {
            return .{ .note = try self.alloc.dupe(u8, "Restore failed (git error — see stderr).") };
        }
        const note = std.fmt.allocPrint(self.alloc, "\u{27F2} restored code to checkpoint {s} ({d} file(s)). Session history unchanged — code-only rewind; /new for a fresh context.", .{ cp.sha, cp.files.len }) catch {
            return .{ .note = try self.alloc.dupe(u8, "Restored."), .restored = true };
        };
        return .{ .note = note, .restored = true };
    }

    /// Restore the goal from a replayed custom entry (resume); counters and
    /// the timer reset (pi: the restored goal starts fresh). "null" clears.
    pub fn restoreGoalFromJson(self: *Session, data: []const u8) void {
        if (std.mem.eql(u8, std.mem.trim(u8, data, " \t"), "null")) {
            if (self.goal) |*g| g.deinit(self.alloc);
            self.goal = null;
            return;
        }
        if (self.goal) |*g| g.deinit(self.alloc);
        self.goal = goal_mod.Goal.fromJson(self.alloc, data);
        if (self.goal) |*g| {
            g.turns = 0;
            g.stalled = 0;
            g.paused = false;
            g.started_ms = ss.nowMs(self.io);
        }
    }

    /// Is `name` allowed by the override (true when no override is set)?
    pub fn toolAllowedByOverride(self: *Session, name: []const u8) bool {
        const o = self.active_tool_override orelse return true;
        for (o.items) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    /// pi getAllTools: every REGISTERED tool as [{name, description}] JSON
    /// (active or not). C-allocated: the caller frees it.
    pub fn allToolsJsonC(self: *Session) ?[*:0]u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        out.appendSlice(self.alloc, "[") catch return null;
        var first = true;
        for (self.registry.tools.items) |t| {
            if (!first) out.appendSlice(self.alloc, ",") catch break;
            first = false;
            const esc_n = self.jsonEscaped(t.name) catch break;
            defer self.alloc.free(esc_n);
            const esc_d = self.jsonEscaped(t.description) catch break;
            defer self.alloc.free(esc_d);
            out.appendSlice(self.alloc, "{\"name\":\"") catch break;
            out.appendSlice(self.alloc, esc_n) catch break;
            out.appendSlice(self.alloc, "\",\"description\":\"") catch break;
            out.appendSlice(self.alloc, esc_d) catch break;
            out.appendSlice(self.alloc, "\"}") catch break;
        }
        out.appendSlice(self.alloc, "]") catch {
            out.deinit(self.alloc);
            return null;
        };
        out.append(self.alloc, 0) catch {
            out.deinit(self.alloc);
            return null;
        };
        const c_alloc = std.heap.c_allocator;
        const copy = c_alloc.dupe(u8, out.items) catch {
            out.deinit(self.alloc);
            return null;
        };
        out.deinit(self.alloc);
        return @ptrCast(copy.ptr);
    }

    /// pi BeforeAgentStartEventResult: a `before_agent_start` handler may
    /// return {"systemPrompt":"..."} to replace the turn's system prompt.
    /// Parses the override out of the bus return value (JSON object with a
    /// "systemPrompt" string). Caller owns the returned slice (allocated
    /// with `alloc`). Returns null when the payload carries no override
    /// (plain observe-handlers return undefined in JS, which emits "").
    fn extractSystemPromptOverride(alloc: std.mem.Allocator, payload: []const u8) !?[]u8 {
        if (payload.len == 0) return null;
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, payload, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const sp = parsed.value.object.get("systemPrompt") orelse return null;
        if (sp != .string or sp.string.len == 0) return null;
        return try alloc.dupe(u8, sp.string);
    }

    pub fn isRetryableTransportError(e: anyerror, error_text: []const u8) bool {
        return switch (e) {
            // Provider budget exhausted. pi _isRetryableError → isRetryableAssistantError:
            // judge the MESSAGE (status + body), so a 429 "quota exceeded"
            // or an exhausted plan fails here while an overloaded / 5xx /
            // stream-drop HttpError gets the agent-layer retry budget.
            error.HttpError => sse.retry.isRetryable(error_text),
            error.ConnectionRefused,
            error.ConnectionResetByPeer,
            error.ConnectionTimedOut,
            error.NetworkUnreachable,
            error.BrokenPipe,
            error.EndOfStream,
            error.StreamTooLong,
            error.TimedOut,
            error.WouldBlock,
            error.UnknownNetwork,
            error.NameServerFailure,
            error.TemporaryNameServerFailure,
            error.UnknownHostName,
            => true,
            else => false,
        };
    }

    /// Auto-compact at a turn boundary if the context exceeds the budget.
    fn maybeAutoCompact(self: *Session) !void {
        const ctx_tokens = compact.estimateContextTokens(self.context.messages.items);
        if (!compact.shouldCompact(ctx_tokens, self.model.context_window, &self.compaction)) return;
        var buf: [128]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "\n[auto-compact: context ~{d} tokens]\n", .{ctx_tokens}) catch "\n[auto-compact]\n";
        self.emit(.tool_info, s);
        // The compaction itself is shown by its own turn event.
        _ = try self.runCompactionReasoned(null, "threshold");
    }

    /// Run a user prompt through the agent loop.
    /// Run a user prompt with image attachments (CLI @file images, web
    /// prompt `images` field). images are owned by the caller; blocks copy
    /// them into the message. Attachments go through the SAME resize policy
    /// as the read tool's image path (2000x2000 / 4.5 MB base64, PNG/JPEG
    /// pick-the-smaller): an oversized web paste used to ride into the
    /// context at full size — the read tool compresses, the attachment path
    /// silently did not.
    pub fn runPromptWithImages(self: *Session, prompt: []const u8, images: []const msg.ImageBlock) !void {
        // Stash images for the user-message construction inside runPrompt.
        self.pending_images = images;
        defer self.pending_images = null;
        return self.runPrompt(prompt);
    }

    /// Normalize one attachment through the read tool's resize policy.
    /// PNG/JPEG that fit every limit pass through byte-for-byte (mime
    /// unchanged); PNG/JPEG over a limit come back re-encoded (the smaller
    /// of PNG and JPEG); formats this module cannot decode (gif/webp/bmp)
    /// pass through unchanged, exactly like the read tool's fallback. A
    /// resize failure (corrupt stream) also passes through — a broken
    /// attachment still rides the message instead of killing the turn.
    /// Returns the (owned) data + mime to store in the message block.
    /// Normalize one attachment through the read tool's resize policy.
    /// `data` is the WIRE base64 (msg.ImageBlock carries base64 on both
    /// sides); decode → resize → re-encode. PNG/JPEG that fit every limit
    /// pass through byte-for-byte (mime unchanged); PNG/JPEG over a limit
    /// come back re-encoded (the smaller of PNG and JPEG); formats the
    /// resizer cannot decode (gif/webp/bmp) pass through unchanged, and a
    /// resize failure keeps the original — a broken attachment still rides
    /// the message instead of killing the turn (same policy as executeRead).
    fn resizeImageAttachment(self: *Session, data: []const u8, mime: []const u8) struct { data: []u8, mime: []const u8 } {
        // Wire format is base64: decode before the resizer sees raw bytes.
        const raw = blk: {
            const n = std.base64.standard.Decoder.calcSizeForSlice(data) catch break :blk null;
            const buf = self.alloc.alloc(u8, n) catch break :blk null;
            std.base64.standard.Decoder.decode(buf, data) catch {
                self.alloc.free(buf);
                break :blk null;
            };
            break :blk buf;
        };
        if (raw == null) {
            // Not valid base64: nothing to normalize; hand it back as-is.
            return .{ .data = self.alloc.dupe(u8, data) catch @constCast(data), .mime = mime };
        }
        defer self.alloc.free(raw.?);
        const r = image_resize.process(self.alloc, raw.?, mime, .{ .no_resize = !tools.image_policy.auto_resize }) catch {
            // Unsupported / corrupt / too-large-after-shrink: keep the original.
            return .{ .data = self.alloc.dupe(u8, data) catch @constCast(data), .mime = mime };
        };
        // Re-encode for the wire (ImageBlock.data is base64 everywhere).
        const enc = std.base64.standard.Encoder;
        const b64 = self.alloc.alloc(u8, enc.calcSize(r.data.len)) catch {
            self.alloc.free(r.data);
            return .{ .data = self.alloc.dupe(u8, data) catch @constCast(data), .mime = mime };
        };
        _ = enc.encode(b64, r.data);
        self.alloc.free(r.data);
        return .{ .data = b64, .mime = r.mime };
    }

    pub fn runPrompt(self: *Session, prompt: []const u8) !void {
        // pi agent-session.prompt(): `if (!this.model) throw
        // formatNoModelSelectedMessage()`. An empty model id is ycode's
        // "nothing selected" (fresh install, no provider configured yet).
        if (self.model.id.len == 0) return error.NoModelSelected;
        self.clearAbort();
        self.goal_turn_used_tools = false;
        self.loop_fp = 0;
        self.loop_count = 0;
        self.turn_running.store(true, .release);
        self.turn_started_ms.store(ss.nowMs(self.io), .release);
        defer {
            self.turn_running.store(false, .release);
            self.turn_started_ms.store(0, .release);
        }
        // Events nobody took belong to an earlier turn.
        self.clearTurnEvents();
        // pi before_agent_start: extension handlers may return
        // {"systemPrompt":"..."} to replace this turn's system prompt (first
        // handler wins). The bus's blocking channel carries the override.
        var outcome_buf: []const u8 = "completed";
        const outcome_ptr: *[]const u8 = &outcome_buf;
        var prompt_override: ?[]u8 = null;
        if (events.getGlobal()) |bus| {
            if (bus.emitBlocking(.{ .before_agent_start = .{ .prompt = prompt } })) |ret| {
                defer bus.alloc.free(ret);
                prompt_override = extractSystemPromptOverride(bus.alloc, ret) catch null;
            }
        }
        defer if (prompt_override) |po| self.alloc.free(po);
        if (prompt_override) |po| {
            // pi: later handlers observe the override; the wire request uses
            // it verbatim. setSystemPrompt dupes internally, so `po` stays
            // ours and is freed by the defer above.
            self.context.setSystemPrompt(po) catch {};
            // Keep system_blocks in sync (it borrows context.system_prompt).
            self.system_blocks[0].text = self.context.system_prompt;
        }
        if (events.getGlobal()) |bus| bus.emit(.agent_start);
        self.jsonEvent("{{\"type\":\"agent_start\",\"startedAt\":{d}}}", .{self.turn_started_ms.load(.acquire)});
        if (events.getGlobal()) |bus| bus.emit(.{ .turn_start = .{ .index = @intCast(self.turn_counter) } });
        self.jsonEvent("{{\"type\":\"turn_start\",\"index\":{d}}}", .{self.turn_counter});
        self.turn_counter += 1;
        const turn_outcome: *[]const u8 = outcome_ptr;
        defer {
            if (events.getGlobal()) |bus| bus.emit(.{ .turn_end = .{ .index = @intCast(self.turn_counter - 1), .outcome = turn_outcome.* } });
            self.jsonEvent("{{\"type\":\"turn_end\"}}", .{});
            if (events.getGlobal()) |bus| bus.emit(.{ .agent_end = .{ .outcome = turn_outcome.* } });
            self.jsonEvent("{{\"type\":\"agent_end\"}}", .{});
            self.jsonEvent("{{\"type\":\"agent_settled\",\"aborted\":{}}}", .{self.isAborted()});
            self.cache_warmer.onAgentSettled(self.cache_warm_mode);
            // Checkpoint (native /rewind): commit the turn's edit set to the
            // shadow repo and persist the entry (pi git-checkpoint).
            self.commitCheckpoint();
            // Memory snapshot boundary (pi-memory "Option P"): a long_term
            // write/forget during this prompt only set the dirty flag; rebuild
            // the <memory> block here, at the turn boundary, so the system
            // prompt stayed byte-stable across this prompt's turns and the
            // prefix cache survived. The next prompt sees the fresh block.
            if (memory_tool.consumeDirty()) memory_tool.refresh();
        }

        // pi agent-loop.js runLoop:
        //   Inner loop: processes the active prompt, tool rounds, and any
        //   steering messages (polled after each assistant response; if any
        //   are present, they continue ahead of follow-ups).
        //   Outer loop: continues when the inner loop stops with steering
        //   pending, or when queued follow-up messages arrive after steering
        //   is also empty.
        //
        // `pending_prompt` owns the next user prompt (initial or follow-up);
        // `pending_steering` owns steering messages already drained from
        // `steering_queue` at the previous turn end (pi `pendingMessages`),
        // injected AFTER `maybeAutoCompact` (pi `prepareNextTurn`) so a new
        // steering message is not compacted away and `one-at-a-time` never
        // double-delivers if another message arrives during compaction.
        var pending_prompt: ?[]u8 = self.alloc.dupe(u8, prompt) catch return error.OutOfMemory;
        defer if (pending_prompt) |p| self.alloc.free(p);
        var pending_steering: [][]u8 = &.{};
        defer self.freeTextSlice(pending_steering);

        while (true) {
            // Per-turn recovery budgets (reset on every new turn, not every
            // tool round: a stall nudge is at most one per user turn, and the
            // empty-retry budget must not be carried over from a turn that
            // ended in a provider failure).
            self.thinking_nudged = false;
            self.length_recovered = false;
            self.retry_attempt = 0;

            // One overflow-recovery attempt per turn (pi _overflowRecoveryAttempted).
            var overflow_recovered = false;
            // Bounded retries when the model emits truncated/malformed tool-call
            // JSON without a user abort (e.g. finish_reason=length).
            var invalid_tool_args_count: usize = 0;
            // pi agent-loop: unbounded — the inner loop runs until the model
            // stops calling tools (or the user aborts). There is NO round limit:
            // a model that keeps making progress must never be cut off.
            while (true) {
                // Round boundary: install any model swap staged by a mid-turn
                // set_model (the previous round finished on its original model),
                // then capture THIS round's (provider, model, thinking) under the
                // swap mutex. Every LLM call below uses the captured pair, so a
                // later swap never changes a round in flight.
                _ = self.applyPendingModelSwap();
                var round_provider: aiprovider.AnyProvider = blk: {
                    self.model_mutex.lock(self.io) catch break :blk self.provider;
                    defer self.model_mutex.unlock(self.io);
                    break :blk self.provider;
                };
                const round_model: *const config.Config.Model = blk: {
                    self.model_mutex.lock(self.io) catch break :blk self.model;
                    defer self.model_mutex.unlock(self.io);
                    break :blk self.model;
                };
                const round_thinking: config.ThinkingLevel = blk: {
                    self.model_mutex.lock(self.io) catch break :blk self.thinking_level;
                    defer self.model_mutex.unlock(self.io);
                    break :blk self.thinking_level;
                };

                // Auto-compact before building the request if context is large
                // (pi prepareNextTurn runs before pushing pendingMessages).
                try self.maybeAutoCompact();

                // Append the turn's user prompt (initial prompt or follow-up).
                if (pending_prompt) |p| {
                    pending_prompt = null;
                    defer self.alloc.free(p);
                    // Add user message (context.append deep-copies; we own user_msg)
                    var user_msg = msg.Message.init(self.alloc);
                    defer user_msg.deinit();
                    user_msg.role = .user;
                    user_msg.timestamp_ms = ss.nowMs(self.io);
                    const prompt_copy = self.alloc.dupe(u8, p) catch return error.OutOfMemory;
                    try user_msg.blocks.append(.{ .text = prompt_copy });
                    if (self.pending_images) |imgs| {
                        for (imgs) |img| {
                            // Resize first (read-tool policy), then dupe the
                            // result into the block: a caller-owned slice
                            // could dangle once runPromptWithImages returns.
                            const rr = self.resizeImageAttachment(img.data, img.mime);
                            defer self.alloc.free(rr.data);
                            try user_msg.blocks.append(.{ .image = .{
                                .data = self.alloc.dupe(u8, rr.data) catch break,
                                .mime = self.alloc.dupe(u8, rr.mime) catch break,
                            } });
                        }
                        // Attach initial images to the first prompt only; never
                        // duplicate them onto steering/follow-up turns.
                        self.pending_images = null;
                    }
                    try self.appendAndRecord(&user_msg);
                }

                // pi: queued steering messages join the context before the next
                // LLM request, so the user can redirect the run mid-flight.
                // If steering was already pre-polled at the previous round end,
                // inject only that batch (do NOT poll again here — otherwise
                // one-at-a-time mode would deliver two messages in one round if
                // another steer arrived during maybeAutoCompact).
                if (pending_steering.len > 0) {
                    const steers = pending_steering;
                    pending_steering = &.{};
                    defer self.freeTextSlice(steers);
                    _ = try self.injectSteeringTexts(steers);
                } else {
                    _ = try self.drainSteeringIntoContext();
                }

                // Build wire messages
                var wire_msgs = std.array_list.Managed(ai.OpenAiProvider.ChatMessage).init(self.alloc);
                defer wire_msgs.deinit();
                try self.buildWireMessages(&wire_msgs);

                // Build tools: the override list (plan mode / setActiveTools)
                // wins; otherwise EVERY registered tool is declared (active or
                // not) so the wire `tools` array stays CONSTANT for the whole
                // session — a tool_search load flips `active` (execution gate)
                // without touching the array, keeping the provider's prompt-
                // cache prefix intact instead of forcing a full re-prefill.
                // execTool still rejects a call to a not-yet-loaded tool.
                const tools_json = if (self.active_tool_override) |ov|
                    try self.registry.toolSchemasJsonAllow(self.alloc, ov.items)
                else
                    try self.registry.toolSchemasJsonAll(self.alloc, null);
                defer self.alloc.free(tools_json);

                // Streaming buffers
                var text_buf = std.array_list.Managed(u8).init(self.alloc);
                var thinking_buf = std.array_list.Managed(u8).init(self.alloc);
                var tool_calls = std.array_list.Managed(msg.ToolCall).init(self.alloc);
                self.stream_text = &text_buf;
                self.stream_thinking = &thinking_buf;
                self.stream_tools = &tool_calls;
                self.stream_usage = null;
                self.stream_finish = null;
                self.tool_args_last_ms = 0;
                self.tool_args_last_len = 0;

                if (events.getGlobal()) |bus| bus.emit(.{ .message_start = .{ .role = "assistant" } });
                self.jsonEvent("{{\"type\":\"message_start\",\"message\":{{\"role\":\"assistant\"}}}}", .{});

                // Fresh error text per round: a transport failure never fills the
                // provider buffer, so clear any stale detail from a prior round.
                round_provider.setLastError(null);

                // Call LLM (retries + abort-aware, see openai.zig). Non-vision
                // models get the image-free wire copy (history keeps the image).
                // Settings "Block images" (pi images.blockImages) strips image
                // blocks from every request even when the model has vision.
                const wire: []ai.OpenAiProvider.ChatMessage = if (round_model.supports_images and !tools.image_policy.block_images) wire_msgs.items else self.withoutImages(wire_msgs.items, tools.image_policy.block_images);

                // Resume first-request image degradation: a resumed session's
                // replayed context can carry dozens of read-tool screenshots
                // (megabytes of base64). For the FIRST request after such a
                // replay, send every image as a text placeholder (budget 0) so
                // the prefill is text-only; the flag is consumed only after the
                // request SUCCEEDS, so a transport retry of this same first
                // request stays degraded too.
                if (self.degrade_images_first_request) {
                    if (round_provider == .openai_completions)
                        round_provider.openai_completions.image_budget_override = 0;
                }

                // Cache warming (pi streamFn wraps the send): start/replace the
                // warmer with a snapshot of THIS request before sending it, so the
                // entry it writes stays alive if the run stalls or settles.
                self.cache_warmer.start(self, self.last_prompt_tokens, tools_json);

                aiprovider.streamDispatch(
                    round_provider,
                    round_model.id,
                    wire,
                    tools_json,
                    round_model.supports_images,
                    round_thinking,
                    .{
                        .format = round_model.thinking_format,
                        .map = &round_model.thinking_level_map,
                        .reasoning = round_model.reasoning,
                        .supports_effort = round_model.supports_reasoning_effort,
                    },
                    round_model.max_tokens,
                    self,
                ) catch |e| {
                    if (e == error.Aborted) {
                        self.finalizeAbortedRound(&text_buf, &thinking_buf, &tool_calls);
                    } else if (!overflow_recovered and compact.isOverflowError(round_provider.lastErrorText())) {
                        // Context overflow recovery (pi _checkCompaction →
                        // _runAutoCompaction("overflow", willRetry=true)): the
                        // failed request produced no assistant message (pi omits
                        // it), so compact and retry the same round exactly once.
                        overflow_recovered = true;
                        text_buf.deinit();
                        thinking_buf.deinit();
                        tool_calls.deinit();
                        self.emit(.tool_info, "\n[auto-compact: context overflow — compacting and retrying]\n");
                        _ = self.runCompactionReasoned(null, "overflow") catch {};
                        continue; // rebuild wire messages against the compacted context
                    } else if (self.retry_cfg.enabled and isRetryableTransportError(e, round_provider.lastErrorText()) and self.retry_attempt < self.retry_cfg.max_retries) {
                        // pi retryAssistantCall: a transient transport failure
                        // (connect refused, stream drop, 5xx) retries at the AGENT
                        // layer too — the provider already retried 3× with short
                        // backoff; this second budget (3×, 2s/4s/8s) survives a
                        // gateway blip lasting tens of seconds without killing
                        // the turn. The failed round left no assistant message,
                        // so the same round is rebuilt and re-requested.
                        self.retry_attempt += 1;
                        text_buf.deinit();
                        thinking_buf.deinit();
                        tool_calls.deinit();
                        // The provider's lastErrorText carries the concrete
                        // reason (HTTP status + server body, or the transport
                        // error name) — show it so a retry is never a mystery.
                        var detail_buf: [512]u8 = undefined;
                        const detail = sse.formatDetail(round_provider.lastErrorText(), &detail_buf, 300);
                        const en = @errorName(e);
                        var what_buf: [400]u8 = undefined;
                        const what_full = if (detail.len > 0)
                            std.fmt.bufPrint(&what_buf, "{s}: {s}", .{ en, detail }) catch en
                        else
                            en;
                        var rb: [1024]u8 = undefined;
                        const rmsg = std.fmt.bufPrint(&rb, "\n[connection lost ({s}) — retrying {d}/{d}]\n", .{ what_full, self.retry_attempt, self.retry_cfg.max_retries }) catch "\n[connection lost — retrying]\n";
                        self.emit(.tool_info, rmsg);
                        const delay_ms = self.retry_cfg.agentDelayMs(self.retry_attempt);
                        if (!self.retrySleep(self.retry_attempt, self.retry_cfg.max_retries, delay_ms, what_full)) {
                            text_buf.deinit();
                            thinking_buf.deinit();
                            tool_calls.deinit();
                            outcome_ptr.* = "aborted";
                            return error.Aborted;
                        }
                        if (self.isAborted()) {
                            text_buf.deinit();
                            thinking_buf.deinit();
                            tool_calls.deinit();
                            outcome_ptr.* = "aborted";
                            return error.Aborted;
                        }
                        continue; // rebuild wire messages, re-request the round
                    } else {
                        // Keep what streamed before the failure on screen.
                        self.recordText(.thinking, thinking_buf.items);
                        self.recordText(.text, text_buf.items);
                        // Transport failure (no HTTP response at all): the
                        // provider buffer is empty, so store a readable reason.
                        var tb: [128]u8 = undefined;
                        const tmsg = std.fmt.bufPrint(&tb, "transport error: {s}", .{@errorName(e)}) catch "transport error";
                        if (verbose) std.debug.print("[verbose] transport error: {s}\n", .{tmsg});
                        round_provider.setLastErrorIfEmpty(tmsg);
                        const le = round_provider.lastErrorText();
                        if (le.len > 0) {
                            if (self.last_error_message) |old| self.alloc.free(old);
                            self.last_error_message = self.alloc.dupe(u8, le) catch null;
                        }
                    }
                    text_buf.deinit();
                    thinking_buf.deinit();
                    tool_calls.deinit();
                    if (e == error.Aborted) return;
                    return e;
                };

                // The first (degraded) request succeeded: consume the flag and
                // drop the override so the NEXT request goes back to the normal
                // image budget. A retry above (continue) never reaches here, so
                // it stays degraded.
                if (self.degrade_images_first_request) {
                    self.degrade_images_first_request = false;
                    if (round_provider == .openai_completions)
                        round_provider.openai_completions.image_budget_override = null;
                }

                // Build assistant message: thinking → text → tool_calls
                var assistant_msg = msg.Message.init(self.alloc);
                defer assistant_msg.deinit();
                assistant_msg.role = .assistant;
                assistant_msg.timestamp_ms = ss.nowMs(self.io);
                assistant_msg.provider = self.alloc.dupe(u8, round_model.provider) catch null;
                assistant_msg.model_id = self.alloc.dupe(u8, round_model.id) catch null;
                if (self.stream_usage) |u| {
                    assistant_msg.usage = u;
                    self.totals.add(u);
                    // A real response arrived: the context size is known again.
                    self.context_unknown = false;
                    self.last_prompt_tokens = u.input + u.cache_read + u.cache_write;
                }
                self.recordText(.thinking, thinking_buf.items);
                self.recordText(.text, text_buf.items);
                if (thinking_buf.items.len > 0) {
                    try assistant_msg.blocks.append(.{ .thinking = try thinking_buf.toOwnedSlice() });
                }
                if (text_buf.items.len > 0) {
                    try assistant_msg.blocks.append(.{ .text = try text_buf.toOwnedSlice() });
                }
                for (tool_calls.items) |tc| {
                    try assistant_msg.blocks.append(.{ .tool_call = tc });
                }
                text_buf.deinit();
                thinking_buf.deinit();
                tool_calls.deinit();

                const aborted = self.isAborted();
                if (aborted) {
                    // The SSE loop returns cleanly on ESC (sse.zig / openai.zig),
                    // so we arrive here with partially streamed text and/or
                    // truncated tool-call JSON. Always record stop_reason="aborted"
                    // (never "toolUse") so buildWireMessages skips this incomplete
                    // turn on replay (pi transform-messages.js parity) instead of
                    // sending broken tool-call JSON that triggers HTTP 500 forever.
                    if (assistant_msg.blocks.items.len > 0) {
                        assistant_msg.stop_reason = msg.Message.allocStr(self.alloc, "aborted");
                        try self.appendAndRecord(&assistant_msg);
                        self.jsonAssistantEnd(&assistant_msg);
                        if (n_tool_calls_pending(&assistant_msg) > 0) {
                            self.appendAbortedToolResults(&assistant_msg);
                        }
                    }
                    self.emit(.tool_info, "\n[interrupted]\n");
                    outcome_ptr.* = "aborted";
                    return;
                }
                if (assistant_msg.blocks.items.len == 0) {
                    // The provider "succeeded" but produced nothing (truncated
                    // stream, gateway hiccup). pi auto-retries transient provider
                    // failures (settings.retry, default 3, exponential backoff);
                    // the failed round left no assistant message in the context,
                    // so the same round is simply rebuilt and re-requested.
                    if (self.retry_cfg.enabled and self.retry_attempt < self.retry_cfg.max_retries) {
                        self.retry_attempt += 1;
                        const delay_ms = Session.emptyRetryDelayMs(self.retry_attempt);
                        var rb: [64]u8 = undefined;
                        const rmsg = std.fmt.bufPrint(&rb, "\n[empty response — retrying ({d}/{d})]\n", .{ self.retry_attempt, self.retry_cfg.max_retries }) catch "\n[empty response — retrying]\n";
                        self.emit(.tool_info, rmsg);
                        if (!self.retrySleep(self.retry_attempt, self.retry_cfg.max_retries, delay_ms, "empty response")) {
                            outcome_ptr.* = "aborted";
                            return;
                        }
                        continue;
                    }
                    outcome_ptr.* = "error";
                    return error.EmptyResponse;
                }
                // A real response arrived: the transient-failure budget resets.
                self.retry_attempt = 0;
                // pi isRecoverableLength: the round was cut by
                // finish_reason=length below the model's output limit — usually
                // context pressure or provider-side truncation. One bounded
                // compact-and-retry, like the overflow path above.
                if (self.isRecoverableLength()) {
                    self.length_recovered = true;
                    self.emit(.tool_info, "\n[length-truncated response — compacting and retrying]\n");
                    _ = self.runCompactionReasoned(null, "length") catch {};
                    continue;
                }
                // Validate every tool call's arguments before persisting or running:
                // a truncated response (finish_reason=length or gateway cut-off) can
                // leave incomplete JSON (e.g. missing closing quote). Never execute
                // truncated calls and never store malformed JSON that would break
                // every subsequent request with HTTP 500.
                var has_invalid_tool_args = false;
                for (assistant_msg.blocks.items) |*b| {
                    if (b.* == .tool_call) {
                        if (!ai_json.isValidJsonObject(self.alloc, b.tool_call.arguments)) {
                            has_invalid_tool_args = true;
                            const empty_args = try self.alloc.dupe(u8, "{}");
                            if (b.tool_call.arguments.len > 0) self.alloc.free(b.tool_call.arguments);
                            b.tool_call.arguments = empty_args;
                        }
                    }
                }
                const sr: []const u8 = if (n_tool_calls_pending(&assistant_msg) > 0) "toolUse" else "stop";
                assistant_msg.stop_reason = msg.Message.allocStr(self.alloc, sr);
                try self.appendAndRecord(&assistant_msg);
                self.jsonAssistantEnd(&assistant_msg);

                // Count tool calls
                const n_tool_calls: usize = n_tool_calls_pending(&assistant_msg);

                if (n_tool_calls == 0) {
                    // P2: a round that produced ONLY thinking (no text, no tool
                    // call) ends the turn silently — the model burned its output
                    // budget reasoning about the work instead of doing it. Nudge
                    // once per turn so the user sees a note and gets an answer.
                    if (msg.blocksAreAllThinking(assistant_msg.blocks.items) and !self.thinking_nudged) {
                        self.thinking_nudged = true;
                        self.emit(.tool_info, "\n[round produced reasoning only — continuing]\n");
                        var nudge = msg.Message.init(self.alloc);
                        defer nudge.deinit();
                        nudge.role = .user;
                        // Ownership: the block owns this dupe; the deferred
                        // nudge.deinit() frees it exactly once (appendAndRecord
                        // deep-copies into the context). An explicit free here
                        // made deinit release the SAME pointer — "pointer being
                        // freed was not allocated" abort on this exact path.
                        const nudge_text = try self.alloc.dupe(u8, "Continue. Your previous response contained only reasoning — now perform the work (call the tools / write the files).");
                        try nudge.blocks.append(.{ .text = nudge_text });
                        try self.appendAndRecord(&nudge);
                        continue;
                    }
                    // pi runLoop (agent-loop.js:191-195): ALWAYS poll steering
                    // when the model stops calling tools (including right after a
                    // final summary / single-round turn). Any queued steering
                    // message keeps the loop running ahead of follow-ups so it
                    // gets a real assistant response instead of being appended
                    // and left unanswered.
                    pending_steering = self.drainSteering() catch @as([][]u8, &.{});
                    break;
                }

                if (has_invalid_tool_args) {
                    // pi failToolCallsFromTruncatedMessage: never execute truncated
                    // tool calls; fail each with an error tool result so the model
                    // can re-issue complete arguments while keeping wire JSON valid.
                    self.appendInvalidArgsToolResults(&assistant_msg);
                    invalid_tool_args_count += 1;
                    if (invalid_tool_args_count <= 2) continue;
                    self.emit(.tool_info, "\n[tool call arguments remained truncated/incomplete — stopping turn]\n");
                    break;
                }

                // Announce tool calls via the structured turn events only — the
                // TUI renders the pending card (name + args) from tool_start.
                // The old text announce ([tool 1/1: bash] {...}) duplicated the
                // card as a muted scrollback line (pi: ToolExecutionComponent
                // only, no text echo).
                for (assistant_msg.blocks.items) |b| {
                    switch (b) {
                        .tool_call => |tc| self.recordToolStart(tc),
                        else => {},
                    }
                }

                // Execute tools (parallel when several, results re-ordered by call id)
                const results = try self.alloc.alloc(tools.ToolResult, n_tool_calls);
                defer {
                    // Tool contract: content/image payloads are heap strings from
                    // ctx.alloc (= session alloc). The message took a COPY of the
                    // content, so the originals free here (the image payloads
                    // still MOVE into the message — see the block below).
                    for (results) |r| {
                        // content: COPY went into the message → free the original.
                        // image_data/image_mime: MOVED into the message (or freed
                        // in the no-mime branch) → do NOT touch them here.
                        if (r.content.len > 0) self.alloc.free(@constCast(r.content));
                    }
                    self.alloc.free(results);
                }
                try self.executeToolsParallel(&assistant_msg, results);
                // Goal loop stall detection: this turn did real work.
                self.goal_turn_used_tools = true;

                // Todo persistence (pi-code parity): a todo tool call may have
                // mutated the list; flush the snapshot as one session entry.
                if (todo_tool.persistIfDirty(self.alloc, self.io)) |json| {
                    if (self.store) |st| st.appendCustomEntry("todo", json) catch {};
                    self.alloc.free(json);
                }

                // Record results in tool-call order
                var res_idx: usize = 0;
                for (assistant_msg.blocks.items) |b| {
                    switch (b) {
                        .tool_call => |tc| {
                            const result = results[res_idx];
                            res_idx += 1;
                            // The structured tool_result event paints the output
                            // into the card (expanded: full, collapsed: preview).
                            // The raw-content echo here duplicated the card as a
                            // muted scrollback line (pi: updateResult only).
                            // Before the content moves into the message below.
                            // recordToolResult BEFORE the image bytes move into
                            // the message block below (it dup's them for the event).
                            self.recordToolResult(tc.id, result.content, result.is_error, result.duration_ms, result.image_data, result.image_mime);

                            var tr_msg = msg.Message.init(self.alloc);
                            defer tr_msg.deinit();
                            tr_msg.role = .tool;
                            tr_msg.timestamp_ms = ss.nowMs(self.io);
                            const tc_id_copy = self.alloc.dupe(u8, tc.id) catch return error.OutOfMemory;
                            const tn_copy = self.alloc.dupe(u8, tc.name) catch null;
                            // ToolResult.content: COPY, never move. Tools return a
                            // mix of heap strings (ctx.alloc) and static literals
                            // ("todo list cleared", permission rejections, ...) —
                            // Message.deinit frees unconditionally, so a moved
                            // literal crashed libmalloc ("pointer being freed was
                            // not allocated") on the first static return. The
                            // heap strings the tools allocated free with their
                            // own allocator at the end of this round (the ToolResult
                            // array is freed below); this copy is what survives.
                            const content_copy = self.alloc.dupe(u8, result.content) catch return error.OutOfMemory;
                            try tr_msg.blocks.append(.{
                                .tool_result = .{
                                    .tool_call_id = tc_id_copy,
                                    .content = content_copy,
                                    .is_error = result.is_error,
                                    .tool_name = tn_copy,
                                    // pi createToolResultMessage: `durationMs` travels
                                    // with the message so `Took` survives a reload.
                                    .duration_ms = result.duration_ms,
                                },
                            });
                            // Image block (from the read tool). Ownership of
                            // image_data/image_mime moves into the message block.
                            if (result.image_data) |img_data| {
                                if (result.image_mime) |img_mime| {
                                    try tr_msg.blocks.append(.{ .image = .{
                                        .data = img_data,
                                        .mime = img_mime,
                                    } });
                                } else {
                                    self.alloc.free(img_data);
                                }
                            }
                            self.jsonEvent("{{\"type\":\"message_start\",\"message\":{{\"role\":\"toolResult\"}}}}", .{});
                            try self.appendAndRecord(&tr_msg);
                            self.jsonToolResultEnd(&tr_msg);
                        },
                        else => {},
                    }
                }

                if (self.isAborted()) {
                    outcome_ptr.* = "aborted";
                    return;
                }
            }

            // Steering polled at the end of the last round continues the
            // outer loop BEFORE follow-up messages are checked (pi runLoop:
            // follow-ups run only when there are no more tool calls or
            // steering messages).
            if (pending_steering.len > 0) continue;

            // Agent would stop here. Check for queued follow-up messages
            // (pi: agent-loop.js:197; mode "all" joins them with "\n\n",
            // "one-at-a-time" takes the oldest).
            const fus = self.drainFollowUpAll() catch @as([][]u8, &.{});
            // Ownership: this defer releases every fu AND the outer slice.
            // The follow-up prompt handed to the next turn is a fresh COPY
            // (joined), so nothing here is aliased.
            defer self.freeTextSlice(fus);
            if (fus.len > 0) {
                // Build the follow-up prompt as a fresh COPY (never alias
                // a drained fu — the defer frees them all). Multiple
                // follow-ups (mode "all") join with "\n\n" (pi). Any OOM
                // while joining falls back to a copy of the first one.
                var joined = std.ArrayListUnmanaged(u8).empty;
                var join_ok = true;
                for (fus, 0..) |fu, i| {
                    if (i > 0) joined.appendSlice(self.alloc, "\n\n") catch {
                        join_ok = false;
                        break;
                    };
                    joined.appendSlice(self.alloc, fu) catch {
                        join_ok = false;
                        break;
                    };
                }
                var prompt2: []u8 = &.{};
                if (join_ok and joined.items.len > 0) {
                    prompt2 = joined.toOwnedSlice(self.alloc) catch &.{};
                } else {
                    joined.deinit(self.alloc);
                }
                if (prompt2.len == 0 and fus[0].len > 0) prompt2 = self.alloc.dupe(u8, fus[0]) catch &.{};
                if (prompt2.len > 0 or fus[0].len == 0) {
                    pending_prompt = prompt2;
                    // Live web clients: the queued follow-up just became a
                    // REAL turn — upgrade its dim pending row to a user
                    // block now (the first prompt is appended client-side
                    // at send time; nothing else announces this one).
                    const esc = self.jsonEscaped(pending_prompt.?) catch "";
                    defer if (esc.len > 0) self.alloc.free(esc);
                    self.jsonEvent("{{\"type\":\"follow_up_started\",\"text\":\"{s}\",\"role\":\"user\"}}", .{esc});
                    continue;
                } else {
                    self.alloc.free(prompt2);
                }
            }
            break;
        }
    }

    fn countToolCalls(m: *const msg.Message) usize {
        var n: usize = 0;
        for (m.blocks.items) |b| {
            switch (b) {
                .tool_call => n += 1,
                else => {},
            }
        }
        return n;
    }

    fn n_tool_calls_pending(m: *const msg.Message) usize {
        return countToolCalls(m);
    }

    /// Persist whatever was streamed before an abort so nothing is lost.
    fn finalizeAbortedRound(
        self: *Session,
        text_buf: *std.array_list.Managed(u8),
        thinking_buf: *std.array_list.Managed(u8),
        tool_calls: *std.array_list.Managed(msg.ToolCall),
    ) void {
        var assistant_msg = msg.Message.init(self.alloc);
        defer assistant_msg.deinit();
        assistant_msg.role = .assistant;
        assistant_msg.timestamp_ms = ss.nowMs(self.io);
        assistant_msg.stop_reason = msg.Message.allocStr(self.alloc, "aborted");
        if (self.stream_usage) |u| {
            assistant_msg.usage = u;
            self.totals.add(u);
        }
        self.recordText(.thinking, thinking_buf.items);
        self.recordText(.text, text_buf.items);
        if (thinking_buf.items.len > 0) {
            const t = thinking_buf.toOwnedSlice() catch return;
            assistant_msg.blocks.append(.{ .thinking = t }) catch return;
        }
        if (text_buf.items.len > 0) {
            const t = text_buf.toOwnedSlice() catch return;
            assistant_msg.blocks.append(.{ .text = t }) catch return;
        }
        while (tool_calls.items.len > 0) {
            const tc = tool_calls.orderedRemove(0);
            assistant_msg.blocks.append(.{ .tool_call = tc }) catch {
                if (tc.id.len > 0) self.alloc.free(tc.id);
                if (tc.name.len > 0) self.alloc.free(tc.name);
                if (tc.arguments.len > 0) self.alloc.free(tc.arguments);
                for (tool_calls.items) |rem| {
                    if (rem.id.len > 0) self.alloc.free(rem.id);
                    if (rem.name.len > 0) self.alloc.free(rem.name);
                    if (rem.arguments.len > 0) self.alloc.free(rem.arguments);
                }
                tool_calls.clearRetainingCapacity();
                return;
            };
        }
        if (assistant_msg.blocks.items.len > 0) {
            self.appendAndRecord(&assistant_msg) catch return;
            self.appendAbortedToolResults(&assistant_msg);
        }
        self.emit(.tool_info, "\n[interrupted]\n");
    }

    /// Record is_error tool results for tool calls whose streamed arguments were
    /// truncated or invalid JSON, without executing them (pi failToolCallsFromTruncatedMessage).
    fn appendInvalidArgsToolResults(self: *Session, assistant_msg: *msg.Message) void {
        const err_text = "Tool call was not executed: its arguments were truncated or invalid JSON — usually the response hit the output token limit mid-argument. Re-issue the call with complete arguments; if it was a large write, split the work: create/rewrite the file in smaller chunks, or use edit for targeted changes instead of one giant write.";
        for (assistant_msg.blocks.items) |b| {
            switch (b) {
                .tool_call => |tc| {
                    self.recordToolStart(tc);
                    self.recordToolResult(tc.id, err_text, true, 0, null, null);

                    var tr_msg = msg.Message.init(self.alloc);
                    defer tr_msg.deinit();
                    tr_msg.role = .tool;
                    tr_msg.timestamp_ms = ss.nowMs(self.io);
                    const tc_id_copy = self.alloc.dupe(u8, tc.id) catch continue;
                    const content_copy = self.alloc.dupe(u8, err_text) catch {
                        self.alloc.free(tc_id_copy);
                        continue;
                    };
                    const tn_copy = self.alloc.dupe(u8, tc.name) catch null;
                    tr_msg.blocks.append(.{ .tool_result = .{
                        .tool_call_id = tc_id_copy,
                        .content = content_copy,
                        .is_error = true,
                        .tool_name = tn_copy,
                    } }) catch {
                        self.alloc.free(tc_id_copy);
                        self.alloc.free(content_copy);
                        if (tn_copy) |tn| self.alloc.free(tn);
                        continue;
                    };
                    self.appendAndRecord(&tr_msg) catch continue;
                },
                else => {},
            }
        }
    }

    /// Record a user-initiated `!cmd` execution (pi recordBashResult):
    /// role=.bash_execution message with command/output/exit metadata.
    /// The text block carries the raw output; wire conversion renders it.
    pub fn appendBashExecution(self: *Session, command: []const u8, output: []const u8, exit_code: ?i32, exclude: bool) void {
        var bm = msg.Message.init(self.alloc);
        defer bm.deinit();
        bm.role = .bash_execution;
        bm.timestamp_ms = ss.nowMs(self.io);
        bm.bash_command = self.alloc.dupe(u8, command) catch return;
        bm.bash_exclude = exclude;
        bm.bash_exit_code = exit_code;
        if (output.len > 0) {
            const copy = self.alloc.dupe(u8, output) catch return;
            bm.blocks.append(.{ .text = copy }) catch return;
        }
        self.appendAndRecord(&bm) catch return;
    }

    /// Append is_error tool results for every tool call of the message.
    fn appendAbortedToolResults(self: *Session, assistant_msg: *msg.Message) void {
        for (assistant_msg.blocks.items) |b| {
            switch (b) {
                .tool_call => |tc| {
                    // These calls were never announced: show them as failed.
                    self.recordToolStart(tc);
                    self.recordToolResult(tc.id, "aborted by user", true, 0, null, null);

                    var tr_msg = msg.Message.init(self.alloc);
                    defer tr_msg.deinit();
                    tr_msg.role = .tool;
                    tr_msg.timestamp_ms = ss.nowMs(self.io);
                    const tc_id_copy = self.alloc.dupe(u8, tc.id) catch continue;
                    const content_copy = self.alloc.dupe(u8, "aborted by user") catch {
                        self.alloc.free(tc_id_copy);
                        continue;
                    };
                    const tn_copy = self.alloc.dupe(u8, tc.name) catch null;
                    tr_msg.blocks.append(.{ .tool_result = .{
                        .tool_call_id = tc_id_copy,
                        .content = content_copy,
                        .is_error = true,
                        .tool_name = tn_copy,
                    } }) catch {
                        self.alloc.free(tc_id_copy);
                        self.alloc.free(content_copy);
                        if (tn_copy) |tn| self.alloc.free(tn);
                        continue;
                    };
                    self.appendAndRecord(&tr_msg) catch continue;
                },
                else => {},
            }
        }
    }

    /// Execute all tool calls of the message. Multiple calls run in parallel
    /// threads; results are stored by call index. Single calls stay inline.
    fn executeToolsParallel(
        self: *Session,
        assistant_msg: *msg.Message,
        results: []tools.ToolResult,
    ) !void {
        var idx: usize = 0;
        var threads = std.array_list.Managed(struct { t: ?std.Thread, i: usize, tc: msg.ToolCall }).init(self.alloc);
        defer threads.deinit();

        for (assistant_msg.blocks.items) |b| {
            switch (b) {
                .tool_call => |tc| {
                    if (idx == 0) {
                        // First call inline: warms nothing, keeps the common
                        // single-tool path thread-free.
                        results[0] = self.execToolTimed(0, tc.name, tc.id, tc.arguments);
                    } else {
                        const slot = @min(idx, @as(usize, 3));
                        const t = std.Thread.spawn(.{}, toolThreadMain, .{ self, tc, &results[idx], slot }) catch {
                            results[idx] = self.execToolTimed(slot, tc.name, tc.id, tc.arguments);
                            try threads.append(.{ .t = null, .i = idx, .tc = tc });
                            idx += 1;
                            continue;
                        };
                        try threads.append(.{ .t = t, .i = idx, .tc = tc });
                    }
                    idx += 1;
                },
                else => {},
            }
        }
        for (threads.items) |entry| {
            if (entry.t) |t| t.join();
        }
    }

    fn toolThreadMain(self: *Session, tc: msg.ToolCall, out: *tools.ToolResult, slot: usize) void {
        out.* = self.execToolTimed(slot, tc.name, tc.id, tc.arguments);
    }

    /// execTool with the wall time filled in. The pre_tool_call hook (Phase
    /// I2) may BLOCK the call — the model then receives the hook's reason as
    /// a tool error; post_tool_call runs observe-only. `slot` + `id` wire up
    /// the live output stream (bash streaming, pi tool_execution_update).
    fn execToolTimed(self: *Session, slot: usize, name: []const u8, id: []const u8, args_json: []const u8) tools.ToolResult {
        // Loop guard (pi #9637): fingerprint tool+args; N consecutive
        // identical calls mean a degenerate model burning tokens on a call
        // that never progresses. Warn once at 3, BLOCK at 6 with an error
        // result the model sees (it can then change course); any differing
        // call resets the counter. Cheap: one FNV pass over the args.
        {
            var h: u64 = 0xcbf29ce484222325;
            for (name) |c| {
                h ^= c;
                h = h *% 0x100000001b3;
            }
            h ^= 0;
            h = h *% 0x100000001b3;
            for (args_json) |c| {
                h ^= c;
                h = h *% 0x100000001b3;
            }
            self.loop_guard_mutex.lock(self.io) catch {};
            if (h == self.loop_fp) {
                self.loop_count += 1;
            } else {
                self.loop_fp = h;
                self.loop_count = 1;
            }
            const n = self.loop_count;
            self.loop_guard_mutex.unlock(self.io);
            if (n == loop_guard_warn_at) {
                self.emit(.tool_info, std.fmt.allocPrint(self.alloc, "\n[loop guard: {s} called {d}× with identical arguments]\n", .{ name, n }) catch "");
            } else if (n >= loop_guard_block_at) {
                return .{
                    .content = std.fmt.allocPrint(
                        self.alloc,
                        "loop guard: \"{s}\" has now been called {d} times in a row with IDENTICAL arguments and is blocked. The call is not making progress — do NOT repeat it. Change the arguments, use a different tool, or finish with a text answer explaining what you found.",
                        .{ name, n },
                    ) catch "loop guard: identical repeated tool call blocked",
                    .is_error = true,
                    .duration_ms = 0,
                };
            }
        }
        // Abort gate: the stop button sets this session's flag but only the
        // LLM stream layer reads it. A tool that starts AFTER the user pressed
        // stop (e.g. the model's second image read, a grep over a huge tree)
        // would run to completion anyway — the tool round only checks the flag
        // AFTER all tools return. Fail fast with an error result so the
        // assistant's tool_call keeps its paired tool result and the turn
        // settles on the next isAborted() check (agent.zig round boundary).
        if (self.isAborted()) {
            return .{
                .content = std.fmt.allocPrint(self.alloc, "aborted by user", .{}) catch "aborted by user",
                .is_error = true,
                .duration_ms = 0,
            };
        }

        // pi executePreparedToolCall: performance.now() (monotonic) before
        // the call, `Math.round(now - startedAt)` after it.
        const start = ss.monoMs(self.io);
        if (events.getGlobal()) |bus| {
            // `hooks_only = true`: hooks.json runs first and may veto. The
            // GUI approval Gate ignores this pass — the blanket approval is
            // decided AFTER the permission rules (see execTool), so a rule
            // that denies never prompts, and a rule that asks prompts once.
            if (bus.emitBlocking(.{ .pre_tool_call = .{ .name = name, .args_json = args_json, .call_id = id, .hooks_only = true } })) |reason| {
                // The hook's reason (hook stderr) is fed back to the model
                // (Claude Code semantics: exit 2 stderr becomes the error).
                const blocked = std.fmt.allocPrint(
                    self.alloc,
                    "blocked by hook: {s}",
                    .{reason},
                ) catch std.fmt.allocPrint(self.alloc, "blocked by hook", .{}) catch "";
                bus.alloc.free(reason);
                return .{ .content = blocked, .is_error = true, .duration_ms = 0 };
            }
        }
        // Arm the live output stream for this slot: clear any stale buffer
        // from a previous round, point the reader threads at it.
        self.live_tool_mutex.lock(self.io) catch {};
        if (self.live_tool_outputs[slot]) |old| old.deinit();
        self.live_tool_outputs[slot] = null;
        self.live_tool_last_ms[slot] = 0;
        self.live_tool_ids[slot] = id;
        self.live_tool_mutex.unlock(self.io);
        var result = self.execTool(slot, name, id, args_json);
        if (events.getGlobal()) |bus| {
            bus.emit(.{ .post_tool_call = .{
                .name = name,
                .args_json = args_json,
                .result = result.content,
                .is_error = result.is_error,
                .duration_ms = @intCast(@max(0, ss.monoMs(self.io) - start)),
            } });
        }
        const elapsed = @max(0, ss.monoMs(self.io) - start);
        result.duration_ms = @intCast(elapsed);
        return result;
    }

    const plan_mode_directive = "[PLAN MODE ACTIVE]\n\nYou are in plan mode. This is a PLANNING PHASE only.\n\nAvailable tools:\n- read: Read files to understand the codebase\n- bash: Run commands for exploration (safe read-only commands only)\n- web_search / fetch_content: Look up documentation and references\n\nNote: write and edit tools are disabled in plan mode.\n\nHelp the user plan what needs to be done:\n- Explore the codebase\n- Discuss the approach\n- Identify files that need changes\n- When ready, remind the user to run /plan to exit plan mode";

    /// Assistant turns that ended in `aborted` or `error` are incomplete and
    /// must not be replayed to the provider (pi transform-messages.js): they may
    /// contain partial text or truncated tool calls that trigger API errors.
    pub fn isSkippedAssistantTurn(m: *const msg.Message) bool {
        if (m.role != .assistant) return false;
        const sr = m.stop_reason orelse return false;
        return std.mem.eql(u8, sr, "aborted") or std.mem.eql(u8, sr, "error");
    }

    fn buildWireMessages(self: *Session, out: *std.array_list.Managed(ai.OpenAiProvider.ChatMessage)) !void {
        try out.append(.{ .role = .system, .blocks = &self.system_blocks });
        // Plan mode directive (pi-plan-mode: appended to the system prompt).
        if (self.plan_mode) {
            var plan_blocks = std.array_list.Managed(msg.ContentBlock).init(self.alloc);
            plan_blocks.append(.{ .text = plan_mode_directive }) catch {};
            try out.append(.{ .role = .system, .blocks = plan_blocks.toOwnedSlice() catch &.{} });
        }
        // Track tool_call IDs from skipped aborted/error assistant messages so
        // their paired tool results are omitted too (preventing orphaned tool
        // role messages on the wire).
        var skipped_tool_ids = std.StringHashMap(void).init(self.alloc);
        defer skipped_tool_ids.deinit();
        for (self.context.messages.items) |*m| {
            if (isSkippedAssistantTurn(m)) {
                for (m.blocks.items) |b| switch (b) {
                    .tool_call => |tc| try skipped_tool_ids.put(tc.id, {}),
                    else => {},
                };
                continue;
            }
            if (m.role == .tool and skipped_tool_ids.count() > 0) {
                var has_tr = false;
                var any_kept = false;
                for (m.blocks.items) |b| switch (b) {
                    .tool_result => |tr| {
                        has_tr = true;
                        if (!skipped_tool_ids.contains(tr.tool_call_id)) any_kept = true;
                    },
                    else => {},
                };
                if (has_tr and !any_kept) continue;
            }
            if (m.role == .bash_execution) {
                // pi convertToLlm: `!!` executions stay out of the context;
                // others become user text (bashExecutionToText format).
                if (m.bash_exclude) continue;
                const text = msg.bashExecutionToText(self.alloc, m.bash_command orelse "", if (m.blocks.items.len > 0) blk: {
                    for (m.blocks.items) |b| switch (b) {
                        .text => |t| break :blk t,
                        else => {},
                    };
                    break :blk "";
                } else "", m.bash_exit_code, false, null) catch continue;
                // The wire messages live until the request completes, longer
                // than this loop iteration — intentionally not freed here.
                var blocks = std.array_list.Managed(msg.ContentBlock).init(self.alloc);
                blocks.append(.{ .text = text }) catch continue;
                try out.append(.{ .role = .user, .blocks = blocks.toOwnedSlice() catch continue });
                continue;
            }
            try out.append(.{ .role = m.role, .blocks = m.blocks.items });
        }
    }

    /// The wire copy of the message list with every image block replaced by
    /// a text note — for models without vision (pi getNonVisionImageNote:
    /// "[Current model does not support images. The image will be omitted
    /// from this request.]"). History is untouched; only the request changes.
    /// Returns the original slice when nothing needs replacing.
    fn withoutImages(self: *Session, msgs: []ai.OpenAiProvider.ChatMessage, blocked: bool) []ai.OpenAiProvider.ChatMessage {
        const note = if (blocked)
            "[Images are blocked by settings. The image will be omitted from this request.]"
        else
            "[Current model does not support images. The image will be omitted from this request.]";
        var any = false;
        for (msgs) |m| {
            for (m.blocks) |b| {
                if (b == .image) {
                    any = true;
                    break;
                }
            }
            if (any) break;
        }
        if (!any) return msgs;
        // Wire copy lives until the request completes (freed with the
        // request's arena semantics: intentionally leaked like bash text).
        var out = self.alloc.alloc(ai.OpenAiProvider.ChatMessage, msgs.len) catch return msgs;
        for (msgs, 0..) |m, i| {
            var blocks = std.array_list.Managed(msg.ContentBlock).init(self.alloc);
            for (m.blocks) |b| {
                switch (b) {
                    .image => blocks.append(.{ .text = note }) catch {},
                    else => blocks.append(b) catch {},
                }
            }
            out[i] = .{ .role = m.role, .blocks = blocks.toOwnedSlice() catch &.{} };
        }
        return out;
    }

    fn execTool(self: *Session, slot: usize, name: []const u8, call_id: []const u8, args_json: []const u8) tools.ToolResult {
        // Abort gate (same reason as execToolTimed): a turn whose flag is set
        // must not START a tool — the LLM stream's abort check only fires on
        // the next round, so a tool launched after the stop press would run to
        // completion. Covers the parallel-tool threads too (they reach this
        // via execToolTimed → toolThreadMain → execTool).
        if (self.isAborted()) {
            return .{
                .content = std.fmt.allocPrint(self.alloc, "aborted by user", .{}) catch "aborted by user",
                .is_error = true,
                .duration_ms = 0,
            };
        }
        const tool = self.registry.find(name) orelse
            return .{ .content = std.fmt.allocPrint(self.alloc, "unknown tool: {s}", .{name}) catch "", .is_error = true };
        // pi setActiveTools: tools outside the override list are not just
        // hidden from the request — a hallucinated call is rejected too.
        if (!self.toolAllowedByOverride(name)) {
            return .{ .content = std.fmt.allocPrint(self.alloc, "tool \"{s}\" is not active (setActiveTools override)", .{name}) catch "tool not active", .is_error = true };
        }
        // Same contract for the settings on/off switch (defaultTools →
        // registry.activateOnly): an inactive tool is not declared to the
        // model, so a call can only come from a hallucination or a stale
        // tool list — and must NOT run. Until now this gate only consulted
        // the setActiveTools override; with it null (the normal case) a
        // switched-off tool executed anyway if the model named it.
        //
        // With the constant wire tools array (toolSchemasJsonAll) an inactive
        // deferred/codemode tool IS declared (so the model can see its schema
        // and name it), which makes this gate the load checkpoint: route the
        // model to tool_search instead of the generic "switched off" wording
        // (which would send it hunting through settings). A direct tool that
        // settings turned off keeps the original message.
        if (!tool.active) {
            if (tool_search.isSearchable(tool.exposure)) {
                return .{ .content = std.fmt.allocPrint(self.alloc, "tool \"{s}\" is declared but not loaded yet — call tool_search (query: \"{s}\") to load it, then call it again.", .{ name, name }) catch "tool not loaded", .is_error = true };
            }
            return .{ .content = std.fmt.allocPrint(self.alloc, "tool \"{s}\" is switched off in settings (Tools)", .{name}) catch "tool switched off", .is_error = true };
        }
        // Native permission engine (settings.permission): allow runs, deny
        // is rejected with an error the model sees, ask goes through the
        // events bus (GUI approval Gate parks the worker there). Bash is
        // matched by the COMMAND string (bash rules take precedence), other
        // tools by name.
        const mode: config.PermissionMode = if (self.permission_mode) |pm| pm.* else .custom;
        // Set when a rule's ask already prompted (and was allowed): the
        // blanket pass below must not prompt a second time for the same call.
        var prompted_by_rule = false;
        if (self.permission_debug) {
            const n_rules = if (self.permission) |pp| pp.tools.rules.items.len + pp.bash.rules.items.len else 999;
            std.debug.print("[perm-debug] {s}: mode={s} perm_ptr={} rules={d} strict={}\n", .{ name, mode.name(), self.permission != null, n_rules, self.permission_strict_ask });
        }
        if (mode == .off) {
            // "关闭（off）— 不做权限检查": the rules are not consulted at
            // all. (They used to run regardless of the mode, so a leftover
            // rule kept denying after the user switched the page to off.)
        } else if (self.permission) |perm| {
            // NOTE: command_text must be dup'd out of the parsed handle —
            // parseArgs' arena dies with the defer below.
            var command_text: []u8 = &.{};
            if (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "powershell")) {
                if (tools.parseArgs(args_json, self.alloc)) |*p| {
                    defer p.deinit();
                    if (tools.getStr(p.value, "command")) |c| command_text = self.alloc.dupe(u8, c) catch &.{};
                }
            }
            defer if (command_text.len > 0) self.alloc.free(command_text);
            var action = if (std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "powershell"))
                perm.decideBash(command_text)
            else
                perm.decideTool(name);
            // Frontends without an approval channel (headless -p, TUI) run
            // with strict_ask: ask degrades to deny. GUI keeps false.
            if ((self.permission_strict_ask or mode == .strict) and action == .ask) action = .deny;
            switch (action) {
                .deny => return .{ .content = std.fmt.allocPrint(self.alloc, "blocked by permission rules: the \"{s}\" tool call is denied", .{name}) catch "blocked by permission rules", .is_error = true },
                .ask => {
                    // Who can answer "ask"?  1) the TUI's approval channel
                    // (a y/n dialog — the TUI also has an events bus for
                    // hooks, so "a bus exists" says nothing about a Gate;
                    // the channel is checked FIRST), 2) the GUI's approval
                    // Gate (an events-bus listener), 3) nobody — headless:
                    // the call passes (rules tighten rather than block)
                    // unless strict.
                    if (self.approval) |ch| {
                        if (!ch.request(name, args_json)) {
                            const blocked = std.fmt.allocPrint(self.alloc, "user denied the {s} tool call (permission: ask)", .{name}) catch "user denied";
                            return .{ .content = blocked, .is_error = true, .duration_ms = 0 };
                        }
                        prompted_by_rule = true;
                    } else if (events.getGlobal()) |bus| {
                        if (bus.emitBlocking(.{ .pre_tool_call = .{ .name = name, .args_json = args_json, .call_id = call_id, .from_rule = true } })) |reason| {
                            const blocked = std.fmt.allocPrint(self.alloc, "user denied the {s} tool call (permission: ask)", .{name}) catch "user denied";
                            bus.alloc.free(reason);
                            return .{ .content = blocked, .is_error = true, .duration_ms = 0 };
                        }
                        prompted_by_rule = true;
                    }
                },
                .allow => {},
            }
        }
        // Blanket approval (the GUI's "审批" switch): every world-changing
        // tool prompts while it is ON, independent of the rules. Runs AFTER
        // the rules so the two never double-prompt and a rule's deny wins.
        // (It used to ride the hooks event BEFORE the rules: with the switch
        // on, a rule that said "deny" still popped a prompt first.)
        if (!prompted_by_rule) {
            if (events.getGlobal()) |bus| {
                if (bus.emitBlocking(.{ .pre_tool_call = .{ .name = name, .args_json = args_json, .call_id = call_id, .blanket = true } })) |reason| {
                    const blocked = std.fmt.allocPrint(self.alloc, "user denied the {s} tool call", .{name}) catch "user denied";
                    bus.alloc.free(reason);
                    return .{ .content = blocked, .is_error = true, .duration_ms = 0 };
                }
            }
        }
        // Plan mode: mutating tools are rejected outright; bash is filtered
        // down to read-only commands (pi-plan-mode semantics, native).
        if (self.plan_mode) {
            if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "powershell")) {
                return .{ .content = self.alloc.dupe(u8, "Plan mode active. Use /plan to enable write tools.") catch "", .is_error = true };
            }
            if (std.mem.eql(u8, name, "bash")) {
                // Extract the command from args for the filter.
                const parsed = tools.parseArgs(args_json, self.alloc) orelse null;
                if (parsed) |*p| {
                    defer p.deinit();
                    if (tools.getStr(p.value, "command")) |cmd| {
                        // Mutating git subcommands first (they pass the
                        // whitelist's "git status" prefix check otherwise).
                        const mutating = [_][]const u8{ "git commit", "git push", "git pull", "git merge", "git rebase", "git reset", "git cherry-pick", "git branch -D", "git branch -d", "git tag -d" };
                        for (mutating) |mg| {
                            if (std.mem.indexOf(u8, cmd, mg) != null) {
                                return .{ .content = self.alloc.dupe(u8, "Plan mode: mutating git commands are not allowed. Use /plan to exit plan mode.") catch "", .is_error = true };
                            }
                        }
                        if (!planModeBashAllowed(cmd)) {
                            return .{ .content = self.alloc.dupe(u8, "Plan mode: not a known-safe read-only command. Use /plan to exit plan mode.") catch "", .is_error = true };
                        }
                    }
                }
            }
        }
        // Per-call context: the shared exec_ctx is borrowed by the tools,
        // but the live-output callback must be armed per slot. A stack copy
        // keeps the shared one untouched for non-streaming callers.
        var ctx = self.exec_ctx;
        var ltc = LiveToolCtx{ .session = self, .slot = slot };
        ctx.on_output = onToolOutput;
        ctx.on_output_ctx = &ltc;
        const result = tool.execute(tool, args_json, &ctx);
        // Checkpoint tracking: record the file edit/write actually touched
        // (pi git-checkpoint: the edit set bounds the snapshot scope).
        if (!result.is_error and self.checkpoint_repo != null) {
            if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit")) {
                if (tools.parseArgs(args_json, self.alloc)) |*p| {
                    defer p.deinit();
                    if (tools.getStr(p.value, "path")) |path| {
                        if (checkpoints.normalizePath(self.alloc, self.exec_ctx.cwd, path)) |norm| {
                            self.checkpoint_mutex.lock(self.io) catch {};
                            defer self.checkpoint_mutex.unlock(self.io);
                            var dup = false;
                            for (self.checkpoint_files.items) |f| {
                                if (std.mem.eql(u8, f, norm)) dup = true;
                            }
                            if (!dup) self.checkpoint_files.append(self.alloc, norm) catch self.alloc.free(norm);
                        }
                    }
                }
            }
        }
        return result;
    }

    /// --mode json: block count before the first tool call slot.
    fn contentBaseIndex(has_thinking: bool, has_text: bool) usize {
        return @as(usize, if (has_thinking) 1 else 0) + @as(usize, if (has_text) 1 else 0);
    }

    /// --mode json: full assistant message object (pi message_end shape).
    fn jsonAssistantEnd(self: *Session, m: *const msg.Message) void {
        // pi message_end (observe-only). Fires regardless of the JSON sink.
        if (events.getGlobal()) |bus| bus.emit(.{ .message_end = .{ .role = "assistant" } });
        if (self.json_sink == null) return;
        var content = std.array_list.Managed(u8).init(self.alloc);
        defer content.deinit();
        content.append('[') catch return;
        var first = true;
        var idx: usize = 0;
        for (m.blocks.items) |b| {
            if (!first) content.append(',') catch return;
            first = false;
            switch (b) {
                .thinking => |t| {
                    const esc = self.jsonEscaped(t) catch return;
                    defer self.alloc.free(esc);
                    const seg = std.fmt.allocPrint(self.alloc, "{{\"type\":\"thinking\",\"contentIndex\":{d},\"thinking\":\"{s}\"}}", .{ idx, esc }) catch return;
                    defer self.alloc.free(seg);
                    content.appendSlice(seg) catch return;
                },
                .text => |t| {
                    const esc = self.jsonEscaped(t) catch return;
                    defer self.alloc.free(esc);
                    const seg = std.fmt.allocPrint(self.alloc, "{{\"type\":\"text\",\"contentIndex\":{d},\"text\":\"{s}\"}}", .{ idx, esc }) catch return;
                    defer self.alloc.free(seg);
                    content.appendSlice(seg) catch return;
                },
                .tool_call => |tc| {
                    const id_esc = self.jsonEscaped(tc.id) catch return;
                    defer self.alloc.free(id_esc);
                    const name_esc = self.jsonEscaped(tc.name) catch return;
                    defer self.alloc.free(name_esc);
                    const args_esc = self.jsonEscaped(tc.arguments) catch return;
                    defer self.alloc.free(args_esc);
                    const seg = std.fmt.allocPrint(self.alloc, "{{\"type\":\"toolCall\",\"contentIndex\":{d},\"id\":\"{s}\",\"name\":\"{s}\",\"arguments\":\"{s}\"}}", .{ idx, id_esc, name_esc, args_esc }) catch return;
                    defer self.alloc.free(seg);
                    content.appendSlice(seg) catch return;
                },
                else => {},
            }
            idx += 1;
        }
        content.append(']') catch return;
        const usage = self.jsonUsage();
        defer if (!std.mem.eql(u8, usage, "null")) self.alloc.free(@constCast(usage));
        const prov_esc = self.jsonEscaped(m.provider orelse "") catch return;
        defer self.alloc.free(prov_esc);
        const model_esc = self.jsonEscaped(m.model_id orelse "") catch return;
        defer self.alloc.free(model_esc);
        const sr_esc = self.jsonEscaped(m.stop_reason orelse "") catch return;
        defer self.alloc.free(sr_esc);
        self.jsonEvent("{{\"type\":\"message_end\",\"message\":{{\"role\":\"assistant\",\"content\":{s},\"stopReason\":\"{s}\",\"model\":\"{s}\",\"provider\":\"{s}\",\"usage\":{s}}}}}", .{ content.items, sr_esc, model_esc, prov_esc, usage });
    }

    /// --mode json: toolResult message object.
    fn jsonToolResultEnd(self: *Session, m: *const msg.Message) void {
        if (self.json_sink == null) return;
        for (m.blocks.items) |b| switch (b) {
            .tool_result => |tr| {
                const id_esc = self.jsonEscaped(tr.tool_call_id) catch return;
                defer self.alloc.free(id_esc);
                const content_esc = self.jsonEscaped(tr.content) catch return;
                defer self.alloc.free(content_esc);
                // An image read by the read tool rides along as an image
                // block (same shape get_messages uses), so live clients can
                // render it inline like the TUI does. Build it once.
                var img_json: ?[]u8 = null;
                defer if (img_json) |ij| self.alloc.free(ij);
                for (m.blocks.items) |ob| switch (ob) {
                    .image => |img| {
                        const mime_esc = self.jsonEscaped(img.mime) catch break;
                        defer self.alloc.free(mime_esc);
                        const data_esc = self.jsonEscaped(img.data) catch break;
                        defer self.alloc.free(data_esc);
                        // jsonEscaped yields the escaped BODY (no quotes): add them.
                        img_json = std.fmt.allocPrint(self.alloc, ",\"images\":[{{\"mime\":\"{s}\",\"data\":\"{s}\"}}]", .{ mime_esc, data_esc }) catch null;
                        break;
                    },
                    else => {},
                };
                const img_part: []const u8 = img_json orelse "";
                if (tr.duration_ms) |ms| {
                    self.jsonEvent("{{\"type\":\"message_end\",\"message\":{{\"role\":\"toolResult\",\"toolCallId\":\"{s}\",\"content\":\"{s}\",\"isError\":{},\"durationMs\":{d}{s}}}}}", .{ id_esc, content_esc, tr.is_error, ms, img_part });
                } else {
                    self.jsonEvent("{{\"type\":\"message_end\",\"message\":{{\"role\":\"toolResult\",\"toolCallId\":\"{s}\",\"content\":\"{s}\",\"isError\":{}{s}}}}}", .{ id_esc, content_esc, tr.is_error, img_part });
                }
                return;
            },
            else => {},
        };
    }

    pub fn onStreamEvent(self: *Session, event: ai.StreamEvent) void {
        switch (event) {
            .text_delta => |text| {
                self.stream_text.appendSlice(text) catch return;
                self.emit(.text, text);
                if (self.json_sink != null) {
                    const esc = self.jsonEscaped(text) catch return;
                    defer self.alloc.free(esc);
                    // contentIndex: thinking (when present) occupies 0, text follows.
                    const ci: usize = if (self.stream_thinking.items.len > 0) 1 else 0;
                    self.jsonEvent("{{\"type\":\"message_update\",\"usage\":null,\"assistantMessageEvent\":{{\"type\":\"text_delta\",\"contentIndex\":{d},\"delta\":\"{s}\"}}}}", .{ ci, esc });
                }
            },
            .thinking_delta => |text| {
                self.stream_thinking.appendSlice(text) catch return;
                self.emit(.thinking, text);
                if (self.json_sink != null) {
                    const esc = self.jsonEscaped(text) catch return;
                    defer self.alloc.free(esc);
                    self.jsonEvent("{{\"type\":\"message_update\",\"usage\":null,\"assistantMessageEvent\":{{\"type\":\"thinking_delta\",\"contentIndex\":0,\"delta\":\"{s}\"}}}}", .{esc});
                }
            },
            .tool_call_delta => |d| {
                const is_new = d.index >= self.stream_tools.items.len;
                while (d.index >= self.stream_tools.items.len) {
                    self.stream_tools.append(.{ .id = "", .name = "", .arguments = "" }) catch return;
                }
                if (is_new and self.json_sink != null) {
                    // toolcall_start: id/name arrive with the first event
                    // (openai) or content_block_start (anthropic).
                    const id_esc = self.jsonEscaped(d.id orelse "") catch return;
                    defer self.alloc.free(id_esc);
                    const name_esc = self.jsonEscaped(d.name orelse "") catch return;
                    defer self.alloc.free(name_esc);
                    const base: usize = contentBaseIndex(self.stream_thinking.items.len > 0, self.stream_text.items.len > 0);
                    self.jsonEvent("{{\"type\":\"message_update\",\"usage\":null,\"assistantMessageEvent\":{{\"type\":\"toolcall_start\",\"contentIndex\":{d},\"id\":\"{s}\",\"toolName\":\"{s}\"}}}}", .{ base + d.index, id_esc, name_esc });
                }
                if (d.id) |id| {
                    self.alloc.free(self.stream_tools.items[d.index].id);
                    self.stream_tools.items[d.index].id = self.alloc.dupe(u8, id) catch return;
                }
                if (d.name) |n| {
                    self.alloc.free(self.stream_tools.items[d.index].name);
                    self.stream_tools.items[d.index].name = self.alloc.dupe(u8, n) catch return;
                }
                if (d.arguments_delta) |delta| {
                    const merged: []u8 = std.mem.concat(self.alloc, u8, &.{ self.stream_tools.items[d.index].arguments, delta }) catch return;
                    self.alloc.free(self.stream_tools.items[d.index].arguments);
                    self.stream_tools.items[d.index].arguments = merged;
                    if (self.json_sink != null and !is_new and delta.len > 0) {
                        const esc = self.jsonEscaped(delta) catch return;
                        defer self.alloc.free(esc);
                        const base = contentBaseIndex(self.stream_thinking.items.len > 0, self.stream_text.items.len > 0);
                        self.jsonEvent("{{\"type\":\"message_update\",\"usage\":null,\"assistantMessageEvent\":{{\"type\":\"toolcall_delta\",\"contentIndex\":{d},\"delta\":\"{s}\"}}}}", .{ base + d.index, esc });
                    }
                }
                // Live tool preview (pi: the tool block renders while the
                // model writes its arguments — write's path first, then the
                // content preview grows). Throttled: at most one event per
                // 250 ms, or immediately when the args length doubled (so
                // fast bursts still show visible progress).
                if (self.record_turn_events) {
                    const now_ms = ss.nowMs(self.io);
                    const cur_len = self.stream_tools.items[d.index].arguments.len;
                    if (cur_len > 0 and (now_ms - self.tool_args_last_ms >= 250 or cur_len >= self.tool_args_last_len * 2)) {
                        self.tool_args_last_ms = now_ms;
                        self.tool_args_last_len = cur_len;
                        const tc = self.stream_tools.items[d.index];
                        const id_c = self.alloc.dupe(u8, tc.id) catch return;
                        const name_c = self.alloc.dupe(u8, tc.name) catch {
                            self.alloc.free(id_c);
                            return;
                        };
                        const args_c = self.alloc.dupe(u8, tc.arguments) catch {
                            self.alloc.free(id_c);
                            self.alloc.free(name_c);
                            return;
                        };
                        self.pushTurnEvent(.{ .tool_args = .{ .id = id_c, .name = name_c, .arguments = args_c } });
                    }
                }
            },
            .usage => |u| {
                var usage_val = u;
                usage_val.computeCost(
                    self.model.cost_input,
                    self.model.cost_output,
                    self.model.cost_cache_read,
                    self.model.cost_cache_write,
                );
                self.stream_usage = usage_val;
            },
            .done => |reason| self.stream_finish = reason,
        }
    }
};

// ---- tool on/off switch (settings → defaultTools → registry.activateOnly) ----

fn switchTestSession(alloc: std.mem.Allocator, io: std.Io, model: *config.Config.Model, registry: *tools.Registry) !Session {
    const provider = try @import("../ai/provider.zig").buildFromModel(alloc, io, model);
    return Session.init(alloc, io, model, registry, provider, "test system prompt");
}

/// Per-session abort flag for a test Session returned BY VALUE from
/// switchTestSession. installAbortFlag points abort_flag at the session's
/// OWN storage, so it must run on the CALLER's variable (the returned copy),
/// not inside the helper — the helper's local would dangle once it returns.
/// WITHOUT a per-session flag the session falls back to the GLOBAL g_abort:
/// any earlier test in the same binary that pressed stop/ESC (tui.zig calls
/// agent.requestAbort()) leaves the global flag set, and every later
/// execTool short-circuits on the abort gate ("aborted by user") before
/// reaching the switched-off gate — observed polluting the switched-off test
/// when run inside test_ui.zig. Installing isolates it both ways.
fn isolateTestAbort(session: *Session) void {
    session.installAbortFlag();
    session.clearAbort();
}

fn switchTestModel(alloc: std.mem.Allocator) !config.Config.Model {
    return .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:9/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
}

test "a tool switched OFF in settings is rejected at execute time" {
    const alloc = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var model = try switchTestModel(alloc);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    var session = try switchTestSession(alloc, io, &model, &registry);
    isolateTestAbort(&session);

    // Sanity: with everything active, bash runs (this call fails on purpose
    // — an unparseable argument — but it must NOT be the "switched off" error).
    const on = session.execTool(0, "bash", "t1", "{not json}");
    try std.testing.expect(std.mem.indexOf(u8, on.content, "switched off") == null);

    // The settings page's "off": everything except bash.
    var sel: [@import("../tools/selection.zig").DEFAULT_TOOL_NAMES.len][]const u8 = undefined;
    var n: usize = 0;
    for (@import("../tools/selection.zig").DEFAULT_TOOL_NAMES) |nm| {
        if (std.mem.eql(u8, nm, "bash")) continue;
        sel[n] = nm;
        n += 1;
    }
    registry.activateOnly(sel[0..n]);

    // The model was never told about bash; if it names it anyway, nothing runs.
    const off = session.execTool(0, "bash", "t2", "{\"command\":\"echo pwned > /tmp/ycode-switch-test\"}");
    try std.testing.expect(off.is_error);
    try std.testing.expect(std.mem.indexOf(u8, off.content, "switched off") != null);
    // (the command must not have run; bash never executed, verified by the error above)

    // A tool that is still ON is untouched by the gate.
    const still_on = session.execTool(0, "read", "t3", "{}");
    try std.testing.expect(std.mem.indexOf(u8, still_on.content, "switched off") == null);
}

// ---- findCutIndex small-window edge (compaction spin fix) --------------

fn cutTestMsg(alloc: std.mem.Allocator, role: msg.Role, text: []const u8) !msg.Message {
    var m = msg.Message.init(alloc);
    m.role = role;
    const owned = try alloc.dupe(u8, text);
    try m.blocks.append(.{ .text = owned });
    return m;
}

test "findCutIndex: large context keeps the keep_recent_tokens window" {
    const alloc = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var model = try switchTestModel(alloc);
    var registry = tools.Registry.init(alloc);
    var session = try switchTestSession(alloc, io, &model, &registry);
    isolateTestAbort(&session);
    defer session.deinit();

    // 10 messages, each ~big enough that the walk crosses keep_recent_tokens
    // well before the start. keep_recent_tokens = 20000 (default); give each
    // message ~5000 tokens (20000 chars / 4) so 4-5 messages fill the budget.
    session.compaction.keep_recent_tokens = 20000;
    session.compaction.reserve_tokens = 16384;
    var chunk_buf: [20000]u8 = undefined;
    @memset(&chunk_buf, 'x');
    const chunk: []const u8 = &chunk_buf; // ~5000 tokens each
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const role: msg.Role = if (i % 2 == 0) .user else .assistant;
        try session.context.messages.append(try cutTestMsg(alloc, role, chunk));
    }

    const cut = session.findCutIndex();
    // The walk accumulates from the newest backward; it should stop once the
    // accumulated tokens reach keep_recent_tokens (20000), i.e. after ~4
    // messages, landing the cut a few messages from the end — NOT at 0.
    try std.testing.expect(cut > 0);
    try std.testing.expect(cut <= 10);
}

test "findCutIndex: tiny context (window < keep+reserve) still finds a real cut" {
    const alloc = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var model = try switchTestModel(alloc);
    var registry = tools.Registry.init(alloc);
    var session = try switchTestSession(alloc, io, &model, &registry);
    isolateTestAbort(&session);
    defer session.deinit();

    // The bug scenario: whole context smaller than keep_recent_tokens, so the
    // backward walk never reaches the threshold. Before the fix, cut stayed at
    // cut_points[0] (= 0) and runCompactionReasoned bailed on cut <= boundary
    // (auto-compaction spun). After the fix the retention budget shrinks to
    // ctx - reserve, so the walk terminates at a real cut > 0.
    session.compaction.keep_recent_tokens = 20000;
    session.compaction.reserve_tokens = 500;
    // 6 small messages, ~200 tokens each → total ~1200 << 20000.
    var small_buf: [800]u8 = undefined;
    @memset(&small_buf, 'y');
    const small: []const u8 = &small_buf; // ~200 tokens each
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const role: msg.Role = if (i % 2 == 0) .user else .assistant;
        try session.context.messages.append(try cutTestMsg(alloc, role, small));
    }
    const ctx = compact.estimateContextTokens(session.context.messages.items);
    try std.testing.expect(ctx < 20000); // sanity: this IS the tiny-context case

    const cut = session.findCutIndex();
    // Fixed: cut lands on a real cut point (>= the second message), not 0.
    // target = min(20000, ctx - 500) ≈ ctx - 500; the walk accumulates from the
    // end until it reaches that, snapping to the nearest user/assistant index.
    try std.testing.expect(cut > 0);
}
