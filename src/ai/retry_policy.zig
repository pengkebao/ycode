//! Provider-error retry classification — pi-ai `utils/retry.js` parity.
//!
//! pi decides with two regex tables over the error MESSAGE (status text +
//! body + transport reason), in this order:
//!   1. NON_RETRYABLE (quota / billing / plan limits) → fail, never retry:
//!      the window resets in hours, not seconds.
//!   2. RETRYABLE (overload, 429/5xx, network, stream drops) → retry.
//!   3. anything else → fail.
//! Zig has no regex, so each pattern is a case-insensitive substring with
//! optional word boundaries (`word` entries: the needle must not touch an
//! ASCII alphanumeric on either side — pi's `(?<![a-z0-9])…(?![a-z0-9])`).
//! `.?` in pi patterns (any one optional char) becomes two literal variants
//! or a needle on the stable half ("stream failed" for "http/?2 stream failed").
//!
//! Pure: no allocator, no I/O, no clock — `zig test src/ai/retry_policy.zig`.

const std = @import("std");

pub const Verdict = enum { retry, fail };

const Pat = struct {
    needle: []const u8, // already lowercase
    word: bool = false,
};

// ---- 1. non-retryable: subscription / quota / billing exhaustion ----
const non_retryable = [_]Pat{
    .{ .needle = "gousagelimiterror" }, // OpenCode Go free-tier limit
    .{ .needle = "freeusagelimiterror" },
    .{ .needle = "monthly usage limit reached" },
    .{ .needle = "available balance" },
    .{ .needle = "insufficient_quota" }, // OpenAI
    .{ .needle = "out of budget" },
    .{ .needle = "quota exceeded" },
    .{ .needle = "billing" },
    .{ .needle = "subscription_sharing_usage_limit_exceeded" },
    .{ .needle = "subscription_sharing_workplace_individual_usage_limit_exceeded" },
    // Zhipu/Z.ai code 1308: plan usage limit, HTTP 429, resets after hours.
    .{ .needle = "\"code\":1308" },
    .{ .needle = "\"code\": 1308" },
    .{ .needle = "\"code\" :1308" },
    .{ .needle = "\"code\" : 1308" },
    .{ .needle = "\"code\":\"1308" },
    .{ .needle = "\"code\": \"1308" },
    // Google AI Ultra plan limits / plan-excluded models.
    .{ .needle = "monthly google ai ultra allowance reached" },
    .{ .needle = "is not available on the google ai ultra plan" },
    // "reached your monthly allowance" / "reached today's limit"
    .{ .needle = "reached your monthly" },
    .{ .needle = "reached today's" },
    // ---- ycode additions (CN providers, not in pi) ----
    // Zhipu code 1310 + the CN "weekly/monthly cap" wording. Keep these:
    // they are a real production case (the 429 that reset on a date).
    .{ .needle = "\"code\":1310" },
    .{ .needle = "\"code\": 1310" },
    .{ .needle = "\"code\":\"1310" },
    .{ .needle = "\"code\": \"1310" },
    .{ .needle = "\xe4\xb8\x8a\xe9\x99\x90" }, // 上限
    .{ .needle = "\xe9\x99\x90\xe9\x87\x8f" }, // 限额
    .{ .needle = "\xe9\x85\x8d\xe9\x80\x9d" }, // 配额
    .{ .needle = "\xe6\xaf\x8f\xe5\x91\xa8" }, // 每周
    .{ .needle = "\xe6\xaf\x8f\xe6\x9c\x88" }, // 每月
    .{ .needle = "\xe4\xbd\x99\xe9\xa2\x9d" }, // 余额
    .{ .needle = "\xe5\x85\x85\xe5\x80\xbc" }, // 充值
    .{ .needle = "\xe7\x94\xa8\xe5\xb0\xbd" }, // 用尽
    // "exceeded your monthly quota" (OpenAI dashboard wording), "usage limit".
    .{ .needle = "exceeded your monthly quota" },
    .{ .needle = "usage limit" },
    // Bare "insufficient" (credits / balance / quota): ycode's original
    // keyword; it is not a word a transient 5xx uses.
    .{ .needle = "insufficient" },
    // "QUOTA EXHAUSTED FOR THIS SUBSCRIPTION PERIOD" / "quota exhausted".
    .{ .needle = "quota exhausted" },
    .{ .needle = "quota_exhausted" },
};

// ---- 2. retryable: overload, status codes, network, stream drops ----
const retryable = [_]Pat{
    // Generic provider load / server-side transient failures.
    .{ .needle = "overloaded" },
    .{ .needle = "server_busy" },
    .{ .needle = "servers are currently busy" },
    .{ .needle = "currently experiencing high demand" },
    .{ .needle = "model is at capacity" },
    .{ .needle = "admission ceiling" },
    .{ .needle = "rate limit" },
    .{ .needle = "rate-limit" }, // rate.?limit
    .{ .needle = "ratelimit" },
    .{ .needle = "too many requests" },
    .{ .needle = "throttling error:" },
    .{ .needle = "rate increased too quickly" }, // OpenAI 429 slow_down
    // Status codes as standalone words (never part of an id / byte count).
    .{ .needle = "429", .word = true },
    .{ .needle = "500", .word = true },
    .{ .needle = "502", .word = true },
    .{ .needle = "503", .word = true },
    .{ .needle = "504", .word = true },
    .{ .needle = "520", .word = true }, // Cloudflare
    .{ .needle = "524", .word = true },
    .{ .needle = "525", .word = true },
    // "The service is temporarily unavailable" (and shorter forms).
    .{ .needle = "service is temporarily unavailable" },
    .{ .needle = "service temporarily unavailable" },
    .{ .needle = "service unavailable" },
    .{ .needle = "provider is temporarily unavailable" },
    .{ .needle = "provider temporarily unavailable" },
    .{ .needle = "server error" },
    .{ .needle = "servererror" },
    .{ .needle = "internal error" },
    .{ .needle = "internalerror" },
    // Gateway wording for upstream failures.
    .{ .needle = "provider returned error" },
    .{ .needle = "provider returned an error" },
    .{ .needle = "exceeded request buffer limit while retrying upstream" },
    .{ .needle = "upstream provider returned an error" },
    .{ .needle = "the upstream provider returned an error" },
    // Anthropic api_error (HTTP 500 before streaming, or an in-stream event).
    .{ .needle = "\"type\":\"api_error\"" },
    .{ .needle = "\"type\": \"api_error\"" },
    .{ .needle = "\"type\" : \"api_error\"" },
    // OpenAI Responses response.failed relays.
    .{ .needle = "unable to forward upstream" },
    .{ .needle = "upstream request failed" },
    .{ .needle = "upstreamrequestfailed" },
    .{ .needle = "upstream_stream_read_error" },
    .{ .needle = "stream was interrupted" },
    .{ .needle = "http2 stream failed" },
    .{ .needle = "http/2 stream failed" },
    .{ .needle = "upstream sse stream failed" },
    .{ .needle = "upstream error: upstream sse stream failed" },
    // Network / proxy / fetch transport failures.
    .{ .needle = "network error" },
    .{ .needle = "networkerror" },
    .{ .needle = "connection error" },
    .{ .needle = "connectionerror" },
    .{ .needle = "connection refused" },
    .{ .needle = "connectionrefused" },
    .{ .needle = "connection lost" },
    .{ .needle = "connectionlost" },
    .{ .needle = "connection closed" },
    .{ .needle = "connectionclosed" },
    .{ .needle = "other side closed" },
    .{ .needle = "fetch failed" },
    .{ .needle = "failed, reason:" }, // "request to X failed, reason: …"
    .{ .needle = "getaddrinfo" },
    // Bare Node socket error codes (word-bounded).
    .{ .needle = "econnreset", .word = true },
    .{ .needle = "econnaborted", .word = true },
    .{ .needle = "econnrefused", .word = true },
    .{ .needle = "etimedout", .word = true },
    .{ .needle = "epipe", .word = true },
    .{ .needle = "connection reset by peer" },
    .{ .needle = "enotfound", .word = true },
    .{ .needle = "eai_again", .word = true },
    .{ .needle = "upstream connect" },
    .{ .needle = "reset before headers" },
    .{ .needle = "socket hang up" },
    .{ .needle = "socket connection was closed" },
    .{ .needle = "timed out" },
    .{ .needle = "timeout" },
    .{ .needle = "terminated" },
    // ycode watchdog verdicts (undici would say "body timeout"; these are ours).
    .{ .needle = "stream stalled" },
    .{ .needle = "stream idle" },
    .{ .needle = "no data for" },
    .{ .needle = "no bytes for" },
    .{ .needle = "keep-alive heartbeats only" },
    .{ .needle = "connection dropped" },
    .{ .needle = "completion marker" }, // "stream ended without a completion marker"
    .{ .needle = "without [done]" },
    .{ .needle = "while sending the request" }, // idle/data timeout pre-head
    .{ .needle = "before the idle timeout" },
    .{ .needle = "before the data timeout" },
    // WebSocket transports.
    .{ .needle = "websocket closed" },
    .{ .needle = "websocketclosed" },
    .{ .needle = "websocket error" },
    .{ .needle = "websocketerror" },
    .{ .needle = "websocket connection limit reached" },
    .{ .needle = "websocket_connection_limit_reached" },
    // Premature stream endings.
    .{ .needle = "ended without" },
    .{ .needle = "stream ended before message_stop" },
    .{ .needle = "stream ended before a terminal response event" },
    .{ .needle = "http2 request did not get a response" },
    .{ .needle = "provider finish_reason: error" },
    .{ .needle = "provider stopped with: error" },
    .{ .needle = "provider stopped with: malformed_response" },
    .{ .needle = "returned an empty response" },
    .{ .needle = "stopped before completing the response" },
    .{ .needle = "stream disconnected before completion" },
    .{ .needle = "cut short after the reply had begun" },
    .{ .needle = "ended the response before it was complete" },
    .{ .needle = "connection to the provider was reset" },
    .{ .needle = "reported a failure while generating the response" },
    .{ .needle = "pending stream has been canceled" },
    // Provider-requested retry-delay cap failures flow through the outer policy.
    .{ .needle = "retry delay" },
    // Explicit retry guidance.
    .{ .needle = "you can retry your request" },
    .{ .needle = "try your request again" },
    .{ .needle = "please retry your request" },
    .{ .needle = "repeat the request later" },
    // gRPC providers.
    .{ .needle = "resourceexhausted" },
    // ChatGPT sharing: usage / user data temporarily unavailable.
    .{ .needle = "subscription_sharing_usage_unavailable" },
    .{ .needle = "subscription_sharing_user_unavailable" },
};

fn isAlnum(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
}

/// Case-insensitive search for `p.needle` in `lower` (which the caller has
/// already lowercased), honouring the word-boundary flag.
fn matches(lower: []const u8, p: Pat) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, lower, from, p.needle)) |i| {
        if (!p.word) return true;
        const before_ok = i == 0 or !isAlnum(lower[i - 1]);
        const end = i + p.needle.len;
        const after_ok = end >= lower.len or !isAlnum(lower[end]);
        if (before_ok and after_ok) return true;
        from = i + 1;
    }
    return false;
}

/// Classify a provider error. `text` is what the user would see: the HTTP
/// status line + body ("<status>: <body>" / "HTTP <status>") or the transport
/// reason ("stream stalled: no data for 5s"). Order is pi's: a non-retryable
/// match wins even if a retryable pattern also matches ("429 … quota
/// exceeded" fails).
pub fn classify(text: []const u8) Verdict {
    // Lowercase into a stack buffer; errors longer than this are matched on
    // their prefix (bodies are truncated to 2 KB before reaching here).
    var buf: [4096]u8 = undefined;
    const n = @min(text.len, buf.len);
    for (text[0..n], 0..) |c, i| {
        buf[i] = if (c >= 'A' and c <= 'Z') 'a' + (c - 'A') else c;
    }
    const lower = buf[0..n];
    for (non_retryable) |p| {
        if (matches(lower, p)) return .fail;
    }
    for (retryable) |p| {
        if (matches(lower, p)) return .retry;
    }
    return .fail;
}

/// Convenience: is this error text worth another attempt?
pub fn isRetryable(text: []const u8) bool {
    return classify(text) == .retry;
}

/// The old sse.isQuotaExhausted contract, now a pure subset of classify:
/// true only for the NON_RETRYABLE (quota / billing / plan) family.
pub fn isQuotaExhausted(text: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const n = @min(text.len, buf.len);
    for (text[0..n], 0..) |c, i| {
        buf[i] = if (c >= 'A' and c <= 'Z') 'a' + (c - 'A') else c;
    }
    const lower = buf[0..n];
    for (non_retryable) |p| {
        if (matches(lower, p)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

test "non-retryable: quota / billing / plan limits fail" {
    try std.testing.expectEqual(Verdict.fail, classify("429: {\"error\":{\"code\":\"1310\",\"message\":\"您已达到每周/每月使用上限\"}}"));
    try std.testing.expectEqual(Verdict.fail, classify("429: You have exceeded your monthly quota"));
    try std.testing.expectEqual(Verdict.fail, classify("insufficient credits, please top up"));
    try std.testing.expectEqual(Verdict.fail, classify("HTTP 429: insufficient_quota"));
    try std.testing.expectEqual(Verdict.fail, classify("{\"type\":\"error\",\"error\":{\"code\":\"1308\",\"message\":\"plan limit\"}}"));
    try std.testing.expectEqual(Verdict.fail, classify("HTTP 429: {\"code\": 1308}"));
    try std.testing.expectEqual(Verdict.fail, classify("GoUsageLimitError: upgrade to use more"));
    try std.testing.expectEqual(Verdict.fail, classify("Monthly usage limit reached"));
    try std.testing.expectEqual(Verdict.fail, classify("This model is not available on the Google AI Ultra plan"));
    try std.testing.expectEqual(Verdict.fail, classify("You've reached your monthly allowance"));
}

test "non-retryable wins over retryable when both match" {
    // 429 (retryable word) + "quota exceeded" (non-retryable) → fail.
    try std.testing.expectEqual(Verdict.fail, classify("429: quota exceeded"));
    try std.testing.expectEqual(Verdict.fail, classify("HTTP 429: billing hard limit reached"));
}

test "retryable: overload / 5xx / rate blips / network / stream drops" {
    try std.testing.expectEqual(Verdict.retry, classify("HTTP 529: overloaded_error"));
    try std.testing.expectEqual(Verdict.retry, classify("HTTP 503 Service Unavailable"));
    try std.testing.expectEqual(Verdict.retry, classify("429: rate limit exceeded, please slow down"));
    try std.testing.expectEqual(Verdict.retry, classify("Rate increased too quickly"));
    try std.testing.expectEqual(Verdict.retry, classify("HTTP 500: {\"type\":\"api_error\",\"message\":\"Unable to complete this request right now\"}"));
    try std.testing.expectEqual(Verdict.retry, classify("stream ended without a completion marker: ReadFailed"));
    try std.testing.expectEqual(Verdict.retry, classify("no response headers before the data timeout (5s)"));
    try std.testing.expectEqual(Verdict.retry, classify("stream stalled: no data for 5s (keep-alive heartbeats only)")); // timeout? no → "stalled" … see next
    try std.testing.expectEqual(Verdict.retry, classify("connection refused"));
    try std.testing.expectEqual(Verdict.retry, classify("read ECONNRESET"));
    try std.testing.expectEqual(Verdict.retry, classify("Provider returned error"));
    try std.testing.expectEqual(Verdict.retry, classify("The service is temporarily unavailable"));
}

test "word-bounded status codes: not inside ids or byte counts" {
    try std.testing.expectEqual(Verdict.retry, classify("HTTP 504 Gateway Timeout"));
    // "1429" / "5000" must NOT match the 429 / 500 words.
    try std.testing.expectEqual(Verdict.fail, classify("request id 1429 not found"));
    try std.testing.expectEqual(Verdict.fail, classify("body of 5000 bytes rejected"));
    try std.testing.expectEqual(Verdict.fail, classify("ECONNRESETX")); // underscore/suffix blocks
    try std.testing.expectEqual(Verdict.retry, classify("Error: ECONNRESET")); // colon boundary ok
}

test "unknown errors fail (pi default: no pattern → not retryable)" {
    try std.testing.expectEqual(Verdict.fail, classify("HTTP 400: invalid request"));
    try std.testing.expectEqual(Verdict.fail, classify("HTTP 401: Unauthorized"));
    try std.testing.expectEqual(Verdict.fail, classify(""));
}

test "isQuotaExhausted: only the plan/billing family, not transient 429" {
    try std.testing.expect(isQuotaExhausted("429: {\"error\":{\"code\":\"1310\",\"message\":\"您已达到每周/每月使用上限，您的限额将在 2026-11-23 16:39:42 重置。\"}}"));
    try std.testing.expect(isQuotaExhausted("429: {\"error\":{\"message\":\"You have exceeded your monthly quota\"}}"));
    try std.testing.expect(isQuotaExhausted("insufficient credits, please top up"));
    try std.testing.expect(!isQuotaExhausted("429: rate limit exceeded"));
    try std.testing.expect(!isQuotaExhausted("HTTP 503 Service Unavailable"));
    try std.testing.expect(!isQuotaExhausted("no response: ReadFailed"));
}

test "case folding and long inputs" {
    try std.testing.expectEqual(Verdict.retry, classify("OVERLOADED"));
    try std.testing.expectEqual(Verdict.retry, classify("Connection REFUSED"));
    var long: [6000]u8 = undefined;
    @memset(&long, 'x');
    // Pattern beyond the 4 KB window is not seen — acceptable: bodies are
    // truncated before classification; the call must not crash.
    try std.testing.expectEqual(Verdict.fail, classify(&long));
}


test "sse.isQuotaExhausted legacy cases all hold" {
    try std.testing.expect(isQuotaExhausted("429: 配额已用完，请充值"));
    try std.testing.expect(isQuotaExhausted("QUOTA EXHAUSTED FOR THIS SUBSCRIPTION PERIOD"));
    try std.testing.expect(!isQuotaExhausted("429: {\"error\":{\"message\":\"Rate limit exceeded, retry after 5s\"}}"));
    try std.testing.expect(!isQuotaExhausted("502: Bad Gateway"));
    try std.testing.expect(!isQuotaExhausted(""));
    // And these transient ones classify as RETRY (not fail):
    try std.testing.expectEqual(Verdict.retry, classify("429: {\"error\":{\"message\":\"Rate limit exceeded, retry after 5s\"}}"));
    try std.testing.expectEqual(Verdict.retry, classify("502: Bad Gateway"));
}
