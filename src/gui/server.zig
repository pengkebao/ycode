//! GuiServer — the `ycode gui` backend: an HTTP server bound to loopback that
//! serves the embedded web UI and bridges browser ↔ Rpc over POST + SSE.
//!
//!   GET  /                      index.html (embedded)
//!   GET  /app.js …              static assets (embedded)
//!   GET  /api/health            {"ok":true,"version":…,"commit":…}   (no auth)
//!   GET  /api/events            SSE: Rpc responses + agent events, one per chunk
//!   POST /api/rpc               body = one JSONL command → 202 {"type":"queued","id":…}
//!
//! Threading: one thread per accepted connection. SSE connections park on
//! the hub (a Semaphore) and wake per event; everything else is served
//! inline and the connection closes. Every request passes auth.zig: Host
//! check, token (cookie or bearer), and in `--host` mode an Origin check.
//!
//! SSE framing is manual (see docs/sse-spike.md): std.http.BodyWriter's
//! chunked mode coalesces the whole body into one chunk, so an event
//! cannot be flushed on its own. We write `<hex>\r\n<data>\r\n` per event
//! on the raw stream writer and flush.

const std = @import("std");
const builtin = @import("builtin");
const sse = @import("sse.zig");
const rpcmod = @import("../core/rpc.zig");
const trustmod = @import("../core/trust.zig");
const agent = @import("../core/agent.zig");
const config = @import("../core/config.zig");
const tools = @import("../tools/registry.zig");
const ss = @import("../core/session_store.zig");
const aiprovider = @import("../ai/provider.zig");
const browser = @import("browser.zig");
const auth = @import("auth.zig");
const approval = @import("approval.zig");

/// Build identity for /api/health. main.zig copies these from the
/// build_info options module at startup (tests leave the defaults).
pub var build_version: []const u8 = "dev";
pub var build_commit: []const u8 = "dev";

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    /// 0 = pick a free port in the ephemeral range.
    port: u16 = 0,
    /// Extra `host:port` values to accept besides the bound address and
    /// its `localhost` alias (remote mode: the public name behind a proxy).
    allow_hosts: []const []const u8 = &.{},
    /// Extra Origins permitted in remote mode (same-origin always allowed).
    allow_origins: []const []const u8 = &.{},
    /// Disable token checks entirely. ONLY for the HTTP-surface tests.
    no_auth: bool = false,
};

const Asset = struct { path: []const u8, mime: []const u8, body: []const u8 };
const JS = "text/javascript; charset=utf-8";
const CSS = "text/css; charset=utf-8";
const PNG = "image/png";
const MANIFEST = "application/manifest+json";
const assets = [_]Asset{
    .{ .path = "/", .mime = "text/html; charset=utf-8", .body = @embedFile("web/index.html") },
    .{ .path = "/app.css", .mime = CSS, .body = @embedFile("web/app.css") },
    .{ .path = "/app.js", .mime = JS, .body = @embedFile("web/app.js") },
    .{ .path = "/state.js", .mime = JS, .body = @embedFile("web/state.js") },
    .{ .path = "/render.js", .mime = JS, .body = @embedFile("web/render.js") },
    .{ .path = "/settings.js", .mime = JS, .body = @embedFile("web/settings.js") },
    .{ .path = "/dialog.js", .mime = JS, .body = @embedFile("web/dialog.js") },
    .{ .path = "/markdown.js", .mime = JS, .body = @embedFile("web/markdown.js") },
    // PWA (issue #21): manifest + service worker + icons. The SW does ALL
    // caching (the server still sends no-store on these, matching the rest).
    .{ .path = "/manifest.webmanifest", .mime = MANIFEST, .body = @embedFile("web/manifest.webmanifest") },
    .{ .path = "/sw.js", .mime = JS, .body = @embedFile("web/sw.js") },
    .{ .path = "/icons/192.png", .mime = PNG, .body = @embedFile("web/icons/192.png") },
    .{ .path = "/icons/512.png", .mime = PNG, .body = @embedFile("web/icons/512.png") },
};

pub fn assets_count() usize {
    return assets.len;
}
pub fn assets_path(i: usize) []const u8 {
    return assets[i].path;
}
pub fn assets_mime(i: usize) []const u8 {
    return assets[i].mime;
}
pub fn assets_body(i: usize) []const u8 {
    return assets[i].body;
}

/// Gate → hub adapter (matches `Gate.notify`'s signature): `ctx` is the
/// `*GuiServer`; the line is broadcast to every SSE subscriber.
pub fn notifyViaHub(ctx: ?*anyopaque, line: []const u8) void {
    const self: *GuiServer = @ptrCast(@alignCast(ctx.?));
    self.hub.publish(self.io, line);
}

/// Tag routing: the line carries `"tag": N`.
const TAG_UNSET: u32 = 0;

/// A tagged JsonSink: wraps every line as `{"tag":N,"event":<line>}` so the
/// frontend can route events to the tab that owns them. One per Rpc.
pub const TagSink = struct {
    server: *GuiServer,
    tag: u32,

    pub fn sink(self: *TagSink) agent.JsonSink {
        return .{ .ctx = self, .write = write };
    }

    fn write(ctx: ?*anyopaque, line: []const u8) void {
        const self: *TagSink = @ptrCast(@alignCast(ctx.?));
        var buf: [40]u8 = undefined;
        const prefix = std.fmt.bufPrint(&buf, "{{\"tag\":{d},\"event\":", .{self.tag}) catch return;
        var out = std.array_list.Managed(u8).init(self.server.alloc);
        defer out.deinit();
        out.appendSlice(prefix) catch return;
        out.appendSlice(line) catch return;
        out.appendSlice("}") catch return;
        self.server.hub.publish(self.server.io, out.items);
    }
};

const common_headers = [_]std.http.Header{
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
};

// ---- web file panel helpers (server-level, unit-testable) ----------------

/// MIME guess for a project file. `inline_ok` = safe to render in the
/// browser (preview); everything else downloads. Note .html/.svg are
/// deliberately NOT inline: stored HTML/SVG can run script in the panel's
/// origin (stored-XSS). nosniff is set on every response.
const PanelMime = struct { type: []const u8, inline_ok: bool };
fn mimeForPath(path: []const u8) PanelMime {
    const ext = std.fs.path.extension(path);
    const map = [_]struct { e: []const u8, m: []const u8, inl: bool }{
        .{ .e = ".txt", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".md", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".json", .m = "application/json", .inl = true },
        .{ .e = ".zig", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".js", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".ts", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".css", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".py", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".go", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".rs", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".sh", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".yaml", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".yml", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".toml", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".log", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".csv", .m = "text/plain; charset=utf-8", .inl = true },
        .{ .e = ".png", .m = "image/png", .inl = true },
        .{ .e = ".jpg", .m = "image/jpeg", .inl = true },
        .{ .e = ".jpeg", .m = "image/jpeg", .inl = true },
        .{ .e = ".gif", .m = "image/gif", .inl = true },
        .{ .e = ".webp", .m = "image/webp", .inl = true },
        .{ .e = ".pdf", .m = "application/pdf", .inl = true },
    };
    for (map) |e| {
        if (std.ascii.eqlIgnoreCase(ext, e.e)) return .{ .type = e.m, .inline_ok = e.inl };
    }
    return .{ .type = "application/octet-stream", .inline_ok = false };
}

/// Percent-encode a filename for the RFC 5987 `filename*` parameter
/// (unreserved = ALPHA / DIGIT / `-._~`; everything else %XX). Owned.
fn urlEncodePathComponent(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    errdefer o.deinit(alloc);
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
            c == '-' or c == '.' or c == '_' or c == '~';
        if (ok) {
            try o.append(alloc, c);
        } else {
            try o.print(alloc, "%{X:0>2}", .{c});
        }
    }
    return o.toOwnedSlice(alloc);
}

/// Strip path-hostile characters from an uploaded FILENAME: control
/// characters out, leading dots collapsed (".." and hidden files),
/// everything else kept (unicode names are fine). Returns a subslice.
fn stripDangerousName(name: []const u8) []const u8 {
    var s = name;
    while (s.len > 0 and (s[0] == '.')) s = s[1..]; // ".."/".hidden"
    // Trim trailing dots/spaces (Windows-hostile artifacts).
    while (s.len > 0 and (s[s.len - 1] == '.' or s[s.len - 1] == ' ')) s = s[0 .. s.len - 1];
    // Reject if any control character remains.
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return "";
    }
    return s;
}

/// `report.pdf` exists → `report(1).pdf`, `report(2).pdf`, … Returns the
/// first free absolute path (owned; falls back to a copy of `abs`).
fn uniqueUploadPath(alloc: std.mem.Allocator, io: std.Io, abs: []const u8) ![]u8 {
    const cwd_dir = std.Io.Dir.cwd();
    const free = if (cwd_dir.access(io, abs, .{})) |_| false else |_| true;
    if (free) return alloc.dupe(u8, abs);
    const dir = std.fs.path.dirname(abs) orelse ".";
    const base = std.fs.path.basename(abs);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    const stem = if (dot) |d| (if (d == 0) base else base[0..d]) else base;
    const ext = if (dot) |d| (if (d == 0) "" else base[d..]) else "";
    var n: u32 = 1;
    while (n < 1000) : (n += 1) {
        const candidate = try std.fmt.allocPrint(alloc, "{s}/{s}({d}){s}", .{ dir, stem, n, ext });
        const cand_free = if (cwd_dir.access(io, candidate, .{})) |_| false else |_| true;
        if (cand_free) return candidate;
        alloc.free(candidate);
    }
    return alloc.dupe(u8, abs);
}

pub const TabFactory = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: *config.Config,
    registry: *tools.Registry,
    sessions_dir: []const u8,
    cwd_abs: []const u8,
    home_dir: ?[]const u8,
    project_trusted: bool,
    /// The trust store (borrowed from main): per-tab Rpcs carry it so a
    /// tab's set_trust resolves decisions for projects other than the
    /// boot cwd too.
    trust_store: ?*trustmod.Store,
};

pub const TagSlot = struct {
    tag: u32,
    rpc: *rpcmod.Rpc,
    thread: ?std.Thread = null,
    tag_sink: TagSink,
};

pub const GuiServer = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    hub: sse.SseHub,
    /// Null in tests of the HTTP surface alone; `ycode gui` always sets it.
    rpc: ?*rpcmod.Rpc = null,
    /// Multi-session: tab N owns rpcs[N] (its own Session/Rpc/job thread).
    /// Tag 0 = the boot Rpc (rpc above), 1.. = opened later. The frontend
    /// addresses a tab by its tag; enqueue routes by it.
    tags: std.ArrayListUnmanaged(TagSlot) = .empty,
    tags_mutex: std.Io.Mutex = .init,
    next_tag: u32 = 1,
    /// Approval gate; the server routes POST /api/approve to it. Null = no
    /// approval mode (the endpoint answers 404).
    approval: ?*approval.Gate = null,
    /// The boot process pid (stamped by main.zig) for tab lock owners.
    boot_pid: i64 = 0,
    /// Boot instant in ms, computed once and reused for the sw.js VERSION
    /// stamp (see swStamp) and /api/health "boot" so the frontend can detect
    /// that the binary behind the page was restarted/upgraded.
    boot_ms: u64 = 0,
    /// Tag-0 sink: wraps the BOOT rpc's events as {"tag":0,...} like every
    /// other tab (an untagged stream would bypass the frontend's tab filter).
    boot_sink: TagSink = .{ .server = undefined, .tag = 0 },
    /// Multi-session tab factory: everything needed to build a new Rpc
    /// (Session/provider/registry) when the frontend opens a tab. Set by
    /// main.zig after the server is constructed; null = open_tab rejected.
    tab_factory: ?TabFactory = null,
    listener: std.Io.net.Server = undefined,
    bound_port: u16 = 0,
    token_buf: [32]u8 = undefined,
    token: []const u8 = "",
    /// host:port strings accepted by the Host check, computed at listen().
    hosts_buf: [12][]const u8 = undefined,
    auth_cfg: auth.Config = undefined,
    quitting: std.atomic.Value(bool) = .init(false),
    accept_thread: ?std.Thread = null,
    conns: std.atomic.Value(usize) = .init(0),

    pub fn init(alloc: std.mem.Allocator, io: std.Io, opts: Options, rpc: ?*rpcmod.Rpc) GuiServer {
        var self = GuiServer{ .alloc = alloc, .io = io, .opts = opts, .hub = sse.SseHub.init(alloc), .rpc = rpc };
        self.token = auth.generateToken(io, &self.token_buf);
        return self;
    }

    /// Repoint `token` at THIS instance's token_buf. init() returns
    /// GuiServer BY VALUE: the token slice set there pointed into the
    /// CONSTRUCTOR's stack copy, so with the final address known the slice
    /// must be re-derived (same pattern as Rpc.installContextGuard).
    /// configureAuth re-reads token_buf directly (below), and
    /// setFixedToken keeps token/token_buf in sync post-listen.
    pub fn fixTokenPointer(self: *GuiServer) void {
        self.token = self.token_buf[0..32];
    }

    /// Pin the token (e.g. from `YCODE_GUI_TOKEN` for a long-running service
    /// whose URL must survive restarts). Must be 32 hex chars; anything
    /// else is ignored so a typo cannot weaken the token.
    pub fn setFixedToken(self: *GuiServer, candidate: []const u8) bool {
        if (!auth.isTokenFormat(candidate)) return false;
        @memcpy(&self.token_buf, candidate);
        self.token = self.token_buf[0..32];
        return true;
    }

    /// Fill hosts_buf / auth_cfg once the port is known.
    fn configureAuth(self: *GuiServer, alloc: std.mem.Allocator) void {
        const remote = !std.mem.eql(u8, self.opts.host, "127.0.0.1") and !std.mem.eql(u8, self.opts.host, "::1") and !std.mem.eql(u8, self.opts.host, "localhost");
        var n: usize = 0;
        self.hosts_buf[n] = std.fmt.allocPrint(alloc, "{s}:{d}", .{ self.opts.host, self.bound_port }) catch "";
        n += 1;
        // The loopback alias: 127.0.0.1 ↔ localhost (browsers may use either).
        if (std.mem.eql(u8, self.opts.host, "127.0.0.1")) {
            self.hosts_buf[n] = std.fmt.allocPrint(alloc, "localhost:{d}", .{self.bound_port}) catch "";
            n += 1;
        }
        // Anything the operator allowed (remote mode: the public name).
        for (self.opts.allow_hosts) |h| {
            if (n >= self.hosts_buf.len) break;
            self.hosts_buf[n] = h;
            n += 1;
        }
        const wildcard = std.mem.eql(u8, self.opts.host, "0.0.0.0") or std.mem.eql(u8, self.opts.host, "::") or std.mem.eql(u8, self.opts.host, "::0");
        // init() returns by value: the token slice points into the
        // constructor's stack copy. auth_cfg must pin THIS instance's
        // token_buf — the token check reads it from the accept thread on
        // every request, long after that stack frame is gone.
        self.token = self.token_buf[0..32];
        self.auth_cfg = .{
            .token = self.token_buf[0..32],
            .allowed_hosts = self.hosts_buf[0..n],
            .allowed_origins = self.opts.allow_origins,
            .remote = remote,
            .any_host = wildcard,
        };
    }

    /// Bind. With port 0, tries up to 16 random ports in [20000, 60000).
    pub fn listen(self: *GuiServer) !void {
        if (self.opts.port != 0) {
            self.listener = try self.bind(self.opts.port);
            self.bound_port = self.opts.port;
            self.configureAuth(self.alloc);
            return;
        }
        var attempt: usize = 0;
        var last_err: anyerror = error.AddressInUse;
        while (attempt < 16) : (attempt += 1) {
            var rnd: [2]u8 = undefined;
            self.io.random(&rnd);
            const port: u16 = 20000 + @as(u16, std.mem.readInt(u16, &rnd, .little)) % 40000;
            self.listener = self.bind(port) catch |e| {
                last_err = e;
                continue;
            };
            self.bound_port = port;
            self.configureAuth(self.alloc);
            return;
        }
        return last_err;
    }

    fn bind(self: *GuiServer, port: u16) !std.Io.net.Server {
        var addr = try std.Io.net.IpAddress.parseIp4(self.opts.host, port);
        return addr.listen(self.io, .{ .reuse_address = true });
    }

    /// Spawn the accept loop. Returns immediately.
    pub fn start(self: *GuiServer) !void {
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    /// Stop: wake SSE waiters, close the listener, wait for the accept
    /// thread. Connection threads finish their current request and exit.
    pub fn stop(self: *GuiServer) void {
        if (self.quitting.swap(true, .acq_rel)) return;
        self.hub.close(self.io);
        if (self.rpc) |r| r.requestStop();
        self.listener.deinit(self.io); // unblocks accept()
        if (self.accept_thread) |t| t.join();
        self.accept_thread = null;
    }

    pub fn deinit(self: *GuiServer) void {
        // Shut down every tab: stop job loops, join threads, free all.
        for (self.tags.items) |slot| {
            slot.rpc.requestStop();
            slot.rpc.session.requestAbort();
            if (slot.thread) |t| t.join();
            const session = slot.rpc.session;
            if (session.store) |st| st.deinit();
            session.deinit();
            self.alloc.destroy(session);
            slot.rpc.deinit();
            self.alloc.destroy(slot.rpc);
        }
        self.tags.deinit(self.alloc);
        self.hub.deinit(self.io);
    }

    fn acceptLoop(self: *GuiServer) void {
        while (!self.quitting.load(.acquire)) {
            const stream = self.accept(self.io) catch |e| switch (e) {
                error.SocketNotListening => return, // stop() closed us
                else => continue,
            };
            _ = self.conns.fetchAdd(1, .monotonic);
            // NO stack_size override: the platform default (8 MB on macOS).
            // Read-only RPC commands run INLINE on this connection thread
            // (get_state / list_projects → std.Io reader frames), and Zig's
            // std.Io call chain puts large per-frame buffers on the stack —
            // 256 KB and even 2 MB overflowed it (KERN_PROTECTION_FAILURE,
            // observed in mem.sort and inside execJobType's switch).
            const th = std.Thread.spawn(.{}, handleConn, .{ self, stream }) catch {
                stream.close(self.io);
                _ = self.conns.fetchSub(1, .monotonic);
                continue;
            };
            th.detach();
        }
    }

    fn accept(self: *GuiServer, io: std.Io) !std.Io.net.Stream {
        return self.listener.accept(io);
    }

    /// The URL to open: `http://<host>:<port>/?token=…`. The server answers
    /// with a 303 to the clean path and sets the cookie, so the token lives
    /// in the URL only for this one navigation.
    pub fn url(self: *GuiServer, buf: []u8) []const u8 {
        return self.urlWith(self.opts.host, buf);
    }

    /// Same, without the token (for /api/health probing and the banner).
    pub fn baseUrl(self: *GuiServer, buf: []u8) []const u8 {
        return self.baseUrlWith(self.opts.host, buf);
    }

    /// `host` may differ from the bound address (0.0.0.0 → 127.0.0.1).
    pub fn urlWith(self: *GuiServer, host: []const u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://{s}:{d}/?token={s}", .{ host, self.bound_port, self.token }) catch "";
    }

    pub fn baseUrlWith(self: *GuiServer, host: []const u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://{s}:{d}/", .{ host, self.bound_port }) catch "";
    }

    /// A JsonSink that broadcasts every line to the SSE hub. Plug it into
    /// `Session.json_sink` (agent events) and `Rpc.out_sink` (responses).
    pub fn hubSink(self: *GuiServer) agent.JsonSink {
        return .{ .ctx = self, .write = hubSinkWrite };
    }

    fn hubSinkWrite(ctx: ?*anyopaque, line: []const u8) void {
        const self: *GuiServer = @ptrCast(@alignCast(ctx.?));
        self.hub.publish(self.io, line);
    }

    // ---- per-connection -----------------------------------------------------

    fn handleConn(self: *GuiServer, stream: std.Io.net.Stream) void {
        defer {
            stream.close(self.io);
            _ = self.conns.fetchSub(1, .monotonic);
        }
        var read_buf: [16 * 1024]u8 = undefined;
        var write_buf: [4 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);

        // Keep-alive: serve requests until the peer closes or errors.
        while (!self.quitting.load(.acquire)) {
            var req = http.receiveHead() catch return;
            const kept = self.dispatch(&req, stream, &writer.interface) catch return;
            if (!kept) return;
        }
    }

    /// Route one request. Returns false when the connection must close
    /// (SSE took the stream, or the client asked for HTTP/1.0-style close).
    fn dispatch(self: *GuiServer, req: *std.http.Server.Request, stream: std.Io.net.Stream, writer: *std.Io.Writer) !bool {
        const target = req.head.target;
        const method = req.head.method;
        // Route matching must use the PATH, not the raw target: a request
        // like /?token=… carries the query on the target, and every route
        // below compares the target exactly — with the query attached the
        // comparison misses and the request falls through to 404. (Reproduced
        // as "open the ?token= URL a second time while the cookie is already
        // set": auth passes, then no route matches.) The 303 handoff only
        // worked before because auth short-circuited it first.
        const path = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target;

        // Auth (spec §7): Host always; Origin in remote mode; token for
        // everything except /api/health and the PWA shell files; `?token=` on
        // a GET trades for a cookie. /sw.js + /manifest.webmanifest are fetched
        // by the browser BEFORE the user has the token cookie (SW registration
        // runs at page load on the unauthenticated redirect), so they must be
        // token-exempt — they contain no secrets (just an icon cache manifest
        // and a cache script), matching /api/health's public treatment.
        if (!self.opts.no_auth) {
            const needs_auth = !std.mem.eql(u8, path, "/api/health") and
                !std.mem.eql(u8, path, "/sw.js") and
                !std.mem.eql(u8, path, "/manifest.webmanifest");
            switch (auth.decide(self.auth_cfg, parseAuthRequest(req), needs_auth)) {
                .allow => {},
                .unauthorized => {
                    // Top-level navigations get a small HTML page explaining
                    // where the token lives instead of a bare 401 JSON blob:
                    // the user can arrive at the clean URL in a fresh
                    // browser/profile, or after the session cookie died with
                    // the previous browser session — the page points them
                    // back to the terminal banner (opening that URL again
                    // re-sets the cookie via the 303 handoff). API calls
                    // keep the JSON body (the front-end handles failures
                    // itself).
                    const ar = parseAuthRequest(req);
                    const is_navigation = ar.method.len > 0 and ar.method[0] == 'G' and
                        !std.mem.eql(u8, ar.path, "/api/rpc") and
                        !std.mem.eql(u8, ar.path, "/api/approve");
                    if (is_navigation) {
                        try req.respond(@embedFile("web/unauthorized.html"), .{
                            .status = .unauthorized,
                            .extra_headers = &.{
                                .{ .name = "cache-control", .value = "no-store" },
                                .{ .name = "content-type", .value = "text/html; charset=utf-8" },
                            },
                        });
                    } else {
                        try req.respond("{\"error\":\"unauthorized\"}", .{
                            .status = .unauthorized,
                            .extra_headers = &common_headers,
                        });
                    }
                    return true;
                },
                .forbidden => |why| {
                    const body = try std.fmt.allocPrint(self.alloc, "{{\"error\":\"forbidden\",\"why\":\"{s}\"}}", .{why});
                    defer self.alloc.free(body);
                    try req.respond(body, .{ .status = .forbidden, .extra_headers = &common_headers });
                    return true;
                },
                .redirect => |location| {
                    var ck: [256]u8 = undefined;
                    const ck_val = auth.cookieHeader(self.auth_cfg, auth.requestIsTls(self.auth_cfg, parseAuthRequest(req)), &ck);
                    try req.respond("", .{
                        .status = .see_other,
                        .extra_headers = &.{
                            .{ .name = "location", .value = location },
                            .{ .name = "set-cookie", .value = ck_val },
                            .{ .name = "cache-control", .value = "no-store" },
                        },
                    });
                    return true;
                },
            }
        }

        if (std.mem.eql(u8, path, "/api/health")) {
            if (method != .GET and method != .HEAD) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            const areq = parseAuthRequest(req);
            if (self.boot_ms == 0) {
                const ns = std.Io.Timestamp.now(self.io, .real).nanoseconds;
                self.boot_ms = @intCast(@divTrunc(ns, std.time.ns_per_ms));
            }
            const plan_json: []const u8 = if (self.rpc) |r| (if (r.session.plan_mode) "true" else "false") else "false";
            const body = try std.fmt.allocPrint(self.alloc, "{{\"ok\":true,\"version\":\"{s}\",\"commit\":\"{s}\",\"boot\":{d},\"planMode\":{s},\"remote\":{},\"tls\":{}}}", .{
                build_version, build_commit, self.boot_ms, plan_json, self.auth_cfg.remote, auth.requestIsTls(self.auth_cfg, areq),
            });
            defer self.alloc.free(body);
            try req.respond(body, .{ .extra_headers = &common_headers });
            return true;
        }

        if (std.mem.eql(u8, path, "/api/events")) {
            if (method != .GET) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            try self.serveEvents(req, stream, writer);
            return false; // stream consumed
        }

        if (std.mem.eql(u8, path, "/api/approve")) {
            if (method != .POST) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            return self.serveApprove(req);
        }

        if (std.mem.eql(u8, path, "/api/rpc")) {
            if (method != .POST) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            return self.serveRpc(req);
        }

        // Web file panel: download a project file (p = project-relative
        // path, tag = which tab's session/project). Upload is POST below.
        if (std.mem.eql(u8, path, "/api/file")) {
            if (method != .GET and method != .HEAD) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            return try self.serveFile(req, target);
        }

        if (std.mem.eql(u8, path, "/api/upload")) {
            if (method != .POST) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            return try self.serveUpload(req);
        }

        // Browsers request this on every navigation; answer 204 so the
        // console stays clean (no favicon shipped).
        if (std.mem.eql(u8, path, "/favicon.ico")) {
            try req.respond("", .{ .status = .no_content, .extra_headers = &common_headers });
            return true;
        }

        for (assets) |a| {
            if (std.mem.eql(u8, path, a.path)) {
                if (method != .GET and method != .HEAD) {
                    try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                    return true;
                }
                const hdrs: []const std.http.Header = &.{
                    .{ .name = "content-type", .value = a.mime },
                    .{ .name = "cache-control", .value = "no-store" },
                    .{ .name = "x-content-type-options", .value = "nosniff" },
                };
                // sw.js: stamp a per-boot VERSION (see swStamp). A constant
                // worker bytes-identical across builds never re-installed,
                // so pages kept cache-first serving the PREVIOUS binary's
                // app/state/render.js until a manual hard-refresh.
                if (std.mem.eql(u8, a.path, "/sw.js")) {
                    const stamped = self.swStamp() catch a.body;
                    defer if (stamped.ptr != a.body.ptr) self.alloc.free(stamped);
                    try req.respond(stamped, .{ .extra_headers = hdrs });
                    return true;
                }
                try req.respond(a.body, .{ .extra_headers = hdrs });
                return true;
            }
        }

        try req.respond("{\"error\":\"not_found\"}", .{ .status = .not_found, .extra_headers = &common_headers });
        return true;
    }

    /// sw.js with a per-boot cache VERSION: replace the `ycode-x.y.z` literal
    /// in `const VERSION = '…'` with `<version>-<boot_ms>` so every restart
    /// (and therefore every new binary) yields different worker bytes and
    /// the browser re-installs + re-caches the shell.
    fn swStamp(self: *GuiServer) ![]u8 {
        const body = blk: {
            for (assets) |a| {
                if (std.mem.eql(u8, a.path, "/sw.js")) break :blk a.body;
            }
            return error.NoSw;
        };
        const marker = std.mem.indexOf(u8, body, "const VERSION = '") orelse return error.NoMarker;
        const vstart = marker + "const VERSION = '".len;
        const end = std.mem.indexOfScalarPos(u8, body, vstart, '\'') orelse return error.NoMarker;
        // The stamp must be STABLE for the lifetime of the process: computed
        // per request it changed on every fetch, so the browser's worker
        // update check saw a different script each time (never settling on
        // one new version to install) and the CACHE name the worker used at
        // install could differ from the one it computed later.
        if (self.boot_ms == 0) {
            const ns = std.Io.Timestamp.now(self.io, .real).nanoseconds;
            self.boot_ms = @intCast(@divTrunc(ns, std.time.ns_per_ms));
        }
        var ms: u64 = self.boot_ms;
        var nbuf: [24]u8 = undefined;
        var nlen: usize = 0;
        if (ms == 0) {
            nbuf[nlen] = '0';
            nlen += 1;
        }
        while (ms > 0) {
            nbuf[nlen] = '0' + @as(u8, @intCast(ms % 10));
            nlen += 1;
            ms /= 10;
        }
        var out = std.array_list.Managed(u8).init(self.alloc);
        errdefer out.deinit();
        try out.appendSlice(body[0..vstart]);
        try out.appendSlice(body[vstart..end]);
        try out.append('-');
        while (nlen > 0) {
            nlen -= 1;
            try out.append(nbuf[nlen]);
        }
        try out.appendSlice(body[end..]);
        return out.toOwnedSlice();
    }

    /// Pull the headers auth looks at off the parsed head.
    fn parseAuthRequest(req: *std.http.Server.Request) auth.Request {
        var r = auth.Request{
            .method = @tagName(req.head.method),
            .path = req.head.target,
            .raw_target = req.head.target,
        };
        if (std.mem.indexOfScalar(u8, r.path, '?')) |q| r.path = r.path[0..q];
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "host")) r.host = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) r.origin = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "cookie")) r.cookie = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) r.authorization = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "x-forwarded-proto")) r.forwarded_proto = h.value;
        }
        return r;
    }

    // ---- POST /api/rpc -----------------------------------------------------

    const MAX_BODY: usize = 1 << 20; // 1 MiB
    const MAX_UPLOAD: usize = 256 << 20; // 256 MiB per file

    /// The Rpc serving `tag` (0 = the boot engine), or null for an unknown
    /// tab. The file panel routes everything by tag so each tab's panel
    /// shows its OWN project's files.
    fn rpcForTag(self: *GuiServer, tag: u32) ?*rpcmod.Rpc {
        if (tag == 0) return self.rpc;
        self.tags_mutex.lock(self.io) catch return null;
        defer self.tags_mutex.unlock(self.io);
        for (self.tags.items) |slot| {
            if (slot.tag == tag) return slot.rpc;
        }
        return null;
    }

    /// Percent-decode a query component in place-ish (small inputs: stack
    /// buffer via the caller). Returns the decoded length. '+' is NOT
    /// treated as space (paths use %20).
    fn pctDecode(out: []u8, src: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < src.len and n < out.len) {
            if (src[i] == '%' and i + 2 < src.len + 0 and i + 2 <= src.len - 1) {
                const hi = std.fmt.charToDigit(src[i + 1], 16) catch {
                    out[n] = src[i];
                    n += 1;
                    i += 1;
                    continue;
                };
                const lo = std.fmt.charToDigit(src[i + 2], 16) catch {
                    out[n] = src[i];
                    n += 1;
                    i += 1;
                    continue;
                };
                out[n] = (hi << 4) | lo;
                n += 1;
                i += 3;
            } else {
                out[n] = src[i];
                n += 1;
                i += 1;
            }
        }
        return n;
    }

    /// GET /api/file?tag=N&p=<url-encoded project-relative path>
    /// Streams the file back. Text/image types inline (panel preview);
    /// everything else downloads. Paths go through the SAME gate as the
    /// RPC commands (resolveUnderRootPub): absolute, `..`, drive/UNC all
    /// refused BEFORE any file is opened.
    fn serveFile(self: *GuiServer, req: *std.http.Server.Request, raw_target: []const u8) !bool {
        const rpc = self.filePanelRpc(raw_target) orelse {
            try req.respond("{\"error\":\"bad_request\"}", .{ .status = .bad_request, .extra_headers = &common_headers });
            return true;
        };
        // &dl=1: FORCE attachment. The download button always sends it —
        // inline responses (text/*, pdf, images) make mobile browsers
        // RENDER the file in a tab instead of saving it, and the "save"
        // that path offers names the file after the URL ("file.txt"),
        // ignoring the a[download] attribute.
        const force_download = std.mem.indexOf(u8, raw_target, "dl=1") != null;
        const rel = self.filePanelPath(raw_target) orelse {
            try req.respond("{\"error\":\"bad_request\"}", .{ .status = .bad_request, .extra_headers = &common_headers });
            return true;
        };
        const root = if (rpc.session.store) |st| st.cwd else rpc.cwd_abs;
        const abs = rpcmod.resolveUnderRootPub(self.alloc, root, rel) catch {
            try req.respond("{\"error\":\"forbidden\"}", .{ .status = .forbidden, .extra_headers = &common_headers });
            return true;
        };
        defer self.alloc.free(abs);
        // Bounded slurp (256 MiB cap): projects' files are far below this;
        // the panel only previews the first 64 KiB anyway, and respond()
        // needs the whole body. openFile+stat first: directories answer
        // 400 instead of a read error.
        const st = std.Io.Dir.cwd().statFile(self.io, abs, .{}) catch {
            try req.respond("{\"error\":\"not_found\"}", .{ .status = .not_found, .extra_headers = &common_headers });
            return true;
        };
        if (st.kind == .directory) {
            try req.respond("{\"error\":\"is_directory\"}", .{ .status = .bad_request, .extra_headers = &common_headers });
            return true;
        }
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, abs, self.alloc, .limited(MAX_UPLOAD)) catch {
            try req.respond("{\"error\":\"io_error\"}", .{ .status = .internal_server_error, .extra_headers = &common_headers });
            return true;
        };
        defer self.alloc.free(data);
        const mime = mimeForPath(abs);
        // Content-Disposition ALWAYS carries the filename (RFC 5987
        // filename* for the UTF-8 name): mobile browsers ignore an empty
        // a[download] and fall back to the URL's last segment — which for
        // /api/file?tag=…&p=… is the literal name "file.txt". inline keeps
        // the browser rendering in-page; attachment downloads. dl=1 (the
        // panel's download button) forces attachment even for inline types:
        // a text/plain or pdf marked inline is RENDERED, not saved, and the
        // save-as that path offers names it "file.txt".
        const base = std.fs.path.basename(abs);
        var disp_buf: [768]u8 = undefined;
        const disposition: []const u8 = blk: {
            const enc = urlEncodePathComponent(self.alloc, base) catch "file";
            defer if (enc.len > 4) self.alloc.free(@constCast(enc));
            const word = if (mime.inline_ok and !force_download) "inline" else "attachment";
            break :blk std.fmt.bufPrint(&disp_buf, "{s}; filename*=UTF-8''{s}", .{ word, enc }) catch "inline";
        };

        // Bounded slurp cap lives above (the panel only previews 64 KiB;
        // respond() needs the whole body).
        var size_buf: [24]u8 = undefined;
        try req.respond(data, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = mime.type },
                .{ .name = "content-disposition", .value = disposition },
                .{ .name = "cache-control", .value = "no-store" },
                .{ .name = "x-content-type-options", .value = "nosniff" },
                .{ .name = "content-length", .value = std.fmt.bufPrint(&size_buf, "{d}", .{data.len}) catch "0" },
            },
        });
        return true;
    }

    /// POST /api/upload with headers X-Tag (tab) and X-File-Path (project-
    /// relative destination; basename-only is enforced). Body = raw bytes.
    /// A name collision auto-renames report.pdf → report(1).pdf. On success
    /// a file_uploaded event rides the SSE stream so the panel refreshes
    /// and the transcript notes the upload for the agent to see.
    fn serveUpload(self: *GuiServer, req: *std.http.Server.Request) !bool {
        var tag: u32 = 0;
        var name_buf: [512]u8 = undefined;
        var name_len: usize = 0;
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "x-tag")) {
                tag = std.fmt.parseInt(u32, std.mem.trim(u8, h.value, " "), 10) catch 0;
            }
            if (std.ascii.eqlIgnoreCase(h.name, "x-file-path")) {
                // The browser sends encodeURIComponent(name): header values
                // cannot carry non-ISO-8859-1 bytes (CJK names would throw
                // in fetch() before the request even leaves the page).
                const v = std.mem.trim(u8, h.value, " ");
                const n = pctDecode(name_buf[0..], v);
                name_len = n;
            }
        }
        const rpc = self.rpcForTag(tag) orelse {
            try req.respond("{\"error\":\"no_such_tab\"}", .{ .status = .bad_request, .extra_headers = &common_headers });
            return true;
        };
        if (name_len == 0) {
            try req.respond("{\"error\":\"missing_x_file_path\"}", .{ .status = .bad_request, .extra_headers = &common_headers });
            return true;
        }
        // Only a basename: the panel uploads into the project ROOT. Strip
        // any directory components the client might have sent. (indexOf
        // returns null when absent → keep the WHOLE string; an `orelse 0`+1
        // here sliced the first character off every plain name: "t.txt" →
        // "txt".)
        const raw_name = blk: {
            const s = name_buf[0..name_len];
            const cut1 = std.mem.lastIndexOfScalar(u8, s, '/');
            const cut2 = std.mem.lastIndexOfScalar(u8, s, '\\');
            const cut = if (cut1 == null and cut2 == null) 0 else @max(cut1 orelse 0, cut2 orelse 0) + 1;
            break :blk s[cut..];
        };
        const clean = stripDangerousName(raw_name);
        if (clean.len == 0) {
            try req.respond("{\"error\":\"bad_file_name\"}", .{ .status = .bad_request, .extra_headers = &common_headers });
            return true;
        }
        const root = if (rpc.session.store) |st| st.cwd else rpc.cwd_abs;
        const abs = rpcmod.resolveUnderRootPub(self.alloc, root, clean) catch {
            try req.respond("{\"error\":\"forbidden\"}", .{ .status = .forbidden, .extra_headers = &common_headers });
            return true;
        };
        defer self.alloc.free(abs);
        // Auto-rename on collision: report.pdf → report(1).pdf.
        const final_abs = uniqueUploadPath(self.alloc, self.io, abs) catch abs;
        defer self.alloc.free(final_abs);

        const body_reader = req.readerExpectNone(&.{});
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.alloc);
        body_reader.appendRemaining(self.alloc, &body, .limited(MAX_UPLOAD)) catch |e| switch (e) {
            error.StreamTooLong => {
                try req.respond("{\"error\":\"too_large\"}", .{ .status = .payload_too_large, .extra_headers = &common_headers });
                return true;
            },
            else => return false,
        };
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = final_abs, .data = body.items }) catch {
            try req.respond("{\"error\":\"write_failed\"}", .{ .status = .internal_server_error, .extra_headers = &common_headers });
            return true;
        };
        // Report the FINAL name (collision may have renamed it).
        const final_name = std.fs.path.basename(final_abs);
        const path_esc = jsonEscapePtr(self.alloc, final_name) catch "\"\"";
        defer if (path_esc.len > 2) self.alloc.free(path_esc);
        const ev = try std.fmt.allocPrint(self.alloc, "{{\"type\":\"file_uploaded\",\"tag\":{d},\"path\":{s},\"size\":{d}}}", .{ tag, path_esc, body.items.len });
        defer self.alloc.free(ev);
        self.hub.publish(self.io, ev);
        const resp = try std.fmt.allocPrint(self.alloc, "{{\"ok\":true,\"path\":{s},\"size\":{d}}}", .{ path_esc, body.items.len });
        defer self.alloc.free(resp);
        try req.respond(resp, .{ .extra_headers = &common_headers });
        return true;
    }

    /// /api/file?query — pull tag + p out of the raw target's query string.
    fn filePanelRpc(self: *GuiServer, raw_target: []const u8) ?*rpcmod.Rpc {
        const q = std.mem.indexOfScalar(u8, raw_target, '?') orelse return null;
        const query = raw_target[q + 1 ..];
        var tag: u32 = 0;
        var fit = std.mem.splitScalar(u8, query, '&');
        while (fit.next()) |pair| {
            if (std.mem.startsWith(u8, pair, "tag=")) {
                tag = std.fmt.parseInt(u32, pair[4..], 10) catch 0;
            }
        }
        return self.rpcForTag(tag);
    }

    /// The `p` query parameter, percent-decoded into an owned buffer.
    fn filePanelPath(self: *GuiServer, raw_target: []const u8) ?[]u8 {
        const q = std.mem.indexOfScalar(u8, raw_target, '?') orelse return null;
        const query = raw_target[q + 1 ..];
        var fit = std.mem.splitScalar(u8, query, '&');
        while (fit.next()) |pair| {
            if (std.mem.startsWith(u8, pair, "p=")) {
                const enc = pair[2..];
                var buf = self.alloc.alloc(u8, enc.len + 1) catch return null;
                const n = pctDecode(buf, enc);
                return buf[0..n];
            }
        }
        return null;
    }

    /// POST /api/approve {"callId":"…","allow":true|false} → 200, or 404
    /// when no such pending call (already decided / unknown id).
    fn serveApprove(self: *GuiServer, req: *std.http.Server.Request) !bool {
        const gate = self.approval orelse {
            try req.respond("{\"error\":\"not_found\"}", .{ .status = .not_found, .extra_headers = &common_headers });
            return true;
        };
        const body_reader = req.readerExpectNone(&.{});
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.alloc);
        body_reader.appendRemaining(self.alloc, &body, .limited(MAX_BODY)) catch |e| switch (e) {
            error.StreamTooLong => {
                try req.respond("{\"error\":\"too_large\"}", .{ .status = .payload_too_large, .extra_headers = &common_headers });
                return true;
            },
            else => return false,
        };
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, body.items, .{}) catch {
            try req.respond("{\"error\":\"bad_json\"}", .{ .status = .bad_request, .extra_headers = &common_headers });
            return true;
        };
        defer parsed.deinit();
        var call_id: []const u8 = "";
        var allow = false;
        if (parsed.value == .object) {
            if (parsed.value.object.get("callId")) |v| {
                if (v == .string) call_id = v.string;
            }
            if (parsed.value.object.get("allow")) |v| {
                if (v == .bool) allow = v.bool;
            }
        }
        if (call_id.len == 0 or !gate.decide(call_id, allow)) {
            try req.respond("{\"error\":\"not_found\"}", .{ .status = .not_found, .extra_headers = &common_headers });
            return true;
        }
        try req.respond("{}", .{ .extra_headers = &common_headers });
        return true;
    }

    fn serveRpc(self: *GuiServer, req: *std.http.Server.Request) !bool {
        // Read the body with a hard cap so a runaway client cannot exhaust
        // memory; over the cap is a 413, not a hang.
        const body_reader = req.readerExpectNone(&.{});
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.alloc);
        body_reader.appendRemaining(self.alloc, &body, .limited(MAX_BODY)) catch |e| switch (e) {
            error.StreamTooLong => {
                try req.respond("{\"error\":\"too_large\"}", .{ .status = .payload_too_large, .extra_headers = &common_headers });
                return true;
            },
            else => return false,
        };
        // `set_approval` is a server-level command (the gate belongs to the
        // GUI, not to Rpc's stdio contract): handle it here and answer on
        // the SSE stream like any other response.
        if (self.handleServerCommand(body.items)) |id_owned| {
            defer self.alloc.free(id_owned);
            const resp = try std.fmt.allocPrint(self.alloc, "{{\"type\":\"queued\",\"id\":\"{s}\"}}", .{id_owned});
            defer self.alloc.free(resp);
            try req.respond(resp, .{ .status = .accepted, .extra_headers = &common_headers });
            return true;
        }
        const id = self.enqueue(body.items);
        defer if (id.len > 0) self.alloc.free(id);
        const esc = jsonEscape(self.alloc, id) catch "";
        defer if (esc.len > 0) self.alloc.free(esc);
        const resp = try std.fmt.allocPrint(self.alloc, "{{\"type\":\"queued\",\"id\":\"{s}\"}}", .{esc});
        defer self.alloc.free(resp);
        try req.respond(resp, .{ .status = .accepted, .extra_headers = &common_headers });
        return true;
    }

    /// Parse just enough of the command to echo its id, then hand the line
    /// to Rpc. The response itself arrives on the SSE stream. Returns an
    /// owned string ("" when the command carries no id).
    fn enqueue(self: *GuiServer, line: []const u8) []const u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch return "";
        defer parsed.deinit();
        if (parsed.value != .object) return "";
        const id = parsed.value.object.get("id") orelse return "";
        if (id != .string) return "";
        // Tag routing: {"tag":N} addresses a specific tab's Rpc. Tag 0 (or
        // absent) = the boot Rpc. Unknown tags are rejected so a stale tab
        // cannot silently drive a closed session.
        var want_tag: u32 = 0;
        if (parsed.value.object.get("tag")) |tv| {
            if (tv == .integer and tv.integer >= 0) want_tag = @intCast(tv.integer);
        }
        if (want_tag == 0) {
            if (self.rpc) |r| r.submit(line);
            return self.alloc.dupe(u8, id.string) catch "";
        }
        self.tags_mutex.lock(self.io) catch return "";
        defer self.tags_mutex.unlock(self.io);
        for (self.tags.items) |slot| {
            if (slot.tag == want_tag) {
                slot.rpc.submit(line);
                return self.alloc.dupe(u8, id.string) catch "";
            }
        }
        return "";
    }

    /// Server-level RPC commands. Returns the (owned) command id when the
    /// command was handled here, null when it should go to Rpc.
    fn handleServerCommand(self: *GuiServer, line: []const u8) ?[]const u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = parsed.value.object;
        const t = obj.get("type") orelse return null;
        if (t != .string) return null;
        const id_v = obj.get("id") orelse return null;
        if (id_v != .string) return null;
        const id = self.alloc.dupe(u8, id_v.string) catch return null;

        // Multi-session tabs.
        if (std.mem.eql(u8, t.string, "get_running")) {
            self.handleGetRunning(id) catch {
                const out = std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"get_running\",\"success\":false}}", .{id}) catch return id;
                defer self.alloc.free(out);
                self.hub.publish(self.io, out);
            };
            return id;
        }
        if (std.mem.eql(u8, t.string, "open_tab")) {
            self.handleOpenTab(parsed.value, id) catch |e| {
                const out = std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"open_tab\",\"success\":false,\"error\":\"{s}\"}}", .{ id, @errorName(e) }) catch return id;
                defer self.alloc.free(out);
                self.hub.publish(self.io, out);
            };
            return id;
        }
        if (std.mem.eql(u8, t.string, "close_tab")) {
            var want: u32 = 0;
            if (obj.get("tag")) |tv| {
                if (tv == .integer and tv.integer >= 1) want = @intCast(tv.integer);
            }
            const ok = self.closeTab(want);
            const out = std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"close_tab\",\"success\":{}}}", .{ id, ok }) catch return id;
            defer self.alloc.free(out);
            self.hub.publish(self.io, out);
            return id;
        }

        if (!std.mem.eql(u8, t.string, "set_approval")) {
            // Not a server-level command: the id dupe would leak (the
            // caller only frees a non-null return).
            self.alloc.free(id);
            return null;
        }
        const gate = self.approval orelse {
            const out = std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"set_approval\",\"success\":false,\"error\":\"approval not available\"}}", .{id}) catch return id;
            defer self.alloc.free(out);
            self.hub.publish(self.io, out);
            return id;
        };
        var enabled = false;
        if (obj.get("enabled")) |v| {
            if (v == .bool) enabled = v.bool;
        }
        gate.setEnabled(enabled);
        const out = std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"set_approval\",\"success\":true,\"data\":{{\"approvalEnabled\":{}}}}}", .{ id, enabled }) catch return id;
        defer self.alloc.free(out);
        self.hub.publish(self.io, out);
        return id;
    }

    /// Every engine's live-turn state: [{tag, sessionId, streaming}]. The
    /// frontend rebuilds its sidebar spinners from this after a page reload
    /// (SSE agent_start events are gone by then) and after each turn ends.
    fn handleGetRunning(self: *GuiServer, id: []const u8) !void {
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        out.appendSlice("{\"type\":\"response\",\"id\":") catch return error.OutOfMemory;
        const id_esc = jsonEscapePtr(self.alloc, id) catch return error.OutOfMemory;
        defer self.alloc.free(id_esc);
        out.appendSlice(id_esc) catch return error.OutOfMemory;
        out.appendSlice(",\"command\":\"get_running\",\"success\":true,\"data\":{\"tabs\":[") catch return error.OutOfMemory;
        var first = true;
        var nbuf: [16]u8 = undefined;
        // Boot engine = tag 0.
        if (self.rpc) |r| {
            if (r.session.store) |st| {
                const sid = jsonEscapePtr(self.alloc, st.id) catch "";
                defer if (sid.len > 0) self.alloc.free(sid);
                out.appendSlice("{\"tag\":0,\"sessionId\":") catch return error.OutOfMemory;
                out.appendSlice(sid) catch return error.OutOfMemory;
                out.appendSlice(",\"streaming\":") catch return error.OutOfMemory;
                out.appendSlice(if (r.session.turn_running.load(.acquire)) "true" else "false") catch return error.OutOfMemory;
                out.appendSlice(",\"compacting\":") catch return error.OutOfMemory;
                out.appendSlice(if (r.session.compacting.load(.acquire)) "true" else "false") catch return error.OutOfMemory;
                out.appendSlice(",\"startedAt\":") catch return error.OutOfMemory;
                const t0 = r.session.turn_started_ms.load(.acquire);
                out.appendSlice(std.fmt.bufPrint(&nbuf, "{d}", .{t0}) catch "0") catch return error.OutOfMemory;
                out.appendSlice("}") catch return error.OutOfMemory;
                first = false;
            }
        }
        self.tags_mutex.lock(self.io) catch {};
        defer self.tags_mutex.unlock(self.io);
        for (self.tags.items) |slot| {
            const st = slot.rpc.session.store orelse continue;
            const sid = jsonEscapePtr(self.alloc, st.id) catch "";
            defer if (sid.len > 0) self.alloc.free(sid);
            if (!first) out.appendSlice(",") catch return error.OutOfMemory;
            first = false;
            out.appendSlice("{\"tag\":") catch return error.OutOfMemory;
            const tn = std.fmt.bufPrint(&nbuf, "{d}", .{slot.tag}) catch "0";
            out.appendSlice(tn) catch return error.OutOfMemory;
            out.appendSlice(",\"sessionId\":") catch return error.OutOfMemory;
            out.appendSlice(sid) catch return error.OutOfMemory;
            out.appendSlice(",\"streaming\":") catch return error.OutOfMemory;
            out.appendSlice(if (slot.rpc.session.turn_running.load(.acquire)) "true" else "false") catch return error.OutOfMemory;
            out.appendSlice(",\"compacting\":") catch return error.OutOfMemory;
            out.appendSlice(if (slot.rpc.session.compacting.load(.acquire)) "true" else "false") catch return error.OutOfMemory;
            out.appendSlice(",\"startedAt\":") catch return error.OutOfMemory;
            const t0 = slot.rpc.session.turn_started_ms.load(.acquire);
            out.appendSlice(std.fmt.bufPrint(&nbuf, "{d}", .{t0}) catch "0") catch return error.OutOfMemory;
            out.appendSlice("}") catch return error.OutOfMemory;
        }
        out.appendSlice("]}}") catch return error.OutOfMemory;
        self.hub.publish(self.io, out.items);
    }

    /// Open a new multi-session tab: build a fresh Session/Rpc for the
    /// requested session file (or a brand-new session when `new_session`),
    /// start its job thread, return the tag on the stream. Each tab is a
    /// fully independent turn engine — concurrent prompts in different tabs
    /// never share state (per-session abort flags from dff31e2 make ■
    /// session-scoped).
    fn handleOpenTab(self: *GuiServer, obj: std.json.Value, id: []const u8) !void {
        const factory = self.tab_factory orelse {
            const out = try std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"open_tab\",\"success\":false,\"error\":\"tabs unavailable\"}}", .{id});
            defer self.alloc.free(out);
            self.hub.publish(self.io, out);
            return;
        };
        const alloc = factory.alloc;
        const io = factory.io;

        // Build the provider/model for the tab: same current model as the
        // boot tab (the model <select> syncs per-tab anyway).
        const boot = self.rpc orelse return error.NoBootRpc;
        const model = boot.session.model; // *const Model — 传指针即可
        const provider = try aiprovider.buildFromModel(alloc, io, model);
        errdefer provider.deinit();
        const session = try alloc.create(agent.Session);
        errdefer alloc.destroy(session);
        session.* = try agent.Session.init(alloc, io, model, factory.registry, provider, "test");
        session.quiet = true;
        // Native permission engine — the SAME wiring main.zig gives the boot
        // session. Without it session.permission stayed null on every tab,
        // execTool skipped the whole permission block, and the Web settings
        // page's rules / mode / approval switch had NO effect on any session
        // opened after startup (rules of any kind ran unimpeded).
        session.permission = &factory.cfg.permission;
        session.permission_mode = &factory.cfg.permission_mode;
        session.permission_debug = @import("../platform.zig").envContains(factory.cfg.environ, "YCODE_DEBUG");
        // Queue delivery modes: read from the live cfg so a tab opened after
        // the settings page saved "one-at-a-time" inherits it (the boot
        // session syncs in cmdSetSetting; a fresh tab would otherwise start
        // at the Session default).
        session.steering_mode_all = factory.cfg.steering_mode_all;
        session.follow_up_mode_all = factory.cfg.follow_up_mode_all;

        const rpc = try alloc.create(rpcmod.Rpc);
        errdefer alloc.destroy(rpc);
        rpc.* = rpcmod.Rpc.init(alloc, io, session, factory.cfg, factory.sessions_dir, factory.cwd_abs, std.Io.File.stdout());
        rpc.installContextGuard();
        rpc.installAbortFlag();
        rpc.configureLock(.gui, self.boot_pid);
        // Trust flag read from the boot Rpc, not the factory snapshot:
        // a web set_trust (settings page) updates the boot Rpc only, and
        // tabs opened after that must see the new decision.
        rpc.configureTrust(factory.trust_store);
        rpc.configureSkills(factory.home_dir, boot.project_trusted);

        // Target: either a fresh session or an existing file.
        const o = switch (obj) {
            .object => |x| x,
            else => return error.BadRequest,
        };
        const cwd_v = o.get("cwd");
        const path_v = o.get("path");
        var opened: []const u8 = "new";
        if (path_v) |pv| {
            if (pv == .string and pv.string.len > 0) {
                const job = rpcmod.Rpc.Job{ .type = "switch_session", .name = try alloc.dupe(u8, pv.string) };
                try rpc.cmdSwitchSessionPub(&job);
                opened = "existing";
            }
        } else if (cwd_v) |cv| {
            if (cv == .string and cv.string.len > 0) {
                const job = rpcmod.Rpc.Job{ .type = "new_session", .cwd = try alloc.dupe(u8, cv.string) };
                rpc.cmdNewSessionPub(&job) catch {};
                opened = "new";
            } else {
                const job = rpcmod.Rpc.Job{ .type = "new_session", .cwd = try alloc.dupe(u8, factory.cwd_abs) };
                rpc.cmdNewSessionPub(&job) catch {};
                opened = "new";
            }
        } else {
            const job = rpcmod.Rpc.Job{ .type = "new_session", .cwd = try alloc.dupe(u8, factory.cwd_abs) };
            rpc.cmdNewSessionPub(&job) catch {};
            opened = "new";
        }

        const tag = blk: {
            self.tags_mutex.lock(io) catch break :blk 0;
            defer self.tags_mutex.unlock(io);
            const t = self.next_tag;
            self.next_tag += 1;
            const sink = TagSink{ .server = self, .tag = t };
            self.tags.append(self.alloc, .{ .tag = t, .rpc = rpc, .thread = null, .tag_sink = sink }) catch break :blk 0;
            break :blk t;
        };
        if (tag == 0) return error.TooManyTabs;
        // Wire sinks AFTER the slot exists (the sink holds a pointer into it
        // via server+tag lookup... actually TagSink is copied into the slot;
        // wire by fetching the slot's sink).
        for (self.tags.items) |*slot| {
            if (slot.tag == tag) {
                session.json_sink = slot.tag_sink.sink();
                rpc.out_sink = slot.tag_sink.sink();
                _ = rpc.acquireInitialLock();
                slot.thread = std.Thread.spawn(.{}, rpcThreadPub, .{rpc}) catch null;
            }
        }

        // Report: tag + the session the tab landed on (header event already
        // flowed via the sink with the tag wrapper).
        const sid = if (session.store) |st| st.id else "";
        const sfile = if (session.store) |st| st.path else "";
        const scwd = session.exec_ctx.cwd;
        const out = try std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"open_tab\",\"success\":true,\"data\":{{\"tag\":{d},\"opened\":\"{s}\",\"sessionId\":\"{s}\",\"sessionFile\":{s},\"cwd\":{s}}}}}", .{ id, tag, opened, sid, jsonEscapePtr(self.alloc, sfile) catch "\"\"", jsonEscapePtr(self.alloc, scwd) catch "\"\"" });
        defer self.alloc.free(out);
        self.hub.publish(self.io, out);
    }

    fn closeTab(self: *GuiServer, want: u32) bool {
        if (want == 0) return false;
        self.tags_mutex.lock(self.io) catch return false;
        var slot_copy: ?TagSlot = null;
        for (self.tags.items, 0..) |slot, i| {
            if (slot.tag == want) {
                slot_copy = slot;
                _ = self.tags.orderedRemove(i);
                break;
            }
        }
        self.tags_mutex.unlock(self.io);
        const slot = slot_copy orelse return false;
        // Stop the turn (background) and the job loop, then free.
        slot.rpc.requestStop();
        slot.rpc.session.requestAbort();
        if (slot.thread) |t| t.join();
        const alloc = self.alloc;
        const session = slot.rpc.session;
        if (session.store) |st| st.deinit();
        session.deinit();
        alloc.destroy(session);
        slot.rpc.deinit();
        alloc.destroy(slot.rpc);
        return true;
    }

    /// Job-loop thread body for tabs (mirrors main.zig's rpcThread).
    fn rpcThreadPub(rpc: *rpcmod.Rpc) void {
        rpc.runJobs();
    }

    /// Escape + quote: returns `"<escaped>"` (owned). null/empty → `""`.
    fn jsonEscapePtr(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
        if (s.len == 0) return alloc.dupe(u8, "\"\"");
        var o: std.ArrayList(u8) = .empty;
        errdefer o.deinit(alloc);
        try o.append(alloc, '"');
        for (s) |c| switch (c) {
            '"' => try o.appendSlice(alloc, "\\\""),
            '\\' => try o.appendSlice(alloc, "\\\\"),
            '\n' => try o.appendSlice(alloc, "\\n"),
            '\r' => try o.appendSlice(alloc, "\\r"),
            '\t' => try o.appendSlice(alloc, "\\t"),
            else => try o.append(alloc, c),
        };
        try o.append(alloc, '"');
        return o.toOwnedSlice(alloc);
    }

    fn jsonEscape(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
        var o: std.ArrayList(u8) = .empty;
        errdefer o.deinit(alloc);
        for (s) |c| switch (c) {
            '"' => try o.appendSlice(alloc, "\\\""),
            '\\' => try o.appendSlice(alloc, "\\\\"),
            '\n' => try o.appendSlice(alloc, "\\n"),
            else => {
                if (c < 0x20) {
                    try o.print(alloc, "\\u{x:0>4}", .{c});
                } else {
                    try o.append(alloc, c);
                }
            },
        };
        return o.toOwnedSlice(alloc);
    }

    // ---- GET /api/events (SSE) ---------------------------------------------

    fn serveEvents(self: *GuiServer, req: *std.http.Server.Request, stream: std.Io.net.Stream, writer: *std.Io.Writer) !void {
        _ = stream;
        _ = req;
        const io = self.io;
        const sub = self.hub.subscribe(io, null) catch return;
        defer self.hub.removeIo(io, sub);

        const out = writer;
        // Response head, written by hand (see module doc).
        out.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncache-control: no-cache\r\nconnection: close\r\ntransfer-encoding: chunked\r\nx-content-type-options: nosniff\r\n\r\n") catch return;
        out.flush() catch return;
        if (!writeChunk(out, "retry: 1000\n\n")) return;

        const ping = sse.timeout(15_000);
        while (!self.quitting.load(.acquire)) {
            const n = sub.next(io, ping);
            switch (n) {
                .entry => |e| {
                    var hdr: [64]u8 = undefined;
                    const frame = std.fmt.bufPrint(&hdr, "id: {d}\ndata: ", .{e.seq}) catch continue;
                    if (!writeChunkParts(out, &.{ frame, e.line, "\n\n" })) return;
                },
                .timeout => {
                    if (!writeChunk(out, ": ping\n\n")) return;
                },
                .closed => break,
            }
        }
        out.writeAll("0\r\n\r\n") catch {};
        out.flush() catch {};
    }

    fn writeChunk(out: *std.Io.Writer, data: []const u8) bool {
        return writeChunkParts(out, &.{data});
    }

    fn writeChunkParts(out: *std.Io.Writer, parts: []const []const u8) bool {
        var total: usize = 0;
        for (parts) |p| total += p.len;
        var hdr: [16]u8 = undefined;
        const h = std.fmt.bufPrint(&hdr, "{x}\r\n", .{total}) catch return false;
        var vec: [16][]const u8 = undefined;
        var n: usize = 0;
        vec[n] = h;
        n += 1;
        for (parts) |p| {
            vec[n] = p;
            n += 1;
        }
        vec[n] = "\r\n";
        n += 1;
        out.writeVecAll(vec[0..n]) catch return false;
        out.flush() catch return false;
        return true;
    }
};

/// GET /api/health on `url`; true when it answers 200. Used to wait for
/// the accept loop before handing the URL to a browser.
pub fn probeHealth(io: std.Io, base_url: []const u8) bool {
    var client = std.http.Client{ .allocator = std.heap.page_allocator, .io = io };
    defer client.deinit();
    var url_buf: [512]u8 = undefined;
    const health_url = std.fmt.bufPrint(&url_buf, "{s}api/health", .{base_url}) catch return false;
    var body: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&body);
    const res = client.fetch(.{
        .location = .{ .url = health_url },
        .response_writer = &out,
    }) catch return false;
    return res.status == .ok;
}
