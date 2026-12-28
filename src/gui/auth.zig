//! Auth for the GUI server (spec §7): a per-process bearer token plus
//! Host / Origin checks against DNS rebinding and cross-site requests.
//!
//! Token: 16 random bytes → 32 hex, generated at startup, kept in memory
//! only. Presented as a Cookie (`ycode_token`) or `Authorization: Bearer`.
//! A first visit with `?token=` sets the cookie and 303-redirects to the
//! clean URL so the token never stays in history / Referer / logs.
//!
//! Host: must be the address we bound (127.0.0.1:<port>, localhost:<port>,
//! or the --host address / --allow-host list in remote mode).
//! Origin (remote mode only): absent (same-origin GET/EventSource often
//! omit it), or equal to the request's own scheme+host, or in --allow-origin.
//!
//! Everything here is a pure function of (request facts, Config) so the
//! decision table is unit-testable without sockets.

const std = @import("std");

pub const COOKIE_NAME = "ycode_token";

pub const Config = struct {
    token: []const u8,
    /// `host:port` strings the server answers for (what we bound + aliases).
    allowed_hosts: []const []const u8,
    /// Extra origins permitted to call the API (remote mode). Same-origin is
    /// always allowed.
    allowed_origins: []const []const u8 = &.{},
    /// Bound to a wildcard (0.0.0.0 / ::): the server is reachable under
    /// any IP or proxy name, so Host cannot be pinned. The token is still
    /// required on every request; Origin is still checked in remote mode.
    /// (DNS rebinding is defeated by the token — an attacker's page cannot
    /// read it — rather than by Host.)
    any_host: bool = false,
    /// Set when listening on a non-loopback address: Origin checks apply.
    remote: bool = false,
    /// Fallback for the cookie's `Secure` attribute when a request carries
    /// no X-Forwarded-Proto (direct TLS is not supported by the server, so
    /// in practice this is only set behind a proxy that strips the header).
    tls: bool = false,
};

pub const Decision = union(enum) {
    allow,
    /// Serve a 401 with this body.
    unauthorized,
    /// Serve a 403.
    forbidden: []const u8,
    /// Serve a 303 to `location` and set the cookie.
    redirect: []const u8,
};

pub const Request = struct {
    method: []const u8,
    /// Path only (query stripped by the caller); the full target is in
    /// `raw_target`.
    path: []const u8,
    raw_target: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    forwarded_proto: ?[]const u8 = null,
};

/// Exactly 32 lowercase hex characters — the only shape `setFixedToken`
/// accepts.
pub fn isTokenFormat(s: []const u8) bool {
    if (s.len != 32) return false;
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

pub fn generateToken(io: std.Io, buf: *[32]u8) []const u8 {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    const hex = "0123456789abcdef";
    for (raw, 0..) |b, i| {
        buf[2 * i] = hex[b >> 4];
        buf[2 * i + 1] = hex[b & 15];
    }
    return buf[0..32];
}

/// Cookie header value for the `?token=` handoff. `tls` = the request
/// arrived over HTTPS (per X-Forwarded-Proto or the config fallback) → the
/// cookie carries `Secure` so the browser never sends it over plain HTTP.
///
/// Deliberately a SESSION cookie (no Max-Age): it dies with the browser
/// session. The "token only works once" symptom this once tried to paper
/// over was actually a route-matching bug (dispatch compared the raw
/// target INCLUDING the query against route paths, so the second visit to
/// /?token=… with the cookie already set fell through to 404) — fixed in
/// dispatch, nothing to do with cookie lifetime. A session cookie keeps
/// the token out of the browser's on-disk cookie store, which matters in
/// remote/LAN mode; the 401 guidance page covers the closed-browser case
/// (open the banner URL again → 303 re-sets the cookie).
pub fn cookieHeader(cfg: Config, tls: bool, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}={s}; Path=/; HttpOnly; SameSite=Strict{s}", .{
        COOKIE_NAME,
        cfg.token,
        if (tls or cfg.tls) "; Secure" else "",
    }) catch "";
}

/// True when THIS request is HTTPS: the proxy said so, or the config
/// forces it.
pub fn requestIsTls(cfg: Config, req: Request) bool {
    return isTls(req.forwarded_proto) or cfg.tls;
}

/// Decide what to do with one request. `path_needs_auth` lets the caller
/// exempt /api/health.
pub fn decide(cfg: Config, req: Request, path_needs_auth: bool) Decision {
    // 1. Host — always checked (rebinding defense applies to every route).
    if (!hostAllowed(cfg, req.host)) return .{ .forbidden = "host" };

    if (!path_needs_auth) return .allow;

    // 2. Origin — remote mode only.
    if (cfg.remote) {
        if (req.origin) |o| {
            if (!originAllowed(cfg, req.host, o)) return .{ .forbidden = "origin" };
        }
    }

    // 3. Token via cookie or bearer.
    if (tokenMatches(cfg, req.cookie, req.authorization)) return .allow;

    // 4. `?token=` on the query string → set cookie and redirect to the
    //    clean path (only for GET navigations; an API call with a query
    //    token is just unauthorized).
    if (req.method.len > 0 and req.method[0] == 'G') {
        if (queryToken(req.raw_target)) |t| {
            if (std.mem.eql(u8, t, cfg.token)) {
                return .{ .redirect = req.path };
            }
        }
    }
    return .unauthorized;
}

fn hostAllowed(cfg: Config, host: ?[]const u8) bool {
    if (cfg.any_host) return true;
    const h = host orelse return false;
    for (cfg.allowed_hosts) |a| {
        if (std.ascii.eqlIgnoreCase(h, a)) return true;
    }
    return false;
}

fn originAllowed(cfg: Config, host: ?[]const u8, origin: []const u8) bool {
    for (cfg.allowed_origins) |a| {
        if (std.ascii.eqlIgnoreCase(origin, a)) return true;
    }
    // Same origin: http(s)://<host>
    const h = host orelse return false;
    var buf: [256]u8 = undefined;
    const http = std.fmt.bufPrint(&buf, "http://{s}", .{h}) catch return false;
    if (std.ascii.eqlIgnoreCase(origin, http)) return true;
    const https = std.fmt.bufPrint(&buf, "https://{s}", .{h}) catch return false;
    if (std.ascii.eqlIgnoreCase(origin, https)) return true;
    return false;
}

fn tokenMatches(cfg: Config, cookie: ?[]const u8, authorization: ?[]const u8) bool {
    if (cookie) |c| {
        if (cookieValue(c, COOKIE_NAME)) |v| {
            if (std.mem.eql(u8, v, cfg.token)) return true;
        }
    }
    if (authorization) |a| {
        if (std.ascii.startsWithIgnoreCase(a, "bearer ")) {
            if (std.mem.eql(u8, std.mem.trim(u8, a[7..], " "), cfg.token)) return true;
        }
    }
    return false;
}

/// `token=abc; other=1` → `abc` for name `token`. Cookie values are not
/// unescaped — the token is hex, nothing to escape.
pub fn cookieValue(header: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, header, ';');
    while (it.next()) |part| {
        const kv = std.mem.trim(u8, part, " ");
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], name)) return kv[eq + 1 ..];
    }
    return null;
}

pub fn queryToken(target: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var it = std.mem.splitScalar(u8, target[q + 1 ..], '&');
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv, "token=")) return kv[6..];
    }
    return null;
}

/// Does the connection look like HTTPS to us? Direct TLS is not supported
/// by the GUI server; a reverse proxy forwards the fact.
pub fn isTls(forwarded_proto: ?[]const u8) bool {
    const p = forwarded_proto orelse return false;
    return std.ascii.eqlIgnoreCase(p, "https");
}

// ---- tests -------------------------------------------------------------

const T = struct {
    const cfg = Config{
        .token = "0123456789abcdef0123456789abcdef",
        .allowed_hosts = &.{ "127.0.0.1:4000", "localhost:4000" },
    };
    fn req(method: []const u8, path: []const u8, host: ?[]const u8) Request {
        return .{ .method = method, .path = path, .raw_target = path, .host = host, .origin = null, .cookie = null, .authorization = null, .forwarded_proto = null };
    }
};

test "host mismatch → forbidden, even for health" {
    try std.testing.expect(decide(T.cfg, T.req("GET", "/", "evil.com:4000"), true) == .forbidden);
    try std.testing.expect(decide(T.cfg, T.req("GET", "/api/health", "evil.com:4000"), false) == .forbidden);
    try std.testing.expect(decide(T.cfg, T.req("GET", "/", null), true) == .forbidden);
}

test "health path is exempt from the token, not from Host" {
    try std.testing.expect(decide(T.cfg, T.req("GET", "/api/health", "127.0.0.1:4000"), false) == .allow);
}

test "no token → unauthorized" {
    try std.testing.expect(decide(T.cfg, T.req("GET", "/", "127.0.0.1:4000"), true) == .unauthorized);
}

test "cookie token → allow" {
    var r = T.req("GET", "/", "localhost:4000");
    r.cookie = "other=x; ycode_token=0123456789abcdef0123456789abcdef; y=1";
    try std.testing.expect(decide(T.cfg, r, true) == .allow);
}

test "bearer token → allow (case-insensitive scheme, trimmed)" {
    var r = T.req("POST", "/api/rpc", "127.0.0.1:4000");
    r.authorization = "Bearer 0123456789abcdef0123456789abcdef";
    try std.testing.expect(decide(T.cfg, r, true) == .allow);
    r.authorization = "bearer   0123456789abcdef0123456789abcdef ";
    try std.testing.expect(decide(T.cfg, r, true) == .allow);
}

test "wrong token → unauthorized" {
    var r = T.req("GET", "/", "127.0.0.1:4000");
    r.cookie = "ycode_token=ffffffffffffffffffffffffffffffff";
    try std.testing.expect(decide(T.cfg, r, true) == .unauthorized);
    r.cookie = null;
    r.authorization = "Bearer nope";
    try std.testing.expect(decide(T.cfg, r, true) == .unauthorized);
}

test "?token= on a GET → redirect to the clean path; wrong token → unauthorized" {
    var r = T.req("GET", "/", "127.0.0.1:4000");
    r.raw_target = "/?token=0123456789abcdef0123456789abcdef";
    try std.testing.expectEqualStrings("/", decide(T.cfg, r, true).redirect);
    r.raw_target = "/?token=bad";
    try std.testing.expect(decide(T.cfg, r, true) == .unauthorized);
    // POST never redirects
    r.method = "POST";
    r.raw_target = "/api/rpc?token=0123456789abcdef0123456789abcdef";
    try std.testing.expect(decide(T.cfg, r, true) == .unauthorized);
}

test "wildcard bind: any Host passes, token still required" {
    const wild = Config{ .token = T.cfg.token, .allowed_hosts = &.{}, .any_host = true, .remote = true };
    var r = T.req("GET", "/", "192.168.1.189:4000");
    try std.testing.expect(decide(wild, r, true) == .unauthorized); // Host ok, no token
    r.cookie = "ycode_token=" ++ T.cfg.token;
    try std.testing.expect(decide(wild, r, true) == .allow);
    r.host = "my-proxy.example:443";
    try std.testing.expect(decide(wild, r, true) == .allow);
}

test "remote mode: foreign Origin → forbidden; same-origin / allowed → ok" {
    const remote = Config{
        .token = T.cfg.token,
        .allowed_hosts = &.{"10.0.0.5:4000"},
        .allowed_origins = &.{"https://my-tablet.example"},
        .remote = true,
    };
    var r = T.req("GET", "/", "10.0.0.5:4000");
    r.cookie = "ycode_token=" ++ T.cfg.token;
    r.origin = "https://evil.com";
    try std.testing.expect(decide(remote, r, true) == .forbidden);
    r.origin = "http://10.0.0.5:4000";
    try std.testing.expect(decide(remote, r, true) == .allow);
    r.origin = "https://my-tablet.example";
    try std.testing.expect(decide(remote, r, true) == .allow);
    r.origin = null; // EventSource often omits it
    try std.testing.expect(decide(remote, r, true) == .allow);
}

test "local mode ignores Origin" {
    var r = T.req("GET", "/", "127.0.0.1:4000");
    r.cookie = "ycode_token=" ++ T.cfg.token;
    r.origin = "https://evil.com";
    try std.testing.expect(decide(T.cfg, r, true) == .allow);
}

test "cookie header: HttpOnly + SameSite=Strict (session cookie); Secure only on TLS" {
    var buf: [256]u8 = undefined;
    const local = cookieHeader(T.cfg, false, &buf);
    try std.testing.expectEqualStrings("ycode_token=0123456789abcdef0123456789abcdef; Path=/; HttpOnly; SameSite=Strict", local);
    var tls_cfg = T.cfg;
    tls_cfg.tls = true;
    const secure = cookieHeader(tls_cfg, false, &buf);
    try std.testing.expect(std.mem.endsWith(u8, secure, "; Secure"));
    // Per-request X-Forwarded-Proto: https → Secure even with cfg.tls = false
    var r = T.req("GET", "/", "127.0.0.1:4000");
    r.forwarded_proto = "https";
    try std.testing.expect(requestIsTls(T.cfg, r));
    try std.testing.expect(std.mem.endsWith(u8, cookieHeader(T.cfg, requestIsTls(T.cfg, r), &buf), "; Secure"));
    r.forwarded_proto = "http";
    try std.testing.expect(!requestIsTls(T.cfg, r));
}

test "generateToken: 32 hex chars, two calls differ" {
    var a: [32]u8 = undefined;
    var b: [32]u8 = undefined;
    const ta = generateToken(std.testing.io, &a);
    const tb = generateToken(std.testing.io, &b);
    try std.testing.expectEqual(@as(usize, 32), ta.len);
    for (ta) |c| try std.testing.expect(std.ascii.isHex(c));
    try std.testing.expect(!std.mem.eql(u8, ta, tb));
}

test "isTokenFormat: 32 lowercase hex only" {
    try std.testing.expect(isTokenFormat("0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!isTokenFormat("0123456789ABCDEF0123456789ABCDEF")); // uppercase
    try std.testing.expect(!isTokenFormat("0123456789abcdef0123456789abcde")); // 31
    try std.testing.expect(!isTokenFormat("0123456789abcdef0123456789abcdef00")); // 34
    try std.testing.expect(!isTokenFormat(""));
    try std.testing.expect(!isTokenFormat("z123456789abcdef0123456789abcdef"));
}

test "helpers: cookieValue / queryToken / isTls" {
    try std.testing.expectEqualStrings("abc", cookieValue("a=1; b=abc; c=2", "b").?);
    try std.testing.expect(cookieValue("a=1", "b") == null);
    try std.testing.expectEqualStrings("tok", queryToken("/x?token=tok&y=1").?);
    try std.testing.expect(queryToken("/x") == null);
    try std.testing.expect(isTls("HTTPS"));
    try std.testing.expect(!isTls("http"));
    try std.testing.expect(!isTls(null));
}
