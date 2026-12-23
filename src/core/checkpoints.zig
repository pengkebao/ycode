//! Native checkpoints — a per-session shadow git repo backing /rewind
//! (pi-code git-checkpoint.ts subset, ycode-native).
//!
//! Claude Code semantics: snapshots cover the files THIS SESSION's edit
//! tools (edit/write) touched — the edit set, not the working tree, so
//! scope stays bounded. Snapshots commit into a bare repo under
//! `<agent_dir>/checkpoints/<session-id>` via `--git-dir/--work-tree`;
//! the project's own git state is never touched. Each checkpoint persists
//! as a "git-checkpoint" session entry {ref, prompt, files}, so /rewind
//! survives resume. Restore checks the snapshot out over the working tree
//! and resets those files' contents.
//!
//! ycode simplification vs pi-code: one checkpoint per TURN (pi does one per
//! user prompt within a run via a moving ref; ycode's per-turn ref is
//! equivalent in practice because a turn is the unit users think in),
//! and restore always resets to the snapshot (files created after the
//! checkpoint stay — matching pi's documented behavior).

const std = @import("std");
const shell = @import("../tools/shell.zig");

pub const ENTRY_TYPE = "git-checkpoint";
/// stderr trace of git commands ([60m env YCODE_CP_DEBUG).
pub var dbg_trace: bool = false;

pub const Checkpoint = struct {
    /// Short sha in the shadow repo.
    sha: []u8,
    /// The user prompt that produced this checkpoint (truncated display).
    prompt: []u8,
    /// File paths (relative to cwd) this checkpoint covers. Owned.
    files: [][]u8,

    pub fn deinit(self: *Checkpoint, alloc: std.mem.Allocator) void {
        alloc.free(self.sha);
        if (self.prompt.len > 0) alloc.free(self.prompt);
        for (self.files) |f| alloc.free(f);
        alloc.free(self.files);
    }

    pub fn toJson(self: *const Checkpoint, alloc: std.mem.Allocator) ![]u8 {
        var out = std.array_list.Managed(u8).init(alloc);
        try out.appendSlice("{\"sha\":");
        const sha_j = try std.json.Stringify.valueAlloc(alloc, self.sha, .{});
        defer alloc.free(sha_j);
        try out.appendSlice(sha_j);
        try out.appendSlice(",\"prompt\":");
        const p_j = try std.json.Stringify.valueAlloc(alloc, self.prompt, .{});
        defer alloc.free(p_j);
        try out.appendSlice(p_j);
        try out.appendSlice(",\"files\":[");
        for (self.files, 0..) |f, i| {
            if (i > 0) try out.append(',');
            const f_j = try std.json.Stringify.valueAlloc(alloc, f, .{});
            defer alloc.free(f_j);
            try out.appendSlice(f_j);
        }
        try out.appendSlice("]}");
        return out.toOwnedSlice();
    }

    /// Extract the "data" object from a raw custom-entry line and parse it.
    /// Full JSON parse (not string slicing): the line continues after the
    /// data object, so brace-counting would need balancing anyway.
    pub fn fromLine(alloc: std.mem.Allocator, line: []const u8) ?Checkpoint {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const data = parsed.value.object.get("data") orelse return null;
        const data_json = std.json.Stringify.valueAlloc(alloc, data, .{}) catch return null;
        defer alloc.free(data_json);
        return fromJson(alloc, data_json);
    }

    pub fn fromJson(alloc: std.mem.Allocator, data: []const u8) ?Checkpoint {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return null;
        defer parsed.deinit();
        const o = switch (parsed.value) {
            .object => |o| o,
            else => return null,
        };
        const sha = switch (o.get("sha") orelse return null) {
            .string => |s| alloc.dupe(u8, s) catch return null,
            else => return null,
        };
        errdefer alloc.free(sha);
        // prompt is optional (commitCheckpoint stores sha+files only).
        const prompt: []u8 = if (o.get("prompt")) |pv| switch (pv) {
            .string => |s| alloc.dupe(u8, s) catch &.{},
            else => &.{},
        } else &.{};
        var files = std.array_list.Managed([]u8).init(alloc);
        errdefer {
            for (files.items) |f| alloc.free(f);
            files.deinit();
        }
        if (o.get("files")) |fv| {
            if (fv == .array) {
                for (fv.array.items) |item| {
                    switch (item) {
                        .string => |s| {
                            const owned = alloc.dupe(u8, s) catch continue;
                            files.append(owned) catch alloc.free(owned);
                        },
                        else => {},
                    }
                }
            }
        }
        return .{ .sha = sha, .prompt = prompt, .files = files.toOwnedSlice() catch &.{} };
    }
};

pub const Repo = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// <agent_dir>/checkpoints/<session-id>
    git_dir: []u8,
    /// The project working directory being snapshotted.
    work_tree: []u8,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, agent_dir: []const u8, session_id: []const u8, work_tree: []const u8) !Repo {
        const git_dir = try std.fmt.allocPrint(alloc, "{s}/checkpoints/{s}", .{ agent_dir, session_id });
        errdefer alloc.free(git_dir);
        const wt = try alloc.dupe(u8, work_tree);
        return .{ .alloc = alloc, .io = io, .git_dir = git_dir, .work_tree = wt };
    }

    pub fn deinit(self: *const Repo) void {
        self.alloc.free(self.git_dir);
        self.alloc.free(self.work_tree);
    }

    /// Run `git --git-dir <git_dir> --work-tree <work_tree> <args...>`;
    /// stdout/stderr land in `out`. Single-quote args (paths are
    /// model-provided; quote escape here since shell.exec takes one string).
    fn git(self: *const Repo, args: []const []const u8, out: *std.array_list.Managed(u8)) !void {
        var cmd = std.array_list.Managed(u8).init(self.alloc);
        defer cmd.deinit();
        try cmd.appendSlice("git --git-dir '");
        try cmd.appendSlice(self.git_dir);
        try cmd.appendSlice("' --work-tree '");
        try cmd.appendSlice(self.work_tree);
        try cmd.appendSlice("'");
        for (args) |a| {
            try cmd.append(' ');
            try shellQuote(&cmd, a);
        }
        _ = shell.exec(self.alloc, self.io, shell.defaultConfig(), cmd.items, .{}, out) catch
            return error.GitMissing;
        if (dbg_trace) std.debug.print("[cp-git] {s}\n  → {s}", .{ cmd.items, out.items });
    }

    fn shellQuote(cmd: *std.array_list.Managed(u8), s: []const u8) !void {
        try cmd.append('\x27');
        for (s) |c| {
            if (c == '\x27') {
                try cmd.appendSlice("'\\''");
            } else {
                try cmd.append(c);
            }
        }
        try cmd.append('\x27');
    }

    /// Init the bare shadow repo (idempotent). Returns false when git is
    /// missing (checkpoints degrade to a no-op; nothing else breaks).
    pub fn ensure(self: *const Repo) bool {
        // Already initialized? (HEAD exists)
        var probe: [512]u8 = undefined;
        const head_path = std.fmt.bufPrint(&probe, "{s}/HEAD", .{self.git_dir}) catch return false;
        if (std.Io.Dir.cwd().readFile(self.io, head_path, &probe) catch null) |_| return true;
        std.Io.Dir.cwd().createDirPath(self.io, self.git_dir) catch return false;
        // `git init --bare` rejects --work-tree: run it WITHOUT the
        // shared prefix (plain `git init --bare <dir>`).
        var cmd = std.array_list.Managed(u8).init(self.alloc);
        defer cmd.deinit();
        cmd.appendSlice("git init --bare '") catch return false;
        cmd.appendSlice(self.git_dir) catch return false;
        cmd.appendSlice("'") catch return false;
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        _ = shell.exec(self.alloc, self.io, shell.defaultConfig(), cmd.items, .{}, &out) catch return false;
        return true;
    }

    /// Commit `files` (cwd-relative paths) into the shadow repo; returns
    /// the new short sha. Empty/shell-safe path assumption: the paths come
    /// from edit/write tool calls (model-provided); quote them by going
    /// through the shell's argv as separate words is NOT possible via
    /// /bin/sh -c, so each path is single-quote escaped here.
    pub fn commit(self: *const Repo, files: []const []const u8) ?[]u8 {
        if (files.len == 0) return null;
        if (!self.ensure()) return null;
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        // add (word args; git() quotes each)
        {
            var args = std.array_list.Managed([]const u8).init(self.alloc);
            defer args.deinit();
            args.append("add") catch return null;
            args.append("--") catch return null;
            for (files) |f| args.append(f) catch return null;
            self.git(args.items, &out) catch return null;
        }
        // commit (allow empty: a checkpoint ref must exist even when the
        // files were unchanged since the last snapshot)
        self.git(&.{ "commit", "--allow-empty", "-m", "checkpoint" }, &out) catch return null;
        // short sha
        out.clearRetainingCapacity();
        self.git(&.{ "rev-parse", "--short", "HEAD" }, &out) catch return null;
        const sha = std.mem.trim(u8, out.items, " \t\r\n");
        if (sha.len == 0) return null;
        return self.alloc.dupe(u8, sha) catch null;
    }

    /// Reset `files` in the work tree to their state at `sha`.
    pub fn restore(self: *const Repo, sha: []const u8, files: []const []const u8) bool {
        if (files.len == 0) return false;
        if (!self.ensure()) return false;
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        var args = std.array_list.Managed([]const u8).init(self.alloc);
        defer args.deinit();
        args.append("checkout") catch return false;
        args.append(sha) catch return false;
        args.append("--") catch return false;
        for (files) |f| args.append(f) catch return false;
        self.git(args.items, &out) catch return false;
        return true;
    }
};

/// Track the files edit/write touched in the current turn. Thread-safe
/// (parallel tool workers): a mutex-guarded list on the session is wired
/// in agent.zig; this helper only dedups/formats.
pub fn normalizePath(alloc: std.mem.Allocator, cwd: []const u8, path: []const u8) ?[]u8 {
    // Make path relative to cwd when possible (snapshot scope = project).
    // Absoluteness is judged by the SHAPE of the input (drive `X:\` / UNC
    // `\\srv` → Windows rules), not the compile target — the same binary
    // must normalize whatever the model typed, and a `C:\x` under a POSIX
    // check here used to be treated as RELATIVE and joined into
    // `<cwd>/C:\x` (the same nonsense platform.setCwd once produced).
    if (path.len == 0) return null;
    const win_shape = (path.len >= 2 and path[1] == ':' and
        ((path[0] >= 'a' and path[0] <= 'z') or (path[0] >= 'A' and path[0] <= 'Z'))) or
        (path.len >= 2 and path[0] == '\\' and path[1] == '\\');
    const posix_abs = path[0] == '/';
    var abs: []const u8 = path;
    var abs_owned: ?[]u8 = null;
    defer if (abs_owned) |a| alloc.free(a);
    if (!win_shape and !posix_abs) {
        abs_owned = std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ cwd, if (std.mem.indexOfScalar(u8, cwd, '/') != null) "/" else "\\", path }) catch return null;
        abs = abs_owned.?;
    }
    if (std.mem.startsWith(u8, abs, cwd)) {
        var rel = abs[cwd.len..];
        while (rel.len > 0 and (rel[0] == '/' or rel[0] == '\\')) rel = rel[1..];
        return alloc.dupe(u8, rel) catch null;
    }
    // Outside cwd: store as-is (absolute) — restore still works.
    return alloc.dupe(u8, abs) catch null;
}

// ---- tests -----------------------------------------------------------------

test "checkpoint json roundtrip" {
    const alloc = std.testing.allocator;
    var files = try alloc.alloc([]u8, 2);
    files[0] = try alloc.dupe(u8, "src/a.zig");
    files[1] = try alloc.dupe(u8, "README.md");
    var cp = Checkpoint{ .sha = try alloc.dupe(u8, "abc1234"), .prompt = try alloc.dupe(u8, "fix the bug"), .files = files };
    defer cp.deinit(alloc);
    const j = try cp.toJson(alloc);
    defer alloc.free(j);
    var cp2 = Checkpoint.fromJson(alloc, j).?;
    defer cp2.deinit(alloc);
    try std.testing.expectEqualStrings("abc1234", cp2.sha);
    try std.testing.expectEqualStrings("fix the bug", cp2.prompt);
    try std.testing.expectEqual(@as(usize, 2), cp2.files.len);
    try std.testing.expectEqualStrings("src/a.zig", cp2.files[0]);
}

test "normalizePath: relative/absolute/outside" {
    const alloc = std.testing.allocator;
    const rel = normalizePath(alloc, "/home/u/proj", "src/a.zig").?;
    defer alloc.free(rel);
    try std.testing.expectEqualStrings("src/a.zig", rel);
    const abs_in = normalizePath(alloc, "/home/u/proj", "/home/u/proj/src/b.zig").?;
    defer alloc.free(abs_in);
    try std.testing.expectEqualStrings("src/b.zig", abs_in);
    const outside = normalizePath(alloc, "/home/u/proj", "/etc/hosts").?;
    defer alloc.free(outside);
    try std.testing.expectEqualStrings("/etc/hosts", outside);
}

test "repo commit+restore (real git)" {
    // Arena: shell.exec's reader threads race the test allocator's leak
    // check on the output buffers (they append from their own thread); the
    // production call sites use a long-lived allocator where this is fine.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const io = std.testing.io;
    // git present?
    var probe = std.array_list.Managed(u8).init(alloc);
    defer probe.deinit();
    const has_git = blk: {
        _ = shell.exec(alloc, io, shell.defaultConfig(), "git --version", .{}, &probe) catch break :blk false;
        break :blk true;
    };
    if (!has_git) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    const agent_dir = try std.fmt.allocPrint(alloc, "{s}/agent", .{root});
    var repo = try Repo.init(alloc, io, agent_dir, "sess1", root);

    // v1
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "version one" });
    const sha1 = repo.commit(&.{"notes.txt"}) orelse return error.TestUnexpectedResult;
    // v2
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "version two BROKEN" });
    // restore to v1
    try std.testing.expect(repo.restore(sha1, &.{"notes.txt"}));
    var back_buf: [256]u8 = undefined;
    const back = try tmp.dir.readFile(io, "notes.txt", &back_buf);
    try std.testing.expectEqualStrings("version one", back);
}
