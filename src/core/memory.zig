//! Native memory — durable facts across sessions (pi-memory subset,
//! ycode-native: plain markdown, no external search binary).
//!
//! Layout (`<agent_dir>/memory/`):
//!   MEMORY.md       curated long-term memory (injected into the system
//!                   prompt every turn, middle-truncated at 4K chars)
//!   SCRATCHPAD.md   checklist of things to fix/remember (open items
//!                   injected, up to 2K chars)
//!   daily/YYYY-MM-DD.md  append-only daily log (today's tail injected,
//!                   up to 3K chars)
//!
//! One tool, `memory` ({action, ...}): write (long_term|daily|scratchpad),
//! read, forget (removes lines matching a needle; the lines are returned
//! so the model can re-add them), scratchpad done/list. The system prompt
//! gets a <memory> block built once per session (KV-cache-stable: built at
//! session start and after long_term writes mark it dirty, not per turn).
//!
//! No semantic search (qmd is an external binary — ycode's zero-dep rule);
//! grep-style `read` covers retrieval well enough at personal-memory scale.

const std = @import("std");

pub const MEMORY_DIR = "memory";
pub const MEMORY_FILE = "MEMORY.md";
pub const SCRATCHPAD_FILE = "SCRATCHPAD.md";
pub const DAILY_DIR = "daily";

pub const INJECT_SCRATCHPAD_MAX = 2_000;
pub const INJECT_DAILY_MAX = 3_000;
pub const INJECT_MEMORY_MAX = 4_000;

/// Paths the memory tool operates on, resolved against the agent dir.
pub const Paths = struct {
    alloc: std.mem.Allocator,
    root: []u8, // <agent_dir>/memory
    memory_file: []u8,
    scratchpad_file: []u8,
    daily_dir: []u8,

    pub fn init(alloc: std.mem.Allocator, agent_dir: []const u8) !Paths {
        paths_g_alloc = alloc;
        const root = try std.fmt.allocPrint(alloc, "{s}/" ++ MEMORY_DIR, .{agent_dir});
        errdefer alloc.free(root);
        const mf = try std.fmt.allocPrint(alloc, "{s}/" ++ MEMORY_FILE, .{root});
        errdefer alloc.free(mf);
        const sf = try std.fmt.allocPrint(alloc, "{s}/" ++ SCRATCHPAD_FILE, .{root});
        errdefer alloc.free(sf);
        const dd = try std.fmt.allocPrint(alloc, "{s}/" ++ DAILY_DIR, .{root});
        return .{ .alloc = alloc, .root = root, .memory_file = mf, .scratchpad_file = sf, .daily_dir = dd };
    }

    pub fn deinit(self: *const Paths) void {
        self.alloc.free(self.root);
        self.alloc.free(self.memory_file);
        self.alloc.free(self.scratchpad_file);
        self.alloc.free(self.daily_dir);
    }
};

/// Project memory: <cwd>/.ycode/memory/ plus the global Paths it rides on.
/// Read paths merge (global first, project overrides in <memory> injection);
/// writes go to exactly one scope (project when allowed, else global with a
/// note). `available` is false when the project dir could not be resolved
/// or memory is disabled for projects via trust/settings.
pub const DualPaths = struct {
    global: Paths,
    project: ?Paths = null,

    /// `project_dir` is the PROJECT CONFIG DIR ("<cwd>/.ycode", agent-dir
    /// style — Paths.init appends "memory"), or null for global-only.
    /// Same convention as memory_tool.installSettings' project_dir.
    pub fn init(alloc: std.mem.Allocator, agent_dir: []const u8, project_dir: ?[]const u8) !DualPaths {
        const g = try Paths.init(alloc, agent_dir);
        var d = DualPaths{ .global = g };
        if (project_dir) |dir| {
            if (Paths.init(alloc, dir)) |pp| {
                d.project = pp;
            } else |_| {}
        }
        return d;
    }

    pub fn deinit(self: *const DualPaths) void {
        self.global.deinit();
        if (self.project) |*p| p.deinit();
    }

    /// A copy whose global sections render as EMPTY (memory.useGlobal=false
    /// with an installed project store): the global Paths struct stays but
    /// its files are redirected to a nonexistent path so readSmallFile
    /// misses. The caller's global entry must not be deinit'd through this.
    pub fn projectOnly(self: *const DualPaths) DualPaths {
        var d = self.*;
        if (d.project) |pp| {
            d.global = pp; // point global at the project store; header=NULL
            // Both scopes now point at the project files; contextBlockDual
            // would render them TWICE (once headerless, once under the
            // project header). Null the project slot so only the global
            // (headerless) pass renders — the headerless pass IS the
            // project content here.
            d.project = null;
        }
        return d;
    }
};

fn readSmallFile(io: std.Io, path: []const u8, buf: []u8) ?[]const u8 {
    return std.Io.Dir.cwd().readFile(io, path, buf) catch null;
}

/// Append via read-modify-write: the files are small (KB scale), and
/// std.Io.File has no positional writes — correctness over cleverness.
fn appendFile(io: std.Io, path: []const u8, text: []const u8) !void {
    var buf: [1 << 16]u8 = undefined;
    const old = std.Io.Dir.cwd().readFile(io, path, &buf) catch "";
    const joined = try std.mem.concat(paths_g_alloc.?, u8, &.{ old, text });
    defer paths_g_alloc.?.free(joined);
    try writeFile(io, path, joined);
}

/// The Paths allocator (set in Paths.init) — appendFile needs one for the
/// join and has no Paths handle. Single-threaded tool execution makes a
/// process-global safe here.
var paths_g_alloc: ?std.mem.Allocator = null;

fn writeFile(io: std.Io, path: []const u8, text: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
}

/// Ensure the memory directories exist (called at session setup).
pub fn ensureDirs(io: std.Io, paths: *const Paths) void {
    std.Io.Dir.cwd().createDirPath(io, paths.root) catch {};
    std.Io.Dir.cwd().createDirPath(io, paths.daily_dir) catch {};
}

/// Today's YYYY-MM-DD (local time via Io.Timestamp.real).
pub fn today(alloc: std.mem.Allocator, io: std.Io) ?[]u8 {
    const ns = std.Io.Timestamp.now(io, .real).nanoseconds;
    const secs = @divTrunc(ns, std.time.ns_per_s);
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(0, secs)) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(alloc, "{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, md.month.numeric(), md.day_index + 1 }) catch null;
}

// ---- tool actions ----------------------------------------------------------

pub const WriteTarget = enum { long_term, daily, scratchpad };

pub fn parseTarget(s: []const u8) ?WriteTarget {
    if (std.ascii.eqlIgnoreCase(s, "long_term") or std.ascii.eqlIgnoreCase(s, "long") or std.ascii.eqlIgnoreCase(s, "memory")) return .long_term;
    if (std.ascii.eqlIgnoreCase(s, "daily") or std.ascii.eqlIgnoreCase(s, "log")) return .daily;
    if (std.ascii.eqlIgnoreCase(s, "scratchpad") or std.ascii.eqlIgnoreCase(s, "todo")) return .scratchpad;
    return null;
}

/// Append an entry. Timestamp comment header (pi-memory format, greppable).
pub fn writeEntry(io: std.Io, paths: *const Paths, target: WriteTarget, text: []const u8, now_stamp: []const u8) !void {
    const clean = std.mem.trim(u8, text, " \t\r\n");
    if (clean.len == 0) return error.Empty;
    switch (target) {
        .long_term => {
            var line = std.array_list.Managed(u8).init(paths.alloc);
            defer line.deinit();
            try line.appendSlice("<!-- ");
            try line.appendSlice(now_stamp);
            try line.appendSlice(" -->\n");
            try line.appendSlice(clean);
            try line.appendSlice("\n");
            try appendFile(io, paths.memory_file, line.items);
        },
        .daily => {
            const day = today(paths.alloc, io) orelse return error.OutOfMemory;
            defer paths.alloc.free(day);
            const path = try std.fmt.allocPrint(paths.alloc, "{s}/{s}.md", .{ paths.daily_dir, day });
            defer paths.alloc.free(path);
            var line = std.array_list.Managed(u8).init(paths.alloc);
            defer line.deinit();
            try line.appendSlice("- ");
            try line.appendSlice(clean);
            try line.appendSlice("\n");
            try appendFile(io, path, line.items);
        },
        .scratchpad => {
            var line = std.array_list.Managed(u8).init(paths.alloc);
            defer line.deinit();
            try line.appendSlice("- [ ] ");
            try line.appendSlice(clean);
            try line.appendSlice("\n");
            try appendFile(io, paths.scratchpad_file, line.items);
        },
    }
}

/// Read a memory file (memory/scratchpad) or today's daily log ("daily").
/// `which` "daily_logs" lists the daily dir. Caller frees.
pub fn readView(alloc: std.mem.Allocator, io: std.Io, paths: *const Paths, which: []const u8) ![]u8 {
    var buf: [1 << 16]u8 = undefined;
    if (std.ascii.eqlIgnoreCase(which, "memory") or std.ascii.eqlIgnoreCase(which, "long_term")) {
        const data = readSmallFile(io, paths.memory_file, &buf) orelse return try alloc.dupe(u8, "(memory is empty)");
        return try alloc.dupe(u8, data);
    }
    if (std.ascii.eqlIgnoreCase(which, "scratchpad")) {
        const data = readSmallFile(io, paths.scratchpad_file, &buf) orelse return try alloc.dupe(u8, "(scratchpad is empty)");
        return try alloc.dupe(u8, data);
    }
    if (std.ascii.eqlIgnoreCase(which, "daily") or std.ascii.eqlIgnoreCase(which, "today")) {
        const day = today(alloc, io) orelse return error.OutOfMemory;
        defer alloc.free(day);
        const path = try std.fmt.allocPrint(alloc, "{s}/{s}.md", .{ paths.daily_dir, day });
        defer alloc.free(path);
        const data = readSmallFile(io, path, &buf) orelse return try alloc.dupe(u8, "(today's log is empty)");
        return try alloc.dupe(u8, data);
    }
    if (std.ascii.eqlIgnoreCase(which, "daily_logs")) {
        var out = std.array_list.Managed(u8).init(alloc);
        var dir = std.Io.Dir.cwd().openDir(io, paths.daily_dir, .{ .iterate = true }) catch
            return try alloc.dupe(u8, "(no daily logs)");
        defer dir.close(io);
        var it = dir.iterate();
        var names = std.array_list.Managed([]u8).init(alloc);
        defer {
            for (names.items) |n| alloc.free(n);
            names.deinit();
        }
        while (it.next(io) catch null) |e| {
            if (e.kind != .file) continue;
            const n = alloc.dupe(u8, e.name) catch continue;
            names.append(n) catch alloc.free(n);
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        for (names.items) |n| {
            out.appendSlice(n) catch {};
            out.append('\n') catch {};
        }
        return out.toOwnedSlice() catch error.OutOfMemory;
    }
    return error.BadWhich;
}

/// Forget: remove lines from MEMORY.md (or the scratchpad with
/// target=scratchpad) that contain `needle`. The removed lines are returned
/// (so the model can re-add corrections). Caller frees.
pub fn forgetLines(alloc: std.mem.Allocator, io: std.Io, paths: *const Paths, target: WriteTarget, needle: []const u8) ![]u8 {
    const path = switch (target) {
        .scratchpad => paths.scratchpad_file,
        else => paths.memory_file,
    };
    var buf: [1 << 16]u8 = undefined;
    const data = readSmallFile(io, path, &buf) orelse return try alloc.dupe(u8, "(nothing to forget)");
    var kept = std.array_list.Managed(u8).init(alloc);
    defer kept.deinit();
    var removed = std.array_list.Managed(u8).init(alloc);
    errdefer removed.deinit();
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, needle) != null) {
            try removed.appendSlice(line);
            try removed.append('\n');
        } else {
            try kept.appendSlice(line);
            try kept.append('\n');
        }
    }
    // Drop orphan stamps: a "<!-- … -->" line whose next kept line is another
    // stamp (or EOF) belonged to an entry whose text was just removed. Without
    // this, repeated forgets accumulate bare comment lines in MEMORY.md.
    if (removed.items.len > 0) {
        var clean = std.array_list.Managed(u8).init(alloc);
        defer clean.deinit();
        var klines = std.mem.splitScalar(u8, kept.items, '\n');
        var all = std.array_list.Managed([]const u8).init(alloc);
        defer all.deinit();
        while (klines.next()) |l| {
            if (l.len == 0) continue;
            all.append(l) catch break;
        }
        for (all.items, 0..) |l, i| {
            const is_stamp = l.len > 8 and std.mem.startsWith(u8, l, "<!-- ") and std.mem.endsWith(u8, l, " -->");
            if (is_stamp and (i + 1 >= all.items.len or (all.items[i + 1].len > 4 and std.mem.startsWith(u8, all.items[i + 1], "<!-- ")))) continue;
            try clean.appendSlice(l);
            try clean.append('\n');
        }
        try writeFile(io, path, clean.items);
    }
    if (removed.items.len == 0) return try alloc.dupe(u8, "(no lines matched)");
    return removed.toOwnedSlice();
}

/// Scratchpad: mark the Nth open item done (1-based, in file order).
pub fn scratchpadDone(io: std.Io, paths: *const Paths, index: usize) ![]const u8 {
    var buf: [1 << 16]u8 = undefined;
    const data = readSmallFile(io, paths.scratchpad_file, &buf) orelse return error.Empty;
    var out = std.array_list.Managed(u8).init(paths.alloc);
    defer out.deinit();
    var seen: usize = 0;
    var hit = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (!hit and std.mem.startsWith(u8, line, "- [ ] ")) {
            seen += 1;
            if (seen == index) {
                try out.appendSlice("- [x] ");
                try out.appendSlice(line["- [ ] ".len..]);
                try out.append('\n');
                hit = true;
                continue;
            }
        }
        try out.appendSlice(line);
        try out.append('\n');
    }
    if (!hit) return error.BadIndex;
    try writeFile(io, paths.scratchpad_file, out.items);
    return "done";
}

/// The <memory> system-prompt block: open scratchpad items, today's log
/// tail, MEMORY.md (middle-truncated). Empty sections are omitted; an
/// entirely empty memory returns null (no block). Caller frees.
pub fn contextBlock(alloc: std.mem.Allocator, io: std.Io, paths: *const Paths) ?[]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    out.appendSlice("<memory>\n") catch return null;

    var buf: [1 << 16]u8 = undefined;
    var any = false;

    // 1. Open scratchpad items.
    if (readSmallFile(io, paths.scratchpad_file, &buf)) |data| {
        var open = std.array_list.Managed(u8).init(alloc);
        defer open.deinit();
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "- [ ] ")) {
                open.appendSlice(line) catch {};
                open.append('\n') catch {};
            }
        }
        if (open.items.len > 0) {
            out.appendSlice("## Scratchpad (open items)\n") catch {};
            appendCapped(&out, open.items, INJECT_SCRATCHPAD_MAX);
            any = true;
        }
    }

    // 2. Today's daily log (tail).
    if (today(alloc, io)) |day| {
        defer alloc.free(day);
        const path = std.fmt.allocPrint(alloc, "{s}/{s}.md", .{ paths.daily_dir, day }) catch return null;
        defer alloc.free(path);
        if (readSmallFile(io, path, &buf)) |data| {
            if (data.len > 0) {
                out.appendSlice("## Today's log\n") catch {};
                appendCappedTail(&out, data, INJECT_DAILY_MAX);
                any = true;
            }
        }
    }

    // 3. MEMORY.md (middle-truncated).
    if (readSmallFile(io, paths.memory_file, &buf)) |data| {
        if (data.len > 0) {
            out.appendSlice("## Long-term memory\n") catch {};
            appendMiddle(&out, data, INJECT_MEMORY_MAX);
            any = true;
        }
    }

    out.appendSlice("</memory>") catch {};
    if (!any) return null;
    return out.toOwnedSlice() catch null;
}

/// Dual-scope <memory> block: global sections first, then a "## Project
/// memory" section from <cwd>/.ycode/memory/ (scratchpad open items +
/// MEMORY.md; no project daily log — per-project date logs add noise).
/// Project sections are omitted when project paths are absent or empty.
/// Caller frees.
pub fn contextBlockDual(alloc: std.mem.Allocator, io: std.Io, dual: *const DualPaths) ?[]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    out.appendSlice("<memory>\n") catch return null;

    var buf: [1 << 16]u8 = undefined;
    var any = false;

    // Global sections (same rendering as contextBlock).
    appendScopeSections(alloc, io, &out, &buf, &any, &dual.global, null);

    // Project sections.
    if (dual.project) |*pp| {
        appendScopeSections(alloc, io, &out, &buf, &any, pp, "## Project memory");
    }

    out.appendSlice("</memory>") catch {};
    if (!any) return null;
    return out.toOwnedSlice() catch null;
}

/// One scope's sections into `out` (scratchpad open items, today's log,
/// MEMORY.md). `header` prefixes the MEMORY.md section when non-null
/// (the project scope). Shared by contextBlock / contextBlockDual.
fn appendScopeSections(
    alloc: std.mem.Allocator,
    io: std.Io,
    out: *std.array_list.Managed(u8),
    buf: []u8,
    any: *bool,
    paths: *const Paths,
    header: ?[]const u8,
) void {
    // Open scratchpad items.
    if (readSmallFile(io, paths.scratchpad_file, buf)) |data| {
        var open = std.array_list.Managed(u8).init(alloc);
        defer open.deinit();
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "- [ ] ")) {
                open.appendSlice(line) catch {};
                open.append('\n') catch {};
            }
        }
        if (open.items.len > 0) {
            if (header) |h| {
                out.appendSlice(h) catch {};
                out.appendSlice(" (scratchpad)\n") catch {};
            } else {
                out.appendSlice("## Scratchpad (open items)\n") catch {};
            }
            appendCapped(out, open.items, INJECT_SCRATCHPAD_MAX);
            any.* = true;
        }
    }

    // Today's daily log (tail) — global scope only (see contextBlockDual).
    if (header == null) {
        if (today(alloc, io)) |day| {
            defer alloc.free(day);
            const path = std.fmt.allocPrint(alloc, "{s}/{s}.md", .{ paths.daily_dir, day }) catch return;
            defer alloc.free(path);
            if (readSmallFile(io, path, buf)) |data| {
                if (data.len > 0) {
                    out.appendSlice("## Today's log\n") catch {};
                    appendCappedTail(out, data, INJECT_DAILY_MAX);
                    any.* = true;
                }
            }
        }
    }

    // MEMORY.md (middle-truncated).
    if (readSmallFile(io, paths.memory_file, buf)) |data| {
        if (data.len > 0) {
            if (header) |h| {
                out.appendSlice(h) catch {};
                out.append('\n') catch {};
            } else {
                out.appendSlice("## Long-term memory\n") catch {};
            }
            appendMiddle(out, data, INJECT_MEMORY_MAX);
            any.* = true;
        }
    }
}

fn appendCapped(out: *std.array_list.Managed(u8), data: []const u8, cap: usize) void {
    const t = std.mem.trim(u8, data, "\n");
    if (t.len <= cap) {
        out.appendSlice(t) catch {};
    } else {
        out.appendSlice(t[0..cap]) catch {};
        out.appendSlice("\n…[truncated]") catch {};
    }
    out.append('\n') catch {};
}

fn appendCappedTail(out: *std.array_list.Managed(u8), data: []const u8, cap: usize) void {
    const t = std.mem.trim(u8, data, "\n");
    if (t.len <= cap) {
        out.appendSlice(t) catch {};
    } else {
        out.appendSlice("…[earlier entries omitted]\n") catch {};
        out.appendSlice(t[t.len - cap ..]) catch {};
    }
    out.append('\n') catch {};
}

fn appendMiddle(out: *std.array_list.Managed(u8), data: []const u8, cap: usize) void {
    const t = std.mem.trim(u8, data, "\n");
    if (t.len <= cap) {
        out.appendSlice(t) catch {};
    } else {
        // Keep head and tail; drop the middle (old entries at the top are
        // the least surprising to hide — pi-memory middle-truncates too).
        const head = cap / 2;
        const tail = cap - head;
        out.appendSlice(t[0..head]) catch {};
        out.appendSlice("\n…[middle omitted]…\n") catch {};
        out.appendSlice(t[t.len - tail ..]) catch {};
    }
    out.append('\n') catch {};
}

// ---- tests -----------------------------------------------------------------

test "write/forget/scratchpad roundtrip" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    var paths = try Paths.init(alloc, root);
    defer paths.deinit();
    ensureDirs(io, &paths);

    try writeEntry(io, &paths, .long_term, "Always use pnpm in this repo.", "<stamp>");
    try writeEntry(io, &paths, .long_term, "Deploy via scripts/deploy.sh.", "<stamp>");
    const view = try readView(alloc, io, &paths, "memory");
    defer alloc.free(view);
    try std.testing.expect(std.mem.indexOf(u8, view, "pnpm") != null);
    try std.testing.expect(std.mem.indexOf(u8, view, "deploy.sh") != null);

    const removed = try forgetLines(alloc, io, &paths, .long_term, "pnpm");
    defer alloc.free(removed);
    try std.testing.expect(std.mem.indexOf(u8, removed, "pnpm") != null);
    const view2 = try readView(alloc, io, &paths, "memory");
    defer alloc.free(view2);
    try std.testing.expect(std.mem.indexOf(u8, view2, "pnpm") == null);
    try std.testing.expect(std.mem.indexOf(u8, view2, "deploy.sh") != null);
}

test "scratchpad done + contextBlock" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    var paths = try Paths.init(alloc, root);
    defer paths.deinit();
    ensureDirs(io, &paths);

    try writeEntry(io, &paths, .scratchpad, "fix the flaky test", "<s>");
    try writeEntry(io, &paths, .scratchpad, "update README", "<s>");
    _ = try scratchpadDone(io, &paths, 1);

    const sp = try readView(alloc, io, &paths, "scratchpad");
    defer alloc.free(sp);
    try std.testing.expect(std.mem.indexOf(u8, sp, "- [x] fix the flaky test") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp, "- [ ] update README") != null);

    const block = contextBlock(alloc, io, &paths).?;
    defer alloc.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "<memory>") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "update README") != null);
}

test "daily log + contextBlock tail" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    var paths = try Paths.init(alloc, root);
    defer paths.deinit();
    ensureDirs(io, &paths);

    try writeEntry(io, &paths, .daily, "shipped the parser rewrite", "<d>");
    const view = try readView(alloc, io, &paths, "daily");
    defer alloc.free(view);
    try std.testing.expect(std.mem.indexOf(u8, view, "parser rewrite") != null);
}

test "project scope: dual paths write project, contextBlockDual merges" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    // Layout: <root>/agent (global), <root>/proj/.ycode (project).
    const agent_dir = try std.fmt.allocPrint(alloc, "{s}/agent", .{root});
    defer alloc.free(agent_dir);
    const proj_dir = try std.fmt.allocPrint(alloc, "{s}/proj/.ycode", .{root});
    defer alloc.free(proj_dir);

    var dual = try DualPaths.init(alloc, agent_dir, proj_dir);
    defer dual.deinit();
    try std.testing.expect(dual.project != null);
    ensureDirs(io, &dual.global);
    ensureDirs(io, &dual.project.?);

    // Distinct roots.
    const expect_root = try std.fmt.allocPrint(alloc, "{s}/proj/.ycode/memory", .{root});
    defer alloc.free(expect_root);
    try std.testing.expect(std.mem.eql(u8, dual.project.?.root, expect_root));

    // Write one entry per scope; neither leaks into the other.
    try writeEntry(io, &dual.global, .long_term, "global fact: user prefers Zig", "<t>");
    try writeEntry(io, &dual.project.?, .long_term, "project fact: build with zig build", "<t>");

    const gv = try readView(alloc, io, &dual.global, "memory");
    defer alloc.free(gv);
    try std.testing.expect(std.mem.indexOf(u8, gv, "global fact") != null);
    try std.testing.expect(std.mem.indexOf(u8, gv, "project fact") == null);

    const pv = try readView(alloc, io, &dual.project.?, "memory");
    defer alloc.free(pv);
    try std.testing.expect(std.mem.indexOf(u8, pv, "project fact") != null);
    try std.testing.expect(std.mem.indexOf(u8, pv, "global fact") == null);

    // Injection block merges both, project under its own header.
    const block = contextBlockDual(alloc, io, &dual).?;
    defer alloc.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "## Long-term memory") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "global fact") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "## Project memory") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "project fact") != null);
}

test "project scope: empty project yields global-only block without header" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const agent_dir = try std.fmt.allocPrint(alloc, "{s}/agent", .{root});
    defer alloc.free(agent_dir);
    const proj_dir = try std.fmt.allocPrint(alloc, "{s}/proj/.ycode", .{root});
    defer alloc.free(proj_dir);

    var dual = try DualPaths.init(alloc, agent_dir, proj_dir);
    defer dual.deinit();
    ensureDirs(io, &dual.global);
    ensureDirs(io, &dual.project.?);
    try writeEntry(io, &dual.global, .long_term, "only global", "<t>");

    const block = contextBlockDual(alloc, io, &dual).?;
    defer alloc.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "only global") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "## Project memory") == null);
}
