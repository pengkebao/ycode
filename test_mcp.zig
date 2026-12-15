//! Unit tests for the MCP client (config parsing + tool-name/schema/result
//! parsing). The live stdio handshake is covered by the E2E harness.

const std = @import("std");
const mcp = @import("src/core/mcp.zig");

test "makeToolName sanitizes" {
    const alloc = std.testing.allocator;
    const a = try mcp.makeToolName(alloc, "my-server", "get_weather");
    defer alloc.free(a);
    try std.testing.expectEqualStrings("mcp__my_server__get_weather", a);
    const b = try mcp.makeToolName(alloc, "srv", "a/b.c-d");
    defer alloc.free(b);
    try std.testing.expectEqualStrings("mcp__srv__a_b_c_d", b);
}

test "parseTools builds owned entries" {
    const alloc = std.testing.allocator;
    const result_json =
        "{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo back\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}}}, {\"name\":\"no-desc\",\"inputSchema\":{\"type\":\"object\"}}]}";
    var tools = try mcp.parseTools(alloc, "mock", result_json);
    defer mcp.freeTools(alloc, &tools);
    try std.testing.expectEqual(@as(usize, 2), tools.len);
    try std.testing.expectEqualStrings("mcp__mock__echo", tools[0].full_name);
    try std.testing.expectEqualStrings("echo", tools[0].raw_name);
    try std.testing.expectEqualStrings("Echo back", tools[0].description);
    try std.testing.expect(std.mem.indexOf(u8, tools[0].input_schema, "text") != null);
    try std.testing.expectEqualStrings("mcp__mock__no_desc", tools[1].full_name);
    try std.testing.expectEqualStrings("", tools[1].description);
    try std.testing.expect(std.mem.indexOf(u8, tools[1].input_schema, "object") != null);
}

test "parseTools empty" {
    const alloc = std.testing.allocator;
    var tools = try mcp.parseTools(alloc, "mock", "{\"tools\":[]}");
    defer mcp.freeTools(alloc, &tools);
    try std.testing.expectEqual(@as(usize, 0), tools.len);
    // Malformed → empty, no crash.
    var tools2 = try mcp.parseTools(alloc, "mock", "not json");
    defer mcp.freeTools(alloc, &tools2);
    try std.testing.expectEqual(@as(usize, 0), tools2.len);
}

test "parseToolCallResult text + isError" {
    const alloc = std.testing.allocator;
    const ok = mcp.parseToolCallResult(alloc,
        "{\"content\":[{\"type\":\"text\",\"text\":\"hello\"},{\"type\":\"text\",\"text\":\"world\"}],\"isError\":false}" );
    try std.testing.expectEqualStrings("hello\nworld", ok.content);
    try std.testing.expect(!ok.is_error);
    alloc.free(ok.content);

    const err = mcp.parseToolCallResult(alloc,
        "{\"content\":[{\"type\":\"text\",\"text\":\"boom\"}],\"isError\":true}" );
    try std.testing.expectEqualStrings("boom", err.content);
    try std.testing.expect(err.is_error);
    alloc.free(err.content);

    const empty = mcp.parseToolCallResult(alloc, "{\"content\":[]}");
    try std.testing.expectEqualStrings("(no output)", empty.content);
    alloc.free(empty.content);
}

test "loadConfig merges user + project (project overrides)" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const root = "/tmp/zpi-mcp-cfg-test";
    _ = std.Io.Dir.cwd().deleteTree(io, root) catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, root) catch {};

    // user mcp.json: two servers.
    const user_dir = try std.fs.path.join(alloc, &.{ root, "agent" });
    defer alloc.free(user_dir);
    try std.Io.Dir.cwd().createDirPath(io, user_dir);
    const user_path = try std.fs.path.join(alloc, &.{ user_dir, "mcp.json" });
    defer alloc.free(user_path);
    const user_json =
        \\{"mcpServers":{
    \\  "alpha":{"command":"python3","args":["a.py"],"description":"user alpha"},
    \\  "beta":{"command":"python3","args":["b.py"],"enabled":true}
    \\}}
    ;
    try writeStr(io, user_path, user_json);

    // project mcp.json: overrides beta (partial: only enabled=false) + adds gamma.
    const proj_dir = try std.fs.path.join(alloc, &.{ root, "proj", ".ycode" });
    defer alloc.free(proj_dir);
    try std.Io.Dir.cwd().createDirPath(io, proj_dir);
    const proj_path = try std.fs.path.join(alloc, &.{ proj_dir, "mcp.json" });
    defer alloc.free(proj_path);
    const proj_json =
        \\{"mcpServers":{
    \\  "beta":{"enabled":false},
    \\  "gamma":{"url":"https://example.com/mcp"}
    \\}}
    ;
    try writeStr(io, proj_path, proj_json);

    const cfgs = try mcp.loadConfig(alloc, io, user_path, proj_path);
    defer mcp.freeConfigs(alloc, cfgs);

    // Expect: alpha (user, stdio), beta (project override → disabled), gamma (project, http).
    try std.testing.expectEqual(@as(usize, 3), cfgs.len);
    const alpha = findCfg(cfgs, "alpha") orelse unreachable;
    try std.testing.expectEqualStrings("python3", alpha.command.?);
    try std.testing.expectEqualStrings("user", alpha.source);
    const beta = findCfg(cfgs, "beta") orelse unreachable;
    try std.testing.expect(!beta.enabled); // overridden by project
    try std.testing.expectEqualStrings("project", beta.source);
    const gamma = findCfg(cfgs, "gamma") orelse unreachable;
    try std.testing.expectEqual(mcp.ServerKind.http, gamma.kind);
    try std.testing.expectEqualStrings("https://example.com/mcp", gamma.url.?);
}

test "loadConfig missing files is empty" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const cfgs = try mcp.loadConfig(alloc, io, "/nonexistent/user.json", "/nonexistent/proj.json");
    defer mcp.freeConfigs(alloc, cfgs);
    try std.testing.expectEqual(@as(usize, 0), cfgs.len);
}

test "parseEntry reads exposure + description" {
    const alloc = std.testing.allocator;
    var p = std.json.parseFromSlice(std.json.Value, alloc,
        "{\"command\":\"node\",\"args\":[\"a.js\"],\"exposure\":\"hidden\",\"description\":\"d\"}", .{}) catch return error.Parse;
    defer p.deinit();
    const cfg = mcp.parseEntry(alloc, "s1", p.value, "user") catch return error.Parse;
    defer mcp.freeConfig(alloc, cfg);
    try std.testing.expectEqualStrings("hidden", cfg.exposure orelse "");
    try std.testing.expectEqualStrings("d", cfg.description orelse "");
    // exposure absent → null (implicit codemode: tools registered)
    var p2 = std.json.parseFromSlice(std.json.Value, alloc, "{\"command\":\"node\"}", .{}) catch return error.Parse;
    defer p2.deinit();
    const cfg2 = mcp.parseEntry(alloc, "s2", p2.value, "user") catch return error.Parse;
    defer mcp.freeConfig(alloc, cfg2);
    try std.testing.expect(cfg2.exposure == null);
}

test "parseEntry reads toolExposure in file order" {
    const alloc = std.testing.allocator;
    var p = std.json.parseFromSlice(std.json.Value, alloc,
        "{\"command\":\"node\",\"exposure\":\"deferred\",\"toolExposure\":{\"get_me\":\"direct\",\"admin_*\":\"hidden\",\"*_v2\":\"direct\"}}", .{}) catch return error.Parse;
    defer p.deinit();
    const cfg = mcp.parseEntry(alloc, "s1", p.value, "user") catch return error.Parse;
    defer mcp.freeConfig(alloc, cfg);
    try std.testing.expectEqual(@as(usize, 3), cfg.tool_exposure.len);
    try std.testing.expectEqualStrings("get_me", cfg.tool_exposure[0].pattern);
    try std.testing.expectEqualStrings("direct", cfg.tool_exposure[0].exposure);
    try std.testing.expectEqualStrings("admin_*", cfg.tool_exposure[1].pattern);
    try std.testing.expectEqualStrings("hidden", cfg.tool_exposure[1].exposure);
    // Non-string values are skipped.
    var p2 = std.json.parseFromSlice(std.json.Value, alloc,
        "{\"command\":\"node\",\"toolExposure\":{\"a\":\"direct\",\"b\":7}}", .{}) catch return error.Parse;
    defer p2.deinit();
    const cfg2 = mcp.parseEntry(alloc, "s2", p2.value, "user") catch return error.Parse;
    defer mcp.freeConfig(alloc, cfg2);
    try std.testing.expectEqual(@as(usize, 1), cfg2.tool_exposure.len);
}

test "toolExposureFor: exact beats pattern, first pattern wins, else server exposure" {
    const alloc = std.testing.allocator;
    const srv = mcp.Server{
        .alloc = alloc,
        .io = std.testing.io,
        .name = "gh",
        .kind = .stdio,
        .exposure = "deferred",
        .tool_exposure = &[_]mcp.ToolExposure{
            .{ .pattern = "get_me", .exposure = "direct" },
            .{ .pattern = "admin_*", .exposure = "hidden" },
            .{ .pattern = "*_v2", .exposure = "direct" },
        },
        .stderr_tail = .init(alloc),
        .http_client = .{ .allocator = alloc, .io = std.testing.io },
    };
    // Exact match.
    try std.testing.expectEqualStrings("direct", srv.toolExposureFor("get_me"));
    // First matching pattern (admin_*) wins over the later *_v2.
    try std.testing.expectEqualStrings("hidden", srv.toolExposureFor("admin_reset_v2"));
    // Later pattern.
    try std.testing.expectEqualStrings("direct", srv.toolExposureFor("search_v2"));
    // Nothing matches → server exposure.
    try std.testing.expectEqualStrings("deferred", srv.toolExposureFor("create_issue"));
    // `*` matches any character including `.` and `_`.
    try std.testing.expectEqualStrings("direct", srv.toolExposureFor("a.b_v2"));
    // No server exposure, no overrides → pi default "codemode".
    const srv2 = mcp.Server{
        .alloc = alloc,
        .io = std.testing.io,
        .name = "x",
        .kind = .stdio,
        .stderr_tail = .init(alloc),
        .http_client = .{ .allocator = alloc, .io = std.testing.io },
    };
    try std.testing.expectEqualStrings("codemode", srv2.toolExposureFor("anything"));
}

test "compactSchema cuts descriptions, keeps structure" {
    const alloc = std.testing.allocator;
    const verbose = "Labels to associate with this issue. NOTE: Only users with push access can set labels for new issues; labels are silently dropped otherwise, so check the token scope first.";
    const schema = try std.fmt.allocPrint(alloc,
        "{{\"type\":\"object\",\"properties\":{{\"labels\":{{\"type\":\"array\",\"items\":{{\"type\":\"string\"}},\"description\":\"{s}\"}},\"kind\":{{\"type\":\"string\",\"enum\":[\"a\",\"b\"],\"description\":\"Short one.\"}}}},\"required\":[\"labels\"]}}",
        .{verbose});
    defer alloc.free(schema);
    const compact = mcp.compactSchema(alloc, schema) orelse return error.CompactFailed;
    defer alloc.free(compact);

    // Structure survives.
    try std.testing.expect(std.mem.indexOf(u8, compact, "\"enum\":[\"a\",\"b\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "\"required\":[\"labels\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "\"items\":{\"type\":\"string\"}") != null);
    // Long description cut with an ellipsis; short one keeps its text minus the trailing period.
    try std.testing.expect(std.mem.indexOf(u8, compact, "…") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "check the token scope first") == null);
    try std.testing.expect(std.mem.indexOf(u8, compact, "\"description\":\"Short one\"") != null);
    // Strictly smaller.
    try std.testing.expect(compact.len < schema.len);

    // Unparseable → null (caller falls back to the full schema).
    try std.testing.expect(mcp.compactSchema(alloc, "not json") == null);
}

test "addServer/removeServer round-trip" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = "/tmp/zpi-mcp-addtest/mcp.json";
    _ = std.Io.Dir.cwd().deleteTree(io, "/tmp/zpi-mcp-addtest") catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, "/tmp/zpi-mcp-addtest") catch {};
    const initial = "{\"mcpServers\":{\"a\":{\"command\":\"node\",\"args\":[\"a.js\"]}}}";
    try writeStr(io, path, initial);
    // add server b
    const replaced = mcp.addServer(alloc, io, path, "b", "{\"command\":\"python\",\"args\":[\"-m\",\"srv\"]}") catch return error.FileError;
    try std.testing.expect(!replaced);
    var entries = try mcp.readServerEntries(alloc, io, path);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    // remove a
    const removed = try mcp.removeServer(alloc, io, path, "a");
    try std.testing.expect(removed);
    for (entries) |e| {
        alloc.free(e.name);
        alloc.free(e.entry_json);
    }
    alloc.free(entries);
    entries = try mcp.readServerEntries(alloc, io, path);
    defer {
        for (entries) |e| {
            alloc.free(e.name);
            alloc.free(e.entry_json);
        }
        alloc.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("b", entries[0].name);
}

test "auth token store/read/remove" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = "/tmp/zpi-mcp-authtest/mcp-auth.json";
    _ = std.Io.Dir.cwd().deleteTree(io, "/tmp/zpi-mcp-authtest") catch {};
    defer _ = std.Io.Dir.cwd().deleteTree(io, "/tmp/zpi-mcp-authtest") catch {};
    const replaced = mcp.storeAuthToken(alloc, io, path, "s1", "tok-1") catch return error.FileError;
    try std.testing.expect(!replaced);
    const t1 = mcp.readAuthToken(alloc, io, path, "s1") orelse return error.NotFound;
    defer alloc.free(t1);
    try std.testing.expectEqualStrings("tok-1", t1);
    // store a second server
    _ = mcp.storeAuthToken(alloc, io, path, "s2", "tok-2") catch return error.FileError;
    const t2 = mcp.readAuthToken(alloc, io, path, "s2") orelse return error.NotFound;
    defer alloc.free(t2);
    try std.testing.expectEqualStrings("tok-2", t2);
    // remove s1; s2 must survive
    const removed = mcp.removeAuthToken(alloc, io, path, "s1") catch return error.FileError;
    try std.testing.expect(removed);
    try std.testing.expect(mcp.readAuthToken(alloc, io, path, "s1") == null);
    const t2b = mcp.readAuthToken(alloc, io, path, "s2") orelse return error.NotFound;
    defer alloc.free(t2b);
    try std.testing.expectEqualStrings("tok-2", t2b);
}

// ── helpers ──────────────────────────────────────────────────────────

fn findCfg(cfgs: []const mcp.ServerConfig, name: []const u8) ?mcp.ServerConfig {
    for (cfgs) |c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
}

fn writeStr(io: std.Io, path: []const u8, content: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return;
    try std.Io.Dir.cwd().createDirPath(io, parent);
    var f = std.Io.Dir.cwd().createFile(io, path, .{}) catch |e| switch (e) {
        error.PathAlreadyExists => return,
        else => return e,
    };
    try f.writePositionalAll(io, content, 0);
    f.close(io);
}
