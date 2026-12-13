//! Cache-warming policy (pi-ai `cache-warming.js` + coding-agent `cache-warmer.js`
//! economics). Pure and side-effect-free: given a model, the prompt size of the
//! last real request, and the current phase, decide whether re-sending the prompt
//! (with a one-token output cap) before the cache entry it wrote expires pays for
//! itself. The host (a background warmer thread) owns scheduling; this module owns
//! the numbers, exactly as in pi.
//!
//! Background: Anthropic (and a few others) write a prompt cache entry when a
//! request is sent, with a finite TTL (the model's `promptCache` short/long tier,
//! seconds). If the next real request arrives after the entry expires, the prompt
//! is re-billed at the (more expensive) cache-write / input rate instead of the
//! cheap cache-read rate. A "warm" request re-sends the same prompt with a
//! one-token cap before the TTL lapses, refreshing the entry, at the cost of one
//! output token plus the cache-read for the prompt. It is worth it when the
//! expected savings (miss cost avoided, discounted by the chance a real request
//! actually arrives before expiry) exceed the warm cost by a margin.

const std = @import("std");
const config = @import("../core/config.zig");

/// Streaming warming never continues past this long after the real request that
/// started it (pi CACHE_WARMING_MAX_AGE_MS).
pub const MAX_AGE_MS: u64 = 60 * 60_000;
/// Idle warming uses a shorter horizon (pi CACHE_WARMING_MAX_IDLE_AGE_MS).
pub const MAX_IDLE_AGE_MS: u64 = 30 * 60_000;
/// A refresh is sent only when it is expected to save at least this many dollars
/// (pi CACHE_WARMING_MINIMUM_EXPECTED_SAVINGS).
pub const MINIMUM_EXPECTED_SAVINGS: f64 = 0.05;
/// Chance that a real request arrives before the entry expires while the agent
/// sits idle (pi CACHE_WARMING_IDLE_CONTINUATION_PROBABILITY).
pub const IDLE_CONTINUATION_PROBABILITY: f64 = 0.15;

/// Retention tier of the cache entry a request wrote (pi `cacheRetention`).
pub const Retention = enum { short, long, none };

/// Warming phase: streaming (agent still running) or idle (agent settled).
pub const Phase = enum { streaming, idle };

/// Refresh at 90% of the TTL while preserving at least ten seconds of margin
/// (pi getCacheWarmingDelayMs). Returns null when the TTL is too short to be
/// worth a refresh (pi: ttl <= 10_000 → undefined).
pub fn warmingDelayMs(ttl_ms: u64) ?u64 {
    if (ttl_ms <= 10_000) return null;
    const a = ttl_ms * 9 / 10; // 0.9 * ttl
    const b = ttl_ms - 10_000;
    const m = if (a < b) a else b;
    return if (m == 0) 1 else m;
}

/// Lifetime of the prompt cache entry a request writes, in milliseconds, from
/// the model's `promptCache` tier for the retention used (pi
/// getPromptCacheTtlMs). Returns null when the model has no lifetime for that
/// tier or caching is off.
pub fn promptCacheTtlMs(model: *const config.Config.Model, retention: Retention) ?u64 {
    if (retention == .none) return null;
    const seconds: ?u32 = switch (retention) {
        .short => model.prompt_cache_short_s,
        .long => model.prompt_cache_long_s,
        .none => null,
    };
    if (seconds) |s| return @as(u64, s) * 1000;
    return null;
}

/// Whether replaying the request with a one-token output cap leaves its cache
/// entry untouched (pi isCacheWarmingReplayable). Anthropic's budget-based
/// thinking (Claude models without adaptive thinking) derives `budget_tokens`
/// from `max_tokens`; the replay would get a different budget, which Anthropic
/// keys the message cache on — so such a request is NOT safely replayable.
/// Every other model/protocol is replayable.
pub fn isReplayable(model: *const config.Config.Model, reasoning: bool) bool {
    if (!reasoning or !std.mem.eql(u8, model.api, "anthropic-messages")) return true;
    // pi: model.compat.forceAdaptiveThinking === true. We do not surface that
    // compat flag in the catalog, so the conservative answer for a reasoning
    // Anthropic model is "not replayable" — the warmer simply won't run for it.
    return false;
}

/// The expected-savings economics of refreshing a `prompt_tokens`-token prompt
/// cache entry in `phase` (pi evaluateCacheWarming).
pub const Evaluation = struct {
    phase: Phase,
    /// Cost of the warm request itself (cache-read of the prompt + 1 output
    /// token), USD.
    warm_cost: f64,
    /// Cost saved by avoiding a cache miss (miss cost minus hit cost, floored
    /// at 0), USD.
    miss_cost: f64,
    /// Continuation probability for the phase (1 streaming, 0.15 idle).
    continuation_probability: f64,
    /// continuation_probability * miss_cost - warm_cost, USD.
    expected_savings: f64,
    /// True when the economics are computable (prompt non-empty and some price
    /// is known).
    economics_available: bool,
    /// "warm" when expected_savings >= MINIMUM_EXPECTED_SAVINGS, else "stop".
    action: Action,
};

pub const Action = enum { warm, stop };

/// Token counts for a price computation.
const Tokens = struct {
    input: u64,
    output: u64,
    cache_read: u64,
    cache_write: u64,
};

/// Price `tokens` at the model's per-million rates (pi `price`). The model's
/// rates are USD per million; unknown rates are treated as 0.
fn price(model: *const config.Config.Model, tokens: Tokens) f64 {
    const inp = model.cost_input orelse 0;
    const out = model.cost_output orelse 0;
    const cr = model.cost_cache_read orelse 0;
    const cw = model.cost_cache_write orelse 0;
    const div = @as(f64, 1_000_000.0);
    return (inp * @as(f64, @floatFromInt(tokens.input)) +
        out * @as(f64, @floatFromInt(tokens.output)) +
        cr * @as(f64, @floatFromInt(tokens.cache_read)) +
        cw * @as(f64, @floatFromInt(tokens.cache_write))) / div;
}

pub fn evaluate(model: *const config.Config.Model, prompt_tokens: u64, phase: Phase) Evaluation {
    // A hit reads the whole prompt from cache; a miss pays cache-write (or
    // input, when the model has no cache-write rate) for the prompt.
    const cache_hit_cost = price(model, .{ .input = 0, .output = 0, .cache_read = prompt_tokens, .cache_write = 0 });
    const miss_tokens: Tokens = if ((model.cost_cache_write orelse 0) > 0)
        .{ .input = 0, .output = 0, .cache_read = 0, .cache_write = prompt_tokens }
    else
        .{ .input = prompt_tokens, .output = 0, .cache_read = 0, .cache_write = 0 };
    const cache_miss_cost = price(model, miss_tokens);

    // The warm request: cache-read of the prompt + exactly one output token.
    const warm_cost = price(model, .{ .input = 0, .output = 1, .cache_read = prompt_tokens, .cache_write = 0 });

    const miss_cost = if (cache_miss_cost - cache_hit_cost > 0.0) (cache_miss_cost - cache_hit_cost) else 0.0;
    const continuation = if (phase == .idle) IDLE_CONTINUATION_PROBABILITY else 1.0;
    const economics_available = prompt_tokens > 0 and (cache_hit_cost > 0 or cache_miss_cost > 0);
    const expected_savings = continuation * miss_cost - warm_cost;
    const action: Action = if (expected_savings >= MINIMUM_EXPECTED_SAVINGS) .warm else .stop;
    return .{
        .phase = phase,
        .warm_cost = warm_cost,
        .miss_cost = miss_cost,
        .continuation_probability = continuation,
        .expected_savings = expected_savings,
        .economics_available = economics_available,
        .action = action,
    };
}

test "warmingDelayMs: 90% of TTL, 10s margin floor, too-short → null" {
    // 3600s TTL (1h) → 90% = 3240s, margin = 3590s → min = 3240s.
    try std.testing.expectEqual(@as(?u64, 3_240_000), warmingDelayMs(3_600_000));
    // 300s TTL → 90% = 270s, margin = 290s → 270s.
    try std.testing.expectEqual(@as(?u64, 270_000), warmingDelayMs(300_000));
    // 15s TTL → 90% = 13.5s, margin = 5s → 5s.
    try std.testing.expectEqual(@as(?u64, 5_000), warmingDelayMs(15_000));
    // <= 10s → not worth it.
    try std.testing.expectEqual(@as(?u64, null), warmingDelayMs(10_000));
    try std.testing.expectEqual(@as(?u64, null), warmingDelayMs(1));
}

/// Build a Model with an owned `api` string (the only string field the policy
/// reads); the other owned fields are never dereferenced, so `undefined` is
/// safe. Caller frees via freeModel.
fn testModel(alloc: std.mem.Allocator, api: []const u8) !config.Config.Model {
    return .{
        .provider = undefined,
        .id = undefined,
        .name = undefined,
        .base_url = undefined,
        .api_key = undefined,
        .api = try alloc.dupe(u8, api),
    };
}

fn freeModel(alloc: std.mem.Allocator, m: config.Config.Model) void {
    alloc.free(m.api);
}

test "promptCacheTtlMs: tier lookup, none → null, absent → null" {
    const alloc = std.testing.allocator;
    var m = try testModel(alloc, "anthropic-messages");
    defer freeModel(alloc, m);
    m.prompt_cache_short_s = 300;
    m.prompt_cache_long_s = 3600;
    try std.testing.expectEqual(@as(?u64, 300_000), promptCacheTtlMs(&m, .short));
    try std.testing.expectEqual(@as(?u64, 3_600_000), promptCacheTtlMs(&m, .long));
    try std.testing.expectEqual(@as(?u64, null), promptCacheTtlMs(&m, .none));
    var m2 = try testModel(alloc, "openai-completions");
    defer freeModel(alloc, m2);
    try std.testing.expectEqual(@as(?u64, null), promptCacheTtlMs(&m2, .short));
}

test "isReplayable: reasoning anthropic not replayable, everything else is" {
    const alloc = std.testing.allocator;
    var anth = try testModel(alloc, "anthropic-messages");
    defer freeModel(alloc, anth);
    try std.testing.expect(!isReplayable(&anth, true));
    try std.testing.expect(isReplayable(&anth, false)); // no reasoning
    var gpt = try testModel(alloc, "openai-completions");
    defer freeModel(alloc, gpt);
    try std.testing.expect(isReplayable(&gpt, true)); // non-anthropic
}

test "evaluate: anthropic long prompt is worth warming (streaming), idle less so" {
    // Anthropic-shaped rates (USD per million): input 3, output 15, cacheRead
    // 0.30, cacheWrite 3.75; 1h long tier. A 100k-token prompt.
    const alloc = std.testing.allocator;
    var m = try testModel(alloc, "anthropic-messages");
    defer freeModel(alloc, m);
    m.cost_input = 3.0;
    m.cost_output = 15.0;
    m.cost_cache_read = 0.30;
    m.cost_cache_write = 3.75;
    const prompt_tokens: u64 = 100_000;
    const streaming = evaluate(&m, prompt_tokens, .streaming);
    // hit = 0.30/1e6*100k = $0.03; miss (cacheWrite) = 3.75/1e6*100k = $0.375;
    // miss_cost = 0.345; warm = 0.03 + 15/1e6*1 = $0.030000015; savings ≈ 0.345
    // - 0.03 = 0.315 (continuation 1) → well above the $0.05 threshold.
    try std.testing.expect(streaming.economics_available);
    try std.testing.expectEqual(.warm, streaming.action);
    try std.testing.expect(streaming.expected_savings > MINIMUM_EXPECTED_SAVINGS);

    // Idle: continuation 0.15 → savings ≈ 0.15*0.345 - 0.03 = 0.02175 < 0.05 →
    // stop. A big prompt is only worth keeping warm while streaming.
    const idle = evaluate(&m, prompt_tokens, .idle);
    try std.testing.expectEqual(.stop, idle.action);
    try std.testing.expect(idle.expected_savings < MINIMUM_EXPECTED_SAVINGS);
}

test "evaluate: zero prompt or unknown prices → economics unavailable, stop" {
    const alloc = std.testing.allocator;
    var m = try testModel(alloc, "openai-completions");
    defer freeModel(alloc, m);
    // No prompt tokens.
    const e0 = evaluate(&m, 0, .streaming);
    try std.testing.expect(!e0.economics_available);
    try std.testing.expectEqual(.stop, e0.action);
    // Prompt present but no prices known (all null → 0).
    const e1 = evaluate(&m, 1000, .streaming);
    try std.testing.expect(!e1.economics_available);
    try std.testing.expectEqual(.stop, e1.action);
}

test "evaluate: no cache-write rate falls back to input for the miss cost" {
    // A model that charges input but has no cache-write rate (cr/cw null): a
    // miss re-pays the full input rate; a hit is free (no cacheRead rate). The
    // warm request is 1 output token.
    const alloc = std.testing.allocator;
    var m = try testModel(alloc, "openai-completions");
    defer freeModel(alloc, m);
    m.cost_input = 5.0;
    m.cost_output = 20.0;
    // cache_read / cache_write null
    const prompt_tokens: u64 = 200_000;
    const e = evaluate(&m, prompt_tokens, .streaming);
    // hit = 0 (no cacheRead rate); miss = 5/1e6*200k = $1.00; miss_cost = 1.00;
    // warm = 20/1e6*1 = 0.00002; savings ≈ 1.0 → warm.
    try std.testing.expect(e.economics_available);
    try std.testing.expectEqual(.warm, e.action);
}
