//! Phase I1 — Command tools: shell commands declared in settings.json and
//! exposed to the model as callable tools (pi's `customTools` subset —
//! pi's come from TypeScript extensions; ycode's are declarative because
//! there is no embedded interpreter).
//!
//! settings.json / .ycode/settings.json (project-trust gated):
//! {
//!   "commandTools": [
//!     { "name": "deploy",
//!       "command": "bash scripts/deploy.sh",
//!       "description": "Deploy the app (args: {target})", 
//!       "schema": { "type": "object", "properties": { "target": { "type": "string" } } } }
//!   ]
//! }
//!
//! Protocol: the tool's JSON arguments are piped to the command's stdin;
//! stdout is the result text (4KB cap); nonzero exit => is_error with
//! stderr appended.

const std = @import("std");
const registry = @import("registry.zig");
const platform = @import("../platform.zig");

pub const CommandTool = struct {
    name: []u8,
    command: []u8,
    description: []u8,
    schema_json: []u8,
    /// "stdin" (default, legacy protocol: the whole JSON args piped to
    /// stdin) or "argv" (the command is a TEMPLATE with ${key} placeholders
    /// replaced by shell-quoted values from the args; the declared schema
    /// properties are the only keys allowed — undeclared args are rejected
    /// before any spawn, so templates cannot be smuggled into).
    args_style: ArgsStyle = .stdin,
    /// Per-tool spawn timeout (seconds); 0 = the 120s default.
    timeout_sec: u32 = 0,
    /// Per-tool stdout capture cap (bytes); 0 = the 4KiB default.
    max_output_bytes: u32 = 0,
};

pub const ArgsStyle = enum { stdin, argv };

pub fn freeAll(alloc: std.mem.Allocator, tools: []CommandTool) void {
    for (tools) |*t| {
        alloc.free(t.name);
        alloc.free(t.command);
        alloc.free(t.description);
        alloc.free(t.schema_json);
    }
    if (tools.len > 0) alloc.free(tools);
}

const DEFAULT_SCHEMA = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}";

/// Parse the "commandTools" array from a parsed settings object.
pub fn parseSettings(alloc: std.mem.Allocator, root: std.json.ObjectMap) []CommandTool {
    var list = std.array_list.Managed(CommandTool).init(alloc);
    const v = root.get("commandTools") orelse return list.toOwnedSlice() catch &.{};
    const arr = switch (v) {
        .array => |a| a,
        else => return list.toOwnedSlice() catch &.{},
    };
    for (arr.items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const name_v = obj.get("name") orelse continue;
        const cmd_v = obj.get("command") orelse continue;
        const name = switch (name_v) {
            .string => |s| s,
            else => continue,
        };
        const command = switch (cmd_v) {
            .string => |s| s,
            else => continue,
        };
        // Name must be a valid tool name ([A-Za-z0-9_], like MCP's
        // makeToolName sanitize rule); invalid entries are skipped entirely.
        if (name.len == 0) continue;
        var name_ok = true;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') {
                name_ok = false;
                break;
            }
        }
        if (!name_ok) continue;
        var description: []const u8 = "";
        if (obj.get("description")) |dv| {
            switch (dv) {
                .string => |s| description = s,
                else => {},
            }
        }
        var schema_json: []const u8 = DEFAULT_SCHEMA;
        if (obj.get("schema")) |sv| {
            schema_json = std.json.Stringify.valueAlloc(alloc, sv, .{}) catch DEFAULT_SCHEMA;
        }
        var args_style: ArgsStyle = .stdin;
        if (obj.get("argsStyle")) |av| {
            if (av == .string and std.mem.eql(u8, av.string, "argv")) args_style = .argv;
        }
        var timeout_sec: u32 = 0;
        if (obj.get("timeoutSec")) |tv| {
            if (tv == .integer and tv.integer > 0) timeout_sec = @intCast(@min(tv.integer, 3600));
        }
        var max_out: u32 = 0;
        if (obj.get("maxOutputBytes")) |mv| {
            if (mv == .integer and mv.integer > 0) max_out = @intCast(@min(mv.integer, 8 << 20));
        }
        list.append(.{
            .name = alloc.dupe(u8, name) catch continue,
            .command = alloc.dupe(u8, command) catch {
                alloc.free(list.items[list.items.len - 1].name);
                continue;
            },
            .description = alloc.dupe(u8, description) catch {
                alloc.free(list.items[list.items.len - 1].name);
                alloc.free(list.items[list.items.len - 1].command);
                continue;
            },
            .schema_json = alloc.dupe(u8, schema_json) catch {
                const last = list.items[list.items.len - 1];
                alloc.free(last.name);
                alloc.free(last.command);
                alloc.free(last.description);
                continue;
            },
            .args_style = args_style,
            .timeout_sec = timeout_sec,
            .max_output_bytes = max_out,
        }) catch {};
    }
    return list.toOwnedSlice() catch &.{};
}

// ---- global registry (the executor resolves the definition by name) ----

var g_tools: []CommandTool = &.{};

/// Resolved env for command spawns (settings "env": {KEY: raw}) — raw
/// values resolved once at registration (literal / "$ENV" / "!command").
pub const EnvVar = struct {
    key: []u8,
    raw: []u8,
};

var g_env_map: ?*std.process.Environ.Map = null;
var g_env_map_alloc: ?std.mem.Allocator = null;

/// Build the env map from settings entries; called once per registration
/// (after global+project merge, so later calls REPLACE earlier ones).
pub fn setEnv(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, entries: []const EnvVar) void {
    if (g_env_map) |old| {
        old.deinit();
        if (g_env_map_alloc) |a| a.destroy(old);
        g_env_map = null;
    }
    if (entries.len == 0) return;
    const arena = alloc.create(std.heap.ArenaAllocator) catch return;
    arena.* = std.heap.ArenaAllocator.init(alloc);
    g_env_map_alloc = alloc;
    const map = alloc.create(std.process.Environ.Map) catch {
        arena.deinit();
        alloc.destroy(arena);
        g_env_map_alloc = null;
        return;
    };
    map.* = .init(arena.allocator());
    for (entries) |e| {
        const resolved = resolveEnvValue(arena.allocator(), io, e.raw, environ) catch continue;
        map.put(e.key, resolved) catch {};
    }
    g_env_map = map;
}

/// literal / "$ENV" / "!command" (apiKey semantics).
fn resolveEnvValue(alloc: std.mem.Allocator, io: std.Io, raw: []const u8, environ: std.process.Environ) ![]const u8 {
    if (raw.len == 0) return "";
    if (raw[0] == '!') {
        const result = std.process.run(alloc, io, .{
            .argv = &.{ "/bin/sh", "-c", raw[1..] },
            .stdout_limit = .limited(1 << 16),
            .stderr_limit = .limited(1 << 12),
        }) catch return "";
        defer alloc.free(result.stdout);
        defer alloc.free(result.stderr);
        return alloc.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
    }
    if (raw[0] == '$') {
        if (platform.envGet(environ, raw[1..])) |v| {
            return alloc.dupe(u8, std.mem.sliceTo(v, 0));
        }
        return "";
    }
    return alloc.dupe(u8, raw);
}

pub fn setGlobal(tools: []CommandTool) void {
    g_tools = tools;
}

pub fn getGlobal() []CommandTool {
    return g_tools;
}

/// Registry `execute` callback: pipe the JSON args to the declared command's
/// stdin; stdout (capped) is the result; nonzero exit => error with stderr.
pub fn execute(tool: *const registry.Tool, args_json: []const u8, ctx: *registry.ExecutionContext) registry.ToolResult {
    const alloc = ctx.alloc;
    const io = ctx.io;
    for (g_tools) |*def| {
        if (!std.mem.eql(u8, def.name, tool.name)) continue;

        // Build the command line. stdin style: the declared command as-is,
        // JSON args piped (legacy protocol). argv style: ${key} placeholders
        // replaced with shell-quoted arg values; keys outside the declared
        // schema properties are rejected up front, so nothing can be
        // smuggled into the command line through the args.
        var final_cmd: []u8 = undefined;
        if (def.args_style == .argv) {
            final_cmd = renderArgvTemplate(alloc, def, args_json) catch |e| switch (e) {
                error.UndeclaredKey => return registry.err(alloc, "args contain keys not declared in the tool schema (argv-style tools only substitute declared properties)"),
                error.MissingRequired => return registry.err(alloc, "missing required args for the tool template"),
                error.BadArgs => return registry.err(alloc, "error: invalid JSON"),
                else => return registry.err(alloc, "template render failed"),
            };
        } else {
            final_cmd = alloc.dupe(u8, def.command) catch return registry.err(alloc, "oom");
        }
        defer alloc.free(final_cmd);

        var argv = [_][]const u8{ "/bin/sh", "-c", final_cmd };
        var child = platform.spawnNoTty(alloc, io, .{
            .argv = &argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .cwd = .{ .path = ctx.cwd },
            .environ_map = if (g_env_map) |m| m else null,
        }) catch {
            return .{ .content = std.fmt.allocPrint(alloc, "command tool '{s}': spawn failed", .{def.name}) catch "", .is_error = true };
        };
        var stdin = child.stdin orelse {
            child.kill(io);
            return registry.err(ctx.alloc, "spawn: no stdin");
        };
        std.Io.File.writeStreamingAll(stdin, io, args_json) catch {};
        stdin.close(io);
        child.stdin = null;
        var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
        var mr: std.Io.File.MultiReader = undefined;
        mr.init(alloc, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer mr.deinit();
        const timeout_s: i64 = if (def.timeout_sec > 0) @intCast(def.timeout_sec) else 120;
        _ = mr.fill(0, .{ .duration = .{ .raw = .fromSeconds(timeout_s), .clock = .real } }) catch {
            child.kill(io);
            mr.fill(0, .none) catch {};
        };
        child.stdout = null;
        child.stderr = null;
        const term = child.wait(io) catch {
            return registry.err(ctx.alloc, "command tool: wait failed");
        };
        const code: i32 = switch (term) {
            .exited => |c| @intCast(c),
            else => -3,
        };
        const out_text = mr.reader(0).buffered();
        const err_text = mr.reader(1).buffered();
        const cap: usize = if (def.max_output_bytes > 0) def.max_output_bytes else 4096;
        const out_take = @min(out_text.len, cap);
        const out_slice = alloc.dupe(u8, out_text[0..out_take]) catch "";
        if (code == 0) {
            if (out_text.len > cap) {
                return .{
                    .content = std.fmt.allocPrint(alloc, "{s}\n…[truncated {d} -> {d} bytes]", .{ out_slice, out_text.len, cap }) catch out_slice,
                    .is_error = false,
                };
            }
            return .{ .content = out_slice, .is_error = false };
        }
        return .{
            .content = std.fmt.allocPrint(alloc, "command tool '{s}' exited {d}\nstdout: {s}\nstderr: {s}", .{
                def.name, code, out_slice, err_text[0..@min(err_text.len, 1024)],
            }) catch out_slice,
            .is_error = true,
        };
    }
    return registry.err(ctx.alloc, "command tool definition vanished");
}

/// Shell-quote `value` for embedding in a /bin/sh -c string: wrap in single
/// quotes, escape embedded quotes as '"'"' (POSIX).
fn shellQuote(alloc: std.mem.Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (value) |c| {
        if (c == '\'') {
            try out.appendSlice(alloc, "'\\''");
        } else {
            try out.append(alloc, c);
        }
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}

/// Replace ${key} placeholders in `def.command` with shell-quoted values
/// from the JSON args object. Only the keys declared in THIS tool's schema
/// properties are accepted; unknown keys are a hard error. Missing required
/// keys error too. Caller frees.
fn renderArgvTemplate(alloc: std.mem.Allocator, def: *const CommandTool, args_json: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch return error.BadArgs;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.BadArgs,
    };

    // Declared property names + required set come from THIS definition's
    // schema_json.
    var declared: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer declared.deinit(alloc);
    var required: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer required.deinit(alloc);
    var sp = std.json.parseFromSlice(std.json.Value, alloc, def.schema_json, .{}) catch return error.BadArgs;
    defer sp.deinit();
    const so = switch (sp.value) {
        .object => |o| o,
        else => return error.BadArgs,
    };
    if (so.get("properties")) |props| {
        if (props == .object) {
            for (props.object.keys()) |k| declared.put(alloc, k, {}) catch {};
        }
    }
    if (so.get("required")) |rq| {
        if (rq == .array) {
            for (rq.array.items) |it| {
                if (it == .string) required.put(alloc, it.string, {}) catch {};
            }
        }
    }
    // Every key in the args must be declared.
    for (obj.keys()) |k| {
        if (!declared.contains(k)) return error.UndeclaredKey;
    }
    // Every required key must be present.
    for (required.keys()) |k| {
        if (obj.get(k) == null) return error.MissingRequired;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < def.command.len) {
        if (def.command[i] == '$' and i + 1 < def.command.len and def.command[i + 1] == '{') {
            const close = std.mem.indexOfScalarPos(u8, def.command, i + 2, '}') orelse {
                try out.append(alloc, def.command[i]);
                i += 1;
                continue;
            };
            const key = def.command[i + 2 .. close];
            if (obj.get(key)) |v| {
                const value_str: []const u8 = switch (v) {
                    .string => |sv| sv,
                    .integer => |n| blk: {
                        var b: [32]u8 = undefined;
                        break :blk std.fmt.bufPrint(&b, "{d}", .{n}) catch "";
                    },
                    .float => |f| blk: {
                        var b: [64]u8 = undefined;
                        break :blk std.fmt.bufPrint(&b, "{d}", .{f}) catch "";
                    },
                    .bool => |b| if (b) "true" else "false",
                    else => return error.UndeclaredKey,
                };
                const quoted = try shellQuote(alloc, value_str);
                defer alloc.free(quoted);
                try out.appendSlice(alloc, quoted);
                i = close + 1;
            } else {
                // Declared but absent (optional key): empty substitution.
                try out.appendSlice(alloc, "''");
                i = close + 1;
            }
        } else {
            try out.append(alloc, def.command[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

// ---- tests ----

const testing = std.testing;

test "parseSettings validates names and fills defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const body =
        \\{ "commandTools": [
        \\  { "name": "deploy", "command": "bash deploy.sh", "description": "Deploy the app",
        \\    "schema": { "type": "object", "properties": { "target": { "type": "string" } } } },
        \\  { "name": "bad name", "command": "x" },
        \\  { "name": "no_cmd" }
        \\] }
    ;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch unreachable;
    defer parsed.deinit();
    const root = parsed.value.object;
    const tools = parseSettings(alloc, root);
    // "bad name" (space) and "no_cmd" (no command) are skipped.
    try testing.expectEqual(@as(usize, 1), tools.len);
    try testing.expectEqualStrings("deploy", tools[0].name);
    try testing.expect(std.mem.indexOf(u8, tools[0].schema_json, "target") != null);
    freeAll(alloc, tools);
}

test "shellQuote escapes embedded quotes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const q = try shellQuote(arena.allocator(), "it's a \"test\"");
    // 'it'\''s a "test"'
    try testing.expect(q[0] == '\'');
    try testing.expect(std.mem.indexOf(u8, q, "'\\''") != null);
    try testing.expect(std.mem.indexOf(u8, q, "test") != null);
}

test "parseSettings reads argv style + limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const body =
        \\{ "commandTools": [
        \\  { "name": "wiki", "command": "wiki-cli search ${query}", "argsStyle": "argv",
        \\    "timeoutSec": 30, "maxOutputBytes": 65536,
        \\    "schema": { "type": "object", "properties": { "query": { "type": "string" } }, "required": ["query"] } }
        \\] }
    ;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch unreachable;
    defer parsed.deinit();
    const tools = parseSettings(alloc, parsed.value.object);
    try testing.expectEqual(@as(usize, 1), tools.len);
    try testing.expectEqual(ArgsStyle.argv, tools[0].args_style);
    try testing.expectEqual(@as(u32, 30), tools[0].timeout_sec);
    try testing.expectEqual(@as(u32, 65536), tools[0].max_output_bytes);
}
