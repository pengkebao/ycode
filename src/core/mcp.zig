//! MCP (Model Context Protocol) client — stdio transport.
//!
//! Reads `mcp.json` (user `<agent-dir>/mcp.json` + project `.ycode/mcp.json`,
//! project overrides a user entry with the same name), spawns every enabled
//! stdio server, performs the JSON-RPC handshake
//! (initialize → notifications/initialized → tools/list) and registers each
//! server tool as `mcp__<server>__<tool>`. `tools/call` is invoked
//! synchronously against the server's stdin/stdout (newline-delimited JSON).
//!
//! Scope of this module (PLAN 10): stdio servers + tools. Streamable HTTP +
//! OAuth, resources, and exposure modes are deferred.

const std = @import("std");
const platform = @import("../platform.zig");
const tools = @import("../tools/registry.zig");
const Io = std.Io;
const File = std.Io.File;
const process = std.process;

/// A single key/value pair from a server's `env` config block.
pub const EnvVar = struct {
    key: []const u8,
    value: []const u8,
};

pub const ServerKind = enum { stdio, http };

/// One server entry from mcp.json (after user/project merge).
pub const ServerConfig = struct {
    name: []const u8,
    kind: ServerKind = .stdio,
    command: ?[]const u8 = null,
    args: []const []const u8 = &[_][]const u8{},
    env: []const EnvVar = &[_]EnvVar{},
    /// HTTP headers (kind == .http); e.g. Authorization.
    headers: []const EnvVar = &[_]EnvVar{},
    cwd: ?[]const u8 = null,
    url: ?[]const u8 = null,
    enabled: bool = true,
    description: ?[]const u8 = null,
    /// Tool exposure: "codemode" (pi default), "deferred", "direct", "hidden".
    /// ycode has no codemode, so codemode tools (like deferred ones) are not
    /// declared; `tool_search` (auto-activated) loads them on demand. Only
    /// "hidden" suppresses registration entirely.
    exposure: ?[]const u8 = null,
    /// pi `toolExposure`: per-tool exposure overrides. Keys are tool names as
    /// the server offers them, or patterns with `*`. An exact name wins; among
    /// patterns the first match wins; otherwise the server's `exposure`.
    tool_exposure: []const ToolExposure = &[_]ToolExposure{},
    /// "user" or "project" — the file that defined (or overrode) this entry.
    source: []const u8 = "user",
    /// pi 1.8 mcp.json `protocol`: "auto" (default — initialize first, fall
    /// back to the stateless revision when rejected) or "2026-07-28"
    /// (stateless only, for servers that speak both).
    protocol: ?[]const u8 = null,
    /// pi mcp.json `timeout`: per-request timeout in seconds (default 60).
    /// Also bounds the connect handshake (pi connectTimeoutMs = min of the
    /// restart timeout and this value); null = pi default.
    timeout_s: ?u32 = null,
};

/// The connect-handshake deadline for one server, in milliseconds:
/// mcp.json `timeout` (seconds, pi default 60) — pi bounds its connect with
/// `min(restartTimeout, requestTimeout)`, and a normal server answers
/// `initialize` in well under 5 s, so the per-request timeout is a generous
/// handshake bound. The startup watchdog (main.zig) kills a still-pending
/// child once this deadline passes, so a hung server is bounded by ITS
/// configured timeout, not a global constant.
pub fn connectDeadlineMs(timeout_s: ?u32) u64 {
    return @as(u64, timeout_s orelse 60) * 1000;
}

/// A `toolExposure` entry: a tool name or `*` pattern, and its exposure.
pub const ToolExposure = struct {
    pattern: []const u8,
    exposure: []const u8,
};

/// pi `toolPatternRegExp`: `*` matches any characters (including `.` and
/// `_`); everything else is literal. `get_*` matches `get_me`, `get_all`.
fn toolPatternMatch(pattern: []const u8, name: []const u8) bool {
    // Classic iterative wildcard match with a single star backtracking point.
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            star_n = n;
        } else if (p < pattern.len and pattern[p] == name[n]) {
            p += 1;
            n += 1;
        } else if (star) |s| {
            p = s + 1;
            star_n += 1;
            n = star_n;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// A tool advertised by a connected server.
pub const McpTool = struct {
    /// Full registry name: `mcp__<server>__<tool>`.
    full_name: []const u8,
    /// The tool name exactly as the server reported it (used in tools/call).
    raw_name: []const u8,
    description: []const u8,
    /// JSON schema object for the tool's arguments.
    input_schema: []const u8,
    /// The same schema with every `description` cut to `NOTE_CHARS` (pi
    /// `api()` summary mode). Declared instead of `input_schema` for tools
    /// the model discovers through `tool_search`, so a verbose MCP server
    /// costs a fraction of the schema tokens per request. Structure (type,
    /// enum, required, items) is untouched; only prose shrinks.
    input_schema_compact: []const u8 = "",
    /// `description` reduced to its first sentence (pi summary mode) for the
    /// declaration of a tool_search-discovered tool: the search result already
    /// showed the model this sentence, so the rest is pure repetition in every
    /// later request. Empty when the description is empty.
    description_summary: []const u8 = "",
};

/// Longest parameter note kept in a compact schema (pi `NOTE_CHARS`).
pub const NOTE_CHARS = 120;

/// Longest first-sentence summary kept for a discovered tool's description
/// (pi `HIT_DESCRIPTION_CHARS`).
pub const HIT_DESCRIPTION_CHARS = 600;

/// First sentence of a description (pi `firstSentence()`): up to the first
/// period followed by whitespace, or the first line; cut with `…` past `max`.
/// "v2.3" and "e.g." do not end it (the dot is followed by a non-space).
pub fn firstSentence(alloc: std.mem.Allocator, description: []const u8, max: usize) ![]u8 {
    const trimmed = std.mem.trim(u8, description, " \t\r\n");
    if (trimmed.len == 0) return alloc.dupe(u8, "");
    var end: usize = trimmed.len;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (c == '\n') {
            end = i;
            break;
        }
        if (c == '.') {
            if (i + 1 >= trimmed.len) {
                end = i + 1;
                break;
            }
            const next = trimmed[i + 1];
            if (next == ' ' or next == '\t' or next == '\n' or next == '\r') {
                end = i + 1;
                break;
            }
        }
    }
    var slice = std.mem.trim(u8, trimmed[0..end], " \t\r\n");
    if (slice.len > max) {
        var cut = max;
        while (cut > 0 and slice[cut] != ' ' and slice[cut] != '\t') cut -= 1;
        if (cut == 0) cut = max;
        slice = std.mem.trim(u8, slice[0..cut], " \t\r\n");
        return std.fmt.allocPrint(alloc, "{s}…", .{slice});
    }
    return alloc.dupe(u8, slice);
}

/// `schema_json` with every `description` string cut to `NOTE_CHARS`
/// (whitespace collapsed, trailing period dropped, `…` appended when cut).
/// Returns the re-serialized JSON, or null when it does not parse.
/// Structural keys are never touched.
pub fn compactSchema(alloc: std.mem.Allocator, schema_json: []const u8) ?[]u8 {
    var p = std.json.parseFromSlice(std.json.Value, alloc, schema_json, .{}) catch return null;
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const root = tryCompact(arena.allocator(), p.value) catch return null;
    return std.json.Stringify.valueAlloc(alloc, root, .{}) catch null;
}

/// Deep-copy `v` into `alloc`, shortening `description` strings.
fn tryCompact(alloc: std.mem.Allocator, v: std.json.Value) !std.json.Value {
    switch (v) {
        .object => |o| {
            var out: std.json.ObjectMap = .{};
            var it = o.iterator();
            while (it.next()) |e| {
                if (std.mem.eql(u8, e.key_ptr.*, "description")) {
                    const s = switch (e.value_ptr.*) {
                        .string => |s| s,
                        else => "",
                    };
                    try out.put(alloc, e.key_ptr.*, .{ .string = try shortenNote(alloc, s) });
                    continue;
                }
                try out.put(alloc, e.key_ptr.*, try tryCompact(alloc, e.value_ptr.*));
            }
            return .{ .object = out };
        },
        .array => |a| {
            var out: std.json.Array = .init(alloc);
            for (a.items) |item| try out.append(try tryCompact(alloc, item));
            return .{ .array = out };
        },
        else => return v,
    }
}

/// pi `note()`: collapse whitespace, drop the trailing period, cut with `…`
/// past `NOTE_CHARS`.
fn shortenNote(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var buf = std.array_list.Managed(u8).init(alloc);
    var prev_ws = false;
    for (std.mem.trim(u8, s, " \t\r\n")) |c| {
        const ws = c == ' ' or c == '\t' or c == '\n' or c == '\r';
        if (ws) {
            if (!prev_ws) try buf.append(' ');
            prev_ws = true;
        } else {
            try buf.append(c);
            prev_ws = false;
        }
    }
    if (buf.items.len > 0 and buf.items[buf.items.len - 1] == '.') _ = buf.pop();
    if (buf.items.len > NOTE_CHARS) {
        var cut: usize = NOTE_CHARS - 1;
        while (cut > 0 and buf.items[cut] != ' ') cut -= 1;
        if (cut == 0) cut = NOTE_CHARS - 1;
        buf.shrinkRetainingCapacity(std.mem.trimEnd(u8, buf.items[0..cut], " ").len);
        try buf.appendSlice("…");
    }
    return buf.items;
}

/// A live MCP server (its child process + discovered tools).
pub const Server = struct {
    alloc: std.mem.Allocator,
    io: Io,
    name: []const u8,
    kind: ServerKind,
    command: ?[]const u8 = null,
    url: ?[]const u8 = null,
    description: ?[]const u8 = null,
    exposure: ?[]const u8 = null,
    tool_exposure: []const ToolExposure = &[_]ToolExposure{},
    headers: []const EnvVar = &[_]EnvVar{},
    source: []const u8 = "user",
    enabled: bool = true,

    child: ?process.Child = null,
    stdin: ?File = null,
    stdout: ?File = null,
    stderr: ?File = null,

    /// Streamable HTTP transport (used when kind == .http).
    http_client: std.http.Client,
    /// Mcp-Session-Id returned by the server (echoed on subsequent requests).
    session_id: ?[]const u8 = null,
    /// Bearer token for HTTP auth (from config or mcp-auth.json).
    bearer_token: ?[]const u8 = null,
    /// Pre-built "Bearer <token>" value (owned; lives as long as the server).
    auth_header: ?[]u8 = null,

    next_id: u64 = 1,
    /// Partial (unterminated) line carry-over; always an owned buffer or null.
    line_buf: ?[]u8 = null,
    stderr_tail: std.array_list.Managed(u8),

    connected: bool = false,
    /// mcp.json `protocol` ("auto"/null or "2026-07-28"), persisted for reconnects.
    protocol_cfg: ?[]const u8 = null,
    /// mcp.json `timeout` (seconds, null = pi default 60); bounds the connect
    /// handshake (the watchdog kills this server's child past its deadline).
    timeout_s: ?u32 = null,
    /// Owned backing store for the stateless Mcp-Name header value; replaced
    /// per tools/call and freed in deinit (the header list borrows it only
    /// for the duration of the request).
    last_header_copy: ?[]u8 = null,
    /// MCP 2026-07-28 stateless revision: no initialize handshake, every
    /// request carries Mcp-Protocol-Version / Mcp-Method / Mcp-Name headers
    /// (HTTP) and the server may exit after rejecting initialize (stdio —
    /// we restart it once). pi 1.8 parity.
    stateless: bool = false,
    error_msg: ?[]const u8 = null,
    /// Last MCP `error` response message (transient, replaced per request).
    last_error: ?[]const u8 = null,
    /// "name (version)" from the initialize response, for /mcp display.
    server_info: ?[]const u8 = null,
    tools: []McpTool = &[_]McpTool{},

    fn setLastError(self: *Server, msg: []const u8) void {
        if (self.last_error) |old| self.alloc.free(old);
        self.last_error = msg;
    }

    pub fn deinit(self: *Server) void {
        if (self.last_header_copy) |lc| self.alloc.free(lc);
        // child.kill closes the pipe fds; closing them first is a use-after-free.
        if (self.child) |*c| {
            c.kill(self.io);
            self.child = null;
        } else {
            if (self.stdin) |f| File.close(f, self.io);
            if (self.stdout) |f| File.close(f, self.io);
            if (self.stderr) |f| File.close(f, self.io);
        }
        self.stdin = null;
        self.stdout = null;
        self.stderr = null;
        if (self.line_buf) |b| self.alloc.free(b);
        self.stderr_tail.deinit();
        for (self.tools) |t| freeTool(self.alloc, t);
        self.alloc.free(self.tools);
        if (self.error_msg) |e| self.alloc.free(e);
        if (self.last_error) |e| self.alloc.free(e);
        if (self.server_info) |s| self.alloc.free(s);
        if (self.exposure) |e| self.alloc.free(e);
        if (self.session_id) |s| self.alloc.free(s);
        if (self.bearer_token) |t| self.alloc.free(t);
        if (self.auth_header) |h| self.alloc.free(h);
        for (self.headers) |h| {
            self.alloc.free(h.key);
            self.alloc.free(h.value);
        }
        self.alloc.free(self.headers);
        for (self.tool_exposure) |te| {
            self.alloc.free(te.pattern);
            self.alloc.free(te.exposure);
        }
        self.alloc.free(self.tool_exposure);
        if (self.command) |c| self.alloc.free(c);
        if (self.url) |u| self.alloc.free(u);
        if (self.description) |d| self.alloc.free(d);
        std.http.Client.deinit(&self.http_client);
        self.alloc.free(self.source);
        self.alloc.free(self.name);
    }

    /// Exposure of one of this server's tools (pi `getMcpToolExposure`): its
    /// exact `toolExposure` entry, else the first `*` pattern that matches the
    /// raw server-side name, else the server's `exposure` (default "codemode").
    pub fn toolExposureFor(self: *const Server, raw_name: []const u8) []const u8 {
        var pattern_hit: ?[]const u8 = null;
        for (self.tool_exposure) |te| {
            if (std.mem.indexOfScalar(u8, te.pattern, '*') == null) {
                if (std.mem.eql(u8, te.pattern, raw_name)) return te.exposure;
            } else if (pattern_hit == null and toolPatternMatch(te.pattern, raw_name)) {
                pattern_hit = te.exposure;
            }
        }
        if (pattern_hit) |p| return p;
        return self.exposure orelse "codemode";
    }

    /// Register this server's tools into `registry` (the /mcp manager
    /// re-registers a single server after reconnect/exposure changes).
    /// Exposure semantics: "hidden" suppresses registration entirely; only
    /// "direct" tools are declared to the model right away. codemode/
    /// deferred tools register INACTIVE — `tool_search` (auto-activated for
    /// such servers) loads matches.
    pub fn registerToolsInto(self: *Server, registry: *tools.Registry) usize {
        if (!self.connected) return 0;
        if (self.tool_exposure.len == 0) {
            const exposure = self.exposure orelse "codemode";
            if (std.mem.eql(u8, exposure, "hidden")) return 0;
        }
        var count: usize = 0;
        for (self.tools) |t| {
            const exposure = self.toolExposureFor(t.raw_name);
            if (std.mem.eql(u8, exposure, "hidden")) continue;
            const active = std.mem.eql(u8, exposure, "direct");
            // Discovered (codemode/deferred) tools are declared in summary form
            // when tool_search loads them (pi `api()` summary mode): the search
            // result already showed the description's first sentence, so the
            // declaration keeps only that and cuts parameter notes to 120
            // chars. `direct` tools keep the full form, like built-ins.
            const schema = if (active or t.input_schema_compact.len == 0) t.input_schema else t.input_schema_compact;
            const description = if (active or t.description_summary.len == 0) t.description else t.description_summary;
            registry.register(.{
                .name = t.full_name,
                .description = description,
                .parameters_json = schema,
                .execute = executeMcpTool,
                .exposure = exposure,
                .active = active,
            }) catch continue;
            count += 1;
        }
        return count;
    }
};

/// Per-call options for the stdio request loop.
const RequestOpts = struct {
    /// Deadline in absolute ms (monotonic); 0 = no deadline. A hung server
    /// that never answers (playwright-mcp wedged on a stale tab) would park
    /// the tool worker here forever — the deadline kills the child (EOF
    /// unblocks the read) and reports error.Timeout. mcp.json `timeout`.
    deadline_ms: i64 = 0,
    /// Esc/interrupt check (Session.abortCheckCtx pattern); polled each
    /// 10ms while waiting for the response. Killing the child on abort is
    /// safe: a wedged server is a dead server anyway (next call reconnects).
    abort_check: ?*const fn (?*anyopaque) bool = null,
    abort_ctx: ?*anyopaque = null,
};

pub fn requestOpts(self: *Server, method: []const u8, params_json: []const u8, opts: RequestOpts) ![]u8 {
    const stdin = self.stdin orelse return error.Disconnected;
    const stdout = self.stdout orelse return error.Disconnected;

    const id = self.next_id;
    self.next_id += 1;
    const req = std.fmt.allocPrint(self.alloc,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
        .{ id, method, params_json }) catch return error.OutOfMemory;
    defer self.alloc.free(req);

    File.writeStreamingAll(stdin, self.io, req) catch return error.WriteFailed;
    File.writeStreamingAll(stdin, self.io, "\n") catch return error.WriteFailed;

    // Read lines until we get a response whose id matches. A plain blocking
    // readLine parked the worker forever when the server stopped answering
    // (the 6-minute browser_evaluate wedge); the deadline/abort poll makes
    // the wait bounded like shell.zig's tool loop.
    var deadline_ns: ?i96 = null;
    var watchdog: ?std.Thread = null;
    var watchdog_stop: ?*std.atomic.Value(bool) = null;
    if (opts.deadline_ms > 0) {
        const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        deadline_ns = now + opts.deadline_ms * 1_000_000;
        // readStreaming blocks in read(2) — a deadline that passes while the
        // read is parked does NOT wake it (the 6-minute wedge). A watchdog
        // thread kills the child once the deadline passes, so the blocked
        // read sees EOF and returns; the stop flag keeps it from firing
        // after a normal response arrives.
        const stop = self.alloc.create(std.atomic.Value(bool)) catch null;
        if (stop) |s| {
            s.store(false, .release);
            watchdog_stop = s;
            watchdog = std.Thread.spawn(.{}, requestWatchdog, .{ self, s, deadline_ns.? }) catch null;
        }
    }
    defer {
        if (watchdog_stop) |s| {
            s.store(true, .release);
            if (watchdog) |t| t.join();
            self.alloc.destroy(s);
        }
    }
    while (true) {
        const line = readLinePoll(self, stdout, deadline_ns, opts) orelse {
            // Deadline / abort / EOF: a wedged child must die so its pipes
            // close (the blocked read returns EOF and we report the reason).
            if (deadline_ns) |dl| {
                const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                if (now >= dl) {
                    teardownProcess(self);
                    return error.Timeout;
                }
            }
            if (opts.abort_check) |f| {
                if (f(opts.abort_ctx)) {
                    teardownProcess(self);
                    return error.Aborted;
                }
            }
            return error.Eof;
        };
        defer self.alloc.free(line);
        if (line.len == 0) continue;
        var p = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch continue;
        defer p.deinit();
        const obj = switch (p.value) {
            .object => |o| o,
            else => continue,
        };
        const resp_id = switch (obj.get("id") orelse continue) {
            .integer => |n| n,
            .float => |n| @as(i64, @intFromFloat(n)),
            else => continue,
        };
        if (@as(i64, @intCast(id)) != resp_id) continue;
        if (obj.get("error")) |errv| {
            const msg = extractString(errv, "message") orelse "unknown MCP error";
            self.setLastError(self.alloc.dupe(u8, msg) catch "unknown MCP error");
            return error.McpError;
        }
        const result = obj.get("result") orelse return error.NoResult;
        return std.json.Stringify.valueAlloc(self.alloc, result, .{});
    }
}

/// readLine with a bounded wait: poll abort/deadline every 10ms while the
/// pipe has no data, so Esc/interrupt and the request deadline can fire
/// even when the server goes silent (a blocking readLine cannot be
/// interrupted — it parks in read(2) until a byte or EOF arrives).
fn readLinePoll(self: *Server, stdout: File, deadline_ns: ?i96, opts: RequestOpts) ?[]const u8 {
    while (true) {
        const cur = self.line_buf orelse &[_]u8{};
        if (std.mem.indexOfScalar(u8, cur, '\n')) |idx| {
            const line_owned = self.alloc.dupe(u8, cur[0..idx]) catch return null;
            if (self.line_buf) |b| self.alloc.free(b);
            const tail_len = cur.len - idx - 1;
            self.line_buf = self.alloc.alloc(u8, tail_len) catch {
                self.alloc.free(line_owned);
                return null;
            };
            @memcpy(self.line_buf.?, cur[idx + 1 ..]);
            return line_owned;
        }
        // Poll conditions FIRST, then a bounded read: readStreaming blocks
        // until a byte or EOF, so checking after it would never run when the
        // server goes silent (the 6-minute wedge). Sleep 10ms, re-check
        // deadline/abort, then read — the loop re-polls until data arrives,
        // the deadline passes, or the child dies (EOF).
        var chunk: [8192]u8 = undefined;
        if (deadline_ns) |dl| {
            const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (now >= dl) return null;
        }
        if (opts.abort_check) |f| {
            if (f(opts.abort_ctx)) return null;
        }
        std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .real) catch return null;
        const n = stdout.readStreaming(self.io, &.{ &chunk }) catch return null;
        if (n == 0) {
            if (cur.len > 0) {
                const line_owned = self.alloc.dupe(u8, cur) catch return null;
                if (self.line_buf) |b| self.alloc.free(b);
                self.line_buf = null;
                return line_owned;
            }
            return null;
        }
        const newbuf = self.alloc.alloc(u8, cur.len + n) catch return null;
        @memcpy(newbuf[0..cur.len], cur);
        @memcpy(newbuf[cur.len ..], chunk[0..n]);
        if (self.line_buf) |b| self.alloc.free(b);
        self.line_buf = newbuf;
    }
}

/// Deadline watchdog for one request: once `deadline_ns` passes, kill the
/// child so the blocked read(2) sees EOF and unblocks. `stop` lets the
/// caller cancel it the moment a response arrives (a normal response is
/// fast; the watchdog only matters when the server goes silent).
fn requestWatchdog(self: *Server, stop: *std.atomic.Value(bool), deadline_ns: i96) void {
    while (!stop.load(.acquire)) {
        std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .real) catch return;
        if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline_ns) {
            // Kill the child WITHOUT reaping: the pipes close so the blocked
            // read returns EOF, and the main thread's teardownProcess does
            // the kill+wait (a zombie tolerates kill, and wait4 then reaps
            // it — no double-reap panic). Platform split: POSIX signal vs
            // Windows TerminateProcess (child.id is HANDLE there).
            if (self.child) |*c| {
                switch (@import("builtin").os.tag) {
                    .windows => {
                        if (c.id) |h| {
                            _ = std.os.windows.ntdll.NtTerminateProcess(h, @enumFromInt(1));
                        }
                    },
                    else => {
                        if (c.id) |pid| {
                            std.posix.kill(@intCast(pid), .TERM) catch {};
                        }
                    },
                }
            }
            return;
        }
    }
}

/// Send a JSON-RPC notification (no id, no response expected).
fn notify(self: *Server, method: []const u8, params_json: []const u8) !void {
    if (self.kind == .http) return httpNotify(self, method, params_json);
    const stdin = self.stdin orelse return error.Disconnected;
    const req = std.fmt.allocPrint(self.alloc,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}",
        .{ method, params_json }) catch return error.OutOfMemory;
    defer self.alloc.free(req);
    File.writeStreamingAll(stdin, self.io, req) catch return error.WriteFailed;
    File.writeStreamingAll(stdin, self.io, "\n") catch return error.WriteFailed;
}

/// Read the next complete newline-terminated line from `stdout` (without the
/// newline). Returns an owned copy (caller frees) or null at EOF.
fn readLine(self: *Server, stdout: File) ?[]const u8 {
    while (true) {
        const cur = self.line_buf orelse &[_]u8{};
        if (std.mem.indexOfScalar(u8, cur, '\n')) |idx| {
            const line_owned = self.alloc.dupe(u8, cur[0..idx]) catch return null;
            // Compact: free the current buffer, allocate one holding the tail
            // after the newline.
            if (self.line_buf) |b| self.alloc.free(b);
            const tail_len = cur.len - idx - 1;
            self.line_buf = self.alloc.alloc(u8, tail_len) catch {
                self.alloc.free(line_owned);
                return null;
            };
            @memcpy(self.line_buf.?, cur[idx + 1 ..]);
            return line_owned;
        }
        var chunk: [8192]u8 = undefined;
        const n = stdout.readStreaming(self.io, &.{ &chunk }) catch return null;
        if (n == 0) {
            if (cur.len > 0) {
                const line_owned = self.alloc.dupe(u8, cur) catch return null;
                if (self.line_buf) |b| self.alloc.free(b);
                self.line_buf = null;
                return line_owned;
            }
            return null;
        }
        // Grow the carry buffer to hold the existing tail plus the new chunk.
        const newbuf = self.alloc.alloc(u8, cur.len + n) catch return null;
        @memcpy(newbuf[0..cur.len], cur);
        @memcpy(newbuf[cur.len ..], chunk[0..n]);
        if (self.line_buf) |b| self.alloc.free(b);
        self.line_buf = newbuf;
    }
}

/// Owns all configured servers.
pub const Manager = struct {
    alloc: std.mem.Allocator,
    io: Io,
    servers: std.array_list.Managed(*Server),
    /// Path to mcp-auth.json (stored bearer tokens for HTTP servers).
    auth_path: ?[]const u8 = null,
    /// Manager-owned startup config copies (rememberConfigs), used by
    /// reconnectServer. Empty until the first rememberConfigs call.
    configs: []ServerConfig = &.{},

    /// Global handle so the shared MCP tool executor (which only receives its
    /// own Tool name) can reach the manager. Single-process, one manager.
    var g: ?*Manager = null;
    pub fn setGlobal(m: ?*Manager) void { g = m; }
    pub fn getGlobal() ?*Manager { return g; }

    pub fn init(alloc: std.mem.Allocator, io: Io) Manager {
        return .{ .alloc = alloc, .io = io, .servers = .init(alloc) };
    }

    pub fn deinit(self: *Manager) void {
        for (self.servers.items) |s| {
            s.deinit();
            self.alloc.destroy(s);
        }
        self.servers.deinit();
        freeConfigs(self.alloc, self.configs);
        if (self.auth_path) |p| self.alloc.free(p);
    }

    /// Kill the children of servers whose handshake has NOT completed,
    /// WITHOUT tearing the servers down. Used by the background-connect
    /// watchdog and shutdown: a handshake blocked in readLine unblocks on
    /// EOF the moment its child dies, so the connect thread is guaranteed
    /// to finish (a hung server must not wedge exit). Already-connected
    /// servers are left alone.
    pub fn killPendingChildren(self: *Manager) void {
        for (self.servers.items) |s| {
            if (s.connected) continue;
            if (s.child) |*c| c.kill(self.io);
        }
    }

    /// Manager-owned copies of the startup configs so `/mcp` reconnect can
    /// respawn a server with its original command/env (main.zig frees its
    /// own copies right after connectAll).
    pub fn rememberConfigs(self: *Manager, cfgs: []const ServerConfig) void {
        self.configs = dupeConfigs(self.alloc, cfgs) catch &.{};
    }

    /// Reconnect one server by name: stdio tears the process down and
    /// respawns it (initialize → tools/list); HTTP re-handshakes. The
    /// caller re-registers tools. Returns true on success.
    pub fn reconnectServer(self: *Manager, name: []const u8) bool {
        const s = self.findByName(name) orelse return false;
        if (!s.enabled) return false;
        const cfg: ServerConfig = for (self.configs) |c| {
            if (std.mem.eql(u8, c.name, name)) break c;
        } else return false;
        teardownProcess(s);
        if (s.error_msg) |e| {
            self.alloc.free(e);
            s.error_msg = null;
        }
        if (s.server_info) |si| {
            self.alloc.free(si);
            s.server_info = null;
        }
        switch (s.kind) {
            .stdio => {
                connectStdio(s, cfg) catch |e| {
                    if (s.error_msg) |em| self.alloc.free(em);
                    s.error_msg = self.alloc.dupe(u8, @errorName(e)) catch null;
                    return false;
                };
            },
            .http => {
                s.http_client.deinit();
                if (s.bearer_token) |bt| {
                    self.alloc.free(bt);
                    s.bearer_token = null;
                }
                if (s.auth_header) |ah| {
                    self.alloc.free(ah);
                    s.auth_header = null;
                }
                if (s.session_id) |sid| {
                    self.alloc.free(sid);
                    s.session_id = null;
                }
                connectHttp(s, cfg) catch |e| {
                    if (s.error_msg) |em| self.alloc.free(em);
                    s.error_msg = self.alloc.dupe(u8, @errorName(e)) catch null;
                    return false;
                };
            },
        }
        return true;
    }

    /// Connect every enabled stdio server (in background semantics: we do it
    /// synchronously here, which is fine because it happens at startup).
    /// HTTP servers are recorded but not connected (deferred).
    pub fn connectAll(self: *Manager, cfgs: []const ServerConfig) void {
        for (cfgs) |cfg| {
            // Each Server is heap-allocated so the pointers stored in
            // self.servers stay valid for the whole session.
            const srv = self.alloc.create(Server) catch continue;
            // tools is always a heap slice (even when empty) so deinit can free it.
            const empty_tools = self.alloc.alloc(McpTool, 0) catch {
                self.alloc.destroy(srv);
                continue;
            };
            srv.* = .{
                .alloc = self.alloc,
                .io = self.io,
                .name = self.alloc.dupe(u8, cfg.name) catch {
                    self.alloc.free(empty_tools);
                    self.alloc.destroy(srv);
                    continue;
                },
                .tools = empty_tools,
                .kind = cfg.kind,
                .command = if (cfg.command) |c| self.alloc.dupe(u8, c) catch null else null,
                .url = if (cfg.url) |u| self.alloc.dupe(u8, u) catch null else null,
                .description = if (cfg.description) |d| self.alloc.dupe(u8, d) catch null else null,
                .exposure = if (cfg.exposure) |e| self.alloc.dupe(u8, e) catch null else null,
                .tool_exposure = dupToolExposure(self.alloc, cfg.tool_exposure),
                .headers = dupEnvVars(self.alloc, cfg.headers),
                .source = self.alloc.dupe(u8, cfg.source) catch "user",
                .enabled = cfg.enabled,
                .timeout_s = cfg.timeout_s,
                .protocol_cfg = if (cfg.protocol) |pr| self.alloc.dupe(u8, pr) catch null else null,
                .stderr_tail = .init(self.alloc),
                .http_client = .{ .allocator = self.alloc, .io = self.io },
            };
            self.servers.append(srv) catch {
                srv.deinit();
                self.alloc.destroy(srv);
                continue;
            };
            if (!cfg.enabled) {
                srv.error_msg = self.alloc.dupe(u8, "disabled") catch null;
                continue;
            }
            switch (cfg.kind) {
                .stdio => connectStdio(srv, cfg) catch |e| {
                    srv.error_msg = std.fmt.allocPrint(self.alloc, "{s}", .{@errorName(e)}) catch null;
                },
                .http => connectHttp(srv, cfg) catch |e| {
                    srv.error_msg = std.fmt.allocPrint(self.alloc, "{s}", .{@errorName(e)}) catch null;
                },
            }
        }
    }

    pub fn findByName(self: *Manager, name: []const u8) ?*Server {
        for (self.servers.items) |s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    /// Match by the SANITIZED name (what makeToolName embeds in
    /// `mcp__<server>__<tool>`): a server named "sl-stdio" appears in tool
    /// names as "sl_stdio", so the raw lookup missed and every tool call on
    /// such a server failed with "unknown MCP server".
    pub fn findBySanitized(self: *Manager, sanitized: []const u8) ?*Server {
        var buf: [128]u8 = undefined;
        for (self.servers.items) |s| {
            if (s.name.len > 96) continue;
            @memcpy(buf[0..s.name.len], s.name);
            for (buf[0..s.name.len]) |*c| {
                const ok = (c.* >= 'a' and c.* <= 'z') or (c.* >= 'A' and c.* <= 'Z') or (c.* >= '0' and c.* <= '9') or c.* == '_';
                if (!ok) c.* = '_';
            }
            if (std.mem.eql(u8, buf[0..s.name.len], sanitized)) return s;
        }
        return null;
    }

    /// Register every connected server's tools into `registry` as
    /// `mcp__<server>__<tool>`. Returns the number registered.
    pub fn registerTools(self: *Manager, registry: *tools.Registry) usize {
        var count: usize = 0;
        for (self.servers.items) |srv| {
            count += srv.registerToolsInto(registry);
        }
        return count;
    }
};

/// Whether a tool comes from MCP: a server tool (`mcp__<server>__<tool>`) or
/// one of the global resource tools (pi `isMcpToolName`). Used by the tool
/// selection engine: `--exclude-tools` and `mcp__`-prefixed `--tools` entries
/// reach MCP tools, plain builtin allowlists keep them.
pub fn isMcpToolName(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "mcp__")) return true;
    const names = [_][]const u8{ "list_mcp_resources", "list_mcp_resource_templates", "read_mcp_resource" };
    for (names) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

// ── stdio connection + JSON-RPC ──────────────────────────────────────

/// Spawn the server process and wire stdin/stdout/stderr. Split from
/// connectStdio so the stateless fallback can restart the process once
/// after a rejected initialize (rmcp-style servers exit on it).
fn connectStdioSpawn(self: *Server, cfg: ServerConfig) !void {
    const command = cfg.command orelse return error.NoCommand;

    // argv: [command, ...args]
    var argv = std.array_list.Managed([]const u8).init(self.alloc);
    defer argv.deinit();
    try argv.append(command);
    for (cfg.args) |a| try argv.append(a);

    // Child environment: inherit the parent environment, then apply the
    // server's `env` overrides (pi semantics: config.env wins). Required for
    // e.g. NODE_PATH pointing at a vendored node_modules.
    var env_map = std.process.Environ.Map.init(self.alloc);
    defer env_map.deinit();
    // Inherit the parent environment (cross-platform: platform walks
    // std.c.environ on POSIX and the PEB global block on Windows).
    platform.copyEnvironToMap(&env_map) catch return error.SpawnFailed;
    for (cfg.env) |e| {
        env_map.put(e.key, e.value) catch return error.SpawnFailed;
    }

    var child = platform.spawnNoTty(self.alloc, self.io, .{
        .argv = argv.items,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .environ_map = &env_map,
    }) catch return error.SpawnFailed;

    const stdin = child.stdin orelse {
        child.kill(self.io);
        return error.NoStdin;
    };
    const stdout = child.stdout orelse {
        child.kill(self.io);
        return error.NoStdout;
    };
    const stderr = child.stderr orelse {
        child.kill(self.io);
        return error.NoStderr;
    };

    self.child = child;
    self.stdin = stdin;
    self.stdout = stdout;
    self.stderr = stderr;
}

pub fn testConnectStdio(self: *Server, cfg: ServerConfig) !void {
    try connectStdio(self, cfg);
}

fn connectStdio(self: *Server, cfg: ServerConfig) !void {
    try connectStdioSpawn(self, cfg);

    // 1) initialize (pi parity: pi 1.8 advertises 2025-11-25; a stdio
    // server that REJECTS initialize is restarted once and spoken to with
    // the stateless MCP 2026-07-28 revision — rmcp-style servers exit on
    // the rejected initialize, so the restart is required).
    const forced_stateless = cfg.protocol != null and std.mem.eql(u8, cfg.protocol.?, "2026-07-28");
    if (forced_stateless) {
        self.stateless = true;
        try statelessDiscover(self);
        return;
    }
    const init_params = "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"ycode\",\"version\":\"0.2.0\"}}";
    const init_res = request(self, "initialize", init_params) catch |e| {
        // pi: not after a timeout (that server ignores unknown requests) —
        // but a rejection (error / EOF right after spawn) is the stateless
        // signal. Restart the process once and probe server/discover.
        teardownProcess(self);
        self.stateless = true;
        connectStdioSpawn(self, cfg) catch return e;
        statelessDiscover(self) catch |e2| {
            teardownProcess(self);
            return e2;
        };
        return;
    };
    // Capture serverInfo for /mcp display.
    if (parseServerInfo(self.alloc, init_res)) |info| {
        self.server_info = info;
    }
    self.alloc.free(init_res);

    // 2) notifications/initialized (no id, no response)
    notify(self, "notifications/initialized", "{}") catch {
        teardownProcess(self);
        return error.HandshakeFailed;
    };

    // 3) tools/list
    const list_res = request(self, "tools/list", "{}") catch |e| {
        teardownProcess(self);
        return e;
    };
    defer self.alloc.free(list_res);
    const new_tools = parseTools(self.alloc, self.name, list_res) catch {
        teardownProcess(self);
        return error.ToolsParse;
    };
    // Reconnect may run over a previous successful tools/list: free each
    // tool's strings too, not just the slice shell.
    freeTools(self.alloc, &self.tools);
    self.tools = new_tools;
    self.connected = true;
}

pub fn teardownProcess(self: *Server) void {
    // child.kill → childCleanupPosix closes stdin/stdout/stderr; closing them
    // first would be a use-after-free (BADF). Only close manually if no child.
    if (self.child) |*c| {
        c.kill(self.io);
        self.child = null;
    } else {
        if (self.stdin) |f| File.close(f, self.io);
        if (self.stdout) |f| File.close(f, self.io);
        if (self.stderr) |f| File.close(f, self.io);
    }
    self.stdin = null;
    self.stdout = null;
    self.stderr = null;
    self.connected = false;
}

// ── streamable HTTP connection + JSON-RPC ────────────────────────────

fn connectHttp(self: *Server, cfg: ServerConfig) !void {
    if (self.url == null) return error.NoUrl;
    self.http_client = .{ .allocator = self.alloc, .io = self.io };

    // pi 1.8 `protocol: "2026-07-28"`: skip the handshake entirely. Every
    // request then carries the stateless headers (see buildHeaders).
    const forced_stateless = cfg.protocol != null and std.mem.eql(u8, cfg.protocol.?, "2026-07-28");
    if (forced_stateless) {
        self.stateless = true;
        try statelessDiscover(self);
        return;
    }

    // If no Authorization header is configured, use a stored token (mcp login).
    var has_auth = false;
    for (self.headers) |h| {
        if (std.mem.eql(u8, h.key, "Authorization")) has_auth = true;
    }
    if (!has_auth) {
        if (Manager.getGlobal()) |mgr| {
            if (mgr.auth_path) |ap| {
                if (readAuthToken(self.alloc, self.io, ap, self.name)) |tok| {
                    self.bearer_token = tok;
                    self.auth_header = std.fmt.allocPrint(self.alloc, "Bearer {s}", .{tok}) catch {
                        self.alloc.free(tok);
                        return error.OutOfMemory;
                    };
                }
            }
        }
    }

    // 1) initialize (pi parity: latest advertised revision; a server that
    // rejects it is probed with `server/discover` — the MCP 2026-07-28
    // stateless revision, no handshake and no session).
    const init_params = "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{},\"clientInfo\":{\"name\":\"ycode\",\"version\":\"0.2.0\"}}";
    const init_res = httpRequest(self, "initialize", init_params) catch {
        // HTTP 4xx / transport rejection: probe the stateless revision.
        self.stateless = true;
        try statelessDiscover(self);
        return;
    };
    // A JSON-RPC error (method-not-found, malformed init) is also a
    // rejection: retry stateless before giving up.
    if (init_res.len == 0 or std.mem.indexOf(u8, init_res, "serverInfo") == null) {
        self.alloc.free(init_res);
        self.stateless = true;
        try statelessDiscover(self);
        return;
    }
    if (parseServerInfo(self.alloc, init_res)) |info| {
        self.server_info = info;
    }
    self.alloc.free(init_res);

    // 2) notifications/initialized (no id; the server may open an SSE stream).
    httpNotify(self, "notifications/initialized", "{}") catch return error.HandshakeFailed;

    // 3) tools/list
    const list_res = httpRequest(self, "tools/list", "{}") catch return;
    defer self.alloc.free(list_res);
    const new_tools = parseTools(self.alloc, self.name, list_res) catch return;
    freeTools(self.alloc, &self.tools);
    self.tools = new_tools;
    self.connected = true;
}

/// POST a JSON-RPC request to the streamable HTTP endpoint; returns the
/// `result` re-serialized (owned). Handles application/json and SSE bodies.
fn httpRequest(self: *Server, method: []const u8, params_json: []const u8) ![]u8 {
    const url = self.url orelse return error.NoUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidUri;
    const id = self.next_id;
    self.next_id += 1;
    const body = std.fmt.allocPrint(self.alloc,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
        .{ id, method, params_json }) catch return error.OutOfMemory;
    defer self.alloc.free(body);
    // MCP 2026-07-28: Mcp-Method / Mcp-Name ride the HTTP headers.
    if (self.stateless) {
        var extra = try buildStatelessMethodHeaders(self, method, params_json);
        defer extra.deinit();
        if (false) std.debug.print("[mcp] req {s} host={s}\n", .{ method, self.url orelse "?" });
        return doHttpPostExtra(self, uri, body, id, extra.items);
    }
    return doHttpPost(self, uri, body, id);
}

fn httpNotify(self: *Server, method: []const u8, params_json: []const u8) !void {
    const url = self.url orelse return error.NoUrl;
    const uri = std.Uri.parse(url) catch return error.InvalidUri;
    const body = std.fmt.allocPrint(self.alloc,
        "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}",
        .{ method, params_json }) catch return error.OutOfMemory;
    defer self.alloc.free(body);
    _ = doHttpPostRaw(self, uri, body) catch return error.HttpError;
}

/// Build the request headers (Accept, configured headers, session id).
fn buildHeaders(self: *Server) !std.array_list.Managed(std.http.Header) {
    var extra = std.array_list.Managed(std.http.Header).init(self.alloc);
    errdefer extra.deinit();
    extra.append(.{ .name = "Accept", .value = "application/json, text/event-stream" }) catch return error.OutOfMemory;
    for (self.headers) |h| {
        extra.append(.{ .name = h.key, .value = h.value }) catch return error.OutOfMemory;
    }
    // MCP 2026-07-28 stateless revision: no session id; every request
    // declares the protocol version (pi standardRequestHeaders parity).
    if (self.stateless) {
        extra.append(.{ .name = "Mcp-Protocol-Version", .value = "2026-07-28" }) catch return error.OutOfMemory;
    }
    if (!self.stateless) {
        if (self.session_id) |sid| {
            extra.append(.{ .name = "Mcp-Session-Id", .value = sid }) catch return error.OutOfMemory;
        }
    }
    if (self.auth_header) |auth| {
        extra.append(.{ .name = "Authorization", .value = auth }) catch return error.OutOfMemory;
    }
    return extra;
}

/// MCP 2026-07-28 headers that mirror the request body: `Mcp-Method` always,
/// `Mcp-Name` for the tool name on tools/call (pi standardRequestHeaders).
fn buildStatelessMethodHeaders(self: *Server, method: []const u8, params_json: []const u8) !std.array_list.Managed(std.http.Header) {
    var extra = try buildHeaders(self);
    errdefer extra.deinit();
    extra.append(.{ .name = "Mcp-Method", .value = method }) catch return error.OutOfMemory;
    if (std.mem.eql(u8, method, "tools/call")) {
        // params: {"name":"<raw>","arguments":...} — pull the name value.
        if (std.json.parseFromSlice(std.json.Value, self.alloc, params_json, .{})) |parsed| {
            var p = parsed;
            defer p.deinit();
            if (p.value == .object) {
                if (p.value.object.get("name")) |nv| {
                    if (nv == .string) {
                        // COPY into Server-owned storage: the parsed arena
                        // dies at p.deinit() while the header list outlives
                        // this function. Replaced per call; freed in deinit.
                        if (self.last_header_copy) |old_c| self.alloc.free(old_c);
                        self.last_header_copy = self.alloc.dupe(u8, nv.string) catch return error.OutOfMemory;
                        extra.append(.{ .name = "Mcp-Name", .value = self.last_header_copy.? }) catch return error.OutOfMemory;
                    }
                }
            }
        } else |_| {}
    }
    return extra;
}

/// MCP 2026-07-28 stateless discovery (pi Client.discover): one
/// `server/discover` request replaces the whole handshake. Its result is an
/// initialize-shaped description (serverInfo, capabilities, instructions).
fn statelessDiscover(self: *Server) !void {
    const res = request(self, "server/discover", "{}") catch |e| {
        return e;
    };
    defer self.alloc.free(res);
    if (parseServerInfo(self.alloc, res)) |info| {
        if (self.server_info) |old_si| self.alloc.free(old_si);
        self.server_info = info;
    }
    // tools/list — same shape as the post-initialize listing.
    const list_res = request(self, "tools/list", "{}") catch |e| {
        return e;
    };
    defer self.alloc.free(list_res);
    const new_tools = parseTools(self.alloc, self.name, list_res) catch return error.ToolsParse;
    freeTools(self.alloc, &self.tools);
    self.tools = new_tools;
    self.connected = true;
}

/// Read a stored bearer token for `server` from an mcp-auth.json file.
pub fn readAuthToken(alloc: std.mem.Allocator, io: Io, path: []const u8, server: []const u8) ?[]u8 {
    const buf = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return null;
    defer alloc.free(buf);
    var p = std.json.parseFromSlice(std.json.Value, alloc, buf, .{}) catch return null;
    defer p.deinit();
    const root = switch (p.value) {
        .object => |o| o,
        else => return null,
    };
    const entry = switch (root.get(server) orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const tok = switch (entry.get("token") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    return alloc.dupe(u8, tok) catch null;
}

const AuthEntry = struct {
    key: []u8,
    json: []u8,
};

/// Read existing mcp-auth.json entries as (key, re-serialized value) pairs.
/// Returns null if the file is missing or unparseable (treated as empty).
fn readAuthEntries(alloc: std.mem.Allocator, io: Io, path: []const u8) ?[]AuthEntry {
    const buf = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return null;
    defer alloc.free(buf);
    const p = std.json.parseFromSlice(std.json.Value, alloc, buf, .{}) catch return null;
    defer p.deinit();
    const root = switch (p.value) {
        .object => |o| o,
        else => return null,
    };
    var list = std.array_list.Managed(AuthEntry).init(alloc);
    for (root.keys()) |k| {
        const v = root.get(k) orelse continue;
        const ej = std.json.Stringify.valueAlloc(alloc, v, .{}) catch continue;
        const kk = alloc.dupe(u8, k) catch continue;
        list.append(.{ .key = kk, .json = ej }) catch {
            alloc.free(kk);
            alloc.free(ej);
            continue;
        };
    }
    return list.toOwnedSlice() catch return null;
}

fn freeAuthEntries(alloc: std.mem.Allocator, entries: []AuthEntry) void {
    for (entries) |e| {
        alloc.free(e.key);
        alloc.free(e.json);
    }
    alloc.free(entries);
}

/// Store a bearer token for `server` in an mcp-auth.json file (creating or
/// merging). Returns true if a token was previously present (replaced).
pub fn storeAuthToken(alloc: std.mem.Allocator, io: Io, path: []const u8, server: []const u8, token: []const u8) !bool {
    const entries = readAuthEntries(alloc, io, path);
    var replaced = false;
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    if (entries) |es| {
        for (es) |e| {
            if (std.mem.eql(u8, e.key, server)) {
                replaced = true;
                continue;
            }
            if (out.items.len > 0) out.append(',') catch return error.OutOfMemory;
            const ne = jsonEscape(alloc, e.key);
            defer alloc.free(ne);
            out.appendSlice("\"") catch return error.OutOfMemory;
            out.appendSlice(ne) catch return error.OutOfMemory;
            out.appendSlice("\":") catch return error.OutOfMemory;
            out.appendSlice(e.json) catch return error.OutOfMemory;
        }
        freeAuthEntries(alloc, es);
    }
    const ne = jsonEscape(alloc, server);
    defer alloc.free(ne);
    const te = jsonEscape(alloc, token);
    defer alloc.free(te);
    if (out.items.len > 0) out.append(',') catch return error.OutOfMemory;
    out.appendSlice("\"") catch return error.OutOfMemory;
    out.appendSlice(ne) catch return error.OutOfMemory;
    out.appendSlice("\":{\"token\":\"") catch return error.OutOfMemory;
    out.appendSlice(te) catch return error.OutOfMemory;
    out.appendSlice("\"}") catch return error.OutOfMemory;
    const content = std.fmt.allocPrint(alloc, "{{{s}}}", .{out.items}) catch return error.OutOfMemory;
    defer alloc.free(content);
    try writeConfigFile(io, path, content);
    return replaced;
}

/// Remove a stored token for `server` from an mcp-auth.json file.
pub fn removeAuthToken(alloc: std.mem.Allocator, io: Io, path: []const u8, server: []const u8) !bool {
    const entries = readAuthEntries(alloc, io, path);
    var removed = false;
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    if (entries) |es| {
        for (es) |e| {
            if (std.mem.eql(u8, e.key, server)) {
                removed = true;
                continue;
            }
            if (out.items.len > 0) out.append(',') catch return error.OutOfMemory;
            const ne = jsonEscape(alloc, e.key);
            defer alloc.free(ne);
            out.appendSlice("\"") catch return error.OutOfMemory;
            out.appendSlice(ne) catch return error.OutOfMemory;
            out.appendSlice("\":") catch return error.OutOfMemory;
            out.appendSlice(e.json) catch return error.OutOfMemory;
        }
        freeAuthEntries(alloc, es);
    }
    const content = std.fmt.allocPrint(alloc, "{{{s}}}", .{out.items}) catch return error.OutOfMemory;
    defer alloc.free(content);
    try writeConfigFile(io, path, content);
    return removed;
}

/// Do one POST and parse the JSON-RPC response (matching `id`). Returns the
/// `result` re-serialized (owned).
fn doHttpPost(self: *Server, uri: std.Uri, body: []const u8, id: u64) ![]u8 {
    var extra = try buildHeaders(self);
    defer extra.deinit();
    return doHttpPostExtra(self, uri, body, id, extra.items);
}

/// The POST itself with caller-owned headers (stateless method headers).
fn doHttpPostExtra(self: *Server, uri: std.Uri, body: []const u8, id: u64, extra_items: []const std.http.Header) ![]u8 {
    const extra_headers = extra_items;
    // Stateless requests never share a connection: a rejected initialize
    // (405) leaves the server closing that socket, and a pooled half-closed
    // connection made the next POST fail with a bogus 400 (node's parse
    // error on a pipelined byte — never reaching the handler). One-shot
    // client per request, like pi's fetch.
    var one_shot: ?std.http.Client = if (self.stateless) .{ .allocator = self.alloc, .io = self.io } else null;
    defer if (one_shot) |*c| c.deinit();
    const client: *std.http.Client = if (one_shot) |*c| c else &self.http_client;
    var req = client.request(.POST, uri, .{
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = extra_headers,
        .keep_alive = false,
    }) catch return error.HttpError;
    // keep_alive=false, enforced: std marks the connection closing only on a
    // successful receiveHead; a pre-head failure would release the dead
    // socket back into the pool where every later request picks it up.
    if (req.connection) |conn| conn.closing = true;
    defer req.deinit();
    req.sendBodyComplete(@constCast(body)) catch return error.HttpError;
    var response = req.receiveHead(&[_]u8{}) catch return error.HttpError;

    // Capture Mcp-Session-Id for subsequent requests.
    var it = response.head.iterateHeaders();
    while (it.next()) |hdr| {
        if (std.mem.eql(u8, hdr.name, "Mcp-Session-Id")) {
            if (self.session_id) |old| self.alloc.free(old);
            self.session_id = self.alloc.dupe(u8, hdr.value) catch return error.OutOfMemory;
        }
    }

    if (response.head.status != .ok) {
        var rbuf: [4096]u8 = undefined;
        var reader = response.reader(&rbuf);
        _ = reader.readSliceShort(&rbuf) catch 0;
        return error.HttpError;
    }

    // Read the whole body.
    const full = try readBody(self, &response);
    defer self.alloc.free(full);
    return parseHttpResponse(self, full, id);
}

/// Do one POST and drain the response (for notifications; no result expected).
fn doHttpPostRaw(self: *Server, uri: std.Uri, body: []const u8) !void {
    var extra = try buildHeaders(self);
    defer extra.deinit();
    var req = self.http_client.request(.POST, uri, .{
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = extra.items,
        .keep_alive = false,
    }) catch return error.HttpError;
    // keep_alive=false, enforced: std marks the connection closing only on a
    // successful receiveHead; a pre-head failure would release the dead
    // socket back into the pool where every later request picks it up.
    if (req.connection) |conn| conn.closing = true;
    defer req.deinit();
    req.sendBodyComplete(@constCast(body)) catch return error.HttpError;
    var response = req.receiveHead(&[_]u8{}) catch return error.HttpError;
    if (self.session_id == null) {
        var it = response.head.iterateHeaders();
        while (it.next()) |hdr| {
            if (std.mem.eql(u8, hdr.name, "Mcp-Session-Id")) {
                self.session_id = self.alloc.dupe(u8, hdr.value) catch return error.OutOfMemory;
            }
        }
    }
    var rbuf: [8192]u8 = undefined;
    var reader = response.reader(&rbuf);
    _ = reader.readSliceShort(&rbuf) catch 0;
}

/// Read the entire response body into an owned buffer.
fn readBody(self: *Server, response: *std.http.Client.Response) ![]u8 {
    var rbuf: [16384]u8 = undefined;
    var reader = response.reader(&rbuf);
    var full = std.array_list.Managed(u8).init(self.alloc);
    defer full.deinit();
    while (true) {
        const n = reader.readSliceShort(&rbuf) catch break;
        if (n == 0) break;
        full.appendSlice(rbuf[0..n]) catch return error.OutOfMemory;
    }
    return full.toOwnedSlice();
}

/// Parse an HTTP response body (application/json or text/event-stream) and
/// return the JSON-RPC `result` re-serialized (owned).
fn parseHttpResponse(self: *Server, body: []const u8, id: u64) ![]u8 {
    // If it's an SSE stream, extract the data: payloads.
    var candidates = std.array_list.Managed([]const u8).init(self.alloc);
    defer candidates.deinit();
    if (std.mem.indexOfScalar(u8, body, 'd') != null and std.mem.indexOf(u8, body, "data:") != null) {
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (!std.mem.startsWith(u8, trimmed, "data:")) continue;
            const payload = std.mem.trim(u8, trimmed[5..], " ");
            if (payload.len == 0 or std.mem.eql(u8, payload, "[DONE]")) continue;
            const owned = self.alloc.dupe(u8, payload) catch continue;
            candidates.append(owned) catch {
                self.alloc.free(owned);
                continue;
            };
        }
    }
    // Try the whole body first (application/json), then each SSE candidate.
    if (body.len > 0 and (body[0] == '{' or body[0] == '[')) {
        const r = parseMcpResponse(self, body, id) catch return error.McpError;
        if (r) |v| return v;
    }
    for (candidates.items) |c| {
        const r = parseMcpResponse(self, c, id) catch return error.McpError;
        if (r) |v| return v;
    }
    if (body.len > 0) {
        const r = parseMcpResponse(self, body, id) catch return error.McpError;
        if (r) |v| return v;
    }
    return error.NoResult;
}

/// Parse one JSON-RPC response candidate; returns the `result` re-serialized
/// (owned), null if it's not a matching response, or error.McpError.
fn parseMcpResponse(self: *Server, candidate: []const u8, id: u64) !?[]u8 {
    var p = std.json.parseFromSlice(std.json.Value, self.alloc, candidate, .{}) catch return null;
    const obj = switch (p.value) {
        .object => |o| o,
        else => {
            p.deinit();
            return null;
        },
    };
    const resp_id = switch (obj.get("id") orelse {
        p.deinit();
        return null;
    }) {
        .integer => |n| n,
        .float => |n| @as(i64, @intFromFloat(n)),
        else => {
            p.deinit();
            return null;
        },
    };
    if (@as(i64, @intCast(id)) != resp_id) {
        p.deinit();
        return null;
    }
    if (obj.get("error")) |errv| {
        const msg = extractString(errv, "message") orelse "unknown MCP error";
        self.setLastError(self.alloc.dupe(u8, msg) catch "unknown MCP error");
        p.deinit();
        return error.McpError;
    }
    const result = obj.get("result") orelse {
        p.deinit();
        return null;
    };
    const out = std.json.Stringify.valueAlloc(self.alloc, result, .{}) catch {
        p.deinit();
        return null;
    };
    p.deinit();
    return out;
}

/// Send a JSON-RPC request and block until the matching response arrives.
/// Returns the `result` field re-serialized as a JSON string (owned).
fn request(self: *Server, method: []const u8, params_json: []const u8) ![]u8 {
    if (self.kind == .http) return httpRequest(self, method, params_json);
    return requestOpts(self, method, params_json, .{});
}

// ── JSON helpers ─────────────────────────────────────────────────────

fn strVal(v: ?std.json.Value) ?[]const u8 {
    return switch (v orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn boolVal(v: ?std.json.Value) ?bool {
    return switch (v orelse return null) {
        .bool => |b| b,
        else => null,
    };
}

fn extractString(v: std.json.Value, key: []const u8) ?[]const u8 {
    const o = switch (v) {
        .object => |o| o,
        else => return null,
    };
    return switch (o.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn parseServerInfo(alloc: std.mem.Allocator, result_json: []const u8) ?[]u8 {
    var p = std.json.parseFromSlice(std.json.Value, alloc, result_json, .{}) catch return null;
    defer p.deinit();
    const obj = switch (p.value) {
        .object => |o| o,
        else => return null,
    };
    const info = switch (obj.get("serverInfo") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const name = switch (info.get("name") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    const version = switch (info.get("version") orelse return null) {
        .string => |s| s,
        else => return null,
    };
    return std.fmt.allocPrint(alloc, "{s} ({s})", .{ name, version }) catch return null;
}

/// Parse the `tools/list` result into owned McpTool entries.
pub fn parseTools(alloc: std.mem.Allocator, server_name: []const u8, result_json: []const u8) ![]McpTool {
    var p = std.json.parseFromSlice(std.json.Value, alloc, result_json, .{}) catch return alloc.alloc(McpTool, 0);
    defer p.deinit();
    const obj = switch (p.value) {
        .object => |o| o,
        else => return alloc.alloc(McpTool, 0),
    };
    const tools_arr = switch (obj.get("tools") orelse return alloc.alloc(McpTool, 0)) {
        .array => |a| a,
        else => return alloc.alloc(McpTool, 0),
    };
    var out = std.array_list.Managed(McpTool).init(alloc);
    defer out.deinit();
    for (tools_arr.items) |tv| {
        const to = switch (tv) {
            .object => |o| o,
            else => continue,
        };
        const raw = switch (to.get("name") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        const desc = strVal(to.get("description")) orelse "";
        // Re-serialize the schema to a JSON object string (default {}). Always
        // owned: valueAlloc on success, else a duped "{}".
        var schema_owned: ?[]u8 = null;
        if (to.get("inputSchema")) |sv| {
            schema_owned = std.json.Stringify.valueAlloc(alloc, sv, .{}) catch null;
        }
        if (schema_owned == null) {
            schema_owned = alloc.dupe(u8, "{}") catch continue;
        }
        // Compact copies for tool_search-loaded declarations; null on failure
        // falls back to the full schema / description.
        const compact_owned: ?[]u8 = compactSchema(alloc, schema_owned.?);
        const summary_owned: ?[]u8 = firstSentence(alloc, desc, HIT_DESCRIPTION_CHARS) catch null;

        const full_name = makeToolName(alloc, server_name, raw) catch continue;
        const raw_name = alloc.dupe(u8, raw) catch continue;
        const desc_owned = alloc.dupe(u8, desc) catch continue;
        out.append(McpTool{
            .full_name = full_name,
            .raw_name = raw_name,
            .description = desc_owned,
            .input_schema = schema_owned.?,
            .input_schema_compact = if (compact_owned) |c| c else "",
            .description_summary = if (summary_owned) |s| s else "",
        }) catch {
            if (compact_owned) |c| alloc.free(c);
            if (summary_owned) |s| alloc.free(s);
            alloc.free(full_name);
            alloc.free(raw_name);
            alloc.free(desc_owned);
            continue;
        };
    }
    return try out.toOwnedSlice();
}

/// Build `mcp__<server>__<tool>`, sanitizing non [A-Za-z0-9_] to `_`.
pub fn makeToolName(alloc: std.mem.Allocator, server: []const u8, tool: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    out.appendSlice("mcp__") catch return error.OutOfMemory;
    try appendSanitized(&out, server);
    out.appendSlice("__") catch return error.OutOfMemory;
    try appendSanitized(&out, tool);
    return out.toOwnedSlice();
}

fn appendSanitized(out: *std.array_list.Managed(u8), s: []const u8) !void {
    for (s) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
        out.append(if (ok) c else '_') catch return error.OutOfMemory;
    }
}

// ── tool execution ───────────────────────────────────────────────────

/// Shared executor for every MCP tool. `tool.name` is `mcp__<server>__<tool>`;
/// the server name is the segment between the first two `__`.
fn executeMcpTool(tool: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    const mgr = Manager.getGlobal() orelse
        return err0(ctx.alloc, "error: MCP not available");
    // Parse server name: mcp__<server>__<tool>. The separator is a DOUBLE
    // underscore; splitting at the first single '_' chopped names like
    // "sl_stdio" into "sl" and made every call on such a server fail.
    const n = tool.name;
    if (!std.mem.startsWith(u8, n, "mcp__")) return err0(ctx.alloc, "error: bad MCP tool name");
    const after_prefix = n[5..]; // strip "mcp__"
    const sep = std.mem.indexOf(u8, after_prefix, "__") orelse return err0(ctx.alloc, "error: bad MCP tool name");
    const server_name = after_prefix[0..sep];
    // The name segment is SANITIZED (makeToolName) — "sl-stdio" became
    // "sl_stdio" on the wire, so a raw-name lookup misses. Match either.
    const srv = mgr.findByName(server_name) orelse
        mgr.findBySanitized(server_name) orelse
        return err0(ctx.alloc, "error: unknown MCP server");
    if (!srv.connected)
        return err0(ctx.alloc, "error: MCP server not connected");

    // The raw tool name is the sanitized tail; but the server expects the
    // ORIGINAL name. We stored it per tool — look it up by full_name.
    var raw: ?[]const u8 = null;
    for (srv.tools) |t| {
        if (std.mem.eql(u8, t.full_name, tool.name)) {
            raw = t.raw_name;
            break;
        }
    }
    const raw_name = raw orelse return err0(ctx.alloc, "error: unknown MCP tool");

    // Build tools/call params: {"name":<raw>,"arguments":<args_json>}.
    const escaped = jsonEscape(ctx.alloc, raw_name);
    defer ctx.alloc.free(escaped);
    const params = std.fmt.allocPrint(ctx.alloc,
        "{{\"name\":\"{s}\",\"arguments\":{s}}}",
        .{ escaped, args_json }) catch return err0(ctx.alloc, "error: oom");
    defer ctx.alloc.free(params);

    // Per-request deadline (mcp.json `timeout`, pi default 60s) + the
    // session's Esc/interrupt check, so a wedged server (playwright-mcp
    // parked on a stale tab) cannot freeze the tool worker forever — the
    // read is killed, the child torn down, and the model gets a clean error.
    const timeout_ms: i64 = @as(i64, srv.timeout_s orelse 60) * 1000;
    const result_json = requestOpts(srv, "tools/call", params, .{
        .deadline_ms = timeout_ms,
        .abort_check = ctx.abort_check,
        .abort_ctx = ctx.abort_ctx,
    }) catch |e| {
        const detail = if (e == error.McpError) srv.last_error orelse "tool error" else @errorName(e);
        return err(ctx.alloc, "error: MCP call failed: {s}", .{detail});
    };
    defer ctx.alloc.free(result_json);

    return parseToolCallResult(ctx.alloc, result_json);
}

/// Escape a string for embedding inside a JSON string literal (returns owned).
fn jsonEscape(alloc: std.mem.Allocator, s: []const u8) []u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    for (s) |c| {
        switch (c) {
            '"' => out.appendSlice("\\\"") catch {},
            '\\' => out.appendSlice("\\\\") catch {},
            '\n' => out.appendSlice("\\n") catch {},
            '\r' => out.appendSlice("\\r") catch {},
            '\t' => out.appendSlice("\\t") catch {},
            else => out.append(c) catch {},
        }
    }
    return out.toOwnedSlice() catch alloc.dupe(u8, s) catch "";
}

/// Parse a tools/call result into a ToolResult. MCP result:
/// `{"content":[{"type":"text","text":"..."},...],"isError":bool}`.
pub fn parseToolCallResult(alloc: std.mem.Allocator, result_json: []const u8) tools.ToolResult {
    var p = std.json.parseFromSlice(std.json.Value, alloc, result_json, .{}) catch
        return err0(alloc, "error: invalid MCP result");
    defer p.deinit();
    const obj = switch (p.value) {
        .object => |o| o,
        else => return err0(alloc, "error: invalid MCP result"),
    };
    const is_error = switch (obj.get("isError") orelse std.json.Value{ .bool = false }) {
        .bool => |b| b,
        else => false,
    };
    var text = std.array_list.Managed(u8).init(alloc);
    defer text.deinit();
    const content_val = obj.get("content") orelse return err0(alloc, "error: no MCP content");
    const content = switch (content_val) {
        .array => |a| a,
        else => return err0(alloc, "error: no MCP content"),
    };
    var first = true;
    for (content.items) |cv| {
        const co = switch (cv) {
            .object => |o| o,
            else => continue,
        };
        const typ = switch (co.get("type") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (!std.mem.eql(u8, typ, "text")) continue;
        const t = switch (co.get("text") orelse continue) {
            .string => |s| s,
            else => continue,
        };
        if (!first) text.append('\n') catch return err0(alloc, "error: oom");
        text.appendSlice(t) catch return err0(alloc, "error: oom");
        first = false;
    }
    const out = text.toOwnedSlice() catch return err0(alloc, "error: oom");
    if (out.len == 0) {
        alloc.free(out);
        return .{ .content = alloc.dupe(u8, "(no output)") catch "", .is_error = is_error };
    }
    return .{ .content = out, .is_error = is_error };
}

fn err(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) tools.ToolResult {
    return .{ .content = std.fmt.allocPrint(alloc, fmt, args) catch "", .is_error = true };
}

fn err0(alloc: std.mem.Allocator, msg: []const u8) tools.ToolResult {
    return .{ .content = alloc.dupe(u8, msg) catch "", .is_error = true };
}

// ── MCP resources (list / templates / read) ───────────────────────────
//
// Global tools that reach every connected server (pi exposes the same three,
// which is what Codex/opencode models are trained on). They take a `server`
// argument to route to the right server.

const LIST_RESOURCES_SCHEMA = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\",\"description\":\"MCP server name. Omit to list every server with resources.\"},\"cursor\":{\"type\":\"string\",\"description\":\"Opaque cursor from a previous call with the same server; omit for the first page.\"}},\"additionalProperties\":false}";
const LIST_TEMPLATES_SCHEMA = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\",\"description\":\"MCP server name. Omit to list every server.\"},\"cursor\":{\"type\":\"string\",\"description\":\"Opaque cursor from a previous call.\"}},\"additionalProperties\":false}";
const READ_RESOURCE_SCHEMA = "{\"type\":\"object\",\"properties\":{\"server\":{\"type\":\"string\",\"description\":\"MCP server name exactly as configured.\"},\"uri\":{\"type\":\"string\",\"description\":\"Resource URI to read, as returned by list_mcp_resources.\"}},\"required\":[\"server\",\"uri\"],\"additionalProperties\":false}";

/// Register the three resource tools (pi: always present when any server can
/// have resources). Returns the number registered.
pub fn registerResourceTools(self: *Manager, registry: *tools.Registry) usize {
    var any_connected = false;
    for (self.servers.items) |s| {
        if (s.connected) any_connected = true;
    }
    if (!any_connected) return 0;
    var count: usize = 0;
    if (registry.register(.{
        .name = "list_mcp_resources",
        .description = "List MCP resources across one or every connected server.",
        .parameters_json = LIST_RESOURCES_SCHEMA,
        .execute = executeListResources,
        .exposure = "direct",
        .active = true,
    })) {
        count += 1;
    } else |_| {}
    if (registry.register(.{
        .name = "list_mcp_resource_templates",
        .description = "List MCP resource templates across one or every connected server.",
        .parameters_json = LIST_TEMPLATES_SCHEMA,
        .execute = executeListResourceTemplates,
        .exposure = "direct",
        .active = true,
    })) {
        count += 1;
    } else |_| {}
    if (registry.register(.{
        .name = "read_mcp_resource",
        .description = "Read an MCP resource by server and URI.",
        .parameters_json = READ_RESOURCE_SCHEMA,
        .execute = executeReadResource,
        .exposure = "direct",
        .active = true,
    })) {
        count += 1;
    } else |_| {}
    return count;
}

fn executeListResources(_: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    return resourceListHelper(args_json, ctx, "resources/list", "resources");
}

fn executeListResourceTemplates(_: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    return resourceListHelper(args_json, ctx, "resources/templates/list", "resourceTemplates");
}

/// Shared lister: for each connected server (or the one named in `server`),
/// call `method` and aggregate the `key` arrays, tagging each item with its
/// `server`. Servers that fail are reported in `errors`.
fn resourceListHelper(args_json: []const u8, ctx: *tools.ExecutionContext, method: []const u8, key: []const u8) tools.ToolResult {
    const mgr = Manager.getGlobal() orelse return err0(ctx.alloc, "error: MCP not available");
    var p = std.json.parseFromSlice(std.json.Value, ctx.alloc, args_json, .{}) catch return err0(ctx.alloc, "error: bad arguments");
    defer p.deinit();
    const obj = switch (p.value) {
        .object => |o| o,
        else => return err0(ctx.alloc, "error: bad arguments"),
    };
    const only = strVal(obj.get("server"));
    const cursor = strVal(obj.get("cursor"));

    var out = std.array_list.Managed(u8).init(ctx.alloc);
    defer out.deinit();
    var errors = std.array_list.Managed(u8).init(ctx.alloc);
    defer errors.deinit();
    var next_cursor: ?[]const u8 = null;

    for (mgr.servers.items) |srv| {
        if (!srv.connected) continue;
        if (only) |os| {
            if (!std.mem.eql(u8, srv.name, os)) continue;
        }
        const params = blk: {
            if (cursor) |c| {
                const e = jsonEscape(ctx.alloc, c);
                defer ctx.alloc.free(e);
                break :blk std.fmt.allocPrint(ctx.alloc, "{{\"cursor\":\"{s}\"}}", .{e}) catch break :blk "{}";
            }
            break :blk ctx.alloc.dupe(u8, "{}") catch return err0(ctx.alloc, "error: oom");
        };
        defer ctx.alloc.free(params);
        const res = request(srv, method, params) catch {
            appendError(&errors, ctx.alloc, srv.name, srv.last_error orelse @errorName(error.McpError)) catch {};
            continue;
        };
        defer ctx.alloc.free(res);
        var rp = std.json.parseFromSlice(std.json.Value, ctx.alloc, res, .{}) catch continue;
        defer rp.deinit();
        const ro = switch (rp.value) {
            .object => |o| o,
            else => continue,
        };
        if (ro.get("nextCursor")) |nc| {
            if (strVal(nc)) |s| next_cursor = s;
        }
        const arr = switch (ro.get(key) orelse continue) {
            .array => |a| a,
            else => continue,
        };
        for (arr.items) |item| {
            const io = switch (item) {
                .object => |o| o,
                else => continue,
            };
            if (!firstItem(&out)) continue;
            appendTaggedObject(&out, ctx.alloc, srv.name, io) catch continue;
        }
    }

    // Assemble {"resources":[...],"nextCursor"?,"errors"?}
    var final = std.array_list.Managed(u8).init(ctx.alloc);
    defer final.deinit();
    final.appendSlice("{\"") catch return err0(ctx.alloc, "error: oom");
    final.appendSlice(key) catch return err0(ctx.alloc, "error: oom");
    final.appendSlice("\":[") catch return err0(ctx.alloc, "error: oom");
    final.appendSlice(out.items) catch return err0(ctx.alloc, "error: oom");
    final.appendSlice("]") catch return err0(ctx.alloc, "error: oom");
    if (next_cursor) |nc| {
        const e = jsonEscape(ctx.alloc, nc);
        defer ctx.alloc.free(e);
        final.appendSlice(",\"nextCursor\":\"") catch return err0(ctx.alloc, "error: oom");
        final.appendSlice(e) catch return err0(ctx.alloc, "error: oom");
        final.appendSlice("\"") catch return err0(ctx.alloc, "error: oom");
    }
    if (errors.items.len > 0) {
        final.appendSlice(",\"errors\":[") catch return err0(ctx.alloc, "error: oom");
        final.appendSlice(errors.items) catch return err0(ctx.alloc, "error: oom");
        final.appendSlice("]") catch return err0(ctx.alloc, "error: oom");
    }
    final.append('}') catch return err0(ctx.alloc, "error: oom");
    const content = final.toOwnedSlice() catch return err0(ctx.alloc, "error: oom");
    return .{ .content = content, .is_error = false };
}

/// Append a JSON object `{"server":"<name>", ...orig}` (skipping an existing
/// `server` key in orig) to `out`, comma-separated. `out` must not yet contain
/// a trailing comma; this appends the item and a following comma.
fn appendTaggedObject(out: *std.array_list.Managed(u8), alloc: std.mem.Allocator, server: []const u8, orig: std.json.ObjectMap) !void {
    out.append('{' ) catch return;
    const se = jsonEscape(alloc, server);
    defer alloc.free(se);
    out.appendSlice("\"server\":\"") catch return;
    out.appendSlice(se) catch return;
    out.appendSlice("\"") catch return;
    for (orig.keys()) |k| {
        if (std.mem.eql(u8, k, "server")) continue;
        const v = orig.get(k) orelse continue;
        const ke = jsonEscape(alloc, k);
        defer alloc.free(ke);
        out.append(',') catch return;
        out.appendSlice("\"") catch return;
        out.appendSlice(ke) catch return;
        out.appendSlice("\":") catch return;
        const vs = std.json.Stringify.valueAlloc(alloc, v, .{}) catch return;
        defer alloc.free(vs);
        out.appendSlice(vs) catch return;
    }
    out.appendSlice("},") catch return;
}

fn firstItem(out: *std.array_list.Managed(u8)) bool {
    return out.items.len == 0;
}

fn appendError(errors: *std.array_list.Managed(u8), alloc: std.mem.Allocator, server: []const u8, msg: []const u8) !void {
    if (errors.items.len > 0) errors.append(',') catch return;
    const se = jsonEscape(alloc, server);
    defer alloc.free(se);
    const me = jsonEscape(alloc, msg);
    defer alloc.free(me);
    errors.appendSlice("{\"server\":\"") catch return;
    errors.appendSlice(se) catch return;
    errors.appendSlice("\",\"error\":\"") catch return;
    errors.appendSlice(me) catch return;
    errors.appendSlice("\"}") catch return;
}

fn executeReadResource(_: *const tools.Tool, args_json: []const u8, ctx: *tools.ExecutionContext) tools.ToolResult {
    const mgr = Manager.getGlobal() orelse return err0(ctx.alloc, "error: MCP not available");
    var p = std.json.parseFromSlice(std.json.Value, ctx.alloc, args_json, .{}) catch return err0(ctx.alloc, "error: bad arguments");
    defer p.deinit();
    const obj = switch (p.value) {
        .object => |o| o,
        else => return err0(ctx.alloc, "error: bad arguments"),
    };
    const server = strVal(obj.get("server")) orelse return err0(ctx.alloc, "error: missing 'server'");
    const uri = strVal(obj.get("uri")) orelse return err0(ctx.alloc, "error: missing 'uri'");
    const srv = mgr.findByName(server) orelse return err0(ctx.alloc, "error: unknown MCP server");
    if (!srv.connected) return err0(ctx.alloc, "error: MCP server not connected");

    const ue = jsonEscape(ctx.alloc, uri);
    defer ctx.alloc.free(ue);
    const params = std.fmt.allocPrint(ctx.alloc, "{{\"uri\":\"{s}\"}}", .{ue}) catch return err0(ctx.alloc, "error: oom");
    defer ctx.alloc.free(params);
    const res = request(srv, "resources/read", params) catch |e| {
        const detail = if (e == error.McpError) srv.last_error orelse "read failed" else @errorName(e);
        return err(ctx.alloc, "error: MCP resource read failed: {s}", .{detail});
    };
    defer ctx.alloc.free(res);

    // result: {contents: [{uri, mimeType, text? / blob?}]}
    var rp = std.json.parseFromSlice(std.json.Value, ctx.alloc, res, .{}) catch return err0(ctx.alloc, "error: invalid result");
    defer rp.deinit();
    const ro = switch (rp.value) {
        .object => |o| o,
        else => return err0(ctx.alloc, "error: invalid result"),
    };
    var text = std.array_list.Managed(u8).init(ctx.alloc);
    defer text.deinit();
    var first = true;
    const contents = switch (ro.get("contents") orelse return err0(ctx.alloc, "error: no contents")) {
        .array => |a| a,
        else => return err0(ctx.alloc, "error: no contents"),
    };
    for (contents.items) |cv| {
        const co = switch (cv) {
            .object => |o| o,
            else => continue,
        };
        if (strVal(co.get("text"))) |t| {
            if (!first) text.append('\n') catch return err0(ctx.alloc, "error: oom");
            text.appendSlice(t) catch return err0(ctx.alloc, "error: oom");
            first = false;
        } else if (co.get("blob")) |b| {
            const mime = strVal(co.get("mimeType")) orelse "application/octet-stream";
            if (!first) text.append('\n') catch return err0(ctx.alloc, "error: oom");
            text.appendSlice("[binary resource: ") catch return err0(ctx.alloc, "error: oom");
            text.appendSlice(mime) catch return err0(ctx.alloc, "error: oom");
            text.appendSlice("]") catch return err0(ctx.alloc, "error: oom");
            first = false;
            _ = b;
        }
    }
    const out = text.toOwnedSlice() catch return err0(ctx.alloc, "error: oom");
    if (out.len == 0) {
        ctx.alloc.free(out);
        return .{ .content = ctx.alloc.dupe(u8, "(empty resource)") catch "", .is_error = false };
    }
    return .{ .content = out, .is_error = false };
}

// ── config loading ───────────────────────────────────────────────────

/// Load and merge mcp.json (user then project). Project entries with the same
/// name replace user entries (a partial project entry keeps the user's
/// command/url and only overrides enabled/description).
pub fn loadConfig(
    alloc: std.mem.Allocator,
    io: Io,
    user_path: []const u8,
    project_path: []const u8,
) ![]ServerConfig {
    var list = std.array_list.Managed(ServerConfig).init(alloc);
    defer list.deinit();

    parseFile(alloc, io, user_path, "user", &list) catch {};
    parseFile(alloc, io, project_path, "project", &list) catch {};

    return try list.toOwnedSlice();
}

/// Per-source view: the two files parsed SEPARATELY (no merge). The web
/// settings page renders 全局 / 项目 sections and marks a project entry that
/// shadows a same-name global one — the merged loadConfig hides that.
pub const SplitConfig = struct {
    user: []const ServerConfig,
    project: []const ServerConfig,
};

pub fn loadSplit(
    alloc: std.mem.Allocator,
    io: Io,
    user_path: []const u8,
    project_path: []const u8,
) SplitConfig {
    var ul = std.array_list.Managed(ServerConfig).init(alloc);
    defer ul.deinit();
    var pl = std.array_list.Managed(ServerConfig).init(alloc);
    defer pl.deinit();
    parseFile(alloc, io, user_path, "user", &ul) catch {};
    parseFile(alloc, io, project_path, "project", &pl) catch {};
    // Always an OWNED slice (freeConfigs frees it) — a zero-length alloc
    // keeps &.{} out of the picture (its ptr is non-null and not freeable).
    const user = ul.toOwnedSlice() catch &.{};
    const project = pl.toOwnedSlice() catch &.{};
    const user_slice: []const ServerConfig = if (user.len > 0) user else alloc.alloc(ServerConfig, 0) catch &.{};
    const project_slice: []const ServerConfig = if (project.len > 0) project else alloc.alloc(ServerConfig, 0) catch &.{};
    return .{ .user = user_slice, .project = project_slice };
}

fn parseFile(
    alloc: std.mem.Allocator,
    io: Io,
    path: []const u8,
    source: []const u8,
    list: *std.array_list.Managed(ServerConfig),
) !void {
    const data = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return;
    defer alloc.free(data);
    var p = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return;
    defer p.deinit();
    const root = switch (p.value) {
        .object => |o| o,
        else => return,
    };
    const servers = switch (root.get("mcpServers") orelse return) {
        .object => |o| o,
        else => return,
    };
    const names = servers.keys();
    for (names) |name| {
        const entry = servers.get(name) orelse continue;
        const cfg = parseEntry(alloc, name, entry, source) catch continue;
        // Project override: if a same-name entry already exists (from user),
        // replace it.
        var replaced = false;
        for (list.items) |*existing| {
            if (std.mem.eql(u8, existing.name, name)) {
                freeConfig(alloc, existing.*);
                existing.* = cfg;
                replaced = true;
                break;
            }
        }
        if (!replaced) list.append(cfg) catch return;
    }
}

pub fn parseEntry(alloc: std.mem.Allocator, name: []const u8, entry: std.json.Value, source: []const u8) !ServerConfig {
    const o = switch (entry) {
        .object => |o| o,
        else => return error.InvalidEntry,
    };
    var cfg = ServerConfig{ .name = alloc.dupe(u8, name) catch return error.OutOfMemory };
    errdefer freeConfig(alloc, cfg);

    if (strVal(o.get("command"))) |s| {
        cfg.kind = .stdio;
        cfg.command = alloc.dupe(u8, s) catch return error.OutOfMemory;
    }
    if (strVal(o.get("url"))) |s| {
        cfg.kind = .http;
        cfg.url = alloc.dupe(u8, s) catch return error.OutOfMemory;
    }
    if (strVal(o.get("cwd"))) |s| cfg.cwd = alloc.dupe(u8, s) catch return error.OutOfMemory;
    if (strVal(o.get("description"))) |s| cfg.description = alloc.dupe(u8, s) catch return error.OutOfMemory;
    if (strVal(o.get("exposure"))) |s| cfg.exposure = alloc.dupe(u8, s) catch return error.OutOfMemory;
    // toolExposure: { "<tool-or-pattern>": "<exposure>" } (pi). Keys are kept
    // in file order so the first matching pattern wins, as in pi.
    if (o.get("toolExposure")) |tev| {
        const te = switch (tev) {
            .object => |m| m,
            else => null,
        };
        if (te) |tm| {
            var list = std.array_list.Managed(ToolExposure).init(alloc);
            for (tm.keys()) |k| {
                const v = tm.get(k) orelse continue;
                const vs = switch (v) {
                    .string => |s| s,
                    else => continue,
                };
                const pat = alloc.dupe(u8, k) catch break;
                const exp = alloc.dupe(u8, vs) catch {
                    alloc.free(pat);
                    break;
                };
                list.append(.{ .pattern = pat, .exposure = exp }) catch {
                    alloc.free(pat);
                    alloc.free(exp);
                    break;
                };
            }
            cfg.tool_exposure = list.toOwnedSlice() catch &[_]ToolExposure{};
        }
    }
    if (strVal(o.get("protocol"))) |s| cfg.protocol = alloc.dupe(u8, s) catch return error.OutOfMemory;
    // pi mcp.json `timeout`: per-request timeout in seconds (number).
    if (o.get("timeout")) |tv| {
        switch (tv) {
            .integer => |n| {
                if (n > 0 and n <= std.math.maxInt(u32)) cfg.timeout_s = @intCast(n);
            },
            .float => |f| {
                if (f > 0 and f <= std.math.maxInt(u32)) cfg.timeout_s = @intFromFloat(f);
            },
            else => {},
        }
    }
    if (o.get("headers")) |hv| {
        const ho = switch (hv) {
            .object => |o2| o2,
            else => null,
        };
        if (ho) |headers_obj| {
            var hs = std.array_list.Managed(EnvVar).init(alloc);
            for (headers_obj.keys()) |k| {
                const val = switch (headers_obj.get(k) orelse continue) {
                    .string => |s| s,
                    else => continue,
                };
                hs.append(.{
                    .key = alloc.dupe(u8, k) catch return error.OutOfMemory,
                    .value = alloc.dupe(u8, val) catch return error.OutOfMemory,
                }) catch return error.OutOfMemory;
            }
            cfg.headers = hs.toOwnedSlice() catch return error.OutOfMemory;
        }
    }
    if (boolVal(o.get("enabled"))) |b| cfg.enabled = b;
    if (o.get("args")) |v| {
        const arr = switch (v) {
            .array => |a| a,
            else => null,
        };
        if (arr) |a| {
            var out = std.array_list.Managed([]const u8).init(alloc);
            for (a.items) |item| {
                const s = switch (item) {
                    .string => |s| s,
                    else => continue,
                };
                out.append(alloc.dupe(u8, s) catch return error.OutOfMemory) catch return error.OutOfMemory;
            }
            cfg.args = out.toOwnedSlice() catch return error.OutOfMemory;
        }
    }
    if (o.get("env")) |v| {
        const eo = switch (v) {
            .object => |o2| o2,
            else => null,
        };
        if (eo) |env_obj| {
            var envs = std.array_list.Managed(EnvVar).init(alloc);
            for (env_obj.keys()) |k| {
                const val = switch (env_obj.get(k) orelse continue) {
                    .string => |s| s,
                    else => continue,
                };
                envs.append(.{
                    .key = alloc.dupe(u8, k) catch return error.OutOfMemory,
                    .value = alloc.dupe(u8, val) catch return error.OutOfMemory,
                }) catch return error.OutOfMemory;
            }
            cfg.env = envs.toOwnedSlice() catch return error.OutOfMemory;
        }
    }
    cfg.source = alloc.dupe(u8, source) catch return error.OutOfMemory;
    return cfg;
}

/// Free a `[]McpTool` returned by `parseTools`.
pub fn freeTools(alloc: std.mem.Allocator, tools_list: *[]McpTool) void {
    for (tools_list.*) |t| freeTool(alloc, t);
    alloc.free(tools_list.*);
    tools_list.* = &[_]McpTool{};
}

/// Release one McpTool's owned fields (the struct itself is not owned).
pub fn freeTool(alloc: std.mem.Allocator, t: McpTool) void {
    alloc.free(t.full_name);
    alloc.free(t.raw_name);
    alloc.free(t.description);
    alloc.free(t.input_schema);
    if (t.input_schema_compact.len > 0) alloc.free(t.input_schema_compact);
    if (t.description_summary.len > 0) alloc.free(t.description_summary);
}

/// A server entry from an mcp.json file, with its entry re-serialized to a
/// valid JSON object string (so we can rebuild the file without juggling
/// dynamic-Value ownership).
pub const ConfigEntry = struct {
    name: []const u8,
    entry_json: []const u8,
};

fn freeEntryList(alloc: std.mem.Allocator, entries: []const ConfigEntry) void {
    for (entries) |e| {
        alloc.free(e.name);
        alloc.free(e.entry_json);
    }
    alloc.free(entries);
}

/// Read the `mcpServers` entries of an mcp.json file (missing file → empty).
/// Each entry is re-serialized to a valid JSON object string.
pub fn readServerEntries(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]ConfigEntry {
    var out = std.array_list.Managed(ConfigEntry).init(alloc);
    defer out.deinit();
    const buf = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch return try out.toOwnedSlice();
    defer alloc.free(buf);
    var p = std.json.parseFromSlice(std.json.Value, alloc, buf, .{}) catch return try out.toOwnedSlice();
    const root = switch (p.value) {
        .object => |o| o,
        else => return try out.toOwnedSlice(),
    };
    const servers = switch (root.get("mcpServers") orelse return try out.toOwnedSlice()) {
        .object => |o| o,
        else => return try out.toOwnedSlice(),
    };
    for (servers.keys()) |k| {
        const v = servers.get(k) orelse continue;
        const ej = std.json.Stringify.valueAlloc(alloc, v, .{}) catch continue;
        const nm = alloc.dupe(u8, k) catch {
            alloc.free(ej);
            continue;
        };
        out.append(.{ .name = nm, .entry_json = ej }) catch {
            alloc.free(nm);
            alloc.free(ej);
            continue;
        };
    }
    p.deinit();
    return try out.toOwnedSlice();
}

fn writeConfigFile(io: Io, path: []const u8, content: []const u8) !void {
    // Ensure the parent directory exists (e.g. <agent-dir>/ or <cwd>/.pi/).
    if (std.fs.path.dirname(path)) |parent| {
        _ = Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content }) catch return error.WriteFailed;
}

/// Add or replace a server in an mcp.json file. `entry_json` must be a valid
/// JSON object string. Returns true if an entry was replaced.
pub fn addServer(alloc: std.mem.Allocator, io: Io, path: []const u8, name: []const u8, entry_json: []const u8) !bool {
    const entries = try readServerEntries(alloc, io, path);
    defer freeEntryList(alloc, entries);
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    out.appendSlice("{\"mcpServers\":{") catch return error.OutOfMemory;
    var replaced = false;
    var first = true;
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, name)) {
            replaced = true;
            continue;
        }
        if (!first) out.append(',') catch return error.OutOfMemory;
        const ne = jsonEscape(alloc, e.name);
        defer alloc.free(ne);
        out.appendSlice("\"") catch return error.OutOfMemory;
        out.appendSlice(ne) catch return error.OutOfMemory;
        out.appendSlice("\":") catch return error.OutOfMemory;
        out.appendSlice(e.entry_json) catch return error.OutOfMemory;
        first = false;
    }
    if (!first) out.append(',') catch return error.OutOfMemory;
    const nn = jsonEscape(alloc, name);
    defer alloc.free(nn);
    out.appendSlice("\"") catch return error.OutOfMemory;
    out.appendSlice(nn) catch return error.OutOfMemory;
    out.appendSlice("\":") catch return error.OutOfMemory;
    out.appendSlice(entry_json) catch return error.OutOfMemory;
    out.appendSlice("}}") catch return error.OutOfMemory;
    const content = out.toOwnedSlice() catch return error.OutOfMemory;
    defer alloc.free(content);
    try writeConfigFile(io, path, content);
    return replaced;
}

/// Remove a server from an mcp.json file. Returns true if it was present.
pub fn removeServer(alloc: std.mem.Allocator, io: Io, path: []const u8, name: []const u8) !bool {
    const entries = try readServerEntries(alloc, io, path);
    defer freeEntryList(alloc, entries);
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    out.appendSlice("{\"mcpServers\":{") catch return error.OutOfMemory;
    var removed = false;
    var first = true;
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, name)) {
            removed = true;
            continue;
        }
        if (!first) out.append(',') catch return error.OutOfMemory;
        const ne = jsonEscape(alloc, e.name);
        defer alloc.free(ne);
        out.appendSlice("\"") catch return error.OutOfMemory;
        out.appendSlice(ne) catch return error.OutOfMemory;
        out.appendSlice("\":") catch return error.OutOfMemory;
        out.appendSlice(e.entry_json) catch return error.OutOfMemory;
        first = false;
    }
    out.appendSlice("}}") catch return error.OutOfMemory;
    const content = out.toOwnedSlice() catch return error.OutOfMemory;
    defer alloc.free(content);
    try writeConfigFile(io, path, content);
    return removed;
}

/// Set one field on a server entry in an mcp.json file (the /mcp manager's
/// enable/disable/exposure persistence; pi writes the entry back to the file
/// that defined it). `value_json` is the raw JSON of the new value (e.g.
/// "false" or "\"direct\""). Returns true if the entry was found.
pub fn setEntryField(
    alloc: std.mem.Allocator,
    io: Io,
    path: []const u8,
    name: []const u8,
    field: []const u8,
    value_json: []const u8,
) !bool {
    const entries = try readServerEntries(alloc, io, path);
    defer freeEntryList(alloc, entries);
    var new_entry_json: ?[]u8 = null;
    for (entries) |e| {
        if (!std.mem.eql(u8, e.name, name)) continue;
        // Everything (parse + put + stringify) happens inside one arena so
        // the map's internal growth never mixes allocators (a put with the
        // caller's allocator would realloc arena-owned memory and corrupt
        // the free path).
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const aa = arena.allocator();
        var p = std.json.parseFromSlice(std.json.Value, aa, e.entry_json, .{}) catch return error.InvalidEntry;
        const obj = switch (p.value) {
            .object => |*o| o,
            else => return error.InvalidEntry,
        };
        const value = std.json.parseFromSlice(std.json.Value, aa, value_json, .{}) catch return error.InvalidValue;
        obj.put(aa, field, value.value) catch return error.OutOfMemory;
        const rendered = std.json.Stringify.valueAlloc(aa, p.value, .{}) catch return error.OutOfMemory;
        new_entry_json = alloc.dupe(u8, rendered) catch return error.OutOfMemory;
        break;
    }
    const replaced_json = new_entry_json orelse return false;
    defer alloc.free(replaced_json);

    // Rebuild the file with the patched entry.
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    out.appendSlice("{\"mcpServers\":{") catch return error.OutOfMemory;
    var first = true;
    for (entries) |e| {
        if (!first) out.append(',') catch return error.OutOfMemory;
        const ne = jsonEscape(alloc, e.name);
        defer alloc.free(ne);
        out.appendSlice("\"") catch return error.OutOfMemory;
        out.appendSlice(ne) catch return error.OutOfMemory;
        out.appendSlice("\":") catch return error.OutOfMemory;
        if (std.mem.eql(u8, e.name, name)) {
            out.appendSlice(replaced_json) catch return error.OutOfMemory;
        } else {
            out.appendSlice(e.entry_json) catch return error.OutOfMemory;
        }
        first = false;
    }
    out.appendSlice("}}") catch return error.OutOfMemory;
    const content = out.toOwnedSlice() catch return error.OutOfMemory;
    defer alloc.free(content);
    try writeConfigFile(io, path, content);
    return true;
}

/// Free a config list (and each entry) returned by `loadConfig`.
pub fn freeConfigs(alloc: std.mem.Allocator, cfgs: []const ServerConfig) void {
    for (cfgs) |c| freeConfig(alloc, c);
    alloc.free(cfgs);
}

/// Deep copy of a config list (for the manager-owned copies used by
/// reconnect). Returns an error on OOM; the caller keeps its old list.
pub fn dupeConfigs(alloc: std.mem.Allocator, cfgs: []const ServerConfig) ![]ServerConfig {
    const out = try alloc.alloc(ServerConfig, cfgs.len);
    var done: usize = 0;
    errdefer {
        // Free only the string fields we duped; leaked arg/env/headers
        // entries on this OOM path are acceptable, but freeing a static
        // empty slice is not (free of invalid memory).
        for (out[0..done]) |c| {
            alloc.free(c.name);
            alloc.free(c.source);
        }
        alloc.free(out);
    }
    for (cfgs, 0..) |c, i| {
        out[i] = c;
        out[i].name = try alloc.dupe(u8, c.name);
        done = i + 1;
        if (c.command) |v| out[i].command = try alloc.dupe(u8, v);
        if (c.url) |v| out[i].url = try alloc.dupe(u8, v);
        if (c.cwd) |v| out[i].cwd = try alloc.dupe(u8, v);
        if (c.description) |v| out[i].description = try alloc.dupe(u8, v);
        if (c.exposure) |v| out[i].exposure = try alloc.dupe(u8, v);
        out[i].tool_exposure = dupToolExposure(alloc, c.tool_exposure);
        out[i].source = try alloc.dupe(u8, c.source);
        const args_copy = try alloc.alloc([]const u8, c.args.len);
        for (c.args, 0..) |a, j| args_copy[j] = try alloc.dupe(u8, a);
        out[i].args = args_copy;
        out[i].env = dupEnvVars(alloc, c.env);
        out[i].headers = dupEnvVars(alloc, c.headers);
    }
    return out;
}

pub fn freeConfig(alloc: std.mem.Allocator, cfg: ServerConfig) void {
    alloc.free(cfg.name);
    if (cfg.command) |c| alloc.free(c);
    for (cfg.args) |a| alloc.free(a);
    alloc.free(cfg.args);
    for (cfg.env) |e| {
        alloc.free(e.key);
        alloc.free(e.value);
    }
    alloc.free(cfg.env);
    if (cfg.cwd) |c| alloc.free(c);
    if (cfg.url) |u| alloc.free(u);
    if (cfg.description) |d| alloc.free(d);
    if (cfg.exposure) |e| alloc.free(e);
    freeToolExposure(alloc, cfg.tool_exposure);
    for (cfg.headers) |h| {
        alloc.free(h.key);
        alloc.free(h.value);
    }
    alloc.free(cfg.headers);
    alloc.free(cfg.source);
}

/// Owned copy of an EnvVar list (empty list → empty slice, no alloc).
/// Duplicate an EnvVar list. Always returns a heap-allocated slice (even
/// when empty) so the caller can free it unconditionally.
fn dupEnvVars(alloc: std.mem.Allocator, src: []const EnvVar) []EnvVar {
    var out = std.array_list.Managed(EnvVar).init(alloc);
    defer out.deinit();
    for (src) |e| {
        const key = alloc.dupe(u8, e.key) catch break;
        const value = alloc.dupe(u8, e.value) catch {
            alloc.free(key);
            break;
        };
        out.append(.{ .key = key, .value = value }) catch break;
    }
    // toOwnedSlice transfers the backing array; deinit is then a no-op.
    return out.toOwnedSlice() catch return alloc.alloc(EnvVar, 0) catch return &[_]EnvVar{};
}

/// Owned copy of a ToolExposure list (see dupEnvVars for the contract).
fn dupToolExposure(alloc: std.mem.Allocator, src: []const ToolExposure) []ToolExposure {
    var out = std.array_list.Managed(ToolExposure).init(alloc);
    defer out.deinit();
    for (src) |e| {
        const pattern = alloc.dupe(u8, e.pattern) catch break;
        const exposure = alloc.dupe(u8, e.exposure) catch {
            alloc.free(pattern);
            break;
        };
        out.append(.{ .pattern = pattern, .exposure = exposure }) catch break;
    }
    return out.toOwnedSlice() catch return alloc.alloc(ToolExposure, 0) catch return &[_]ToolExposure{};
}

fn freeToolExposure(alloc: std.mem.Allocator, src: []const ToolExposure) void {
    for (src) |e| {
        alloc.free(e.pattern);
        alloc.free(e.exposure);
    }
    alloc.free(src);
}
