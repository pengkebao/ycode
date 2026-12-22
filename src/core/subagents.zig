//! Native subagents (pi-subagents foreground subset, ycode-native).
//!
//! pi's extension is ~9k lines: detached Node runners, missions, intercom,
//! workflows, watchdogs — infrastructure for npm distribution and background
//! jobs. ycode's single-binary shape needs none of that: a subagent is a
//! child Session with its own context window, system prompt and tool
//! allowlist, run to completion INSIDE the subagent tool call. The result
//! text comes back as the tool result — the parent's context stays clean
//! no matter how much the child read.
//!
//! Definitions: <agent_dir>/agents/<name>.md (user) and
//! <cwd>/.ycode/agents/<name>.md (project, same name shadows user):
//!
//!     ---
//!     name: reviewer
//!     description: Reviews code diffs and plans (when to use it)
//!     tools: read, grep, find, ls          (omit = all default tools)
//!     model: glm-4.6                       (omit = parent's model)
//!     thinking: high                       (off/low/medium/high/max)
//!     ---
//!
//!     Your system prompt body goes here.
//!
//! The model calls: subagent({ agent: "reviewer", task: "review this diff" })
//! and receives the child's final assistant text (truncated). Child turns
//! are silenced (no live output); a one-line progress note streams to the
//! parent's transcript instead.

const std = @import("std");

pub const ThinkingLevel = enum { off, low, medium, high, max };

pub const AgentDef = struct {
    name: []u8,
    description: []u8,
    /// System prompt body (everything below the frontmatter). Owned.
    prompt: []u8,
    /// Tool allowlist (owned names). Empty = caller's default set.
    tools: [][]u8,
    /// Model id override (owned). Empty/null = parent's model.
    model: ?[]u8,
    /// Thinking level override; null = parent's.
    thinking: ?ThinkingLevel,
};

pub fn freeDefs(alloc: std.mem.Allocator, defs: []AgentDef) void {
    for (defs) |*d| {
        alloc.free(d.name);
        alloc.free(d.description);
        alloc.free(d.prompt);
        for (d.tools) |t| alloc.free(t);
        if (d.tools.len > 0) alloc.free(d.tools);
        if (d.model) |m| alloc.free(m);
    }
    if (defs.len > 0) alloc.free(defs);
}

fn trimWs(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// Parse one agent markdown file: YAML-ish frontmatter (simple key: value
/// lines between --- fences) + body. pi-subagents compat subset: name,
/// description, tools (comma list), model, thinking.
fn parseAgentFile(alloc: std.mem.Allocator, data: []const u8, fallback_name: []const u8) ?AgentDef {
    var content = trimWs(data);
    var name: []u8 = alloc.dupe(u8, fallback_name) catch return null;
    errdefer alloc.free(name);
    var description: []u8 = alloc.dupe(u8, "") catch return null;
    var tools_list = std.array_list.Managed([]u8).init(alloc);
    var model: ?[]u8 = null;
    var thinking: ?ThinkingLevel = null;
    var body: []const u8 = content;

    if (std.mem.startsWith(u8, content, "---")) {
        const rest = content[3..];
        const end = std.mem.indexOf(u8, rest, "\n---") orelse {
            alloc.free(name);
            return null;
        };
        const fm = rest[0..end];
        body = trimWs(rest[end + 4 ..]);
        var lines = std.mem.splitScalar(u8, fm, '\n');
        while (lines.next()) |line_raw| {
            const line = trimWs(line_raw);
            if (line.len == 0 or line[0] == '#') continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const key = trimWs(line[0..colon]);
            const value = trimWs(line[colon + 1 ..]);
            if (std.ascii.eqlIgnoreCase(key, "name") and value.len > 0) {
                alloc.free(name);
                name = alloc.dupe(u8, value) catch return null;
            } else if (std.ascii.eqlIgnoreCase(key, "description")) {
                alloc.free(description);
                description = alloc.dupe(u8, value) catch return null;
            } else if (std.ascii.eqlIgnoreCase(key, "model") and value.len > 0) {
                model = alloc.dupe(u8, value) catch null;
            } else if (std.ascii.eqlIgnoreCase(key, "thinking") and value.len > 0) {
                inline for (@typeInfo(ThinkingLevel).@"enum".field_names) |f_name| {
                    if (std.ascii.eqlIgnoreCase(value, f_name)) {
                        thinking = @field(ThinkingLevel, f_name);
                    }
                }
            } else if (std.ascii.eqlIgnoreCase(key, "tools") and value.len > 0) {
                var it = std.mem.splitScalar(u8, value, ',');
                while (it.next()) |t_raw| {
                    const t = trimWs(t_raw);
                    if (t.len == 0) continue;
                    const owned = alloc.dupe(u8, t) catch continue;
                    tools_list.append(owned) catch alloc.free(owned);
                }
            }
        }
    }

    return .{
        .name = name,
        .description = description,
        .prompt = alloc.dupe(u8, body) catch {
            alloc.free(name);
            alloc.free(description);
            return null;
        },
        .tools = tools_list.toOwnedSlice() catch &.{},
        .model = model,
        .thinking = thinking,
    };
}

/// Discover agent definitions: <agent_dir>/agents/*.md then
/// <cwd>/.ycode/agents/*.md (project shadows user on name collision).
pub fn discover(
    alloc: std.mem.Allocator,
    io: std.Io,
    agent_dir: []const u8,
    cwd: []const u8,
) []AgentDef {
    var defs = std.array_list.Managed(AgentDef).init(alloc);
    addDir(alloc, io, &defs, agent_dir, "agents");
    if (cwd.len > 0) addDir(alloc, io, &defs, cwd, ".ycode/agents");
    return defs.toOwnedSlice() catch &.{};
}

/// Split discovery for the web settings page: user-level and project-level
/// lists stay SEPARATE (no shadow-merge), so the page can render 全局/项目
/// sections and badge project entries that shadow a same-name global one —
/// the same pattern as mcp.loadSplit. `discover` (merged) stays the runtime
/// path; this is read-only for the editor.
pub const SplitDefs = struct {
    user: []AgentDef = &.{},
    project: []AgentDef = &.{},
};

pub fn discoverSplit(
    alloc: std.mem.Allocator,
    io: std.Io,
    agent_dir: []const u8,
    cwd: []const u8,
) SplitDefs {
    var ul = std.array_list.Managed(AgentDef).init(alloc);
    defer ul.deinit();
    var pl = std.array_list.Managed(AgentDef).init(alloc);
    defer pl.deinit();
    addDir(alloc, io, &ul, agent_dir, "agents");
    if (cwd.len > 0) addDir(alloc, io, &pl, cwd, ".ycode/agents");
    // Owned slices (freeDefs frees them); zero-length keeps a freeable ptr.
    // toOwnedSlice returns []const T (the list is const), so cast away the
    // const here — the slice is owned by the caller either way.
    const user = ul.toOwnedSlice() catch &.{};
    const project = pl.toOwnedSlice() catch &.{};
    const user_slice: []AgentDef = @constCast(if (user.len > 0) user else alloc.alloc(AgentDef, 0) catch &.{});
    const project_slice: []AgentDef = @constCast(if (project.len > 0) project else alloc.alloc(AgentDef, 0) catch &.{});
    return .{ .user = user_slice, .project = project_slice };
}

fn addDir(alloc: std.mem.Allocator, io: std.Io, defs: *std.array_list.Managed(AgentDef), base: []const u8, sub: []const u8) void {
    const dir_path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ base, sub }) catch return;
    defer alloc.free(dir_path);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        const stem = entry.name[0 .. entry.name.len - 3];
        const path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
        defer alloc.free(path);
        var buf: [1 << 16]u8 = undefined;
        const data = std.Io.Dir.cwd().readFile(io, path, &buf) catch continue;
        if (parseAgentFile(alloc, data, stem)) |def| {
            // Project file with the same name shadows the user one.
            for (defs.items, 0..) |existing, i| {
                if (std.mem.eql(u8, existing.name, def.name)) {
                    var old = defs.items[i];
                    freeOne(alloc, &old);
                    defs.items[i] = def;
                    break;
                }
            } else {
                defs.append(def) catch {
                    var d = def;
                    freeOne(alloc, &d);
                };
            }
        }
    }
}

fn freeOne(alloc: std.mem.Allocator, d: *AgentDef) void {
    alloc.free(d.name);
    alloc.free(d.description);
    alloc.free(d.prompt);
    for (d.tools) |t| alloc.free(t);
    if (d.tools.len > 0) alloc.free(d.tools);
    if (d.model) |m| alloc.free(m);
}

/// Comma-joined agent names for the tool description (updated on /reload).
pub fn namesJson(defs: []const AgentDef, alloc: std.mem.Allocator) []u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    for (defs, 0..) |d, i| {
        if (i > 0) out.appendSlice(", ") catch {};
        out.appendSlice(d.name) catch {};
    }
    return out.toOwnedSlice() catch "";
}

// ---- tests -----------------------------------------------------------------

test "parseAgentFile: frontmatter + body" {
    const alloc = std.testing.allocator;
    const md =
        \\---
        \\name: reviewer
        \\description: Reviews code diffs
        \\tools: read, grep, find, ls
        \\model: glm-4.6
        \\thinking: high
        \\---
        \\
        \\You are a disciplined review subagent.
        \\Verify from the code.
    ;
    const def = parseAgentFile(alloc, md, "file_stem").?;
    defer {
        var d = def;
        freeOne(alloc, &d);
    }
    try std.testing.expectEqualStrings("reviewer", def.name);
    try std.testing.expectEqualStrings("Reviews code diffs", def.description);
    try std.testing.expectEqual(@as(usize, 4), def.tools.len);
    try std.testing.expectEqualStrings("glm-4.6", def.model.?);
    try std.testing.expectEqual(ThinkingLevel.high, def.thinking.?);
    try std.testing.expect(std.mem.indexOf(u8, def.prompt, "disciplined review") != null);
}

test "parseAgentFile: no frontmatter → whole body is the prompt" {
    const alloc = std.testing.allocator;
    const def = parseAgentFile(alloc, "Just do the thing.", "bare").?;
    defer {
        var d = def;
        freeOne(alloc, &d);
    }
    try std.testing.expectEqualStrings("bare", def.name);
    try std.testing.expectEqualStrings("Just do the thing.", def.prompt);
    try std.testing.expectEqual(@as(usize, 0), def.tools.len);
    try std.testing.expect(def.model == null);
}

test "wildcard-free name matching via discover (no dirs on CI → empty)" {
    const alloc = std.testing.allocator;
    const defs = discover(alloc, std.testing.io, "/nonexistent/ycode-agents", "/nonexistent/proj");
    defer freeDefs(alloc, defs);
    try std.testing.expectEqual(@as(usize, 0), defs.len);
}
