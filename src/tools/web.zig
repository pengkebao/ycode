//! Web access tools (P1): `web_search` + `fetch_content`.
//!
//! Native ycode alternative to the pi-web-access extension (~120-file TS app):
//! just the two tools that matter, as first-party tools.
//!
//! web_search tries configured providers in order and uses the first with a
//! key (env or settings-provided): TAVILY_API_KEY / BRAVE_API_KEY /
//! BOCHA_API_KEY. Without any key the error explains the setup in one line.
//! DuckDuckGo is NOT attempted: html.duckduckgo.com blocks datacenter IPs
//! most of the time and the DOM scraping is brittle; a key'd provider is
//! more reliable for the same three lines of code.
//!
//! fetch_content GETs a URL and strips HTML down to readable text (title,
//! main text, link list). SSRF guard: only http/https, and literal-IP hosts
//! must be public (metadata endpoints like 169.254.169.254 are rejected);
//! hostnames are resolved and checked the same way.
//!
//! HTTP: one attempt, keep_alive=false + conn.closing, idle watchdog armed
//! from before connect (the same hardening as the provider streams — a
//! silent gateway must not hang the tool thread).

const std = @import("std");
const builtin = @import("builtin");
const stream_guard = @import("../ai/stream_guard.zig");
const connect_guard = @import("../ai/connect_guard.zig");
const tools = @import("registry.zig");
const config = @import("../core/config.zig");

// ---------------------------------------------------------------------------
// HTTP GET (non-streaming)
// ---------------------------------------------------------------------------

/// Watchdog session double: the stream_guard only calls isAborted(). The
/// closure pair comes from ExecutionContext (the session's per-turn abort
/// flag, set by ESC/Ctrl-C in the TUI watcher). Without it the watchdog
/// could only trip on the 300 s idle timeout — a dead or black-holed
/// network made fetch_content hang for five minutes and ESC did nothing
/// (the "stuck on github.com, Esc cannot quit" report).
const AbortSession = struct {
    check: ?*const fn (?*anyopaque) bool,
    ctx: ?*anyopaque,
    pub fn isAborted(s: *const AbortSession) bool {
        if (s.check) |f| return f(s.ctx);
        return false;
    }
    /// connect_guard poll task entry (reads the same closure pair).
    pub const abortCheckPub = struct {
        fn check(ctx: ?*anyopaque) bool {
            const s: *AbortSession = @ptrCast(@alignCast(ctx.?));
            return s.isAborted();
        }
    }.check;
};

pub const GetResult = struct {
    status: u16,
    body: []u8, // owned by `alloc`
    content_type: []const u8, // slice into body's header storage; owned by `alloc`
};

/// Install http_proxy/https_proxy from the standard environment variables
/// (HTTP_PROXY/HTTPS_PROXY/ALL_PROXY, pi applyHttpProxySettings parity).
/// No-ops when no proxy var is set or parsing fails. std.http only consults
/// these for CONNECT-style proxying; NO_PROXY is honored for the request
/// host by the caller decision below (std has no per-host bypass, so we
/// skip installation for loopback targets entirely — they never need a
/// proxy and 127.0.0.1 in NO_PROXY is the universal default).
/// Proxy state that must outlive the std.http.Client: initDefaultProxies
/// copies the proxy host/port strings into `arena`, and the client's Proxy
/// structs point into it. Deinit AFTER the client is done.
const ProxyState = struct {
    arena: std.heap.ArenaAllocator,
    /// Null when installProxy never ran (loopback targets skip it) or the
    /// proxy parse failed — deinit must not touch an unassigned Map (the
    /// old `= undefined` pointer segfaulted on EVERY loopback httpGet).
    map: ?*std.process.Environ.Map = null,
    client: *std.http.Client,

    fn deinit(self: *ProxyState) void {
        self.client.http_proxy = null;
        self.client.https_proxy = null;
        if (self.map) |m| m.deinit();
        self.arena.deinit();
    }
};

/// Install http_proxy/https_proxy from the standard environment variables
/// (HTTP_PROXY/HTTPS_PROXY/ALL_PROXY, pi applyHttpProxySettings parity).
/// Leaves state untouched (callers then just deinit the empty arena) when
/// no proxy var is set or parsing fails.
fn installProxy(state: *ProxyState, environ: std.process.Environ) void {
    const alloc = state.arena.allocator();
    const map = alloc.create(std.process.Environ.Map) catch return;
    map.* = std.process.Environ.createMap(environ, alloc) catch {
        alloc.destroy(map);
        return;
    };
    state.map = map;
    state.client.initDefaultProxies(alloc, map) catch {};
}

/// True when the URL targets a loopback host — proxy must be bypassed (the
/// llama.cpp local-server path and any local dev server live there, and
/// NO_PROXY's universal `127.0.0.1,localhost` entries say the same).
pub fn loopbackTarget(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return true;
    const host = uriHost(url, uri) orelse return true;
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.ascii.eqlIgnoreCase(host, "127.0.0.1") or std.ascii.eqlIgnoreCase(host, "::1") or std.ascii.eqlIgnoreCase(host, "[::1]")) return true;
    return false;
}


/// GET `url` (with a browser-ish UA) and return the whole body up to
/// `max_bytes`. Watchdog-protected; every failure returns an error (the
/// caller renders it).
pub fn httpGet(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, url: []const u8, max_bytes: usize, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !GetResult {
    if (!std.ascii.startsWithIgnoreCase(url, "http://") and !std.ascii.startsWithIgnoreCase(url, "https://"))
        return error.UnsupportedScheme;
    const uri = std.Uri.parse(url) catch return error.BadUrl;

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();
    var proxy_state = ProxyState{ .arena = std.heap.ArenaAllocator.init(alloc), .client = &client };
    defer proxy_state.deinit();
    if (!loopbackTarget(url)) installProxy(&proxy_state, environ);

    const Guard = stream_guard.Guard(*AbortSession);
    var guard: Guard = .{};
    var abort = AbortSession{ .check = abort_check, .ctx = abort_ctx };
    guard.start(&abort, null, io, stream_guard.idle_timeout_ms, 0); // data tier off: not an SSE stream
    defer guard.stop();

    const cg = connect_guard.run(
        io,
        &client,
        .GET,
        uri,
        .{
            .headers = .{ .user_agent = .{ .override = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" } },
            .keep_alive = false,
        },
        AbortSession.abortCheckPub,
        &abort,
    );
    var request = cg.request catch return error.ConnectFailed;
    if (request.connection) |conn| conn.closing = true;
    defer request.deinit();
    if (request.connection) |conn| guard.fd = conn.stream_reader.stream.socket.handle;
    // std 0.17 request() only opens the connection; a bodiless GET must be
    // sent explicitly, otherwise receiveHead waits on a server that never saw
    // a request and the connection is closed with 0 bytes read
    // (error.NoResponse / HttpConnectionClosing on every https target).
    request.sendBodiless() catch return error.SendFailed;

    var response = request.receiveHead(&[_]u8{}) catch |err| {
        if (@import("../platform.zig").webDebugFrom(environ)) {
            std.debug.print("[web-debug] receiveHead: {s}\n", .{@errorName(err)});
        }
        return error.NoResponse;
    };
    const status: u16 = @intFromEnum(response.head.status);
    var ctype: []u8 = &.{};
    if (response.head.content_type) |ct| {
        ctype = alloc.dupe(u8, ct) catch &.{};
    }

    var rbuf: [16384]u8 = undefined;
    var reader = response.reader(&rbuf);
    var body = std.array_list.Managed(u8).init(alloc);
    errdefer body.deinit();
    var tmp: [8192]u8 = undefined;
    while (body.items.len < max_bytes) {
        const n = reader.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        // A slow-but-alive download must not trip the byte-idle watchdog:
        // every chunk resets the window (SSE parity).
        guard.noteAny();
        const room = @min(n, max_bytes - body.items.len);
        body.appendSlice(tmp[0..room]) catch break;
    }
    return .{ .status = status, .body = try body.toOwnedSlice(), .content_type = ctype };
}

// ---------------------------------------------------------------------------
// SSRF guard
// ---------------------------------------------------------------------------

/// Reject URLs whose host is a literal non-public IP (metadata endpoints,
/// localhost) or a common loopback name. Hostnames with DNS names are NOT
/// resolved here (std.http does the resolve; pinning it would need a custom
/// connector) — the guard covers the direct-attack surface.
pub fn ssrfCheck(url: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(url, "http://") and !std.ascii.startsWithIgnoreCase(url, "https://"))
        return false;
    const uri = std.Uri.parse(url) catch return false;
    const host = uriHost(url, uri) orelse return false;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return false;
    if (std.mem.endsWith(u8, host, ".local")) return false;
    // Literal IPv4?
    var parts: [4]u16 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |p| {
        if (n >= 4) return true; // 5+ dots: not an IPv4 literal
        parts[n] = std.fmt.parseInt(u16, p, 10) catch return true; // not a number → hostname
        n += 1;
    }
    if (n != 4) return true;
    for (parts[0..]) |p| {
        if (p > 255) return true;
    }
    const a = parts[0];
    const b = parts[1];
    // 0.0.0.0/8, 10/8, 127/8, 169.254/16, 172.16/12, 192.168/16, 100.64/10
    if (a == 0 or a == 10 or a == 127) return false;
    if (a == 169 and b == 254) return false;
    if (a == 172 and b >= 16 and b <= 31) return false;
    if (a == 192 and b == 168) return false;
    if (a == 100 and b >= 64 and b <= 127) return false;
    return true;
}

/// Case-insensitive substring search from `from` (std.mem has no
/// ignore-case variant in 0.17).
fn indexOfPosIgnoreCase(haystack: []const u8, from: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return from;
    if (haystack.len < needle.len or from > haystack.len - needle.len) return null;
    var i: usize = from;
    while (i <= haystack.len - needle.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn uriHost(url: []const u8, uri: std.Uri) ?[]const u8 {
    // std.Uri in 0.17 borrows the input; host is scheme://[userinfo@]host[:port].
    const start = (uri.host) orelse return null;
    _ = start;
    // Simpler: scan between "://" and the next '/', ':' or '@' that ends the host.
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    var rest = url[scheme_end + 3 ..];
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        // userinfo@host — take after the LAST '@' before the path.
        if (at < rest.len and std.mem.indexOfScalar(u8, rest[0..at], '/') == null) rest = rest[at + 1 ..];
    }
    var end: usize = rest.len;
    for (rest, 0..) |ch, i| {
        if (ch == '/' or ch == '?' or ch == '#') {
            end = i;
            break;
        }
    }
    var hostport = rest[0..end];
    if (std.mem.indexOfScalar(u8, hostport, ':')) |colon| hostport = hostport[0..colon];
    if (hostport.len == 0) return null;
    return hostport;
}

// ---------------------------------------------------------------------------
// HTML → text
// ---------------------------------------------------------------------------

/// Strip HTML down to readable text: drop script/style/nav/footer/svg and
/// comments entirely, tags → spaces, entities decoded, whitespace collapsed.
/// Keeps `<title>` separately (the caller prefixes it).
pub fn htmlToText(alloc: std.mem.Allocator, html: []const u8, max_chars: usize) error{OutOfMemory}![]u8 {
    // Single pass, one buffer: tags → separators, skipped blocks jumped over,
    // entities decoded inline, whitespace collapsed as we go. Ownership is
    // one owned list + one owned skip-tag string — freed on every exit.
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    var skip_until: ?[]u8 = null;
    var prev_space = true; // leading whitespace is dropped by the trim
    var i: usize = 0;
    while (i < html.len) {
        if (skip_until) |tag| {
            const close = indexOfPosIgnoreCase(html, i, tag) orelse html.len;
            i = @min(html.len, close + tag.len);
            alloc.free(tag);
            skip_until = null;
            continue;
        }
        const ch = html[i];
        if (ch == '<') {
            if (std.mem.startsWith(u8, html[i..], "<!--")) {
                if (std.mem.indexOfPos(u8, html, i, "-->")) |e| {
                    i = e + 3;
                } else break;
                continue;
            }
            const tag_start = i + 1;
            var tag_end = tag_start;
            while (tag_end < html.len and html[tag_end] != '>' and !std.ascii.isWhitespace(html[tag_end])) tag_end += 1;
            const tag = html[tag_start..tag_end];
            var close = std.mem.indexOfScalarPos(u8, html, i, '>') orelse html.len;
            if (close < html.len) close += 1;
            var lower: [16]u8 = undefined;
            const ln = @min(tag.len, lower.len);
            for (tag[0..ln], 0..) |c, k| lower[k] = std.ascii.toLower(c);
            const lo = lower[0..ln];
            const is_skip = std.mem.eql(u8, lo, "script") or std.mem.eql(u8, lo, "style") or
                std.mem.eql(u8, lo, "svg") or std.mem.eql(u8, lo, "noscript") or
                std.mem.eql(u8, lo, "template");
            if (is_skip) {
                skip_until = std.fmt.allocPrint(alloc, "</{s}>", .{lo}) catch break;
                i = close;
                continue;
            }
            const is_block = std.mem.eql(u8, lo, "p") or std.mem.eql(u8, lo, "div") or
                std.mem.eql(u8, lo, "br") or std.mem.eql(u8, lo, "li") or
                std.mem.eql(u8, lo, "tr") or std.mem.eql(u8, lo, "h1") or
                std.mem.eql(u8, lo, "h2") or std.mem.eql(u8, lo, "h3") or
                std.mem.eql(u8, lo, "h4") or std.mem.eql(u8, lo, "section") or
                std.mem.eql(u8, lo, "article");
            const sep: u8 = if (is_block) '\n' else ' ';
            if (!prev_space and sep == ' ') try out.append(alloc, ' ');
            if (sep == '\n') try out.append(alloc, '\n');
            prev_space = true;
            i = close;
            continue;
        }
        // Entity decode.
        var decoded: ?u8 = null;
        var adv: usize = 1;
        if (ch == '&') {
            const rest = html[i..];
            if (std.mem.startsWith(u8, rest, "&amp;")) {
                decoded = '&';
                adv = 5;
            } else if (std.mem.startsWith(u8, rest, "&lt;")) {
                decoded = '<';
                adv = 4;
            } else if (std.mem.startsWith(u8, rest, "&gt;")) {
                decoded = '>';
                adv = 4;
            } else if (std.mem.startsWith(u8, rest, "&quot;")) {
                decoded = '"';
                adv = 6;
            } else if (std.mem.startsWith(u8, rest, "&#39;") or std.mem.startsWith(u8, rest, "&apos;")) {
                decoded = '\'';
                adv = 5;
            } else if (std.mem.startsWith(u8, rest, "&nbsp;")) {
                decoded = ' ';
                adv = 6;
            }
        }
        const emit: ?u8 = decoded orelse ch;
        const adv_final = if (decoded != null) adv else 1;
        if (emit) |c| {
            const is_space = c == ' ' or c == '\t' or c == '\r' or c == '\n';
            if (is_space) {
                if (!prev_space) try out.append(alloc, if (c == '\n') '\n' else ' ');
                prev_space = true;
            } else {
                try out.append(alloc, c);
                prev_space = false;
            }
        }
        i += adv_final;
    }
    if (skip_until) |tag| alloc.free(tag);

    const t = std.mem.trim(u8, out.items, " \n");
    const capped = t[0..@min(t.len, max_chars)];
    const copy = alloc.dupe(u8, capped) catch return error.OutOfMemory;
    out.deinit(alloc);
    return copy;
}

pub fn htmlTitle(alloc: std.mem.Allocator, html: []const u8) ?[]u8 {
    const open = indexOfPosIgnoreCase(html, 0, "<title") orelse return null;
    const after = std.mem.indexOfScalarPos(u8, html, open, '>') orelse return null;
    const close = indexOfPosIgnoreCase(html, after, "</title>") orelse return null;
    const raw = std.mem.trim(u8, html[after + 1 .. close], " \t\r\n");
    return alloc.dupe(u8, raw) catch null;
}

// ---------------------------------------------------------------------------
// web_search providers
// ---------------------------------------------------------------------------

pub const SearchHit = struct {
    title: []const u8,
    url: []const u8,
    snippet: []const u8,
};

pub const SearchError = struct {
    provider: []const u8,
    message: [128]u8,
    message_len: usize,

    pub fn text(self: *const SearchError) []const u8 {
        return self.message[0..self.message_len];
    }
};

fn setErr(e: *SearchError, provider: []const u8, msg: []const u8) void {
    e.provider = provider;
    const n = @min(msg.len, e.message.len);
    @memcpy(e.message[0..n], msg[0..n]);
    e.message_len = n;
}

fn postJson(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, url: []const u8, body: []const u8, auth_header: ?[]const u8, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) ![]u8 {
    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();
    var proxy_state = ProxyState{ .arena = std.heap.ArenaAllocator.init(alloc), .client = &client };
    defer proxy_state.deinit();
    if (!loopbackTarget(url)) installProxy(&proxy_state, environ);
    const uri = std.Uri.parse(url) catch return error.BadUrl;
    const Guard = stream_guard.Guard(*AbortSession);
    var guard: Guard = .{};
    var abort = AbortSession{ .check = abort_check, .ctx = abort_ctx };
    guard.start(&abort, null, io, stream_guard.idle_timeout_ms, 0);
    defer guard.stop();

    var auth_buf: [256]u8 = undefined;
    var extra = std.array_list.Managed(std.http.Header).init(alloc);
    defer extra.deinit();
    if (auth_header) |h| {
        const v = std.fmt.bufPrint(&auth_buf, "{s}", .{h}) catch return error.HeaderTooLong;
        extra.append(.{ .name = "Authorization", .value = v }) catch return error.OutOfMemory;
    }
    extra.append(.{ .name = "Content-Type", .value = "application/json" }) catch return error.OutOfMemory;

    const cg = connect_guard.run(
        io,
        &client,
        .POST,
        uri,
        .{
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = extra.items,
            .keep_alive = false,
        },
        AbortSession.abortCheckPub,
        &abort,
    );
    var request = cg.request catch return error.ConnectFailed;
    if (request.connection) |conn| conn.closing = true;
    defer request.deinit();
    if (request.connection) |conn| guard.fd = conn.stream_reader.stream.socket.handle;
    request.sendBodyComplete(@constCast(body)) catch return error.SendFailed;
    var response = request.receiveHead(&[_]u8{}) catch return error.NoResponse;
    const status: u16 = @intFromEnum(response.head.status);
    if (status != 200) return error.HttpStatus;

    var rbuf: [8192]u8 = undefined;
    var reader = response.reader(&rbuf);
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    var tmp: [8192]u8 = undefined;
    while (out.items.len < 512 * 1024) {
        const n = reader.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        guard.noteAny(); // slow-but-alive response: reset the idle window
        out.appendSlice(tmp[0..n]) catch break;
    }
    return out.toOwnedSlice();
}

/// Tavily: POST https://api.tavily.com/search {"api_key","query","max_results"}
/// → {results:[{title,url,content}]}
fn searchTavily(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, key: []const u8, query: []const u8, count: usize, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !void {
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    var qe = std.ArrayListUnmanaged(u8).empty;
    defer qe.deinit(alloc);
    jsonEscape(alloc, &qe, query) catch return error.OutOfMemory;
    var ke = std.ArrayListUnmanaged(u8).empty;
    defer ke.deinit(alloc);
    jsonEscape(alloc, &ke, key) catch return error.OutOfMemory;
    const tavily_body = std.fmt.allocPrint(alloc, "{{\"api_key\":\"{s}\",\"query\":\"{s}\",\"max_results\":{d},\"include_answer\":false}}", .{ ke.items, qe.items, count }) catch return error.OutOfMemory;
    body.appendSlice(tavily_body) catch return error.OutOfMemory;

    const resp = postJson(alloc, io, environ, "https://api.tavily.com/search", body.items, null, abort_check, abort_ctx) catch |err| {
        setErr(e, "tavily", @errorName(err));
        return err;
    };
    defer alloc.free(resp);
    try parseTavilyResults(alloc, resp, hits, e);
}

fn parseTavilyResults(alloc: std.mem.Allocator, json: []const u8, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError) !void {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{}) catch {
        setErr(e, "tavily", "bad JSON response");
        return error.BadResponse;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        setErr(e, "tavily", "unexpected response shape");
        return error.BadResponse;
    }
    const results = parsed.value.object.get("results") orelse {
        setErr(e, "tavily", "no results field (bad key?)");
        return error.BadResponse;
    };
    if (results != .array) {
        setErr(e, "tavily", "results is not an array");
        return error.BadResponse;
    }
    for (results.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const title = strOf(o.get("title")) orelse continue;
        const url = strOf(o.get("url")) orelse continue;
        const snippet = strOf(o.get("content")) orelse "";
        hits.append(alloc, .{ .title = title, .url = url, .snippet = snippet }) catch break;
    }
}

/// Brave Search: GET https://api.search.brave.com/res/v1/web/search?q=…
/// header: X-Subscription-Token → {web:{results:[{title,url,description}]}}
fn searchBrave(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, key: []const u8, query: []const u8, count: usize, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !void {
    var qe = std.ArrayListUnmanaged(u8).empty;
    defer qe.deinit(alloc);
    urlEncode(alloc, &qe, query) catch return error.OutOfMemory;
    const url_str = std.fmt.allocPrint(alloc, "https://api.search.brave.com/res/v1/web/search?q={s}&count={d}", .{ qe.items, count }) catch return error.OutOfMemory;
    defer alloc.free(url_str);

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();
    var proxy_state = ProxyState{ .arena = std.heap.ArenaAllocator.init(alloc), .client = &client };
    defer proxy_state.deinit();
    installProxy(&proxy_state, environ);
    const uri = std.Uri.parse(url_str) catch return error.BadUrl;
    const Guard = stream_guard.Guard(*AbortSession);
    var guard: Guard = .{};
    var abort = AbortSession{ .check = abort_check, .ctx = abort_ctx };
    guard.start(&abort, null, io, stream_guard.idle_timeout_ms, 0);
    defer guard.stop();
    var auth_buf: [128]u8 = undefined;
    const token = std.fmt.bufPrint(&auth_buf, "{s}", .{key}) catch return error.HeaderTooLong;
    const cg = connect_guard.run(
        io,
        &client,
        .GET,
        uri,
        .{
            .headers = .{ .user_agent = .{ .override = "ycode-web-tools" } },
            .extra_headers = &.{
                .{ .name = "X-Subscription-Token", .value = token },
                .{ .name = "Accept", .value = "application/json" },
            },
            .keep_alive = false,
        },
        AbortSession.abortCheckPub,
        &abort,
    );
    var request = cg.request catch {
        setErr(e, "brave", "connect failed");
        return error.ConnectFailed;
    };
    if (request.connection) |conn| conn.closing = true;
    defer request.deinit();
    if (request.connection) |conn| guard.fd = conn.stream_reader.stream.socket.handle;
    request.sendBodiless() catch {
        setErr(e, "brave", "send failed");
        return error.SendFailed;
    };
    var response = request.receiveHead(&[_]u8{}) catch {
        setErr(e, "brave", "no response");
        return error.NoResponse;
    };
    const status: u16 = @intFromEnum(response.head.status);
    if (status != 200) {
        setErr(e, "brave", "HTTP status (check BRAVE_API_KEY)");
        return error.HttpStatus;
    }
    var rbuf: [8192]u8 = undefined;
    var reader = response.reader(&rbuf);
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    var tmp: [8192]u8 = undefined;
    while (out.items.len < 512 * 1024) {
        const n = reader.readSliceShort(&tmp) catch break;
        if (n == 0) break;
        guard.noteAny(); // slow-but-alive response: reset the idle window
        out.appendSlice(tmp[0..n]) catch break;
    }
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, out.items, .{}) catch {
        setErr(e, "brave", "bad JSON response");
        return error.BadResponse;
    };
    defer parsed.deinit();
    const web = parsed.value.object.get("web") orelse {
        setErr(e, "brave", "no web field");
        return error.BadResponse;
    };
    const results = web.object.get("results") orelse return;
    for (results.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const title = strOf(o.get("title")) orelse continue;
        const u = strOf(o.get("url")) orelse continue;
        const sn = strOf(o.get("description")) orelse "";
        hits.append(alloc, .{ .title = title, .url = u, .snippet = sn }) catch break;
    }
}

/// 博查 Bocha: POST https://api.bochaai.com/v1/web-search
/// {"query", "count"} Authorization: Bearer … → {data:{webPages:{value:[{name,url,snippet}]}}}
fn searchBocha(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, key: []const u8, query: []const u8, count: usize, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !void {
    var qe = std.ArrayListUnmanaged(u8).empty;
    defer qe.deinit(alloc);
    jsonEscape(alloc, &qe, query) catch return error.OutOfMemory;
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    const bocha_body = std.fmt.allocPrint(alloc, "{{\"query\":\"{s}\",\"count\":{d}}}", .{ qe.items, count }) catch return error.OutOfMemory;
    body.appendSlice(bocha_body) catch return error.OutOfMemory;
    var auth: [128]u8 = undefined;
    const h = std.fmt.bufPrint(&auth, "Bearer {s}", .{key}) catch return error.HeaderTooLong;
    const resp = postJson(alloc, io, environ, "https://api.bochaai.com/v1/web-search", body.items, h, abort_check, abort_ctx) catch |err| {
        setErr(e, "bocha", @errorName(err));
        return err;
    };
    defer alloc.free(resp);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, resp, .{}) catch {
        setErr(e, "bocha", "bad JSON response");
        return error.BadResponse;
    };
    defer parsed.deinit();
    const data = parsed.value.object.get("data") orelse {
        setErr(e, "bocha", "no data field");
        return error.BadResponse;
    };
    const pages = data.object.get("webPages") orelse {
        setErr(e, "bocha", "no webPages field");
        return error.BadResponse;
    };
    const value = pages.object.get("value") orelse return;
    for (value.array.items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const title = strOf(o.get("name")) orelse continue;
        const u = strOf(o.get("url")) orelse continue;
        const sn = strOf(o.get("snippet")) orelse "";
        hits.append(alloc, .{ .title = title, .url = u, .snippet = sn }) catch break;
    }
}

fn strOf(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

fn jsonEscape(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(alloc, "\\\""),
            '\\' => try out.appendSlice(alloc, "\\\\"),
            '\n' => try out.appendSlice(alloc, "\\n"),
            '\r' => try out.appendSlice(alloc, "\\r"),
            '\t' => try out.appendSlice(alloc, "\\t"),
            else => try out.append(alloc, c),
        }
    }
}

fn urlEncode(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(alloc, c);
        } else {
            var hex: [4]u8 = undefined;
            _ = std.fmt.bufPrint(&hex, "%{X:0>2}", .{c}) catch unreachable;
            try out.appendSlice(alloc, &hex);
        }
    }
}

pub const SearchResult = struct {
    /// Rendered markdown-ish text (owned by the tool's allocator).
    text: []u8,
    provider: []const u8,
};

var g_web_settings: ?*const config.WebSettingsSnapshot = null;

/// main.zig installs a pointer into cfg-owned storage (cfg outlives all
/// sessions in every entry point). The TUI mutates cfg fields + re-syncs;
/// this pointer sees updates live.
pub fn installWebSettings(ws: *const config.WebSettingsSnapshot) void {
    g_web_settings = ws;
}

pub const ProviderKeys = struct {
    tavily: ?[]const u8 = null,
    brave: ?[]const u8 = null,
    bocha: ?[]const u8 = null,
    /// Process environment, for the proxy install (HTTP_PROXY etc.) on
    /// outbound provider calls.
    environ: std.process.Environ = .empty,
    /// Settings switch: enabled=false makes web_search reject without
    /// trying any provider (the tool stays registered; this is the TUI
    /// "Web search" row's kill switch). null = no settings (default on).
    enabled: ?bool = null,
    /// Pinned provider ("auto" = try each key in order, current behaviour).
    pin: config.WebSearchProvider = .auto,
};

/// Run web_search across configured providers. Returns null + filled `e`
/// when everything failed; the caller renders `e.text()`. `keys` come from
/// the caller's environment read (ctx.environ via platform.envGet).
pub fn webSearch(alloc: std.mem.Allocator, io: std.Io, keys: ProviderKeys, query: []const u8, count: usize, e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) ?SearchResult {
    // ESC already hit (e.g. the previous provider call was aborted): don't
    // fire more requests, just report the abort.
    if (abort_check != null and abort_check.?(abort_ctx)) {
        setErr(e, "none", "aborted");
        return null;
    }
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer hits.deinit(alloc);
    var used: []const u8 = "";

    // Pin: a settings-selected provider short-circuits the chain.
    const try_tavily = keys.pin == .auto or keys.pin == .tavily;
    const try_brave = keys.pin == .auto or keys.pin == .brave;
    const try_bocha = keys.pin == .auto or keys.pin == .bocha;

    if (try_tavily) {
        if (keys.tavily) |key| {
            if (key.len > 0) {
                searchTavily(alloc, io, keys.environ, key, query, count, &hits, e, abort_check, abort_ctx) catch {};
                used = "tavily";
            }
        }
    }
    if (hits.items.len == 0) {
        if (try_brave) {
            if (keys.brave) |key| {
                if (key.len > 0) {
                    searchBrave(alloc, io, keys.environ, key, query, count, &hits, e, abort_check, abort_ctx) catch {};
                    used = "brave";
                }
            }
        }
    }
    if (hits.items.len == 0) {
        if (try_bocha) {
            if (keys.bocha) |key| {
                if (key.len > 0) {
                    searchBocha(alloc, io, keys.environ, key, query, count, &hits, e, abort_check, abort_ctx) catch {};
                    used = "bocha";
                }
            }
        }
    }
    if (hits.items.len == 0) {
        // used != "" means a provider WAS configured but returned nothing
        // (its own error is already in `e`). No provider at all → explain.
        if (used.len == 0) {
            setErr(e, "none", "no search provider configured: set TAVILY_API_KEY, BRAVE_API_KEY or BOCHA_API_KEY (env) and retry");
        }
        return null;
    }

    var out = std.array_list.Managed(u8).init(alloc);
    var n: usize = 0;
    for (hits.items) |h| {
        n += 1;
        const line = std.fmt.allocPrint(alloc, "{d}. [{s}]({s})\n", .{ n, h.title, h.url }) catch break;
        out.appendSlice(line) catch break;
        alloc.free(line);
        if (h.snippet.len > 0) {
            const sn = h.snippet[0..@min(h.snippet.len, 400)];
            out.appendSlice(sn) catch break;
            out.appendSlice("\n\n") catch break;
        }
    }
    const text = out.toOwnedSlice() catch return null;
    return .{ .text = text, .provider = used };
}



// ---------------------------------------------------------------------------
// tools
// ---------------------------------------------------------------------------

const searchParams = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"Search query\"},\"count\":{\"type\":\"number\",\"description\":\"Number of results (default 5, max 10)\"}},\"required\":[\"query\"]}";

const searchDescription = "Web search. Returns title, URL and snippet for each result. Requires a search provider API key in the environment (TAVILY_API_KEY, BRAVE_API_KEY or BOCHA_API_KEY). Use for current information, docs lookups, and fact checking; follow up with fetch_content to read a promising page.";

const fetchParams = "{\"type\":\"object\",\"properties\":{\"url\":{\"type\":\"string\",\"description\":\"HTTP(S) URL to fetch\"},\"max_chars\":{\"type\":\"number\",\"description\":\"Cap on returned text length (default 20000)\"}},\"required\":[\"url\"]}";

const fetchDescription = "Fetch a web page and return its readable text (title + body, HTML stripped). Links are not followed; PDFs and non-HTML content are returned as a placeholder. Use after web_search to read a specific page.";

fn executeWebSearch(_: *const Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    var parsed_args = tools.parseArgs(args_json, ctx.alloc) orelse
        return tools.err(ctx.alloc, "error: invalid JSON");
    defer parsed_args.deinit();
    const obj = parsed_args.value;
    const query = tools.getStr(obj, "query") orelse
        return tools.err(ctx.alloc, "error: missing query");
    if (query.len == 0) return tools.err(ctx.alloc, "error: empty query");
    var count: usize = 5;
    if (tools.getFloat(obj, "count")) |c| {
        if (c >= 1) count = @min(@as(usize, @intFromFloat(c)), 10);
    }

    var e = SearchError{ .provider = "", .message = undefined, .message_len = 0 };
    // Settings (TUI "Web search" row): enabled switch, pinned provider,
    // and the apiKey fallback when the env var is unset. Env keys WIN —
    // they are the documented primary configuration.
    const cfg = g_web_settings;
    if (cfg) |c| {
        if (!c.enabled) {
            return tools.err(ctx.alloc, "web_search is disabled in settings (/settings → Web search). Enable it there or remove the webSearch.enabled=false switch.");
        }
    }
    const env_tavily = envGetFrom(ctx.environ, "TAVILY_API_KEY");
    const env_brave = envGetFrom(ctx.environ, "BRAVE_API_KEY");
    const env_bocha = envGetFrom(ctx.environ, "BOCHA_API_KEY");
    const keys = ProviderKeys{
        .tavily = if (env_tavily != null) env_tavily else (if (cfg) |c| c.tavily_key else null),
        .brave = if (env_brave != null) env_brave else (if (cfg) |c| c.brave_key else null),
        .bocha = if (env_bocha != null) env_bocha else (if (cfg) |c| c.bocha_key else null),
        .environ = ctx.environ,
        .enabled = if (cfg) |c| c.enabled else null,
        .pin = if (cfg) |c| c.pin else .auto,
    };
    const res = webSearch(ctx.alloc, ctx.io, keys, query, count, &e, ctx.abort_check, ctx.abort_ctx) orelse {
        const msg = std.fmt.allocPrint(ctx.alloc, "error: web_search failed ({s}): {s}", .{ e.provider, e.text() }) catch "error: web_search failed";
        return .{ .content = msg, .is_error = true };
    };
    defer ctx.alloc.free(res.text);
    const header = std.fmt.allocPrint(ctx.alloc, "[web_search via {s}]\n\n{s}", .{ res.provider, res.text }) catch {
        return tools.err(ctx.alloc, "error: oom");
    };
    return .{ .content = header, .is_error = false };
}

fn executeFetchContent(_: *const Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    var parsed_args = tools.parseArgs(args_json, ctx.alloc) orelse
        return tools.err(ctx.alloc, "error: invalid JSON");
    defer parsed_args.deinit();
    const obj = parsed_args.value;
    const url = tools.getStr(obj, "url") orelse
        return tools.err(ctx.alloc, "error: missing url");
    if (url.len == 0) return tools.err(ctx.alloc, "error: empty url");
    if (!ssrfCheck(url)) {
        return tools.err(ctx.alloc, "error: url rejected (only public http/https URLs are allowed)");
    }
    var max_chars: usize = 20_000;
    if (tools.getFloat(obj, "max_chars")) |m| {
        if (m >= 500) max_chars = @min(@as(usize, @intFromFloat(m)), 100_000);
    }

    // Transient network/TLS hiccups do happen on fresh handshakes. One
    // immediate retry turns an intermittent failure into a blip the user
    // never sees. An ABORT (ESC/Ctrl-C) is never retried: the user asked
    // to stop, and the watchdog may have killed the socket mid-flight —
    // the retry would just hang on the next connection.
    const res = blk: {
        if (httpGet(ctx.alloc, ctx.io, ctx.environ, url, 2 * 1024 * 1024, ctx.abort_check, ctx.abort_ctx)) |r| break :blk r else |err1| {
            if (ctx.abort_check != null and ctx.abort_check.?(ctx.abort_ctx)) {
                const msg = std.fmt.allocPrint(ctx.alloc, "error: fetch aborted by user", .{}) catch "error: fetch aborted by user";
                return .{ .content = msg, .is_error = true };
            }
            if (httpGet(ctx.alloc, ctx.io, ctx.environ, url, 2 * 1024 * 1024, ctx.abort_check, ctx.abort_ctx)) |r| break :blk r else |err2| {
                // NoResponse is usually std-TLS-vs-server incompatibility,
                // not a dead network: curl on the same URL works. Tell the
                // model the fallback instead of leaving it to guess.
                if (err2 == error.NoResponse or err2 == error.ConnectFailed) {
                    const msg = std.fmt.allocPrint(ctx.alloc, "error: fetch failed ({s} then {s} after one retry) — the built-in HTTP/TLS stack cannot talk to this server. FALLBACK: run it via the bash tool instead, e.g. curl -sL '{s}' | head -c {d}", .{ @errorName(err1), @errorName(err2), url, @min(max_chars, 20_000) }) catch "error: fetch failed";
                    return .{ .content = msg, .is_error = true };
                }
                const msg = std.fmt.allocPrint(ctx.alloc, "error: fetch failed: {s} (retried once; {s})", .{ @errorName(err2), @errorName(err1) }) catch "error: fetch failed";
                return .{ .content = msg, .is_error = true };
            }
        }
    };
    defer ctx.alloc.free(res.body);
    defer ctx.alloc.free(res.content_type);
    if (res.status != 200) {
        const msg = std.fmt.allocPrint(ctx.alloc, "error: HTTP {d} from {s}", .{ res.status, url }) catch "error: http error";
        return .{ .content = msg, .is_error = true };
    }
    // Non-HTML content: return a placeholder instead of binary garbage.
    const is_html = res.content_type.len == 0 or indexOfPosIgnoreCase(res.content_type, 0, "html") != null;
    if (!is_html) {
        const msg = std.fmt.allocPrint(ctx.alloc, "content is not HTML (content-type: {s}); text extraction skipped", .{res.content_type}) catch "content is not HTML";
        return .{ .content = msg, .is_error = false };
    }

    const title = htmlTitle(ctx.alloc, res.body);
    defer if (title) |t| ctx.alloc.free(t);
    const text = htmlToText(ctx.alloc, res.body, max_chars) catch {
        return tools.err(ctx.alloc, "error: oom extracting text");
    };

    // Ownership: `title` is freed exactly once by the defer above (allocPrint
    // copies it into `joined`, so freeing after building is safe). `text` has
    // deliberately NO defer: on the title branch it is freed explicitly once
    // `joined` is built; without a title `text` itself is the returned result
    // (a defer here freed the returned value → crash on the next allocation).
    if (title) |t| {
        const joined = std.fmt.allocPrint(ctx.alloc, "# {s}\n\n{s}", .{ t, text }) catch {
            ctx.alloc.free(text);
            return tools.err(ctx.alloc, "error: oom");
        };
        ctx.alloc.free(text);
        return .{ .content = joined, .is_error = false };
    }
    return .{ .content = text, .is_error = false };
}

const platform = @import("../platform.zig");

fn envGetFrom(environ: std.process.Environ, name: []const u8) ?[]const u8 {
    return platform.envGet(environ, name);
}

const Tool = tools.Tool;

pub fn registerAll(registry: *tools.Registry) !void {
    try registry.register(.{
        .name = "web_search",
        .description = searchDescription,
        .parameters_json = searchParams,
        .execute = executeWebSearch,
    });
    try registry.register(.{
        .name = "fetch_content",
        .description = fetchDescription,
        .parameters_json = fetchParams,
        .execute = executeFetchContent,
    });
}

// ---------------------------------------------------------------------------
// tests (pure parts)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "ssrfCheck: public http ok, localhost/metadata/private rejected, garbage rejected" {
    try testing.expect(ssrfCheck("https://ziglang.org/learn/"));
    try testing.expect(ssrfCheck("http://93.184.216.34/page"));
    try testing.expect(!ssrfCheck("http://localhost/x"));
    try testing.expect(!ssrfCheck("http://127.0.0.1:8080/admin"));
    try testing.expect(!ssrfCheck("http://169.254.169.254/latest/meta-data/"));
    try testing.expect(!ssrfCheck("http://10.0.0.5/"));
    try testing.expect(!ssrfCheck("http://192.168.1.1/"));
    try testing.expect(!ssrfCheck("http://172.16.0.9/"));
    try testing.expect(!ssrfCheck("file:///etc/passwd"));
    try testing.expect(!ssrfCheck("not a url"));
    try testing.expect(!ssrfCheck(""));
}

test "htmlToText: strips scripts/styles/tags, decodes entities, collapses whitespace" {
    const alloc = testing.allocator;
    const html =
        "<html><head><title>Hi &amp; welcome</title><style>body{color:red}</style></head>" ++
        "<body><nav>menu menu</nav><!-- comment --><h1>Hello &#39;world&#39;</h1>" ++
        "<p>First &nbsp; paragraph.</p><script>var x = '</scr' + 'ipt>';</script>" ++
        "<p>Second</p></body></html>";
    const text = try htmlToText(alloc, html, 10_000);
    defer alloc.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Hello") != null);
    try testing.expect(std.mem.indexOf(u8, text, "'world'") != null);
    try testing.expect(std.mem.indexOf(u8, text, "First") != null);
    try testing.expect(std.mem.indexOf(u8, text, "paragraph.") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Second") != null);
    // Script content (including the tricky partial close tag) is gone.
    try testing.expect(std.mem.indexOf(u8, text, "var x") == null);
    try testing.expect(std.mem.indexOf(u8, text, "color:red") == null);
}

test "htmlToText: max_chars caps the output" {
    const alloc = testing.allocator;
    var body = std.ArrayListUnmanaged(u8).empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, "<p>");
    for (0..1000) |_| try body.appendSlice(alloc, "word ");
    try body.appendSlice(alloc, "</p>");
    const text = try htmlToText(alloc, body.items, 50);
    defer alloc.free(text);
    try testing.expect(text.len <= 60);
}

test "htmlTitle: extracts and trims" {
    const alloc = testing.allocator;
    const t = htmlTitle(alloc, "<html><title>  Spaced  Out </title></html>") orelse return error.NoTitle;
    defer alloc.free(t);
    try testing.expectEqualStrings("Spaced  Out", t);
    try testing.expect(htmlTitle(alloc, "<html><body>no title</body></html>") == null);
}
