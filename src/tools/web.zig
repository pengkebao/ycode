//! Web access tools (P1): `web_search` + `fetch_content`.
//!
//! Native ycode alternative to the pi-web-access extension (~120-file TS app):
//! just the two tools that matter, as first-party tools.
//!
//! web_search tries configured providers in order and uses the first with a
//! key (env or settings-provided): TAVILY_API_KEY / BRAVE_API_KEY /
//! BOCHA_API_KEY. When no key'd provider is configured (or one is pinned to
//! a key'd engine that returns nothing), it falls back to the KEY-FREE
//! engines — cn.bing.com ("bing") and 360 Search ("so") — so web_search
//! works out of the box with zero setup. The key'd-first order keeps the
//! cleaner JSON APIs preferred when available.
//! DuckDuckGo is NOT attempted: html.duckduckgo.com blocks datacenter IPs
//! most of the time and the DOM scraping is brittle. Baidu/Sogou were
//! tested and rejected: both 302 to a CAPTCHA page from plain HTTP clients
//! (desktop AND mobile), so HTML scraping never gets past the wall.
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
const ss = @import("../core/session_store.zig");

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
    /// Monotonic ms (session_store.monoMs) after which the request counts as
    /// aborted; 0 = no deadline. Both guards poll isAborted — connect_guard
    /// on its poll task and stream_guard's idle watchdog — so a deadline
    /// cuts the connect phase AND a stalled/Trickling body alike. This is
    /// what bounds the free-engine chain: without it each engine could sit
    /// on the full 5-minute provider idle timeout, and one `web_search` on
    /// a bad network hung the whole turn for 10+ minutes (observed).
    deadline_ms: i64 = 0,
    io: ?std.Io = null,
    pub fn isAborted(s: *const AbortSession) bool {
        if (s.check) |f| return f(s.ctx);
        return false;
    }
    /// Deadline-aware form, used by the guards: true once past the deadline.
    pub fn expired(s: *const AbortSession) bool {
        if (s.deadline_ms == 0) return false;
        const io = s.io orelse return false;
        return ss.monoMs(io) >= s.deadline_ms;
    }
    /// connect_guard poll task entry (reads the same closure pair).
    pub const abortCheckPub = struct {
        fn check(ctx: ?*anyopaque) bool {
            const s: *AbortSession = @ptrCast(@alignCast(ctx.?));
            return s.isAborted() or s.expired();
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
pub fn httpGet(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, url: []const u8, max_bytes: usize, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque, authorization: ?[]const u8) !GetResult {
    return httpGetUntil(alloc, io, environ, url, max_bytes, abort_check, abort_ctx, authorization, 0);
}

/// `httpGet` with a deadline (monotonic ms via session_store.monoMs; 0 =
/// none). Past the deadline the guards report an abort and the request
/// unwinds with error.Canceled — see AbortSession.deadline_ms.
pub fn httpGetUntil(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, url: []const u8, max_bytes: usize, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque, authorization: ?[]const u8, deadline_ms: i64) !GetResult {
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
    var abort = AbortSession{ .check = abort_check, .ctx = abort_ctx, .deadline_ms = deadline_ms, .io = io };
    // The idle watchdog itself is bounded by the deadline too: never wait
    // longer than the remaining budget on a stalled body.
    const idle: i64 = blk: {
        if (deadline_ms == 0) break :blk stream_guard.idle_timeout_ms;
        const left = deadline_ms - ss.monoMs(io);
        break :blk @max(1, @min(stream_guard.idle_timeout_ms, left));
    };
    guard.start(&abort, null, io, idle, 0); // data tier off: not an SSE stream
    defer guard.stop();

    const cg = connect_guard.run(
        io,
        &client,
        .GET,
        uri,
        .{
            .headers = .{
                .user_agent = .{ .override = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" },
                .authorization = blk: {
                    if (authorization) |a| break :blk .{ .override = a };
                    break :blk .default;
                },
            },
            .keep_alive = false,
        },
        AbortSession.abortCheckPub,
        &abort,
    );
    var request = cg.request catch return error.ConnectFailed;
    // Ask servers for uncompressed identity responses: Zig 0.17's
    // std.http.Client otherwise sends `accept-encoding: zstd, gzip, deflate`
    // while `response.reader()` returns RAW compressed bytes (Client.zig:722),
    // which used to feed raw gzip binary garbage straight into htmlToText and
    // the TUI. Allow gzip/deflate/zstd in `request.accept_encoding` ONLY so
    // that if a misbehaving server compresses anyway despite `Accept-Encoding:
    // identity`, we decompress cleanly via `response.readerDecompressing`.
    request.headers.accept_encoding = .{ .override = "identity" };
    request.accept_encoding = @splat(false);
    request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
    request.accept_encoding[@backingInt(std.http.ContentEncoding.gzip)] = true;
    request.accept_encoding[@backingInt(std.http.ContentEncoding.deflate)] = true;
    request.accept_encoding[@backingInt(std.http.ContentEncoding.zstd)] = true;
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
    const encoding = response.head.content_encoding;

    const decomp_buf: []u8 = switch (encoding) {
        .identity => &.{},
        .zstd => alloc.alloc(u8, std.compress.zstd.default_window_len) catch return error.OutOfMemory,
        .deflate, .gzip => alloc.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory,
        .compress => return error.HttpContentEncodingUnsupported,
    };
    defer if (decomp_buf.len > 0) alloc.free(decomp_buf);

    var rbuf: [16384]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = if (encoding == .identity)
        response.reader(&rbuf)
    else
        response.readerDecompressing(&rbuf, &decompress, decomp_buf);
    var body = std.array_list.Managed(u8).init(alloc);
    errdefer body.deinit();
    var tmp: [8192]u8 = undefined;
    while (body.items.len < max_bytes) {
        const n = reader.readSliceShort(&tmp) catch |err| {
            if (encoding != .identity) return error.HttpContentEncodingUnsupported;
            if (err == error.ReadFailed) break;
            break;
        };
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

/// Encode a Unicode scalar value as UTF-8 into `out`, returning byte length (0 if invalid).
fn encodeUtf8(cp: u21, out: *[4]u8) usize {
    if (cp == 0 or cp > 0x10FFFF) return 0;
    if (cp >= 0xD800 and cp <= 0xDFFF) return 0; // surrogates
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    } else if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    } else {
        out[0] = @intCast(0xF0 | (cp >> 18));
        out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[3] = @intCast(0x80 | (cp & 0x3F));
        return 4;
    }
}

/// Decode one well-formed UTF-8 sequence at `s[i..]`, returning `{codepoint, byte_len}`
/// or `null` if malformed/overlong/surrogate/truncated.
fn decodeUtf8At(s: []const u8, i: usize) ?struct { cp: u21, len: usize } {
    const c = s[i];
    if (c < 0x80) return .{ .cp = c, .len = 1 };
    if (c < 0xC2 or c > 0xF4) return null;
    const expected_len: usize = if (c < 0xE0) 2 else if (c < 0xF0) 3 else 4;
    if (i + expected_len > s.len) return null;
    var cp: u21 = switch (expected_len) {
        2 => @as(u21, c & 0x1F),
        3 => @as(u21, c & 0x0F),
        else => @as(u21, c & 0x07),
    };
    for (s[i + 1 .. i + expected_len]) |cont| {
        if ((cont & 0xC0) != 0x80) return null;
        cp = (cp << 6) | @as(u21, cont & 0x3F);
    }
    const min_cp: u21 = switch (expected_len) {
        2 => 0x80,
        3 => 0x800,
        else => 0x10000,
    };
    if (cp < min_cp or cp > 0x10FFFF) return null;
    if (cp >= 0xD800 and cp <= 0xDFFF) return null;
    return .{ .cp = cp, .len = expected_len };
}

/// Step a byte slice back to a valid UTF-8 codepoint boundary so truncation
/// never cuts a multi-byte character (Chinese, emoji) in half.
pub fn utf8Floor(s: []const u8, max_bytes: usize) []const u8 {
    var end = @min(s.len, max_bytes);
    while (end > 0 and end < s.len and (s[end] & 0xC0) == 0x80) end -= 1;
    if (end > 0) {
        // Guard against landing right after a truncated leading byte.
        var start = end - 1;
        while (start > 0 and (s[start] & 0xC0) == 0x80) start -= 1;
        if (decodeUtf8At(s, start)) |d| {
            if (start + d.len > end) end = start;
        } else if ((s[start] & 0x80) != 0) {
            end = start;
        }
    }
    return s[0..end];
}

/// Extract a `charset=...` value from a Content-Type header or HTML `<meta>` tag.
pub fn detectCharset(content_type: []const u8, body: []const u8) ?[]const u8 {
    if (extractCharsetParameter(content_type)) |cs| return cs;
    const head = body[0..@min(body.len, 4096)];
    if (indexOfPosIgnoreCase(head, 0, "charset")) |pos| {
        const slice = head[pos + "charset".len ..];
        return extractCharsetParameter(slice);
    }
    return null;
}

fn extractCharsetParameter(s: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < s.len) {
        const rel = indexOfPosIgnoreCase(s, i, "charset") orelse return null;
        var j = rel + "charset".len;
        while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
        if (j < s.len and s[j] == '=') {
            j += 1;
            while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
            if (j < s.len and (s[j] == '"' or s[j] == '\'')) {
                const q = s[j];
                j += 1;
                const start = j;
                while (j < s.len and s[j] != q and s[j] != ';' and s[j] != '>' and !std.ascii.isWhitespace(s[j])) j += 1;
                if (j > start) return s[start..j];
            } else {
                const start = j;
                while (j < s.len and s[j] != ';' and s[j] != '>' and s[j] != '"' and s[j] != '\'' and !std.ascii.isWhitespace(s[j])) j += 1;
                if (j > start) return s[start..j];
            }
        }
        i = rel + "charset".len;
    }
    return null;
}

/// WHATWG Windows-1252 table for bytes 0x80..0x9F (also handles ISO-8859-1).
const WIN1252_HIGH: [32]u21 = .{
    0x20AC, 0x0081, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,
    0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x008D, 0x017D, 0x008F,
    0x0090, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
    0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x009D, 0x017E, 0x0178,
};

fn transcodeLatin1ToUtf8(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, raw.len);
    for (raw) |b| {
        if (b < 0x80) {
            try out.append(alloc, b);
        } else if (b < 0xA0) {
            var buf: [4]u8 = undefined;
            const n = encodeUtf8(WIN1252_HIGH[b - 0x80], &buf);
            try out.appendSlice(alloc, buf[0..n]);
        } else {
            var buf: [4]u8 = undefined;
            const n = encodeUtf8(b, &buf);
            try out.appendSlice(alloc, buf[0..n]);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Transcode non-UTF-8 legacy charsets (GBK, GB2312, GB18030, Big5, Shift_JIS,
/// EUC-KR, etc.) to UTF-8 using the OS iconv (dyld shared cache on macOS, libc
/// on Linux) without adding any build-time link dependency.
fn transcodeIconv(alloc: std.mem.Allocator, from_charset: []const u8, raw: []const u8) ?[]u8 {
    if (builtin.os.tag == .windows or from_charset.len == 0 or from_charset.len > 63 or raw.len == 0) return null;
    const lib: ?*anyopaque = if (builtin.os.tag == .macos)
        std.c.dlopen("/usr/lib/libiconv.2.dylib", .{ .LAZY = true })
    else
        std.c.dlopen(null, .{ .LAZY = true });
    const handle = lib orelse return null;
    defer _ = std.c.dlclose(handle);

    const open_sym = std.c.dlsym(handle, "iconv_open") orelse return null;
    const conv_sym = std.c.dlsym(handle, "iconv") orelse return null;
    const close_sym = std.c.dlsym(handle, "iconv_close") orelse return null;
    const open_fn: *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) ?*anyopaque = @ptrCast(@alignCast(open_sym));
    const conv_fn: *const fn (?*anyopaque, ?*?[*]u8, ?*usize, ?*?[*]u8, ?*usize) callconv(.c) usize = @ptrCast(@alignCast(conv_sym));
    const close_fn: *const fn (?*anyopaque) callconv(.c) c_int = @ptrCast(@alignCast(close_sym));

    var from_buf: [64]u8 = undefined;
    @memcpy(from_buf[0..from_charset.len], from_charset);
    from_buf[from_charset.len] = 0;
    const from_z: [*:0]const u8 = @ptrCast(&from_buf);

    const cd = open_fn("UTF-8//IGNORE", from_z) orelse open_fn("UTF-8", from_z) orelse return null;
    defer _ = close_fn(cd);

    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    const in_copy = alloc.dupe(u8, raw) catch return null;
    defer alloc.free(in_copy);

    var in_ptr: ?[*]u8 = in_copy.ptr;
    var in_left: usize = in_copy.len;
    var chunk: [4096]u8 = undefined;
    var stalled_rounds: usize = 0;
    while (in_left > 0 and stalled_rounds < 8) {
        var out_ptr: ?[*]u8 = &chunk;
        var out_left: usize = chunk.len;
        const rc = conv_fn(cd, &in_ptr, &in_left, &out_ptr, &out_left);
        const produced = chunk.len - out_left;
        if (produced > 0) {
            out.appendSlice(alloc, chunk[0..produced]) catch return null;
            stalled_rounds = 0;
        }
        if (rc == std.math.maxInt(usize)) {
            const err = std.posix.errno(@as(c_int, -1));
            if (err == .@"2BIG") continue;
            // Skip one undecodable byte and keep going.
            if (in_left > 0) {
                in_ptr = in_ptr.? + 1;
                in_left -= 1;
            }
            stalled_rounds += 1;
        } else if (produced == 0) {
            break;
        }
    }
    // Flush any pending shift state.
    var out_ptr: ?[*]u8 = &chunk;
    var out_left: usize = chunk.len;
    _ = conv_fn(cd, null, null, &out_ptr, &out_left);
    const tail = chunk.len - out_left;
    if (tail > 0) out.appendSlice(alloc, chunk[0..tail]) catch return null;
    return out.toOwnedSlice(alloc) catch null;
}

pub const DecodedUtf8 = struct {
    data: []const u8,
    owned: ?[]u8 = null,

    pub fn deinit(self: DecodedUtf8, alloc: std.mem.Allocator) void {
        if (self.owned) |buf| alloc.free(buf);
    }
};

/// Decode an HTTP response body into valid UTF-8 based on Content-Type / `<meta charset>`.
pub fn decodeBodyToUtf8(alloc: std.mem.Allocator, content_type: []const u8, body: []const u8) error{OutOfMemory}!DecodedUtf8 {
    const cs = detectCharset(content_type, body);
    if (cs) |charset| {
        if (std.ascii.eqlIgnoreCase(charset, "windows-1252") or
            std.ascii.eqlIgnoreCase(charset, "cp1252") or
            std.ascii.eqlIgnoreCase(charset, "iso-8859-1") or
            std.ascii.eqlIgnoreCase(charset, "latin1") or
            std.ascii.eqlIgnoreCase(charset, "latin-1"))
        {
            const converted = try transcodeLatin1ToUtf8(alloc, body);
            return .{ .data = converted, .owned = converted };
        }
        const is_utf8 = charset.len == 0 or
            std.ascii.eqlIgnoreCase(charset, "utf-8") or
            std.ascii.eqlIgnoreCase(charset, "utf8") or
            std.ascii.eqlIgnoreCase(charset, "us-ascii") or
            std.ascii.eqlIgnoreCase(charset, "ascii");
        if (!is_utf8) {
            if (transcodeIconv(alloc, charset, body)) |converted| {
                return .{ .data = converted, .owned = converted };
            }
        }
    }
    if (std.unicode.utf8ValidateSlice(body)) {
        return .{ .data = body, .owned = null };
    }
    const cleaned = try sanitizeUtf8Text(alloc, body, true);
    return .{ .data = cleaned, .owned = cleaned };
}

/// Sanitize arbitrary text into valid UTF-8 with C0/C1 control characters and
/// bidi overrides removed (preserving `\n` and `\t` when `keep_newlines` is true).
/// Never leaks invalid UTF-8 bytes or terminal control characters into tool
/// results or the TUI.
pub fn sanitizeUtf8Text(alloc: std.mem.Allocator, raw: []const u8, keep_newlines: bool) error{OutOfMemory}![]u8 {
    var out = std.ArrayListUnmanaged(u8).empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c < 0x80) {
            if (c == '\n') {
                if (keep_newlines) try out.append(alloc, '\n') else try out.append(alloc, ' ');
            } else if (c == '\t') {
                if (keep_newlines) try out.append(alloc, '\t') else try out.append(alloc, ' ');
            } else if (c == '\r' or c == 0x1b) {
                // Drop CR and bare ESC.
            } else if (c >= 0x20 and c != 0x7f) {
                try out.append(alloc, c);
            }
            i += 1;
            continue;
        }
        if (decodeUtf8At(raw, i)) |d| {
            i += d.len;
            // Strip C1 controls (U+0080..U+009F, incl. 8-bit CSI U+009B) and
            // Unicode bidi control overrides that scramble terminal rendering.
            if (d.cp >= 0x80 and d.cp <= 0x9F) continue;
            if (d.cp == 0x200E or d.cp == 0x200F) continue;
            if ((d.cp >= 0x202A and d.cp <= 0x202E) or (d.cp >= 0x2066 and d.cp <= 0x2069)) continue;
            try out.appendSlice(alloc, raw[i - d.len .. i]);
        } else {
            // Ill-formed UTF-8 byte: replace with '?' instead of leaking raw garbage.
            try out.append(alloc, '?');
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Heuristic binary-payload detector so compressed or binary bytes accidentally
/// served as HTML/text are never dumped as mojibake into the transcript.
pub fn looksBinary(raw: []const u8) bool {
    const sample = raw[0..@min(raw.len, 4096)];
    if (sample.len == 0) return false;
    var ctrl: usize = 0;
    for (sample) |b| {
        if (b == 0) return true;
        if (b < 0x20 and b != '\t' and b != '\n' and b != '\r' and b != 0x0c and b != 0x1b) {
            ctrl += 1;
        }
    }
    return sample.len >= 32 and ctrl * 10 > sample.len;
}

/// Decode an HTML entity starting at `html[i] == '&'`, returning `{cp, advance}`.
fn decodeHtmlEntity(html: []const u8, i: usize) ?struct { cp: u21, adv: usize } {
    const rest = html[i..];
    if (std.mem.startsWith(u8, rest, "&amp;")) return .{ .cp = '&', .adv = 5 };
    if (std.mem.startsWith(u8, rest, "&lt;")) return .{ .cp = '<', .adv = 4 };
    if (std.mem.startsWith(u8, rest, "&gt;")) return .{ .cp = '>', .adv = 4 };
    if (std.mem.startsWith(u8, rest, "&quot;")) return .{ .cp = '"', .adv = 6 };
    if (std.mem.startsWith(u8, rest, "&#39;") or std.mem.startsWith(u8, rest, "&apos;")) return .{ .cp = '\'', .adv = 5 };
    if (std.mem.startsWith(u8, rest, "&nbsp;")) return .{ .cp = ' ', .adv = 6 };
    // Bing SERP snippets are packed with spacing entities: &ensp; (U+2002),
    // &emsp; (U+2003), &thinsp; (U+2009), &zwnj;/&zwj; (zero-width joiners).
    // Without these, every snippet rendered with literal "&ensp;" text.
    if (std.mem.startsWith(u8, rest, "&ensp;")) return .{ .cp = 0x2002, .adv = 6 };
    if (std.mem.startsWith(u8, rest, "&emsp;")) return .{ .cp = 0x2003, .adv = 6 };
    if (std.mem.startsWith(u8, rest, "&thinsp;")) return .{ .cp = 0x2009, .adv = 8 };
    if (std.mem.startsWith(u8, rest, "&zwnj;")) return .{ .cp = 0x200C, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&zwj;")) return .{ .cp = 0x200D, .adv = 6 };
    if (std.mem.startsWith(u8, rest, "&mdash;")) return .{ .cp = 0x2014, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&ndash;")) return .{ .cp = 0x2013, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&hellip;")) return .{ .cp = 0x2026, .adv = 8 };
    if (std.mem.startsWith(u8, rest, "&ldquo;")) return .{ .cp = 0x201C, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&rdquo;")) return .{ .cp = 0x201D, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&lsquo;")) return .{ .cp = 0x2018, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&rsquo;")) return .{ .cp = 0x2019, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&middot;")) return .{ .cp = 0x00B7, .adv = 8 };
    if (std.mem.startsWith(u8, rest, "&bull;")) return .{ .cp = 0x2022, .adv = 6 };
    if (std.mem.startsWith(u8, rest, "&copy;")) return .{ .cp = 0x00A9, .adv = 6 };
    if (std.mem.startsWith(u8, rest, "&reg;")) return .{ .cp = 0x00AE, .adv = 5 };
    if (std.mem.startsWith(u8, rest, "&trade;")) return .{ .cp = 0x2122, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&times;")) return .{ .cp = 0x00D7, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&divide;")) return .{ .cp = 0x00F7, .adv = 8 };
    if (std.mem.startsWith(u8, rest, "&laquo;")) return .{ .cp = 0x00AB, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&raquo;")) return .{ .cp = 0x00BB, .adv = 7 };
    if (std.mem.startsWith(u8, rest, "&rarr;")) return .{ .cp = 0x2192, .adv = 6 };
    if (std.mem.startsWith(u8, rest, "&larr;")) return .{ .cp = 0x2190, .adv = 6 };

    // Numeric character reference: &#123; or &#x1F600;
    if (rest.len >= 4 and rest[0] == '&' and rest[1] == '#') {
        var j: usize = 2;
        var is_hex = false;
        if (j < rest.len and (rest[j] == 'x' or rest[j] == 'X')) {
            is_hex = true;
            j += 1;
        }
        const digits_start = j;
        var val: u32 = 0;
        while (j < rest.len and j - digits_start < 8) : (j += 1) {
            const d = rest[j];
            const digit: u32 = if (d >= '0' and d <= '9')
                d - '0'
            else if (is_hex and d >= 'a' and d <= 'f')
                10 + (d - 'a')
            else if (is_hex and d >= 'A' and d <= 'F')
                10 + (d - 'A')
            else
                break;
            val = val * (if (is_hex) @as(u32, 16) else @as(u32, 10)) + digit;
        }
        if (j > digits_start and j < rest.len and rest[j] == ';') {
            if (val >= 0x20 and val <= 0x10FFFF and val != 0x7F and !(val >= 0x80 and val <= 0x9F) and !(val >= 0xD800 and val <= 0xDFFF)) {
                return .{ .cp = @intCast(val), .adv = j + 1 };
            }
        }
    }
    return null;
}

/// Strip HTML down to readable text: drop script/style/svg/noscript/template and
/// comments entirely, tags → separators, entities decoded, whitespace collapsed,
/// sanitized UTF-8 output capped on a UTF-8 boundary.
pub fn htmlToText(alloc: std.mem.Allocator, html: []const u8, max_chars: usize) error{OutOfMemory}![]u8 {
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
                std.mem.eql(u8, lo, "template") or std.mem.eql(u8, lo, "title");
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
            if (sep == '\n') {
                if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
                    out.items[out.items.len - 1] = '\n';
                } else {
                    try out.append(alloc, '\n');
                }
            }
            prev_space = true;
            i = close;
            continue;
        }
        if (ch == '&') {
            if (decodeHtmlEntity(html, i)) |ent| {
                var utf8_buf: [4]u8 = undefined;
                const n = encodeUtf8(ent.cp, &utf8_buf);
                if (n > 0) {
                    const c = utf8_buf[0];
                    if (n == 1 and (c == ' ' or c == '\t' or c == '\r' or c == '\n')) {
                        if (!prev_space) try out.append(alloc, if (c == '\n') '\n' else ' ');
                        prev_space = true;
                    } else {
                        try out.appendSlice(alloc, utf8_buf[0..n]);
                        prev_space = false;
                    }
                }
                i += ent.adv;
                continue;
            }
        }
        if (ch < 0x80) {
            const is_space = ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
            if (is_space) {
                if (!prev_space) try out.append(alloc, if (ch == '\n') '\n' else ' ');
                prev_space = true;
            } else if (ch >= 0x20 and ch != 0x7f) {
                try out.append(alloc, ch);
                prev_space = false;
            }
            i += 1;
        } else if (decodeUtf8At(html, i)) |d| {
            const start = i;
            i += d.len;
            if (d.cp >= 0x80 and d.cp <= 0x9F) continue;
            if (d.cp == 0x200E or d.cp == 0x200F) continue;
            if ((d.cp >= 0x202A and d.cp <= 0x202E) or (d.cp >= 0x2066 and d.cp <= 0x2069)) continue;
            try out.appendSlice(alloc, html[start..i]);
            prev_space = false;
        } else {
            // Drop or replace invalid UTF-8 byte cleanly (never emit raw garbage).
            try out.append(alloc, '?');
            prev_space = false;
            i += 1;
        }
    }
    if (skip_until) |tag| alloc.free(tag);

    const t = std.mem.trim(u8, out.items, " \n");
    const capped = utf8Floor(t, max_chars);
    const copy = alloc.dupe(u8, capped) catch return error.OutOfMemory;
    out.deinit(alloc);
    return copy;
}

pub fn htmlTitle(alloc: std.mem.Allocator, html: []const u8) ?[]u8 {
    const open = indexOfPosIgnoreCase(html, 0, "<title") orelse return null;
    const after = std.mem.indexOfScalarPos(u8, html, open, '>') orelse return null;
    const close = indexOfPosIgnoreCase(html, after, "</title>") orelse return null;
    const raw = std.mem.trim(u8, html[after + 1 .. close], " \t\r\n");
    return htmlToText(alloc, raw, 512) catch null;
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

fn postJson(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, deadline_ms: i64, url: []const u8, body: []const u8, auth_header: ?[]const u8, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) ![]u8 {
    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();
    var proxy_state = ProxyState{ .arena = std.heap.ArenaAllocator.init(alloc), .client = &client };
    defer proxy_state.deinit();
    if (!loopbackTarget(url)) installProxy(&proxy_state, environ);
    const uri = std.Uri.parse(url) catch return error.BadUrl;
    const Guard = stream_guard.Guard(*AbortSession);
    var guard: Guard = .{};
    var abort = AbortSession{ .check = abort_check, .ctx = abort_ctx, .deadline_ms = deadline_ms, .io = io };
    const idle: i64 = blk: {
        if (deadline_ms == 0) break :blk stream_guard.idle_timeout_ms;
        const left = deadline_ms - ss.monoMs(io);
        break :blk @max(1, @min(stream_guard.idle_timeout_ms, left));
    };
    guard.start(&abort, null, io, idle, 0);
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
    request.headers.accept_encoding = .{ .override = "identity" };
    request.accept_encoding = @splat(false);
    request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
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
fn searchTavily(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, deadline_ms: i64, key: []const u8, query: []const u8, count: usize, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !void {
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

    const resp = postJson(alloc, io, environ, deadline_ms, "https://api.tavily.com/search", body.items, null, abort_check, abort_ctx) catch |err| {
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
        // OWN the strings: they are slices into `parsed`'s arena, which the
        // defer below releases on return. Storing the slices left hits with
        // dangling pointers — webSearch's cleanup then freed memory that was
        // not allocated (malloc abort "pointer being freed was not
        // allocated", the 2026-12-22 web_search crashes), and anything read
        // before that was use-after-free.
        appendHit(alloc, hits, title, url, snippet);
    }
}

/// Dupe the three fields and append; on any allocation failure nothing is
/// appended and nothing leaks. `hits` owns the copies.
fn appendHit(alloc: std.mem.Allocator, hits: *std.ArrayListUnmanaged(SearchHit), title: []const u8, url: []const u8, snippet: []const u8) void {
    const t = alloc.dupe(u8, title) catch return;
    const u = alloc.dupe(u8, url) catch {
        alloc.free(t);
        return;
    };
    const sn = alloc.dupe(u8, snippet) catch {
        alloc.free(t);
        alloc.free(u);
        return;
    };
    hits.append(alloc, .{ .title = t, .url = u, .snippet = sn }) catch {
        alloc.free(t);
        alloc.free(u);
        alloc.free(sn);
    };
}

/// Brave Search: GET https://api.search.brave.com/res/v1/web/search?q=…
/// header: X-Subscription-Token → {web:{results:[{title,url,description}]}}
fn searchBrave(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, deadline_ms: i64, key: []const u8, query: []const u8, count: usize, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !void {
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
    var abort = AbortSession{ .check = abort_check, .ctx = abort_ctx, .deadline_ms = deadline_ms, .io = io };
    const idle: i64 = blk: {
        if (deadline_ms == 0) break :blk stream_guard.idle_timeout_ms;
        const left = deadline_ms - ss.monoMs(io);
        break :blk @max(1, @min(stream_guard.idle_timeout_ms, left));
    };
    guard.start(&abort, null, io, idle, 0);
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
    request.headers.accept_encoding = .{ .override = "identity" };
    request.accept_encoding = @splat(false);
    request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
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
        appendHit(alloc, hits, title, u, sn); // own the slices — see parseTavilyResults
    }
}

/// 博查 Bocha: POST https://api.bochaai.com/v1/web-search
/// {"query", "count"} Authorization: Bearer … → {data:{webPages:{value:[{name,url,snippet}]}}}
fn searchBocha(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, deadline_ms: i64, key: []const u8, query: []const u8, count: usize, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !void {
    var qe = std.ArrayListUnmanaged(u8).empty;
    defer qe.deinit(alloc);
    jsonEscape(alloc, &qe, query) catch return error.OutOfMemory;
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    const bocha_body = std.fmt.allocPrint(alloc, "{{\"query\":\"{s}\",\"count\":{d}}}", .{ qe.items, count }) catch return error.OutOfMemory;
    body.appendSlice(bocha_body) catch return error.OutOfMemory;
    var auth: [128]u8 = undefined;
    const h = std.fmt.bufPrint(&auth, "Bearer {s}", .{key}) catch return error.HeaderTooLong;
    const resp = postJson(alloc, io, environ, deadline_ms, "https://api.bochaai.com/v1/web-search", body.items, h, abort_check, abort_ctx) catch |err| {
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
        appendHit(alloc, hits, title, u, sn); // own the slices — see parseTavilyResults
    }
}

/// Bing China (cn.bing.com): GET https://cn.bing.com/search?q=…&count=N
/// → results in <li class="b_algo"><h2><a href="URL">TITLE</a></h2><p>SNIPPET</p></li>.
/// Key-free; the desktop page needs no cookies (verified 2026-12). cn.bing.com
/// resolves from mainland China without a proxy, so it doubles as the
/// default free fallback.
fn searchBing(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, deadline_ms: i64, query: []const u8, count: usize, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !void {
    var qe = std.ArrayListUnmanaged(u8).empty;
    defer qe.deinit(alloc);
    urlEncode(alloc, &qe, query) catch return error.OutOfMemory;
    const url_str = std.fmt.allocPrint(alloc, "https://cn.bing.com/search?q={s}&count={d}&setlang=zh-CN", .{ qe.items, count }) catch return error.OutOfMemory;
    defer alloc.free(url_str);

    // Transient network failures (SendFailed / ConnectionReset / NoResponse)
    // happen on ~1-in-6 requests to cn.bing.com — a single retry recovers.
    // Without it the search reports "no provider" even though a retry would
    // have succeeded (observed 2026-12 live testing).
    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        if (attempt > 0) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(400), .real) catch {};
        const res = httpGetUntil(alloc, io, environ, url_str, 512 * 1024, abort_check, abort_ctx, null, deadline_ms) catch |err| {
            if (attempt == 0) {
                setErr(e, "bing", @errorName(err));
                continue; // retry once
            }
            setErr(e, "bing", @errorName(err));
            return err;
        };
        defer alloc.free(res.body);
        defer alloc.free(res.content_type);
        if (res.status != 200) {
            setErr(e, "bing", "HTTP status (rate-limited?)");
            return error.HttpStatus;
        }
        var body = decodeBodyToUtf8(alloc, res.content_type, res.body) catch return error.OutOfMemory;
        defer body.deinit(alloc);
        try parseBingResults(alloc, body.data, hits, e);
        return;
    }
}

/// Split the Bing SERP into <li class="b_algo"> blocks and pull title/url/
/// snippet out of each. Blocks are found by scanning for the marker (cheap,
/// no full-document parse); the inner <a href> gives the real URL, the text
/// after stripping tags gives title/snippet.
fn parseBingResults(alloc: std.mem.Allocator, html: []const u8, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError) !void {
    // Live cn.bing.com markup (2026-12): <li class="b_algo" …> carries ~2.9 KB
    // of <link rel="stylesheet"> noise before the actual result:
    //   <div class="b_tpcn"><a class="tilk" href="URL" …>…</a></div>
    //   <h2><a … href="URL" …>TITLE</a></h2>
    //   <div class="b_caption"><p class="b_lineclamp2" …>SNIPPET<a …>阅读更多</a></p></div>
    // So: locate each b_algo marker, then find the FIRST <h2> within a
    // generous window (the noise is ~3 KB), pull the anchor's href + text,
    // then the first <p> after the h2 for the snippet.
    const marker = "class=\"b_algo\"";
    var pos: usize = 0;
    var n: usize = 0;
    while (hits.items.len < 10) {
        const start = indexOfPosIgnoreCase(html, pos, marker) orelse break;
        // Window: from the marker to the next marker (or 12 KB, whichever
        // comes first — the noise is ~3 KB, results never span more).
        const next = indexOfPosIgnoreCase(html, start + marker.len, marker) orelse html.len;
        const win_end = @min(next, start + 12 * 1024);
        const block = html[start..win_end];
        pos = win_end;
        // <h2><a … href="URL" …>TITLE</a></h2>
        const h2 = indexOfPosIgnoreCase(block, 0, "<h2") orelse continue;
        const href_at = indexOfPosIgnoreCase(block[h2..], 0, "href=\"") orelse continue;
        const url_start = h2 + href_at + 6;
        const url_end = indexOfPosScalar(block, url_start, '"') orelse continue;
        const url = block[url_start..url_end];
        const a_open_end = indexOfPosScalar(block, url_end, '>') orelse continue;
        const title_end = indexOfPosIgnoreCase(block[a_open_end + 1 ..], 0, "</a>") orelse continue;
        const title_raw = block[a_open_end + 1 .. a_open_end + 1 + title_end];
        // First <p> after the h2 (the b_lineclamp2 snippet).
        const p_start = indexOfPosIgnoreCase(block[a_open_end + 1 ..], 0, "<p") orelse continue;
        const p_content = indexOfPosScalar(block, a_open_end + 1 + p_start, '>') orelse continue;
        const p_end = indexOfPosIgnoreCase(block[p_content + 1 ..], 0, "</p>") orelse continue;
        const snip_raw = block[p_content + 1 .. p_content + 1 + p_end];
        const title = htmlToText(alloc, title_raw, 300) catch continue;
        defer alloc.free(title);
        const snip = htmlToText(alloc, snip_raw, 400) catch continue;
        defer alloc.free(snip);
        appendHit(alloc, hits, title, url, snip);
        n += 1;
    }
    if (n == 0 and hits.items.len == 0) {
        // A 200 with zero b_algo blocks is a CAPTCHA/redirect page, not
        // an empty SERP — say so instead of reporting "no results".
        setErr(e, "bing", "no results parsed (possible CAPTCHA/redirect page)");
    }
}

fn indexOfPosScalar(haystack: []const u8, from: usize, needle: u8) ?usize {
    return std.mem.indexOfScalarPos(u8, haystack, from, needle);
}

/// 360 Search (www.so.com): GET https://www.so.com/s?q=…&pn=1&rn=N
/// → results in <li class="res-list">…<a data-mdurl="REAL_URL">…<h3>
/// TITLE</h3>…<p data-result-summary>SNIPPET</p></li>. Key-free; the
/// data-mdurl attribute carries the real destination URL (the visible href
/// is a so.com/link redirect). SO_USE_MOBILE=1 switches to m.so.com, whose
/// results live in https://m.so.com/jump?u=<urlencoded> anchors.
fn searchSo(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, deadline_ms: i64, query: []const u8, count: usize, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) !void {
    var qe = std.ArrayListUnmanaged(u8).empty;
    defer qe.deinit(alloc);
    urlEncode(alloc, &qe, query) catch return error.OutOfMemory;
    const mobile = platform.envGet(environ, "SO_USE_MOBILE") != null and
        !std.mem.eql(u8, platform.envGet(environ, "SO_USE_MOBILE").?, "0");
    const url_str = if (mobile)
        std.fmt.allocPrint(alloc, "https://m.so.com/s?q={s}&rn={d}", .{ qe.items, count }) catch return error.OutOfMemory
    else
        std.fmt.allocPrint(alloc, "https://www.so.com/s?q={s}&pn=1&rn={d}", .{ qe.items, count }) catch return error.OutOfMemory;
    defer alloc.free(url_str);

    // Same transient-failure retry as searchBing (see there for why).
    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        if (attempt > 0) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(400), .real) catch {};
        const res = httpGetUntil(alloc, io, environ, url_str, 512 * 1024, abort_check, abort_ctx, null, deadline_ms) catch |err| {
            if (attempt == 0) {
                setErr(e, "so", @errorName(err));
                continue; // retry once
            }
            setErr(e, "so", @errorName(err));
            return err;
        };
        defer alloc.free(res.body);
        defer alloc.free(res.content_type);
        if (res.status != 200) {
            setErr(e, "so", "HTTP status (rate-limited?)");
            return error.HttpStatus;
        }
        var body = decodeBodyToUtf8(alloc, res.content_type, res.body) catch return error.OutOfMemory;
        defer body.deinit(alloc);
        if (mobile) try parseSoMobileResults(alloc, body.data, hits, e) else try parseSoResults(alloc, body.data, hits, e);
        return;
    }
}

/// Desktop www.so.com results: <li class="res-list"> blocks. The real URL is
/// the data-mdurl attribute on the title anchor (visible href is a
/// so.com/link?m=… redirect); the title is the anchor's text; the snippet
/// is the data-result-summary span. Blocks without data-mdurl are ads/oneboxes.
fn parseSoResults(alloc: std.mem.Allocator, html: []const u8, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError) !void {
    const marker = "<li class=\"res-list\"";
    var pos: usize = 0;
    var n: usize = 0;
    while (hits.items.len < 10) {
        const start = indexOfPosIgnoreCase(html, pos, marker) orelse break;
        const end = indexOfPosIgnoreCase(html, start + marker.len, "</li>") orelse html.len;
        const block = html[start .. end + 5];
        pos = end + 5;
        const md = indexOfPosIgnoreCase(block, 0, "data-mdurl=\"") orelse continue;
        const url_start = md + "data-mdurl=\"".len;
        const url_end = indexOfPosScalar(block, url_start, '"') orelse continue;
        const url = block[url_start..url_end];
        const title_at = indexOfPosIgnoreCase(block, 0, "<h3") orelse continue;
        const title_open = indexOfPosScalar(block, title_at, '>') orelse continue;
        const title_close = indexOfPosIgnoreCase(block[title_open + 1 ..], 0, "</h3>") orelse continue;
        const title_raw = block[title_open + 1 .. title_open + 1 + title_close];
        const snip_at = indexOfPosIgnoreCase(block, 0, "data-result-summary>") orelse continue;
        const snip_open = snip_at + "data-result-summary>".len;
        const snip_close = indexOfPosIgnoreCase(block[snip_open ..], 0, "</span>") orelse continue;
        const snip_raw = block[snip_open .. snip_open + snip_close];
        const title = htmlToText(alloc, title_raw, 300) catch continue;
        defer alloc.free(title);
        const snip = htmlToText(alloc, snip_raw, 400) catch continue;
        defer alloc.free(snip);
        appendHit(alloc, hits, title, url, snip);
        n += 1;
    }
    if (n == 0 and hits.items.len == 0) {
        setErr(e, "so", "no results parsed (possible CAPTCHA/redirect page)");
    }
}

/// m.so.com results: <a href="https://m.so.com/jump?u=<urlencoded>" …>
/// <h3 class="res-title">TITLE</h3> … <p class="g-main summary">SNIPPET</p>.
/// The jump anchor's u= parameter carries the real URL; fanyi.so.com anchors
/// (translation onebox) are skipped.
fn parseSoMobileResults(alloc: std.mem.Allocator, html: []const u8, hits: *std.ArrayListUnmanaged(SearchHit), e: *SearchError) !void {
    const marker = "m.so.com/jump?u=";
    var pos: usize = 0;
    var n: usize = 0;
    while (hits.items.len < 10) {
        const start = indexOfPosIgnoreCase(html, pos, marker) orelse break;
        const u_start = start + marker.len;
        const u_end = indexOfPosScalar(html, u_start, '&') orelse continue;
        const url_enc = html[u_start..u_end];
        pos = u_end;
        // Skip the translation onebox and any non-result jump anchors.
        if (indexOfPosIgnoreCase(html[u_start..@min(u_end, u_start + 30)], 0, "fanyi.so.com") != null) continue;
        // Real URL: percent-decode the u= parameter. Ownership moves into
        // hits on success; a parse failure after this point frees it here
        // (no defer — the append takes ownership, a defer would double-free).
        const url = urlPercentDecode(alloc, url_enc) catch continue;
        var url_freed = false;
        defer if (!url_freed) alloc.free(url);
        // Title/snippet: scan forward from this anchor for the h3 and summary.
        const scan = html[u_end .. @min(html.len, u_end + 2000)];
        const title_at = indexOfPosIgnoreCase(scan, 0, "<h3") orelse continue;
        const title_open = indexOfPosScalar(scan, title_at, '>') orelse continue;
        const title_close = indexOfPosIgnoreCase(scan[title_open + 1 ..], 0, "</h3>") orelse continue;
        const title_raw = scan[title_open + 1 .. title_open + 1 + title_close];
        const snip_at = indexOfPosIgnoreCase(scan, 0, "g-main summary\">") orelse continue;
        const snip_open = snip_at + "g-main summary\">".len;
        const snip_close = indexOfPosIgnoreCase(scan[snip_open ..], 0, "</p>") orelse continue;
        const snip_raw = scan[snip_open .. snip_open + snip_close];
        const title = htmlToText(alloc, title_raw, 300) catch continue;
        defer alloc.free(title);
        const snip = htmlToText(alloc, snip_raw, 400) catch continue;
        defer alloc.free(snip);
        const title_d = alloc.dupe(u8, title) catch continue;
        const snip_d = alloc.dupe(u8, snip) catch continue;
        hits.append(alloc, .{ .title = title_d, .url = url, .snippet = snip_d }) catch break;
        url_freed = true;
        n += 1;
    }
    if (n == 0 and hits.items.len == 0) {
        setErr(e, "so", "no results parsed (possible CAPTCHA/redirect page)");
    }
}

/// Percent-decode a URL component (u= parameter of a m.so.com jump link).
fn urlPercentDecode(alloc: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '%' and i + 2 < s.len) {
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch {
                try out.append(s[i]);
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch {
                try out.append(s[i]);
                i += 1;
                continue;
            };
            try out.append(hi * 16 + lo);
            i += 3;
        } else if (s[i] == '+') {
            try out.append(' ');
            i += 1;
        } else {
            try out.append(s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice();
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
            // "%{X:0>2}" — the % is part of the FORMAT STRING (percent-
            // encoded hex), not the value. Two latent bugs lived here until
            // the bing 400 exposed them: (1) the % was dropped when this was
            // rewritten to "{X:0>2}", so every space encoded as "20" instead
            // of "%20"; (2) appending the whole [4]u8 buffer instead of the
            // returned slice leaked 2 uninitialised bytes per escape.
            const r = std.fmt.bufPrint(&hex, "%{X:0>2}", .{c}) catch unreachable;
            try out.appendSlice(alloc, r);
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
/// Whole-chain budget for one web_search (all engines, retries included).
/// A stalled connect/body used to sit on the provider idle timeout (300 s)
/// PER ENGINE — up to five engines deep on auto, so one call on a bad
/// network held the turn for 10+ minutes. YCODE_WEB_SEARCH_BUDGET_MS
/// overrides (ms). Each engine still honours its own shorter failure; the
/// budget only caps the total.
pub var search_budget_ms: i64 = 25_000;

pub fn webSearch(alloc: std.mem.Allocator, io: std.Io, keys: ProviderKeys, query: []const u8, count: usize, e: *SearchError, abort_check: ?*const fn (?*anyopaque) bool, abort_ctx: ?*anyopaque) ?SearchResult {
    // One deadline for the whole chain, read once: every engine's guards
    // (connect poll + idle watchdog) report an abort the moment it passes.
    const deadline_ms: i64 = ss.monoMs(io) + search_budget_ms;
    // ESC already hit (e.g. the previous provider call was aborted): don't
    // fire more requests, just report the abort.
    if (abort_check != null and abort_check.?(abort_ctx)) {
        setErr(e, "none", "aborted");
        return null;
    }
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer hits.deinit(alloc);
    defer for (hits.items) |h| { alloc.free(h.title); alloc.free(h.url); alloc.free(h.snippet); };
    var used: []const u8 = "";

    // Pin: a settings-selected provider short-circuits the chain.
    const try_tavily = keys.pin == .auto or keys.pin == .tavily;
    const try_brave = keys.pin == .auto or keys.pin == .brave;
    const try_bocha = keys.pin == .auto or keys.pin == .bocha;
    const try_bing = keys.pin == .auto or keys.pin == .bing;
    const try_so = keys.pin == .auto or keys.pin == .so;

    if (try_tavily) {
        if (keys.tavily) |key| {
            if (key.len > 0) {
                searchTavily(alloc, io, keys.environ, deadline_ms, key, query, count, &hits, e, abort_check, abort_ctx) catch {};
                used = "tavily";
            }
        }
    }
    // Budget exhausted (or user abort): stop trying engines, report what we have.
    const out_of_time = ss.monoMs(io) >= deadline_ms;
    if (hits.items.len == 0) {
        if (try_brave and !out_of_time) {
            if (keys.brave) |key| {
                if (key.len > 0) {
                    searchBrave(alloc, io, keys.environ, deadline_ms, key, query, count, &hits, e, abort_check, abort_ctx) catch {};
                    used = "brave";
                }
            }
        }
    }
    if (hits.items.len == 0) {
        if (try_bocha and !out_of_time) {
            if (keys.bocha) |key| {
                if (key.len > 0) {
                    searchBocha(alloc, io, keys.environ, deadline_ms, key, query, count, &hits, e, abort_check, abort_ctx) catch {};
                    used = "bocha";
                }
            }
        }
    }
    // Key-free fallbacks: cn.bing.com then 360. These need no key, so an
    // unconfigured setup still works; a pinned key'd engine that returned
    // nothing also lands here. Only mark `used` when the attempt actually
    // produced hits — otherwise the next engine's error must remain the
    // reported one (a failed bing attempt must not shadow a working 360).
    if (hits.items.len == 0 and try_bing and !out_of_time) {
        const before = hits.items.len;
        searchBing(alloc, io, keys.environ, deadline_ms, query, count, &hits, e, abort_check, abort_ctx) catch {};
        if (hits.items.len > before) used = "bing";
    }
    if (hits.items.len == 0 and try_so and ss.monoMs(io) < deadline_ms) {
        const before = hits.items.len;
        searchSo(alloc, io, keys.environ, deadline_ms, query, count, &hits, e, abort_check, abort_ctx) catch {};
        if (hits.items.len > before) used = "so";
    }
    if (hits.items.len == 0) {
        // used != "" means a provider WAS configured but returned nothing
        // (its own error is already in `e`). No provider at all → explain.
        if (used.len == 0 and e.message_len == 0) {
            setErr(e, "none", "no search provider configured: set TAVILY_API_KEY, BRAVE_API_KEY or BOCHA_API_KEY (env) and retry");
        }
        if (ss.monoMs(io) >= deadline_ms and (e.provider.len == 0 or std.mem.eql(u8, e.text(), "aborted"))) {
            setErr(e, e.provider, "timed out: web_search budget exhausted");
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

const searchDescription = "Web search. Returns title, URL and snippet for each result. Works with zero setup (free engines: cn.bing.com and 360 Search); set TAVILY_API_KEY / BRAVE_API_KEY / BOCHA_API_KEY in the environment (or webSearch.apiKey in settings.json) for cleaner JSON results. Use for current information, docs lookups, and fact checking; follow up with fetch_content to read a promising page.";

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
        if (httpGet(ctx.alloc, ctx.io, ctx.environ, url, 2 * 1024 * 1024, ctx.abort_check, ctx.abort_ctx, null)) |r| break :blk r else |err1| {
            if (ctx.abort_check != null and ctx.abort_check.?(ctx.abort_ctx)) {
                const msg = std.fmt.allocPrint(ctx.alloc, "error: fetch aborted by user", .{}) catch "error: fetch aborted by user";
                return .{ .content = msg, .is_error = true };
            }
            if (httpGet(ctx.alloc, ctx.io, ctx.environ, url, 2 * 1024 * 1024, ctx.abort_check, ctx.abort_ctx, null)) |r| break :blk r else |err2| {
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
    // Reject binary payloads (images, archives, PDFs, etc.) instead of dumping
    // mojibake into the model context and TUI. Textual types (HTML, plain text,
    // markdown, JSON, XML, YAML, JS/TS) are decoded to UTF-8 and sanitized.
    const is_html = res.content_type.len == 0 or indexOfPosIgnoreCase(res.content_type, 0, "html") != null;
    const is_text = is_html or isTextContentType(res.content_type);
    if (!is_text or looksBinary(res.body)) {
        const ct_label = if (res.content_type.len > 0) res.content_type else "unknown/binary";
        const msg = std.fmt.allocPrint(ctx.alloc, "content is not readable text/HTML (content-type: {s}); text extraction skipped", .{ct_label}) catch "content is not text/HTML";
        return .{ .content = msg, .is_error = false };
    }

    const decoded = decodeBodyToUtf8(ctx.alloc, res.content_type, res.body) catch {
        return tools.err(ctx.alloc, "error: oom decoding response charset");
    };
    defer decoded.deinit(ctx.alloc);

    if (!is_html) {
        const trimmed = std.mem.trim(u8, decoded.data, " \t\r\n");
        const capped = utf8Floor(trimmed, max_chars);
        const sanitized = sanitizeUtf8Text(ctx.alloc, capped, true) catch {
            return tools.err(ctx.alloc, "error: oom sanitizing text");
        };
        return .{ .content = sanitized, .is_error = false };
    }

    const title = htmlTitle(ctx.alloc, decoded.data);
    defer if (title) |t| ctx.alloc.free(t);
    const text = htmlToText(ctx.alloc, decoded.data, max_chars) catch {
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

fn isTextContentType(ct: []const u8) bool {
    if (ct.len == 0) return true;
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    const mime = std.mem.trim(u8, ct[0..semi], " \t");
    if (indexOfPosIgnoreCase(mime, 0, "text/") != null) return true;
    if (indexOfPosIgnoreCase(mime, 0, "json") != null) return true;
    if (indexOfPosIgnoreCase(mime, 0, "xml") != null) return true;
    if (indexOfPosIgnoreCase(mime, 0, "javascript") != null) return true;
    if (indexOfPosIgnoreCase(mime, 0, "ecmascript") != null) return true;
    if (indexOfPosIgnoreCase(mime, 0, "yaml") != null) return true;
    if (indexOfPosIgnoreCase(mime, 0, "toml") != null) return true;
    if (indexOfPosIgnoreCase(mime, 0, "csv") != null) return true;
    if (indexOfPosIgnoreCase(mime, 0, "markdown") != null) return true;
    return false;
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
    const t = htmlTitle(alloc, "<html><title>  Spaced &amp; Out &#x4E2D;&#x6587; </title></html>") orelse return error.NoTitle;
    defer alloc.free(t);
    try testing.expectEqualStrings("Spaced & Out 中文", t);
    try testing.expect(htmlTitle(alloc, "<html><body>no title</body></html>") == null);
}

test "htmlToText: decodes numeric/Unicode entities, caps on UTF-8 boundary, strips C1/invalid UTF-8" {
    const alloc = testing.allocator;
    const html = "<p>&#20013;&#x6587; &mdash; &ldquo;ok&rdquo; \xc2\x9b31mhi\xff!</p>";
    const text = try htmlToText(alloc, html, 1000);
    defer alloc.free(text);
    try testing.expectEqualStrings("中文 — “ok” 31mhi?!", text);

    // UTF-8 boundary cap: "你好世界" is 12 bytes (3 bytes each). Cap at 7 bytes => 6 bytes ("你好").
    const capped = try htmlToText(alloc, "<p>你好世界</p>", 7);
    defer alloc.free(capped);
    try testing.expect(std.unicode.utf8ValidateSlice(capped));
    try testing.expectEqualStrings("你好", capped);
}

test "decodeBodyToUtf8: GBK/GB18030, Windows-1252, and binary detection" {
    const alloc = testing.allocator;
    // GBK bytes for "中文测试" (D6 D0 CE C4 B2 E2 CA D4)
    const gbk_bytes = [_]u8{ 0xD6, 0xD0, 0xCE, 0xC4, 0xB2, 0xE2, 0xCA, 0xD4 };
    const decoded = try decodeBodyToUtf8(alloc, "text/html; charset=gbk", &gbk_bytes);
    defer decoded.deinit(alloc);
    try testing.expectEqualStrings("中文测试", decoded.data);

    // Windows-1252 smart quotes & em-dash: “hi” — café
    const win1252 = [_]u8{ 0x93, 'h', 'i', 0x94, ' ', 0x97, ' ', 'c', 'a', 'f', 0xE9 };
    const wdec = try decodeBodyToUtf8(alloc, "text/html; charset=windows-1252", &win1252);
    defer wdec.deinit(alloc);
    try testing.expectEqualStrings("“hi” — café", wdec.data);

    // Binary detection catches gzip magic / NUL bytes
    try testing.expect(looksBinary("\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03abc\x00def\x00ghi\x00jkl\x00mno\x00pqr\x00stu"));
    try testing.expect(!looksBinary("<html><body>Hello 中文世界</body></html>"));
    try testing.expect(isTextContentType("application/json; charset=utf-8"));
    try testing.expect(isTextContentType("text/markdown"));
    try testing.expect(!isTextContentType("image/png"));
    try testing.expect(!isTextContentType("application/pdf"));
}

test "parseBingResults: b_algo blocks yield title/url/snippet" {
    const alloc = testing.allocator;
    const html =
        \\<html><body><ol id="b_results">
        \\<li class="b_algo"><h2><a href="https://ziglang.org/">Home ⚡ Zig</a></h2><p>Use Zig as a zero-dependency compiler</p></li>
        \\<li class="b_algo"><h2><a href="https://zh.wikipedia.org/wiki/Zig">Zig - 维基百科</a></h2><p>Zig 是一种通用编程语言</p></li>
        \\</ol></body></html>
    ;
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer hits.deinit(alloc);
    var e = SearchError{ .provider = "", .message = undefined, .message_len = 0 };
    defer for (hits.items) |h| { alloc.free(h.title); alloc.free(h.url); alloc.free(h.snippet); };
    try parseBingResults(alloc, html, &hits, &e);
    try testing.expectEqual(@as(usize, 2), hits.items.len);
    try testing.expectEqualStrings("https://ziglang.org/", hits.items[0].url);
    try testing.expectEqualStrings("Home ⚡ Zig", hits.items[0].title);
    try testing.expectEqualStrings("Use Zig as a zero-dependency compiler", hits.items[0].snippet);
    try testing.expectEqualStrings("https://zh.wikipedia.org/wiki/Zig", hits.items[1].url);
}

test "parseBingResults: empty page sets CAPTCHA error, not silent" {
    const alloc = testing.allocator;
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer hits.deinit(alloc);
    var e = SearchError{ .provider = "", .message = undefined, .message_len = 0 };
    try parseBingResults(alloc, "<html><body>安全验证</body></html>", &hits, &e);
    try testing.expectEqual(@as(usize, 0), hits.items.len);
    try testing.expect(e.message_len > 0);
}

test "parseSoResults: data-mdurl + h3 title + summary snippet" {
    const alloc = testing.allocator;
    const html =
        \\<html><body>
        \\<li class="res-list"><h3 class="res-title"><a href="https://www.so.com/link?m=abc" data-mdurl="https://ziglang.org/">Home ⚡ Zig</a></h3><p class="res-desc"><span data-result-summary>Zero-dependency toolchain</span></p></li>
        \\<li class="res-list"><h3 class="res-title"><a href="https://www.so.com/link?m=def" data-mdurl="https://www.zhihu.com/question/1">如何评价 Zig</a></h3><p class="res-desc"><span data-result-summary>知乎讨论</span></p></li>
        \\</body></html>
    ;
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer hits.deinit(alloc);
    var e = SearchError{ .provider = "", .message = undefined, .message_len = 0 };
    defer for (hits.items) |h| { alloc.free(h.title); alloc.free(h.url); alloc.free(h.snippet); };
    try parseSoResults(alloc, html, &hits, &e);
    try testing.expectEqual(@as(usize, 2), hits.items.len);
    try testing.expectEqualStrings("https://ziglang.org/", hits.items[0].url);
    try testing.expectEqualStrings("Home ⚡ Zig", hits.items[0].title);
    try testing.expectEqualStrings("Zero-dependency toolchain", hits.items[0].snippet);
    try testing.expectEqualStrings("https://www.zhihu.com/question/1", hits.items[1].url);
}

test "parseSoResults: ad block without data-mdurl is skipped" {
    const alloc = testing.allocator;
    const html =
        \\<li class="res-list"><style>.x{}</style><div>ad</div></li>
        \\<li class="res-list"><h3 class="res-title"><a href="https://www.so.com/link?m=abc" data-mdurl="https://ziglang.org/">Zig</a></h3><p><span data-result-summary>s</span></p></li>
    ;
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer hits.deinit(alloc);
    var e = SearchError{ .provider = "", .message = undefined, .message_len = 0 };
    defer for (hits.items) |h| { alloc.free(h.title); alloc.free(h.url); alloc.free(h.snippet); };
    try parseSoResults(alloc, html, &hits, &e);
    try testing.expectEqual(@as(usize, 1), hits.items.len);
    try testing.expectEqualStrings("https://ziglang.org/", hits.items[0].url);
}

test "parseSoMobileResults: jump URL decoded, fanyi skipped" {
    const alloc = testing.allocator;
    const html =
        \\<a href="https://m.so.com/jump?u=https%3A%2F%2Fziglang.org%2F&m=1" data-md='{"b":"title"}'><h3 class="res-title">Home ⚡ Zig</h3><p class="g-main summary">Zero-dependency toolchain</p></a>
        \\<a href="https://m.so.com/jump?u=https%3A%2F%2Ffanyi.so.com%2F%3Fsrc%3Donebox&m=2"><h3 class="res-title">翻译</h3><p class="g-main summary">x</p></a>
        \\<a href="https://m.so.com/jump?u=https%3A%2F%2Fwww.zhihu.com%2Fquestion%2F1&m=3"><h3 class="res-title">如何评价 Zig</h3><p class="g-main summary">知乎讨论</p></a>
    ;
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer hits.deinit(alloc);
    var e = SearchError{ .provider = "", .message = undefined, .message_len = 0 };
    defer for (hits.items) |h| { alloc.free(h.title); alloc.free(h.url); alloc.free(h.snippet); };
    try parseSoMobileResults(alloc, html, &hits, &e);
    try testing.expectEqual(@as(usize, 2), hits.items.len);
    try testing.expectEqualStrings("https://ziglang.org/", hits.items[0].url);
    try testing.expectEqualStrings("Home ⚡ Zig", hits.items[0].title);
    try testing.expectEqualStrings("https://www.zhihu.com/question/1", hits.items[1].url);
}

test "urlPercentDecode: percent signs, plus, plain text" {
    const alloc = testing.allocator;
    const a = try urlPercentDecode(alloc, "https%3A%2F%2Fziglang.org%2F");
    defer alloc.free(a);
    try testing.expectEqualStrings("https://ziglang.org/", a);
    const b = try urlPercentDecode(alloc, "hello+world%21");
    defer alloc.free(b);
    try testing.expectEqualStrings("hello world!", b);
    const c = try urlPercentDecode(alloc, "plain%zz");
    defer alloc.free(c);
    try testing.expectEqualStrings("plain%zz", c);
}

test "parseTavilyResults: hits own their strings (no dangling slices into the JSON arena)" {
    const alloc = std.testing.allocator;
    const payload = "{\"results\":[{\"title\":\"T1\",\"url\":\"https://a.example/1\",\"content\":\"S1\"}," ++
        "{\"title\":\"T2\",\"url\":\"https://a.example/2\",\"content\":\"S2\"}]}";
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer {
        // Exactly webSearch's cleanup. Before the fix the strings were freed
        // TWICE (parsed.deinit, then here) -> malloc abort "pointer being
        // freed was not allocated": the 2026-12-22 web_search crashes.
        for (hits.items) |h| {
            alloc.free(h.title);
            alloc.free(h.url);
            alloc.free(h.snippet);
        }
        hits.deinit(alloc);
    }
    var e = SearchError{ .provider = "", .message = undefined, .message_len = 0 };
    try parseTavilyResults(alloc, payload, &hits, &e);
    try std.testing.expectEqual(@as(usize, 2), hits.items.len);
    // The copies must be independent of the (already released) JSON memory.
    try std.testing.expectEqualStrings("T1", hits.items[0].title);
    try std.testing.expectEqualStrings("https://a.example/2", hits.items[1].url);
    try std.testing.expectEqualStrings("S2", hits.items[1].snippet);
}

test "appendHit: owns the three copies" {
    const alloc = std.testing.allocator;
    var hits = std.ArrayListUnmanaged(SearchHit).empty;
    defer hits.deinit(alloc);
    appendHit(alloc, &hits, "t", "u", "s");
    try std.testing.expectEqual(@as(usize, 1), hits.items.len);
    alloc.free(hits.items[0].title);
    alloc.free(hits.items[0].url);
    alloc.free(hits.items[0].snippet);
}
