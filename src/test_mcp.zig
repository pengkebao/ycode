//! Test root for the MCP client (core/mcp.zig). Lives at the src/ level so
//! it can import core/ and tools/.
const std = @import("std");
const mcp = @import("core/mcp.zig");

test {
    std.testing.refAllDecls(mcp);
}

test "mcp: connectDeadlineMs uses mcp.json timeout, pi default 60 s" {
    try std.testing.expectEqual(@as(u64, 60_000), mcp.connectDeadlineMs(null));
    try std.testing.expectEqual(@as(u64, 5_000), mcp.connectDeadlineMs(5));
    try std.testing.expectEqual(@as(u64, 120_000), mcp.connectDeadlineMs(120));
}

fn entry(alloc: std.mem.Allocator, name: []const u8, json: []const u8) !mcp.ServerConfig {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    return mcp.parseEntry(alloc, name, parsed.value, "user");
}

test "mcp: parseEntry reads timeout (integer, float, absent, invalid)" {
    const alloc = std.testing.allocator;
    // integer seconds
    var cfg = try entry(alloc, "a", "{\"command\":\"node\",\"timeout\":15}");
    try std.testing.expectEqual(@as(?u32, 15), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
    // float seconds
    cfg = try entry(alloc, "b", "{\"command\":\"node\",\"timeout\":2.5}");
    try std.testing.expectEqual(@as(?u32, 2), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
    // absent -> null (pi default 60 applies)
    cfg = try entry(alloc, "c", "{\"command\":\"node\"}");
    try std.testing.expectEqual(@as(?u32, null), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
    // non-positive / non-numeric -> ignored
    cfg = try entry(alloc, "d", "{\"command\":\"node\",\"timeout\":0}");
    try std.testing.expectEqual(@as(?u32, null), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
    cfg = try entry(alloc, "e", "{\"command\":\"node\",\"timeout\":\"60\"}");
    try std.testing.expectEqual(@as(?u32, null), cfg.timeout_s);
    mcp.freeConfig(alloc, cfg);
}


// ── requestOpts bounded wait (deadline / abort) ──────────────────────
// The wedge this guards: playwright-mcp parked on a stale tab stopped
// answering tools/call; the old blocking readLine sat in read(2) forever
// and the tool worker never returned (observed: 6-minute freeze, Esc did
// nothing). requestOpts now bounds the wait with a deadline and an abort
// check, killing the child so the read unblocks.

/// Stub stdio server: answers initialize + tools/list, then HANGS on
/// tools/call (the playwright-mcp wedge). Written to a temp file per run
/// so the test is hermetic.
fn hangServerScript(alloc: std.mem.Allocator, io: std.Io) ![]const u8 {
    const script = std.mem.join(alloc, "\n", &.{
        "#!/usr/bin/env python3",
        "import sys, json",
        "def send(o):",
        "    sys.stdout.write(json.dumps(o) + chr(10))",
        "    sys.stdout.flush()",
        "for line in sys.stdin:",
        "    line = line.strip()",
        "    if not line: continue",
        "    try: req = json.loads(line)",
        "    except Exception: continue",
        "    m = req.get('method', ''); rid = req.get('id')",
        "    if m == 'initialize':",
        "        send({'jsonrpc':'2.0','id':rid,'result':{'protocolVersion':'2025-11-25','capabilities':{'tools':{}},'serverInfo':{'name':'hang','version':'0'}}})",
        "    elif m == 'notifications/initialized':",
        "        pass",
        "    elif m == 'tools/list':",
        "        send({'jsonrpc':'2.0','id':rid,'result':{'tools':[{'name':'hang_tool','description':'hangs','inputSchema':{'type':'object','properties':{}}}]}})",
        "    elif m == 'tools/call':",
        "        pass  # HANG: never respond",
        "    else:",
        "        send({'jsonrpc':'2.0','id':rid,'result':{}})",
    }) catch return error.OutOfMemory;
    const path = std.fs.path.join(alloc, &.{ "/tmp", "ycode-mcp-hang-test.py" }) catch return error.OutOfMemory;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = script });
    alloc.free(script); // content lives in the file now
    return path;
}

fn makeServer(alloc: std.mem.Allocator, io: std.Io, script_path: []const u8) !*mcp.Server {
    const srv = try alloc.create(mcp.Server);
    srv.* = .{
        .alloc = alloc,
        .io = io,
        .name = try alloc.dupe(u8, "hang"),
        .kind = .stdio,
        .command = try alloc.dupe(u8, "python3"),
        .source = try alloc.dupe(u8, "test"),
        .tools = &.{},
        .stderr_tail = .init(alloc),
        .http_client = .{ .allocator = alloc, .io = io },
    };
    const cfg = mcp.ServerConfig{
        .name = "hang",
        .kind = .stdio,
        .command = "python3",
        .args = &.{script_path},
        .timeout_s = 1,
    };
    // Direct spawn + handshake via the package-private path: connectStdio
    // is private, so exercise requestOpts through a minimal connect instead.
    // (initialize/tools/list go through request; the hang test only needs
    // the child's stdin/stdout wired.)
    try mcp.testConnectStdio(srv, cfg);
    return srv;
}

test "mcp: requestOpts deadline kills a hung server (error.Timeout)" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const script = try hangServerScript(alloc, io);
    defer alloc.free(script);
    var srv = try makeServer(alloc, io, script);
    defer alloc.destroy(srv);
    defer srv.deinit();

    // tools/call with a 300ms deadline: the stub never answers, so the
    // deadline must fire, kill the child (EOF unblocks the read), and
    // report error.Timeout.
    const start = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const res = mcp.requestOpts(srv, "tools/call", "{}", .{ .deadline_ms = 300 });
    const elapsed_ms = @divTrunc(std.Io.Timestamp.now(io, .awake).nanoseconds - start, 1_000_000);
    try std.testing.expectError(error.Timeout, res);
    // Generous lower bound (spawn+handshake happened before) and upper
    // bound (no infinite park): 300ms deadline + a little slack.
    try std.testing.expect(elapsed_ms < 5_000);
}

test "mcp: requestOpts abort_check interrupts immediately (error.Aborted)" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const script = try hangServerScript(alloc, io);
    defer alloc.free(script);
    var srv = try makeServer(alloc, io, script);
    defer alloc.destroy(srv);
    defer srv.deinit();

    // Abort flag already set: the poll must return error.Aborted without
    // waiting for the (never-arriving) response.
    var aborted = std.atomic.Value(bool).init(true);
    const check = struct {
        fn f(ctx: ?*anyopaque) bool {
            const v: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
            return v.load(.acquire);
        }
    }.f;
    const res = mcp.requestOpts(srv, "tools/call", "{}", .{
        .deadline_ms = 60_000,
        .abort_check = check,
        .abort_ctx = &aborted,
    });
    try std.testing.expectError(error.Aborted, res);
}
