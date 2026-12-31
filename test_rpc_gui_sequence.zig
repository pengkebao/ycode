//! Regression: a GUI click sequence around "清除 / 新会话 / 切换会话"
//! must not double-free.
//!
//! Observed (zpi gui abort, "pointer being freed was not allocated"):
//! after clearing the view / starting a new session and then clicking
//! around (switch session, takeover), the process died. Driven through the
//! REAL command path — Rpc.submit (JSON parse, like the browser's POST)
//! followed by execJob (the job loop body) — so the Job's own allocations
//! (type/id/text/name/cwd) are exercised exactly as in production.
const std = @import("std");
const agent = @import("src/core/agent.zig");
const msgmod = @import("src/core/message.zig");
const config = @import("src/core/config.zig");
const rpcmod = @import("src/core/rpc.zig");
const ss = @import("src/core/session_store.zig");
const sl = @import("src/core/session_lock.zig");
const tools = @import("src/tools/registry.zig");
const aiprovider = @import("src/ai/provider.zig");
const connect_guard = @import("src/ai/connect_guard.zig");
const sse = @import("src/ai/sse.zig");
const platform = @import("src/platform.zig");

fn myPid() i64 {
    return @intCast(platform.pid());
}

const Fixture = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    tmp: std.testing.TmpDir,
    root: [1024]u8,
    root_len: usize,
    sess_dir: []u8,
    path_a: []u8,
    path_b: []u8,
    lock_b: []u8,
    foreign: sl.Lock,
    model: config.Config.Model,
    registry: tools.Registry,
    session: agent.Session,
    cfg: config.Config,
    rpc: rpcmod.Rpc,

    fn rootPath(self: *Fixture) []const u8 {
        return self.root[0..self.root_len];
    }

    fn deinit(self: *Fixture) void {
        self.rpc.deinit();
        if (self.session.store) |st| st.deinit();
        self.session.deinit(); // releases the provider it owns
        self.registry.deinit();
        self.cfg.models.deinit();
        self.foreign.deinit();
        // list_sessions/list_projects populated the process-lifetime sidebar
        // metadata cache with this fixture's allocator — release it or the
        // leak checker fails the run.
        ss.clearListMetaCacheForTests(self.alloc, self.io);
        self.alloc.free(self.lock_b);
        self.alloc.free(self.path_b);
        self.alloc.free(self.path_a);
        self.alloc.free(self.sess_dir);
        self.alloc.free(self.model.provider);
        self.alloc.free(self.model.id);
        self.alloc.free(self.model.name);
        self.alloc.free(self.model.base_url);
        self.alloc.free(self.model.api_key);
        self.alloc.free(self.model.api);
        self.tmp.cleanup();
    }
};

fn writeSession(io: std.Io, path: []const u8, cwd: []const u8, id: []const u8) !void {
    const line = try std.fmt.allocPrint(std.testing.allocator,
        "{{\"type\":\"session\",\"version\":3,\"id\":\"{s}\",\"timestamp\":\"2026-01-01T00:00:00.000Z\",\"cwd\":\"{s}\"}}\n" ++
            "{{\"type\":\"message\",\"id\":\"aaaa0001\",\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:01.000Z\",\"message\":{{\"role\":\"user\",\"content\":\"hi\"}}}}\n",
        .{ id, cwd });
    defer std.testing.allocator.free(line);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = line });
}

fn initFixture(alloc: std.mem.Allocator) !*Fixture {
    const io = std.Io.Threaded.global_single_threaded.io();
    const f = try alloc.create(Fixture);
    errdefer alloc.destroy(f);
    f.* = undefined;
    f.alloc = alloc;
    f.io = io;
    f.tmp = std.testing.tmpDir(.{});
    f.root_len = try f.tmp.dir.realPath(io, &f.root);
    const root = f.rootPath();
    f.sess_dir = try std.fmt.allocPrint(alloc, "{s}/sessions", .{root});
    try std.Io.Dir.cwd().createDirPath(io, f.sess_dir);
    f.path_a = try std.fmt.allocPrint(alloc, "{s}/a.jsonl", .{f.sess_dir});
    f.path_b = try std.fmt.allocPrint(alloc, "{s}/b.jsonl", .{f.sess_dir});
    try writeSession(io, f.path_a, root, "aaaaaaaa-0000-0000-0000-000000000001");
    try writeSession(io, f.path_b, root, "bbbbbbbb-0000-0000-0000-000000000002");
    f.lock_b = try sl.lockPath(alloc, f.path_b);
    // B is held by another live process (pid 1): the "TUI has it open" case.
    f.foreign = sl.acquireWithPid(alloc, io, f.lock_b, .tui, "mac", 1).acquired;

    // Port 1 is reserved (RFC 6890) and nothing listens on loopback:1 →
    // connect() fails with ECONNREFUSED IMMEDIATELY. The fixture must not
    // point at a real host: steer/follow_up go through cmdQueue →
    // runPrompt → streamChat, and with the default 30 s connect budget the
    // test would sit in the connect-guard poll for 30 s per prompt.
    f.model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &f.model);
    f.registry = tools.Registry.init(alloc);
    try tools.registerAll(&f.registry);
    f.session = try agent.Session.init(alloc, io, &f.model, &f.registry, provider, "test");
    f.cfg = config.Config{ .base_dir = @constCast(root), .models = .init(alloc), .special_models = .init(alloc), .permission = config.permissions.Config.init(alloc) };
    f.rpc = rpcmod.Rpc.init(alloc, io, &f.session, &f.cfg, f.sess_dir, root, std.Io.File.stdout());
    f.rpc.lock_pid = myPid();
    return f;
}

/// Run one command the way the GUI does: JSON in, job loop body executes it.
fn cmd(f: *Fixture, json: []const u8) void {
    f.rpc.submit(json);
    f.rpc.execJob();
}

test "gui click sequence: new_session / switch / takeover around a cleared view" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    const A = f.path_a;
    const B = f.path_b;
    var buf: [512]u8 = undefined;

    // Boot on A (the GUI restores the last session).
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"1\",\"name\":\"{s}\"}}", .{A}));
    // The user chatted in A → the prompt path took A's lock.
    _ = f.rpc.acquireInitialLock();
    try std.testing.expect(f.rpc.lock != null);

    // "＋ 新会话" (what one clicks after 清除): store is replaced; the lock
    // handle still belongs to A until the next prompt/switch drops it.
    cmd(f, "{\"type\":\"new_session\",\"id\":\"2\"}");
    try std.testing.expect(f.session.store != null);
    const new_path = try alloc.dupe(u8, f.session.store.?.path);
    defer alloc.free(new_path);
    try std.testing.expect(!std.mem.eql(u8, new_path, A));

    // Then clicking around: B is locked (read-only), back to A, new again,
    // A again, takeover attempts on B…
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"3\",\"name\":\"{s}\"}}", .{B}));
    try std.testing.expect(f.rpc.lock_holder != null);
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"4\",\"name\":\"{s}\"}}", .{A}));
    try std.testing.expect(f.rpc.lock != null);
    cmd(f, "{\"type\":\"new_session\",\"id\":\"5\"}");
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"6\",\"name\":\"{s}\"}}", .{A}));
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"7\",\"name\":\"{s}\"}}", .{B}));
    // Takeover on the locked B: rewrites B's lock with our pid.
    cmd(f, "{\"type\":\"takeover_session\",\"id\":\"8\"}");
    try std.testing.expect(f.rpc.lock != null);
    try std.testing.expect(f.rpc.lock_holder == null);
    // Back to A, then re-select A while holding it.
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"9\",\"name\":\"{s}\"}}", .{A}));
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"10\",\"name\":\"{s}\"}}", .{A}));
    // Clone / fork path also swaps the store.
    cmd(f, "{\"type\":\"clone\",\"id\":\"11\"}");
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"12\",\"name\":\"{s}\"}}", .{B}));
    // Read-only commands interleaved (the page fires these after every switch).
    cmd(f, "{\"type\":\"get_state\",\"id\":\"13\"}");
    cmd(f, "{\"type\":\"list_sessions\",\"id\":\"14\"}");
    cmd(f, "{\"type\":\"list_projects\",\"id\":\"15\"}");
    cmd(f, "{\"type\":\"get_commands\",\"id\":\"16\"}");
    cmd(f, "{\"type\":\"get_messages\",\"id\":\"17\"}");
}

test "new_session with a cwd, then switch back to the previous session" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    var buf: [512]u8 = undefined;
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"1\",\"name\":\"{s}\"}}", .{f.path_a}));
    _ = f.rpc.acquireInitialLock();
    // "new chat in <project>" from the sidebar: carries a cwd.
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{f.rootPath()});
    defer alloc.free(proj);
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"new_session\",\"id\":\"2\",\"cwd\":\"{s}\"}}", .{proj}));
    try std.testing.expectEqualStrings(proj, f.session.store.?.cwd);
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"3\",\"name\":\"{s}\"}}", .{f.path_a}));
    try std.testing.expect(f.rpc.lock != null);
}

test "new_session / switch_session re-render the <cwd> system-prompt section" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    var buf: [512]u8 = undefined;
    // Boot prompt: fixture says "test" — the OLD bug left it untouched on
    // adoptStore (only exec_ctx.cwd moved), so the model kept reading the
    // boot cwd from <cwd> in the system prompt.
    try std.testing.expectEqualStrings("test", f.session.context.system_prompt);

    // New project: the prompt must be rebuilt with the NEW cwd section.
    const proj = try std.fmt.allocPrint(alloc, "{s}/proj", .{f.rootPath()});
    defer alloc.free(proj);
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"new_session\",\"id\":\"1\",\"cwd\":\"{s}\"}}", .{proj}));
    try std.testing.expectEqualStrings(proj, f.session.store.?.cwd);
    try std.testing.expectEqualStrings(proj, f.session.exec_ctx.cwd);
    try std.testing.expect(std.mem.indexOf(u8, f.session.context.system_prompt, "<cwd>\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.session.context.system_prompt, proj) != null);

    // Switch back to A: the prompt must show A's cwd again (both session
    // files carry root as cwd — writeSession writes the header with it).
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"2\",\"name\":\"{s}\"}}", .{f.path_a}));
    try std.testing.expectEqualStrings(root_of(f), f.session.exec_ctx.cwd);
    try std.testing.expect(std.mem.indexOf(u8, f.session.context.system_prompt, root_of(f)) != null);
    try std.testing.expect(std.mem.indexOf(u8, f.session.context.system_prompt, proj) == null);
}

fn root_of(f: *Fixture) []const u8 {
    return f.root[0..f.root_len];
}

test "user-reported sequence: switch → locked → takeover → switch → locked → takeover → switch" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    var buf: [512]u8 = undefined;
    // Session "你好" (A, free) and the "/var/folders/…" one (B, held by pid 1).
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"1\",\"name\":\"{s}\"}}", .{f.path_a}));
    try std.testing.expect(f.rpc.lock != null);
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"2\",\"name\":\"{s}\"}}", .{f.path_b}));
    try std.testing.expect(f.rpc.lock == null);
    try std.testing.expect(f.rpc.lock_holder != null); // "此会话正在其它窗口中使用"
    // 接管
    cmd(f, "{\"type\":\"takeover_session\",\"id\":\"3\"}");
    try std.testing.expect(f.rpc.lock != null);
    try std.testing.expect(f.rpc.lock_holder == null);
    // back to 你好 — the user says this ALSO showed "in use"
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"4\",\"name\":\"{s}\"}}", .{f.path_a}));
    const a_locked = f.rpc.lock == null and f.rpc.lock_holder != null;
    // 接管 again
    cmd(f, "{\"type\":\"takeover_session\",\"id\":\"5\"}");
    // then click 你好 once more
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"6\",\"name\":\"{s}\"}}", .{f.path_a}));
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"7\",\"name\":\"{s}\"}}", .{f.path_b}));
    cmd(f, "{\"type\":\"takeover_session\",\"id\":\"8\"}");
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"9\",\"name\":\"{s}\"}}", .{f.path_a}));
    std.debug.print("\n  A locked after takeover-of-B: {}\n", .{a_locked});
}

test "ensureSessionLock: holding THIS session's lock is a no-op (no drop/re-acquire)" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    var buf: [512]u8 = undefined;
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"1\",\"name\":\"{s}\"}}", .{f.path_a}));
    const held = f.rpc.lock.?;
    const gen = held.generation;
    const st = try std.Io.Dir.cwd().statFile(f.io, held.path, .{});
    const mtime0: i128 = st.mtime.nanoseconds;
    // The prompt path's pre-write check, twice. Must keep the SAME Lock node
    // (the old lock-path-vs-jsonl-path comparison never matched, so every
    // prompt dropped and re-created the lock file).
    _ = f.rpc.acquireInitialLock();
    _ = f.rpc.acquireInitialLock();
    try std.testing.expect(f.rpc.lock == held);
    try std.testing.expectEqual(gen, f.rpc.lock.?.generation);
    const st2 = try std.Io.Dir.cwd().statFile(f.io, held.path, .{});
    try std.testing.expectEqual(mtime0, st2.mtime.nanoseconds); // file untouched
    // Re-selecting the session we hold must be writable, never "locked" by us.
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"2\",\"name\":\"{s}\"}}", .{f.path_a}));
    try std.testing.expect(f.rpc.lock != null);
    try std.testing.expect(f.rpc.lock_holder == null);
}

test "delete_session: removes file + lock sidecar; refuses active / foreign-locked / outside paths" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    var buf: [512]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    // Boot on A so B is not the active session.
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"switch_session\",\"id\":\"1\",\"name\":\"{s}\"}}", .{f.path_a}));
    // A third, free session with an export next to it.
    const path_c = try std.fmt.allocPrint(alloc, "{s}/c.jsonl", .{f.sess_dir});
    defer alloc.free(path_c);
    const html_c = try std.fmt.allocPrint(alloc, "{s}.html", .{path_c});
    defer alloc.free(html_c);
    try writeSession(f.io, path_c, f.rootPath(), "cccccccc-0000-0000-0000-000000000003");
    try cwd.writeFile(f.io, .{ .sub_path = html_c, .data = "<html></html>" });
    const lock_c = try sl.lockPath(alloc, path_c);
    defer alloc.free(lock_c);
    // Our OWN stale lock next to C (left by dropLock) must not block the delete.
    const own_lock = try std.fmt.allocPrint(alloc, "{{\"pid\":{d},\"frontend\":\"gui\",\"host\":\"zpi\",\"acquired_at\":\"x\",\"takeover_generation\":1}}", .{myPid()});
    defer alloc.free(own_lock);
    try cwd.writeFile(f.io, .{ .sub_path = lock_c, .data = own_lock });

    // 1. active session → refused, file intact.
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"delete_session\",\"id\":\"2\",\"name\":\"{s}\"}}", .{f.path_a}));
    try cwd.access(f.io, f.path_a, .{}); // still there
    // 2. outside the sessions dir → refused.
    cmd(f, "{\"type\":\"delete_session\",\"id\":\"3\",\"name\":\"/etc/hosts\"}");
    // 3. B is held by a live foreign pid (fixture: pid 1) → refused "locked".
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"delete_session\",\"id\":\"4\",\"name\":\"{s}\"}}", .{f.path_b}));
    try cwd.access(f.io, f.path_b, .{}); // still there
    // 4. C: free → deleted together with its .lock and .html.
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"delete_session\",\"id\":\"5\",\"name\":\"{s}\"}}", .{path_c}));
    try std.testing.expectError(error.FileNotFound, cwd.access(f.io, path_c, .{}));
    try std.testing.expectError(error.FileNotFound, cwd.access(f.io, lock_c, .{}));
    try std.testing.expectError(error.FileNotFound, cwd.access(f.io, html_c, .{}));
    // 5. already gone → "no such session", no crash.
    cmd(f, try std.fmt.bufPrint(&buf, "{{\"type\":\"delete_session\",\"id\":\"6\",\"name\":\"{s}\"}}", .{path_c}));
}

test "set_model: accepts the GUI's provider/id reference as well as a bare id" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    // Two providers; one model id exists under BOTH (the ref must be
    // unambiguous), and one id contains a slash (org/model).
    const P = struct {
        fn add(cfg: *config.Config, a: std.mem.Allocator, prov: []const u8, id: []const u8) !void {
            try cfg.models.append(.{
                .provider = try a.dupe(u8, prov),
                .id = try a.dupe(u8, id),
                .name = try a.dupe(u8, id),
                .base_url = try a.dupe(u8, "http://localhost:1/v1"),
                .api_key = try a.dupe(u8, ""),
                .api = try a.dupe(u8, "openai-completions"),
            });
        }
    };
    try P.add(&f.cfg, alloc, "alpha", "m1");
    try P.add(&f.cfg, alloc, "beta", "m1");
    try P.add(&f.cfg, alloc, "gamma", "org/m2");

    defer for (f.cfg.models.items) |*m| {
        alloc.free(m.provider);
        alloc.free(m.id);
        alloc.free(m.name);
        alloc.free(m.base_url);
        alloc.free(m.api_key);
        alloc.free(m.api);
    };
    // Bare id: ambiguous (alpha/m1 and beta/m1) → the first match (same as before).
    try std.testing.expectEqualStrings("m1", f.rpc.findModel(null, "m1").?.id);
    // The GUI's reference: "beta/m1" must resolve to beta's m1, not fail.
    const bm = f.rpc.findModel(null, "beta/m1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("beta", bm.provider);
    try std.testing.expectEqualStrings("m1", bm.id);
    // Explicit provider + ref still works.
    try std.testing.expect(f.rpc.findModel("alpha", "alpha/m1") != null);
    // An id that itself contains a slash, under a provider that is NOT a
    // known provider prefix: "gamma/org/m2" → gamma + "org/m2"; the bare
    // "org/m2" (no such provider "org") must still match by full id.
    try std.testing.expect(f.rpc.findModel(null, "gamma/org/m2") != null);
    try std.testing.expect(f.rpc.findModel(null, "org/m2") != null);
    // Unknown → null.
    try std.testing.expect(f.rpc.findModel(null, "nope/xyz") == null);
}

test "abort bypasses the job queue: the flag is set before the queued prompt would run" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    // The connect-guard budget is process-global: keep it tiny so a steer
    // that does reach runPrompt fails fast instead of polling for 30 s.
    // provider_max_retries likewise: a ConnectionRefused would otherwise
    // burn the 1s/2s/4s exponential backoff (~7 s) before giving up.
    connect_guard.connect_budget_ms = 200;
    sse.provider_max_retries = 1;
    f.session.retry_cfg.enabled = false; // agent-layer retry: 2s/4s/8s backoff
    defer {
        connect_guard.connect_budget_ms = 30_000;
        sse.provider_max_retries = 3;
    }
    agent.clearAbort();
    // Since dev.46 steer/follow_up execute INLINE (queue ops only take the
    // queue mutex — never the context), the steer never enters the queue.
    // The abort must also not sit behind anything.
    f.rpc.submit("{\"type\":\"steer\",\"id\":\"1\",\"message\":\"x\"}");
    f.rpc.submit("{\"type\":\"abort\",\"id\":\"2\"}");
    try std.testing.expect(agent.isAbortedGlobal());
    // Both were handled inline — the job queue stays empty.
    try std.testing.expectEqual(@as(usize, 0), f.rpc.jobs.items.len);
    agent.clearAbort();
}

fn makeModel(alloc: std.mem.Allocator) !config.Config.Model {
    return .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://127.0.0.1:1/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
}

fn freeModel(alloc: std.mem.Allocator, m: *const config.Config.Model) void {
    alloc.free(m.provider);
    alloc.free(m.id);
    alloc.free(m.name);
    alloc.free(m.base_url);
    alloc.free(m.api_key);
    alloc.free(m.api);
}

test "per-session abort: the session flag stops only its own turn" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var model = try makeModel(alloc);
    defer freeModel(alloc, &model);
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools.Registry.init(alloc);
    try tools.registerAll(&registry);
    defer registry.deinit();
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    defer session.deinit();
    // No flag installed: fallback semantics (global flag drives isAborted).
    agent.clearAbort();
    try std.testing.expect(!session.isAborted());
    agent.requestAbort();
    try std.testing.expect(session.isAborted());
    session.clearAbort();
    try std.testing.expect(!session.isAborted());
    // Install the per-session flag: global broadcast is now IGNORED.
    session.installAbortFlag();
    agent.requestAbort();
    try std.testing.expect(!session.isAborted()); // global alone doesn't stop it
    session.requestAbort();
    try std.testing.expect(session.isAborted()); // own flag does
    session.clearAbort();
    try std.testing.expect(!session.isAborted());
    agent.clearAbort();
    // exec_ctx closure reads the session flag (what tools see).
    try std.testing.expect(session.exec_ctx.abort_check != null);
    try std.testing.expect(!session.exec_ctx.abort_check.?(session.exec_ctx.abort_ctx));
    session.requestAbort();
    try std.testing.expect(session.exec_ctx.abort_check.?(session.exec_ctx.abort_ctx));
    session.clearAbort();
}

test "set_setting followUpMode: the saved mode reaches the session's queue drain" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    // Regression: the web settings page saves followUpMode/steeringMode via
    // set_setting, which only reloaded cfg — the session kept its OWN flag,
    // so a saved "one-at-a-time" never took effect and the follow-up queue
    // drained ALL at once (two queued prompts went out together).
    // 1) Default session flag follows config ("one-at-a-time" = false).
    try std.testing.expect(!f.session.follow_up_mode_all);
    try std.testing.expect(!f.session.steering_mode_all);
    // 2) Save "all" the way the web does: set_setting with scope global.
    cmd(f, "{\"type\":\"set_setting\",\"id\":\"1\",\"key\":\"followUpMode\",\"value\":\"all\",\"scope\":\"global\"}");
    try std.testing.expect(f.cfg.follow_up_mode_all); // cfg updated by the reload
    try std.testing.expect(f.session.follow_up_mode_all); // session synced (the fix)
    // 3) "all" drains the WHOLE queue at once (pi semantics).
    f.session.queueFollowUp("first");
    f.session.queueFollowUp("second");
    try std.testing.expectEqual(@as(usize, 2), f.session.queuedPeekLen());
    // 4) Save "one-at-a-time": the session goes back to false and the
    // oldest message stays alone in the queue.
    cmd(f, "{\"type\":\"set_setting\",\"id\":\"2\",\"key\":\"followUpMode\",\"value\":\"one-at-a-time\",\"scope\":\"global\"}");
    try std.testing.expect(!f.session.follow_up_mode_all);
    // queuedPeek still shows both (nothing drained yet — the turn loop is
    // what drains, and the mode flag is what it reads).
    try std.testing.expectEqual(@as(usize, 2), f.session.queuedPeekLen());
    // 5) steeringMode syncs the same way.
    cmd(f, "{\"type\":\"set_setting\",\"id\":\"3\",\"key\":\"steeringMode\",\"value\":\"all\",\"scope\":\"global\"}");
    try std.testing.expect(f.session.steering_mode_all);
}

test "stop button: a tool started after the abort is not executed" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    // Regression: the stop RPC sets the session's abort flag, but only the
    // LLM stream layer read it — a tool call that STARTED after the user
    // pressed stop still ran to completion (the tool round checks the flag
    // only after all tools return). execToolTimed/execTool now fail fast.
    // `ls` on the project root would succeed if the tool actually ran.
    agent.clearAbort();
    f.session.requestAbort(); // per-session flag (installAbortFlag path)
    f.session.installAbortFlag();
    f.session.requestAbort();
    try std.testing.expect(f.session.isAborted());
    const res = f.session.execToolTimedPub(0, "ls", "call_1", "{\"path\":\".\"}");
    try std.testing.expect(res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "aborted by user") != null);
    alloc.free(res.content); // tool contract: the caller frees content
    f.session.clearAbort();
    // And without the flag the same call succeeds (the guard is the flag,
    // not a hard block).
    const ok = f.session.execToolTimedPub(0, "ls", "call_2", "{\"path\":\".\"}");
    try std.testing.expect(!ok.is_error);
    alloc.free(ok.content);
}

test "image-only prompt: empty message + images is legal" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    // Same connect-guard story as the abort test: the prompt reaches
    // streamChat → connect_guard, and with the default 30 s budget the
    // single-threaded test Io serialises poll ahead of await. Retry +
    // backoff are capped too (ConnectionRefused would burn 1s/2s/4s).
    connect_guard.connect_budget_ms = 200;
    sse.provider_max_retries = 1;
    f.session.retry_cfg.enabled = false; // agent-layer retry: 2s/4s/8s backoff
    defer {
        connect_guard.connect_budget_ms = 30_000;
        sse.provider_max_retries = 3;
    }
    // 纯图片提问（message 为空串）曾被 strField 的空串=absent 规则拒绝：
    // missing "message"。图片随 prompt 落盘，必须放行。
    f.rpc.submit("{\"type\":\"prompt\",\"id\":\"1\",\"message\":\"\",\"images\":[{\"data\":\"aGVsbG8=\",\"mime\":\"image/png\"}]}");
    f.rpc.execJob();
    try std.testing.expect(f.session.context.messages.items.len > 0);
    const last = f.session.context.messages.items[f.session.context.messages.items.len - 1];
    try std.testing.expectEqual(msgmod.Role.user, last.role);
    var has_image = false;
    for (last.blocks.items) |b| {
        if (b == .image) has_image = true;
    }
    try std.testing.expect(has_image);
}

// ---- file panel (list_files / rename_file / resolveUnderRootPub) ---------

test "resolveUnderRootPub: relative joins, escape attempts are refused" {
    const alloc = std.testing.allocator;
    // Relative path joins under the root.
    {
        const p = try rpcmod.resolveUnderRootPub(alloc, "/proj", "src/main.zig");
        defer alloc.free(p);
        try std.testing.expectEqualStrings("/proj/src/main.zig", p);
    }
    // Empty → the root itself.
    {
        const p = try rpcmod.resolveUnderRootPub(alloc, "/proj", "");
        defer alloc.free(p);
        try std.testing.expectEqualStrings("/proj", p);
    }
    // Every escape shape is refused.
    for ([_][]const u8{ "/etc/passwd", "../outside", "a/../../outside", "a/../..", "C:\\win", "\\\\srv\\share" }) |bad| {
        const r = rpcmod.resolveUnderRootPub(alloc, "/proj", bad);
        try std.testing.expectError(error.PathEscape, r);
    }
    // `.` collapses.
    {
        const p = try rpcmod.resolveUnderRootPub(alloc, "/proj", "./src/./x.zig");
        defer alloc.free(p);
        try std.testing.expectEqualStrings("/proj/src/x.zig", p);
    }
}

test "list_files: lists the project root, skipping noise dirs" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    const io = f.io;
    const cwd_dir = std.Io.Dir.cwd();
    // Fixture project root (the session cwd): add a file, a subdir, and
    // noise dirs that must NOT appear.
    const root = f.rootPath();
    const a_file = try std.fmt.allocPrint(alloc, "{s}/report.txt", .{root});
    defer alloc.free(a_file);
    try cwd_dir.writeFile(io, .{ .sub_path = a_file, .data = "hello" });
    const sub = try std.fmt.allocPrint(alloc, "{s}/sub", .{root});
    defer alloc.free(sub);
    try cwd_dir.createDirPath(io, sub);
    const git = try std.fmt.allocPrint(alloc, "{s}/.git", .{root});
    defer alloc.free(git);
    try cwd_dir.createDirPath(io, git);

    // Capture the response (the fixture wires stdout; swap in a buffer
    // sink like the GUI does).
    var captured = std.array_list.Managed(u8).init(alloc);
    defer captured.deinit();
    const Cap = struct {
        list: *std.array_list.Managed(u8),
        fn write(ctx: ?*anyopaque, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.list.appendSlice(line) catch {};
            self.list.appendSlice("\n") catch {};
        }
    };
    var cap = Cap{ .list = &captured };
    f.rpc.out_sink = .{ .ctx = &cap, .write = Cap.write };

    // Root listing: report.txt + sub present, .git skipped, escape refused.
    f.rpc.submit("{\"type\":\"list_files\",\"id\":\"1\",\"query\":\"\"}");
    f.rpc.execJob();
    f.rpc.submit("{\"type\":\"list_files\",\"id\":\"2\",\"query\":\"../..\"}");
    f.rpc.execJob();
    f.rpc.submit("{\"type\":\"list_files\",\"id\":\"3\",\"query\":\"sub\"}");
    f.rpc.execJob();

    const out = captured.items;
    // id=1: root listed; .git is noise (never appears); report.txt + sub do.
    if (std.mem.indexOf(u8, out, "\"id\":\"1\"")) |r1| {
        const seg = out[r1..];
        try std.testing.expect(std.mem.indexOf(u8, seg, "report.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, seg, "\"path\":\"sub\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, seg, ".git") == null);
    } else return error.TestUnexpectedResult;
    // id=2: escape → "bad path" failure, NOT a listing of the parent.
    if (std.mem.indexOf(u8, out, "\"id\":\"2\"")) |r2| {
        try std.testing.expect(std.mem.indexOf(u8, out[r2..], "\"success\":false") != null);
    } else return error.TestUnexpectedResult;
    // id=3: subdir listed without crashing.
    if (std.mem.indexOf(u8, out, "\"id\":\"3\"")) |r3| {
        try std.testing.expect(std.mem.indexOf(u8, out[r3..], "\"success\":true") != null);
    } else return error.TestUnexpectedResult;
}

test "rename_file: renames inside the project, refuses escape + target-exists" {
    const alloc = std.testing.allocator;
    const f = try initFixture(alloc);
    defer {
        f.deinit();
        alloc.destroy(f);
    }
    const io = f.io;
    const cwd_dir = std.Io.Dir.cwd();
    const root = f.rootPath();
    const src = try std.fmt.allocPrint(alloc, "{s}/old.txt", .{root});
    defer alloc.free(src);
    try cwd_dir.writeFile(io, .{ .sub_path = src, .data = "data" });
    const dst = try std.fmt.allocPrint(alloc, "{s}/new.txt", .{root});
    defer alloc.free(dst);
    try cwd_dir.writeFile(io, .{ .sub_path = dst, .data = "existing" });
    const dst2 = try std.fmt.allocPrint(alloc, "{s}/renamed.txt", .{root});
    defer alloc.free(dst2);

    // 1. target exists → refused (old.txt untouched, new.txt intact).
    f.rpc.submit("{\"type\":\"rename_file\",\"id\":\"1\",\"name\":\"old.txt\",\"mode\":\"new.txt\"}");
    f.rpc.execJob();
    try cwd_dir.access(io, src, .{});
    // 2. escape → refused (error response, no file created outside).
    f.rpc.submit("{\"type\":\"rename_file\",\"id\":\"2\",\"name\":\"old.txt\",\"mode\":\"../evil.txt\"}");
    f.rpc.execJob();
    // 3. free target → renamed.
    f.rpc.submit("{\"type\":\"rename_file\",\"id\":\"3\",\"name\":\"old.txt\",\"mode\":\"renamed.txt\"}");
    f.rpc.execJob();
    try std.testing.expectError(error.FileNotFound, cwd_dir.access(io, src, .{}));
    try cwd_dir.access(io, dst2, .{});
    const content = try cwd_dir.readFileAlloc(io, dst2, alloc, .limited(64));
    defer alloc.free(content);
    try std.testing.expectEqualStrings("data", content);
}
