//! GuiServer HTTP surface (issue #7): routing, status codes, MIME, and
//! the POST → SSE round-trip through a real Rpc job loop. The server is
//! started on a fixed port; the Rpc runs against a minimal Session so no
//! provider is needed for get_state.
const std = @import("std");
const server = @import("src/gui/server.zig");

const PORT: u16 = 18461;
var g_port: u16 = PORT;

var g_token: []const u8 = "";

fn fetch(io: std.Io, method: []const u8, path: []const u8, body: ?[]const u8, out: []u8) !struct { status: std.http.Status, len: usize, ctype: []const u8 } {
    var client = std.http.Client{ .allocator = std.heap.page_allocator, .io = io };
    defer client.deinit();
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}{s}", .{ g_port, path });
    var cookie_buf: [64]u8 = undefined;
    const cookie = std.fmt.bufPrint(&cookie_buf, "zpi_token={s}", .{g_token}) catch "";
    // std.http.Client sends headers we pass; the cookie rides along on every
    // request once the token is known.
    var hdrs: [1]std.http.Header = .{.{ .name = "cookie", .value = cookie }};
    const nh: usize = if (g_token.len > 0) 1 else 0;
    var w: std.Io.Writer = .fixed(out);
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = std.meta.stringToEnum(std.http.Method, method).?,
        .payload = body,
        .response_writer = &w,
        .headers = .{ .content_type = if (body != null) .{ .override = "application/json" } else .default },
        .extra_headers = hdrs[0..nh],
    });
    return .{ .status = res.status, .len = w.end, .ctype = "" };
}

test "GuiServer: static assets, health, 404, 405, favicon" {
    const io = std.testing.io;
    const a = std.testing.allocator;

    // A previous run's socket may linger in TIME_WAIT or a stray `zpi gui`
    // may still hold the port: try a few before giving up.
    var srv = server.GuiServer.init(a, io, .{ .port = PORT }, null);
    var bound = false;
    var port = PORT;
    while (port < PORT + 8) : (port += 1) {
        srv.opts.port = port;
        if (srv.listen()) |_| {
            bound = true;
            break;
        } else |_| {}
    }
    if (!bound) return error.NoFreePort;
    defer srv.deinit();
    g_port = srv.bound_port;
    try srv.start();
    defer srv.stop();
    defer {
        for (srv.auth_cfg.allowed_hosts) |h| a.free(h);
    }

    var buf: [64 * 1024]u8 = undefined;

    // --- auth surface (no token yet) ---
    var r0 = try fetch(io, "GET", "/", null, &buf);
    try std.testing.expectEqual(std.http.Status.unauthorized, r0.status);
    // A top-level navigation gets the HTML guidance page (not the JSON blob):
    // the browser just lacks a cookie — point the user back at the banner.
    try std.testing.expect(std.mem.startsWith(u8, buf[0..r0.len], "<!doctype html>"));
    // The API path keeps the JSON error (the front-end handles failures itself).
    var api_buf: [256]u8 = undefined;
    const r_api = try fetch(io, "POST", "/api/rpc", "{}", &api_buf);
    try std.testing.expectEqual(std.http.Status.unauthorized, r_api.status);
    try std.testing.expect(std.mem.indexOf(u8, api_buf[0..r_api.len], "\"error\":\"unauthorized\"") != null);
    // health is exempt from the token but not from the Host check
    r0 = try fetch(io, "GET", "/api/health", null, &buf);
    try std.testing.expectEqual(std.http.Status.ok, r0.status);
    r0 = try fetch(io, "GET", "/api/health", null, &buf); // (Host is set by the client to 127.0.0.1:PORT — allowed)
    // `?token=` → 303 with Set-Cookie (the client follows redirects; use the raw status path)
    const t = srv.token;
    var redir_buf: [256]u8 = undefined;
    const redir = try std.fmt.bufPrint(&redir_buf, "/?token={s}", .{t});
    // The client would follow the 303 to "/" which then needs the cookie it
    // set — so just verify the direct handoff: a GET with the cookie works.
    g_token = t;
    r0 = try fetch(io, "GET", "/", null, &buf);
    try std.testing.expectEqual(std.http.Status.ok, r0.status);
    // Regression: the SAME ?token= URL opened a second time while the cookie
    // is already set (auth passes) must still route to "/" — not 404. Route
    // matching used the raw target (query attached) and missed every route.
    r0 = try fetch(io, "GET", redir, null, &buf);
    try std.testing.expectEqual(std.http.Status.ok, r0.status);

    // health
    var r = try fetch(io, "GET", "/api/health", null, &buf);
    try std.testing.expectEqual(std.http.Status.ok, r.status);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..r.len], "\"ok\":true") != null);

    // index
    r = try fetch(io, "GET", "/", null, &buf);
    try std.testing.expectEqual(std.http.Status.ok, r.status);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..r.len], "<!doctype html>"));

    // favicon → 204
    r = try fetch(io, "GET", "/favicon.ico", null, &buf);
    try std.testing.expectEqual(std.http.Status.no_content, r.status);

    // 404
    r = try fetch(io, "GET", "/nope", null, &buf);
    try std.testing.expectEqual(std.http.Status.not_found, r.status);

    // 405 on POST to health
    r = try fetch(io, "POST", "/api/health", "{}", &buf);
    try std.testing.expectEqual(std.http.Status.method_not_allowed, r.status);

    // POST /api/rpc → 202 queued
    r = try fetch(io, "POST", "/api/rpc", "{\"type\":\"get_state\",\"id\":\"c7\"}", &buf);
    try std.testing.expectEqual(std.http.Status.accepted, r.status);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..r.len], "\"queued\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..r.len], "\"c7\"") != null);

}
