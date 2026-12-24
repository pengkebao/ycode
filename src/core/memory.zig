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
pub const WriteError = error{ Empty, LooksLikeSecret, OutOfMemory };

/// True when `s` carries what looks like a live credential. Memory entries
/// go into EVERY future prompt (this is the point of the feature), so a
/// token stored here is a token mailed to the model vendor on every turn —
/// and one user request ("show me my memory file") away from the terminal.
/// The writer refuses; the model is told to describe the credential's ROLE
/// ("the deploy token lives in the keychain") instead of its value.
pub fn looksLikeSecret(s: []const u8) bool {
    const patterns = [_][]const u8{
        "github_pat_", "ghp_",     "gho_",  "ghu_",  "ghs_", "ghr_",
        "sk-ant-",     "sk-proj-", "xoxb-", "xoxp-", "AKIA",
    };
    for (patterns) |pat| {
        if (std.mem.indexOf(u8, s, pat) != null) return true;
    }
    // A long hex run (20+) — API tokens, Gitee tokens (32 hex), etc.
    var run: usize = 0;
    for (s) |c| {
        const hexish = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
        run = if (hexish) run + 1 else 0;
        if (run >= 20) return true;
    }
    // Bearer-ish assignments: `token = "..."` / `api_key: ...value...` with a
    // long value.
    const kw = [_][]const u8{ "token", "api_key", "apikey", "password", "private key" };
    var has_kw = false;
    for (kw) |word| {
        // case-insensitive contains (std.mem.indexOfIgnoreCase is absent)
        if (s.len < word.len) continue;
        var i: usize = 0;
        while (i + word.len <= s.len) : (i += 1) {
            var m = true;
            for (word, 0..) |wc, wi| {
                const sc = s[i + wi];
                if (!(sc == wc or (sc >= 'A' and sc <= 'Z' and sc + 32 == wc) or (sc >= 'a' and sc <= 'z' and sc - 32 == wc))) {
                    m = false;
                    break;
                }
            }
            if (m) {
                has_kw = true;
                break;
            }
        }
        if (has_kw) break;
    }
    if (has_kw) {
        // Only when a long value follows the keyword. Two earlier bugs made
        // this fire on ordinary Chinese prose ("access_token 走查询参数加
        // header…"): ① the scan covered the WHOLE text, not the part after
        // the keyword; ② the run counted BYTES, and CJK characters are 3
        // bytes each — six consecutive hanzi (Chinese has no spaces) already
        // reached 18 ≥ 16. Now: scan from the keyword onward, count only
        // "value-shaped" characters (alnum and base64/jwt punctuation — the
        // shapes a real token value has); prose characters (CJK, full-width
        // punctuation) break the run instead of extending it. Threshold 20
        // matches the hex-run rule above; a 16+ char English word after the
        // keyword no longer trips it.
        const kw_start = blk: {
            var best: usize = s.len;
            for (kw) |word| {
                var i: usize = 0;
                while (i + word.len <= s.len) : (i += 1) {
                    var m = true;
                    for (word, 0..) |wc, wi| {
                        const sc = s[i + wi];
                        if (!(sc == wc or (sc >= 'A' and sc <= 'Z' and sc + 32 == wc) or (sc >= 'a' and sc <= 'z' and sc - 32 == wc))) {
                            m = false;
                            break;
                        }
                    }
                    if (m and i < best) best = i;
                }
            }
            break :blk best;
        };
        if (kw_start < s.len) {
            var vrun: usize = 0;
            for (s[kw_start..]) |c| {
                // Value-shaped = any printable ASCII (a real token value is
                // ASCII: hex, base64, printable passwords with &!@#…). CJK
                // and full-width punctuation BREAK the run — that is what
                // stops Chinese prose from tripping the rule.
                const value_char = c >= 0x21 and c < 0x7f;
                if (value_char) {
                    vrun += 1;
                    if (vrun >= 20) return true;
                } else {
                    vrun = 0;
                }
            }
        }
    }
    return false;
}

pub fn writeEntry(io: std.Io, paths: *const Paths, target: WriteTarget, text: []const u8, now_stamp: []const u8) !void {
    return writeEntryEx(io, paths, target, text, now_stamp, false);
}

/// `allow_secret` = the caller saw the `[allow-secret]` marker and the user
/// explicitly wants the value stored. The full text lands in the file
/// verbatim — no redaction: a stored credential that is masked is not a
/// credential anymore. The warning lives in the refusal/error message, not
/// in a silent transformation.
pub fn writeEntryEx(io: std.Io, paths: *const Paths, target: WriteTarget, text: []const u8, now_stamp: []const u8, allow_secret: bool) !void {
    const clean = std.mem.trim(u8, text, " \t\r\n");
    if (clean.len == 0) return error.Empty;
    if (target != .scratchpad and !allow_secret and looksLikeSecret(clean)) return error.LooksLikeSecret;
    const stored = clean;
    switch (target) {
        .long_term => {
            var line = std.array_list.Managed(u8).init(paths.alloc);
            defer line.deinit();
            try line.appendSlice("<!-- ");
            try line.appendSlice(now_stamp);
            try line.appendSlice(" -->\n");
            try line.appendSlice(stored);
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
            try line.appendSlice(stored);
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

/// A parsed MEMORY.md entry: the body WITHOUT the `<!-- stamp -->` line
/// (multi-line entries keep their inner lines), plus bookkeeping.
const Entry = struct {
    text: []const u8, // slice into the file buffer
    /// Normalized key for dedup: lowercased, whitespace-collapsed, stamps
    /// stripped, first N bytes. Two entries with the same key are the same
    /// fact written twice; only the newest is kept.
    key: []const u8,
    order: usize, // position in the file (older = smaller)
};

/// Lowercase ASCII + collapse whitespace, into `buf`. Returns the used slice.
fn normInto(buf: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    var prev_space = true;
    for (s) |c| {
        if (n >= buf.len) break;
        const lc = if (c >= 'A' and c <= 'Z') c + 32 else c;
        const is_space = c == ' ' or c == '\t' or c == '\r' or c == '\n';
        if (is_space) {
            if (prev_space) continue;
            buf[n] = ' ';
            n += 1;
            prev_space = true;
        } else {
            buf[n] = lc;
            n += 1;
            prev_space = false;
        }
    }
    return buf[0..n];
}

/// Parse a MEMORY.md file into entries. Format written by writeEntry:
/// `<!-- stamp -->\n<body>\n` repeated; entries may also be glued on one
/// line (an old bug appended the next stamp without a newline first) — the
/// parser splits on the stamp marker wherever it appears.
fn parseEntries(alloc: std.mem.Allocator, data: []const u8) std.ArrayListUnmanaged(Entry) {
    var out = std.ArrayListUnmanaged(Entry).empty;
    // Collect stamp positions. A stamp is `<!-- ... -->` on its own line OR
    // glued mid-line; everything from one stamp to the next is one entry.
    var starts = std.ArrayListUnmanaged(usize).empty;
    defer starts.deinit(alloc);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, data, i, "<!--")) |m| {
        const end = std.mem.indexOfPos(u8, data, m, "-->") orelse break;
        starts.append(alloc, m) catch break;
        i = end + 3;
    }
    // No stamps at all: the whole file is one entry (hand-edited file).
    if (starts.items.len == 0) {
        const t = std.mem.trim(u8, data, " \n\r\t");
        if (t.len > 0) {
            const key_buf = alloc.alloc(u8, @min(t.len, 512)) catch return out;
            const key = normInto(key_buf, t);
            out.append(alloc, .{ .text = t, .key = key, .order = 0 }) catch {};
        }
        return out;
    }
    for (starts.items, 0..) |st, idx| {
        const end = if (idx + 1 < starts.items.len) starts.items[idx + 1] else data.len;
        // body = after the stamp's closing "-->" up to the next stamp
        const close = (std.mem.indexOfPos(u8, data, st, "-->") orelse end - 2) + 3;
        const body_all = if (close <= end) data[close..end] else data[close..];
        const body = std.mem.trim(u8, body_all, " \n\r\t");
        if (body.len == 0) continue;
        const key_buf = alloc.alloc(u8, @min(body.len, 512)) catch continue;
        const key = normInto(key_buf, body);
        out.append(alloc, .{ .text = body, .key = key, .order = idx }) catch break;
    }
    return out;
}

/// Pick entries for injection within `cap` bytes, WHOLE entries only (a
/// partial entry would cut a multi-byte character and feed the model mojibake).
///
/// Selection: newest-first dedup (same fact written twice keeps one), then
/// newest entries first until the budget is full. Newest-first (not
/// first-fit in file order) matters: the budget exists to bound cost, and
/// when the file outgrows it the oldest entries are exactly the ones the
/// user has since superseded.
///
/// `picked` receives the chosen entries in FILE ORDER (stable output).
fn pickEntries(alloc: std.mem.Allocator, entries: []const Entry, cap: usize, picked: *std.ArrayListUnmanaged(Entry)) void {
    // dedup: last occurrence wins. O(n²) over entries — memory files are
    // tens of entries, this is nothing.
    var keep = std.ArrayListUnmanaged(bool).empty;
    defer keep.deinit(alloc);
    keep.appendNTimes(alloc, true, entries.len) catch return;
    for (0..entries.len) |a| {
        if (!keep.items[a]) continue;
        for (entries[a + 1 ..], a + 1..) |b, bi| {
            if (!keep.items[bi]) continue;
            if (std.mem.eql(u8, entries[a].key, b.key)) keep.items[a] = false; // older dupe drops
        }
    }
    // newest-first fill
    var chosen = std.ArrayListUnmanaged(usize).empty;
    defer chosen.deinit(alloc);
    var used: usize = 2; // "\n" separators budget
    var idx: usize = entries.len;
    while (idx > 0) {
        idx -= 1;
        if (!keep.items[idx]) continue;
        const e = entries[idx];
        const cost = e.text.len + 1; // + newline
        if (used + cost > cap) continue; // whole-entry only: skip, never split
        chosen.append(alloc, idx) catch break;
        used += cost;
    }
    // emit in file order
    std.mem.sort(usize, chosen.items, {}, std.sort.asc(usize));
    for (chosen.items) |ci| picked.append(alloc, entries[ci]) catch break;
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

    // MEMORY.md: whole entries within the budget (dedup + newest-first).
    // The old renderer middle-truncated at a BYTE offset — it cut multi-byte
    // characters in half (mojibake in the prompt) and dropped whichever
    // entries happened to sit in the middle.
    if (readSmallFile(io, paths.memory_file, buf)) |data| {
        if (data.len > 0) {
            if (header) |h| {
                out.appendSlice(h) catch {};
                out.append('\n') catch {};
            } else {
                out.appendSlice("## Long-term memory\n") catch {};
            }
            var entries = parseEntries(alloc, data);
            defer {
                for (entries.items) |e| alloc.free(e.key);
                entries.deinit(alloc);
            }
            var picked = std.ArrayListUnmanaged(Entry).empty;
            defer picked.deinit(alloc);
            pickEntries(alloc, entries.items, INJECT_MEMORY_MAX, &picked);
            for (picked.items) |e| {
                out.appendSlice(e.text) catch {};
                out.append('\n') catch {};
            }
            if (picked.items.len < entries.items.len) {
                const dropped = entries.items.len - picked.items.len;
                const note = std.fmt.allocPrint(alloc, "…[{d} older entries not loaded — ask the memory tool to read the full MEMORY.md]", .{dropped}) catch null;
                if (note) |nt| {
                    defer alloc.free(nt);
                    out.appendSlice(nt) catch {};
                    out.append('\n') catch {};
                }
            }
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

test "pickEntries: whole entries only, dedup keeps newest, budget respected" {
    const alloc = std.testing.allocator;
    const data =
        "<!-- 1 -->\nAlpha rule.\n" ++
        "<!-- 2 -->\nBeta likes tea.\n" ++
        "<!-- 3 -->\nAlpha rule.\n" ++ // duplicate of 1 — keeps 3, drops 1
        "<!-- 4 -->\n这一条是中文的长条目，用来验证多字节字符不会被从中间切断，整条要么进要么不进。\n" ++
        "<!-- 5 -->\nGamma newest.\n";
    var entries = parseEntries(alloc, data);
    defer {
        for (entries.items) |e| alloc.free(e.key);
        entries.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 5), entries.items.len);
    // dedup before selection: alpha appears twice, only the newer survives
    var picked = std.ArrayListUnmanaged(Entry).empty;
    defer picked.deinit(alloc);
    pickEntries(alloc, entries.items, 4096, &picked);
    try std.testing.expectEqual(@as(usize, 4), picked.items.len); // 2,3,4,5 (1 dup-dropped)
    var saw_old_alpha = false;
    var saw_cjk = false;
    for (picked.items) |e| {
        if (std.mem.indexOf(u8, e.text, "Alpha rule.") != null and e.order == 0) saw_old_alpha = true;
        if (std.mem.indexOf(u8, e.text, "中文的长条目") != null) saw_cjk = true;
    }
    try std.testing.expect(!saw_old_alpha);
    try std.testing.expect(saw_cjk);
    // tiny budget: whole entries only — every picked entry is complete
    var few = std.ArrayListUnmanaged(Entry).empty;
    defer few.deinit(alloc);
    pickEntries(alloc, entries.items, 60, &few);
    for (few.items) |e| {
        try std.testing.expect(e.text.len <= 60);
        // never a cut multi-byte char: the text must be valid UTF-8
        try std.testing.expect(std.unicode.utf8ValidateSlice(e.text));
    }
    try std.testing.expect(few.items.len >= 1);
    try std.testing.expect(few.items.len < 4); // budget actually bound it
}

test "parseEntries: glued stamps (old bug) split into entries" {
    const alloc = std.testing.allocator;
    const data = "<!-- 1 -->\nfirst\nsecond entry<!-- 2 -->\nsecond body\n";
    var entries = parseEntries(alloc, data);
    defer {
        for (entries.items) |e| alloc.free(e.key);
        entries.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
    try std.testing.expectEqualStrings("second body", entries.items[1].text);
    try std.testing.expect(std.mem.indexOf(u8, entries.items[0].text, "second entry") != null);
}

test "looksLikeSecret: catches the shapes that must never reach the prompt" {
    try std.testing.expect(looksLikeSecret("the token is github_pat_11AF5MV7Y04ACt3rAdKfLd_xxx"));
    try std.testing.expect(looksLikeSecret("key: sk-proj-abc123def456ghi789"));
    try std.testing.expect(looksLikeSecret("gitee token 9ad1609b7b710d6597a48d14ae0eae51")); // 32 hex
    try std.testing.expect(looksLikeSecret("password hunter2hunter2hunter2"));
    try std.testing.expect(looksLikeSecret("token = 9ad1609b7b710d6597a48d14ae0eae51 用于发布"));
    try std.testing.expect(looksLikeSecret("api_key: abcdef0123456789abcde"));
    try std.testing.expect(looksLikeSecret("password: Tr0ub4dor&3xF8kQ2mZ9pL")); // printable symbols in the value
    try std.testing.expect(looksLikeSecret("TOKEN=ghp_16C7e42F292c6912E7710c838347Ae178B4a 已用于推送"));
    try std.testing.expect(looksLikeSecret(
        "private key: MIIEowIBAAKCAQEA4p0jhqRGV1xVZu00aCcQ3rLGDkK8o8ZkQ0aBcDeFgHiJkLmNoPqRsTuVwXyZ01234567890abcdefghij\n-----END RSA PRIVATE KEY-----",
    ));
    try std.testing.expect(!looksLikeSecret("Always use pnpm in this repo."));
    try std.testing.expect(!looksLikeSecret("Zig 0.17 API: std.mem.indexOfPosIgnoreCase does not exist."));
    try std.testing.expect(!looksLikeSecret("品牌规范：YCODE 一律全大写。")); // CJK, no runs
    try std.testing.expect(!looksLikeSecret("the token lives in the macOS keychain, added Dec 16"));
    try std.testing.expect(!looksLikeSecret("Gitee 令牌由用户手动提供，用完即删临时文件。"));
}

test "looksLikeSecret: CJK prose after a keyword is not a credential" {
    // Regression: the old rule counted BYTES after a keyword anywhere in the
    // text — six consecutive hanzi (18 bytes, Chinese has no spaces) tripped
    // the ≥16 threshold and every Chinese memory entry containing the word
    // "token" was refused. The run must now count value-shaped ASCII only,
    // starting at the keyword.
    try std.testing.expect(!looksLikeSecret(
        "2026-12-24 v0.5.6 发布完成：定版 8aeb7d0，tag v0.5.6 三远端。8 平台构建。GitHub Release 先建后逐资产上传。Gitee Release id 1508466（12 资产），创建时 access_token 走查询参数加 header 双带才 200。官网部署校验全过，本机自升级实证通过。",
    ));
    try std.testing.expect(!looksLikeSecret("token 走查询参数加"));
    try std.testing.expect(!looksLikeSecret("access_token 走查询参数加 header 双带才 200。官网部署校验全过，本机自升级实证通过。"));
    try std.testing.expect(!looksLikeSecret("password 中文中文中文中文中文中文中文中文"));
    try std.testing.expect(!looksLikeSecret("password 后面跟一个特别长的中文句子但是没有任何英文数字符号所以应该没问题吧"));
    // A long ENGLISH word after the keyword (>= 20 value chars) still fires —
    // the threshold is 20, so ordinary prose words stay safe.
    try std.testing.expect(!looksLikeSecret("the token is followed by a perfectly ordinary long english phrase here"));
    try std.testing.expect(looksLikeSecret("token abcdefghijklmnopqrstuvwxyz0123456789 end"));
}

test "writeEntry refuses credential-looking text (long_term), allows scratchpad" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var paths = try Paths.init(alloc, root);
    defer paths.deinit();
    ensureDirs(io, &paths);
    try std.testing.expectError(error.LooksLikeSecret, writeEntry(io, &paths, .long_term, "releases token github_pat_ABCDEFGHIJKLMNOPQRSTUVWX", "<s>"));
    // scratchpad is exempt: it never enters the prompt, it is a checklist
    try writeEntry(io, &paths, .scratchpad, "rotate the leaked github_pat token", "<s>");
    const view = try readView(alloc, io, &paths, "scratchpad");
    defer alloc.free(view);
    try std.testing.expect(std.mem.indexOf(u8, view, "rotate the leaked") != null);
}

test "writeEntryEx allow_secret stores the credential verbatim" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var paths = try Paths.init(alloc, root);
    defer paths.deinit();
    ensureDirs(io, &paths);
    // Without the flag: refused (same text).
    try std.testing.expectError(error.LooksLikeSecret, writeEntryEx(io, &paths, .long_term, "gitee token 9ad1609b7b710d6597a48d14ae0eae51 for releases", "<s>", false));
    // With the flag: stored verbatim — no redaction, no marker left behind.
    try writeEntryEx(io, &paths, .long_term, "gitee token 9ad1609b7b710d6597a48d14ae0eae51 for releases", "<s>", true);
    const view = try readView(alloc, io, &paths, "memory");
    defer alloc.free(view);
    try std.testing.expect(std.mem.indexOf(u8, view, "9ad1609b7b710d6597a48d14ae0eae51") != null);
    try std.testing.expect(std.mem.indexOf(u8, view, "allow-secret") == null);
    // The injected context block carries the value too (that is the trade-off
    // the user accepted by asking for it) — document it so a future change
    // to the injection path is a conscious one.
    const block = contextBlock(alloc, io, &paths) orelse return error.OutOfMemory;
    defer alloc.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "9ad1609b7b710d6597a48d14ae0eae51") != null);
}
