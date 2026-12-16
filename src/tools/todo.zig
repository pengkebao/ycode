//! The `todo` tool (pi-code todo.ts parity, native): a session-scoped task
//! list the model maintains while working through multi-step jobs.
//!
//! State machine per todo: pending → in_progress → completed. Exactly one
//! todo is in_progress at a time; `start` moves any other in_progress todo
//! back to pending. `activeForm` is a present-continuous label ("Writing
//! tests") the UI can show while that todo is in_progress.
//!
//! Persistence: the whole list is written as ONE custom session entry on
//! every mutation (`{"type":"custom","customType":"todo","data":{...}}`),
//! so it survives resume and replay like any session entry (pi-code
//! persists the same way). No external files, no store locks.

const std = @import("std");
const tools = @import("registry.zig");

const Tool = tools.Tool;

pub const TodoStatus = enum { pending, in_progress, completed };

pub const Todo = struct {
    id: u32,
    text: []u8,
    status: TodoStatus,
    active_form: ?[]u8 = null,
};

/// The session's todo list (owned). Lives on the ExecutionContext owner's
/// allocation (the Session); the tool mutates it through the ctx registry
/// pointer's owner — simplest carrier is a module-level instance keyed by
/// nothing (single-session TUI/CLI), which matches how exec_ctx.registry is
/// shared today. The RPC multi-session path routes through its own Session
/// and shares the same process-wide list (todo is per-run scratch, not a
/// concurrent store).
pub const TodoList = struct {
    alloc: std.mem.Allocator,
    items: std.ArrayListUnmanaged(Todo) = .empty,
    next_id: u32 = 1,
    /// Set after every mutation: the caller (tool execute) persists.
    dirty: bool = false,

    pub fn deinit(self: *TodoList) void {
        for (self.items.items) |*t| {
            self.alloc.free(t.text);
            if (t.active_form) |af| self.alloc.free(af);
        }
        self.items.deinit(self.alloc);
    }

    pub fn add(self: *TodoList, text: []const u8, active_form: ?[]const u8) !u32 {
        const id = self.next_id;
        self.next_id += 1;
        const t_copy = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(t_copy);
        const af_copy = if (active_form) |af| try self.alloc.dupe(u8, af) else null;
        try self.items.append(self.alloc, .{
            .id = id,
            .text = t_copy,
            .status = .pending,
            .active_form = af_copy,
        });
        self.dirty = true;
        return id;
    }

    pub fn find(self: *TodoList, id: u32) ?*Todo {
        for (self.items.items) |*t| {
            if (t.id == id) return t;
        }
        return null;
    }

    pub fn start(self: *TodoList, id: u32) !void {
        const t = self.find(id) orelse return error.NotFound;
        // Exactly one in_progress: move any other back to pending.
        for (self.items.items) |*other| {
            if (other.status == .in_progress and other.id != id) other.status = .pending;
        }
        t.status = .in_progress;
        self.dirty = true;
    }

    pub fn complete(self: *TodoList, id: u32) !void {
        const t = self.find(id) orelse return error.NotFound;
        t.status = .completed;
        self.dirty = true;
    }

    pub fn delete(self: *TodoList, id: u32) !void {
        for (self.items.items, 0..) |*t, i| {
            if (t.id == id) {
                self.alloc.free(t.text);
                if (t.active_form) |af| self.alloc.free(af);
                _ = self.items.orderedRemove(i);
                self.dirty = true;
                return;
            }
        }
        return error.NotFound;
    }

    pub fn clear(self: *TodoList) void {
        for (self.items.items) |*t| {
            self.alloc.free(t.text);
            if (t.active_form) |af| self.alloc.free(af);
        }
        self.items.clearRetainingCapacity();
        self.dirty = true;
    }

    /// Rendered list for the model: the state machine view (id, marker,
    /// text, optional activeForm).
    pub fn render(self: *TodoList, alloc: std.mem.Allocator) ![]u8 {
        if (self.items.items.len == 0) return alloc.dupe(u8, "(todo list is empty)");
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(alloc);
        for (self.items.items) |t| {
            const marker = switch (t.status) {
                .pending => "[ ]",
                .in_progress => "[~]",
                .completed => "[x]",
            };
            const line = if (t.active_form) |af|
                std.fmt.allocPrint(alloc, "{d}. {s} {s} ({s})\n", .{ t.id, marker, t.text, af }) catch break
            else
                std.fmt.allocPrint(alloc, "{d}. {s} {s}\n", .{ t.id, marker, t.text }) catch break;
            out.appendSlice(alloc, line) catch break;
            alloc.free(line);
        }
        const trimmed = std.mem.trimEnd(u8, out.items, "\n");
        const copy = try alloc.dupe(u8, trimmed);
        out.deinit(alloc);
        return copy;
    }

    /// JSON snapshot for persistence: {"todos":[{id,text,status,activeForm?}],
    /// "nextId":N}. Owned by `alloc`.
    pub fn toJson(self: *TodoList, alloc: std.mem.Allocator) ![]u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(alloc);
        try out.appendSlice(alloc, "{\"todos\":[");
        for (self.items.items, 0..) |t, i| {
            if (i > 0) try out.appendSlice(alloc, ",");
            try out.appendSlice(alloc, "{\"id\":");
            var buf: [16]u8 = undefined;
            try out.appendSlice(alloc, std.fmt.bufPrint(&buf, "{d}", .{t.id}) catch "0");
            try out.appendSlice(alloc, ",\"text\":");
            try appendJsonString(alloc, &out, t.text);
            try out.appendSlice(alloc, ",\"status\":");
            try appendJsonString(alloc, &out, @tagName(t.status));
            if (t.active_form) |af| {
                try out.appendSlice(alloc, ",\"activeForm\":");
                try appendJsonString(alloc, &out, af);
            }
            try out.appendSlice(alloc, "}");
        }
        try out.appendSlice(alloc, "],\"nextId\":");
        var buf2: [16]u8 = undefined;
        try out.appendSlice(alloc, std.fmt.bufPrint(&buf2, "{d}", .{self.next_id}) catch "1");
        try out.appendSlice(alloc, "}");
        return out.toOwnedSlice(alloc);
    }

    /// Rebuild from a JSON snapshot (resume/replay).
    pub fn fromJson(alloc: std.mem.Allocator, json: []const u8) !TodoList {
        var list = TodoList{ .alloc = alloc };
        errdefer list.deinit();
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{}) catch return error.BadJson;
        defer parsed.deinit();
        if (parsed.value != .object) return error.BadJson;
        const todos = parsed.value.object.get("todos") orelse return list;
        if (todos != .array) return error.BadJson;
        for (todos.array.items) |item| {
            if (item != .object) continue;
            const o = item.object;
            const id_v = o.get("id") orelse continue;
            const id: u32 = switch (id_v) {
                .integer => |n| @intCast(@max(n, 0)),
                else => continue,
            };
            const text_v = o.get("text") orelse continue;
            if (text_v != .string) continue;
            const status: TodoStatus = if (o.get("status")) |sv| blk: {
                if (sv == .string) {
                    if (std.mem.eql(u8, sv.string, "in_progress")) break :blk .in_progress;
                    if (std.mem.eql(u8, sv.string, "completed")) break :blk .completed;
                }
                break :blk .pending;
            } else .pending;
            const af: ?[]u8 = if (o.get("activeForm")) |afv| blk: {
                if (afv == .string) break :blk alloc.dupe(u8, afv.string) catch null;
                break :blk null;
            } else null;
            const t_copy = alloc.dupe(u8, text_v.string) catch continue;
            list.items.append(alloc, .{ .id = id, .text = t_copy, .status = status, .active_form = af }) catch {
                alloc.free(t_copy);
            };
            if (id >= list.next_id) list.next_id = id + 1;
        }
        if (parsed.value.object.get("nextId")) |nv| {
            if (nv == .integer and nv.integer > list.next_id) list.next_id = @intCast(nv.integer);
        }
        return list;
    }
};

fn appendJsonString(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try out.append(alloc, '"');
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
    try out.append(alloc, '"');
}

// ---- process-wide instance (todo is per-run scratch; the TUI/CLI is
// single-session; RPC sessions share one list, matching exec_ctx.registry) ----

var g_list: ?TodoList = null;
var g_list_for_alloc: usize = 0; // alloc.ptr identity (allocators have no ==)
// Guards g_list AND every TodoList mutation: the parallel tool executor
// runs non-first tool calls on worker threads, and one assistant message
// can carry several todo calls — unlocked add() raced two appends on the
// same ArrayList (realloc while the other thread rendered/freed the old
// buffer) and corrupted the heap (crash: spinner malloc hitting a smashed
// freelist; symptom: "0. [ ]" empty rows in the rendered list).
var g_list_mutex: std.Io.Mutex = .init;

/// Caller must hold g_list_mutex.
fn listInstance(alloc: std.mem.Allocator) *TodoList {
    const key = @intFromPtr(alloc.ptr);
    if (g_list == null or g_list_for_alloc != key) {
        if (g_list) |*old| {
            old.deinit();
            g_list = null;
        }
        g_list = TodoList{ .alloc = alloc };
        g_list_for_alloc = key;
    }
    return &g_list.?;
}

/// Rehydrate the list from a persisted snapshot (resume/replay path).
/// The current snapshot (for the caller to persist) or null when unchanged.
pub fn takeSnapshotIfDirty(alloc: std.mem.Allocator, io: std.Io) ?[]u8 {
    const inst = listInstance(alloc);
    g_list_mutex.lockUncancelable(io);
    defer g_list_mutex.unlock(io);
    if (!inst.dirty) return null;
    inst.dirty = false;
    return inst.toJson(alloc) catch null;
}

/// Agent helper: flush the snapshot into the session store as a todo entry
/// (null-safe on both ends). Returns the JSON when persisted (caller frees).
pub fn persistIfDirty(alloc: std.mem.Allocator, io: std.Io) ?[]u8 {
    const json = takeSnapshotIfDirty(alloc, io) orelse return null;
    return json;
}

// ---- tool ----

const params_json = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"add\",\"start\",\"complete\",\"delete\",\"clear\",\"list\"],\"description\":\"Todo action\"},\"text\":{\"type\":\"string\",\"description\":\"Todo text (for add)\"},\"activeForm\":{\"type\":\"string\",\"description\":\"Present-continuous label shown while in_progress, e.g. 'Writing tests' (for add/start)\"},\"id\":{\"type\":\"number\",\"description\":\"Todo ID (for start, complete, delete)\"}},\"required\":[\"action\"]}";

const description = "Manage a session task list so the user can track progress on multi-step work. Actions: add (text, activeForm?), start (id - sets in_progress, exactly one at a time), complete (id), delete (id), clear (all), list. Create todos BEFORE starting a multi-step task (3+ steps), update status as you go (mark completed IMMEDIATELY after finishing each), and have exactly ONE in_progress at any time. Skip the todo list for single trivial tasks or pure conversation.";

fn okResult(alloc: std.mem.Allocator, list: *TodoList) tools.ToolResult {
    const text = list.render(alloc) catch return tools.err(alloc, "error: oom");
    return .{ .content = text, .is_error = false };
}

/// Public for the concurrency regression test (test_todo_parallel.zig).
pub fn executeTodo(_: *const Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    var parsed_args = tools.parseArgs(args_json, ctx.alloc) orelse
        return tools.err(ctx.alloc, "error: invalid JSON");
    defer parsed_args.deinit();
    const obj = parsed_args.value;
    const action = tools.getStr(obj, "action") orelse
        return tools.err(ctx.alloc, "error: missing action");

    const list = listInstance(ctx.alloc);
    // One lock over the whole action: every branch reads AND mutates the
    // list (add renders the new state, list renders at all). The parallel
    // tool executor runs non-first calls on worker threads — one assistant
    // message can carry several todo calls.
    g_list_mutex.lockUncancelable(ctx.io);
    defer g_list_mutex.unlock(ctx.io);

    if (std.mem.eql(u8, action, "add")) {
        const text = tools.getStr(obj, "text") orelse
            return tools.err(ctx.alloc, "error: add needs text");
        if (text.len == 0) return tools.err(ctx.alloc, "error: empty todo text");
        const af = tools.getStr(obj, "activeForm");
        const id = list.add(text, af) catch return tools.err(ctx.alloc, "error: oom");
        const msg = std.fmt.allocPrint(ctx.alloc, "todo #{d} added\n{s}", .{ id, list.render(ctx.alloc) catch "" }) catch "todo added";
        return .{ .content = msg, .is_error = false };
    }
    if (std.mem.eql(u8, action, "start") or std.mem.eql(u8, action, "complete") or std.mem.eql(u8, action, "delete")) {
        const obj_map = switch (obj) {
            .object => |o| o,
            else => return tools.err(ctx.alloc, "error: invalid arguments"),
        };
        const id_v = obj_map.get("id") orelse
            return tools.err(ctx.alloc, "error: this action needs id");
        const id: u32 = switch (id_v) {
            .integer => |n| @intCast(@max(n, 0)),
            .float => |n| @intFromFloat(n),
            else => return tools.err(ctx.alloc, "error: id must be a number"),
        };
        if (std.mem.eql(u8, action, "start")) {
            list.start(id) catch return errNotFound(ctx.alloc, id);
        } else if (std.mem.eql(u8, action, "complete")) {
            list.complete(id) catch return errNotFound(ctx.alloc, id);
        } else {
            list.delete(id) catch return errNotFound(ctx.alloc, id);
        }
        return okResult(ctx.alloc, list);
    }
    if (std.mem.eql(u8, action, "clear")) {
        list.clear();
        return .{ .content = ctx.alloc.dupe(u8, "todo list cleared") catch "todo list cleared", .is_error = false };
    }
    if (std.mem.eql(u8, action, "list")) {
        return okResult(ctx.alloc, list);
    }
    return tools.err(ctx.alloc, "error: unknown action (add|start|complete|delete|clear|list)");
}

fn errNotFound(alloc: std.mem.Allocator, id: u32) tools.ToolResult {
    const msg = std.fmt.allocPrint(alloc, "error: todo #{d} not found", .{id}) catch "error: todo not found";
    return .{ .content = msg, .is_error = true };
}

pub fn register(registry: *tools.Registry) !void {
    try registry.register(.{
        .name = "todo",
        .description = description,
        .parameters_json = params_json,
        .execute = executeTodo,
    });
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "todo: state machine — add/start/complete, one in_progress at a time" {
    var list = TodoList{ .alloc = testing.allocator };
    defer list.deinit();
    const id1 = try list.add("Write tests", "Writing tests");
    const id2 = try list.add("Run tests", null);
    try list.start(id1);
    try testing.expect(list.find(id1).?.status == .in_progress);
    // Starting #2 moves #1 back to pending.
    try list.start(id2);
    try testing.expect(list.find(id2).?.status == .in_progress);
    try testing.expect(list.find(id1).?.status == .pending);
    try list.complete(id2);
    try testing.expect(list.find(id2).?.status == .completed);
    // delete + not-found
    try list.delete(id1);
    try testing.expect(list.find(id1) == null);
    try testing.expectError(error.NotFound, list.complete(id1));
}

test "todo: JSON round-trip preserves ids/status/activeForm and nextId" {
    var list = TodoList{ .alloc = testing.allocator };
    defer list.deinit();
    const id1 = try list.add("Write tests", "Writing tests");
    const id2 = try list.add("Ship it", null);
    try list.start(id1);
    const json = try list.toJson(testing.allocator);
    defer testing.allocator.free(json);
    var back = try TodoList.fromJson(testing.allocator, json);
    defer back.deinit();
    try testing.expectEqual(list.items.items.len, back.items.items.len);
    try testing.expectEqual(list.next_id, back.next_id);
    try testing.expect(back.find(id1).?.status == .in_progress);
    try testing.expectEqualStrings("Writing tests", back.find(id1).?.active_form.?);
    // Continues numbering after restore.
    const id3 = try back.add("Next", null);
    try testing.expect(id3 >= id2);
}

test "todo: clear frees everything and render handles empty" {
    var list = TodoList{ .alloc = testing.allocator };
    defer list.deinit();
    _ = try list.add("a", null);
    _ = try list.add("b", "Doing b");
    list.clear();
    try testing.expect(list.items.items.len == 0);
    const rendered = try list.render(testing.allocator);
    defer testing.allocator.free(rendered);
    try testing.expectEqualStrings("(todo list is empty)", rendered);
}
