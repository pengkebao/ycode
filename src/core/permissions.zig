//! Native permission engine (pi-permission-system subset, ycode-native).
//!
//! pi's extension carries OpenCode-style rules over agent markdown files,
//! zellij modals and config UIs (~7k lines). ycode's version is the core
//! decision engine only: rules live in settings.json (global +
//! project `.ycode/settings.json`, project overrides — same merge as every
//! other settings key), and enforcement sits in `Session.execTool`, the
//! single path every tool call takes.
//!
//! settings.json:
//! {
//!   "permission": {
//!     "tools":  { "read": "allow", "edit": "ask", "rm": "deny", "web_*": "ask" },
//!     "bash":   { "git push*": "ask", "npm install*": "ask", "rm *": "deny", "*": "allow" },
//!     "default": "allow"
//!   }
//! }
//!
//! Semantics (pi-permission-system compat):
//!   - actions: "allow" (run silently) | "ask" (interactive approval) |
//!     "deny" (rejected with an error fed back to the model)
//!   - LAST matching rule wins (declaration order, not specificity)
//!   - bash patterns match against the whole command string; `*` matches
//!     anything (including spaces) so "git push*" style prefixes work
//!   - tool names support `*` wildcards ("mcp_*", "web_*")
//!   - unset tool → "default" action (default "allow"; yolo/--approve
//!     means every rule is skipped entirely)
//!   - "ask" needs a frontend: GUI uses the approval Gate; TUI and headless
//!     (-p) have no interactive channel, so ask degrades to allow there
//!     unless ycode is run with --strict-permissions (ask → deny).

const std = @import("std");

pub const Action = enum(u8) {
    allow = 0,
    ask = 1,
    deny = 2,

    pub fn parse(s: []const u8) ?Action {
        if (std.ascii.eqlIgnoreCase(s, "allow")) return .allow;
        if (std.ascii.eqlIgnoreCase(s, "ask")) return .ask;
        if (std.ascii.eqlIgnoreCase(s, "deny")) return .deny;
        return null;
    }

    pub fn name(self: Action) []const u8 {
        return switch (self) {
            .allow => "allow",
            .ask => "ask",
            .deny => "deny",
        };
    }
};

/// One rule: a pattern plus the action it maps to. Order matters —
/// `rules` is evaluated front to back and the LAST match wins
/// (pi-permission-system last-declared-match-wins).
pub const Rule = struct {
    pattern: []u8, // owned
    action: Action,
};

pub const Section = struct {
    rules: std.array_list.Managed(Rule),

    pub fn empty(alloc: std.mem.Allocator) Section {
        return .{ .rules = std.array_list.Managed(Rule).init(alloc) };
    }

    pub fn deinit(self: *Section, alloc: std.mem.Allocator) void {
        for (self.rules.items) |r| alloc.free(r.pattern);
        self.rules.deinit();
    }

    /// Append (copy) a rule from a parsed settings map entry.
    pub fn add(self: *Section, alloc: std.mem.Allocator, pattern: []const u8, action: Action) void {
        const pat = alloc.dupe(u8, pattern) catch return;
        self.rules.append(.{ .pattern = pat, .action = action }) catch {
            alloc.free(pat);
        };
    }
};

pub const Config = struct {
    tools: Section,
    bash: Section,
    /// Action for calls no rule matches (pi permission.default).
    default: Action = .allow,
    /// When true, ask degrades to deny (headless / TUI without an approval
    /// channel, --strict-permissions).
    strict_ask: bool = false,

    pub fn init(alloc: std.mem.Allocator) Config {
        return .{ .tools = Section.empty(alloc), .bash = Section.empty(alloc) };
    }

    pub fn deinit(self: *Config, alloc: std.mem.Allocator) void {
        self.tools.deinit(alloc);
        self.bash.deinit(alloc);
    }

    pub fn isEmpty(self: *const Config) bool {
        return self.tools.rules.items.len == 0 and self.bash.rules.items.len == 0 and self.default == .allow;
    }

    /// Resolve a tool name (bash NOT included — that goes through
    /// decideBash so the command string drives the match).
    /// No match → default action.
    pub fn decideTool(self: *const Config, tool_name: []const u8) Action {
        return decideSection(&self.tools, tool_name, self.default);
    }

    /// Resolve a bash command. Command rules take precedence over the
    /// tool-level "bash" rules: the bash section is checked first (null
    /// fallback = keep looking), then the tools section decides the bare
    /// "bash" name, then the global default.
    pub fn decideBash(self: *const Config, command: []const u8) Action {
        if (decideSectionOpt(&self.bash, command)) |a| return a;
        return decideSection(&self.tools, "bash", self.default);
    }

    /// The ask fallback for frontends without an approval channel.
    pub fn resolveAsk(self: *const Config, action: Action) Action {
        if (action == .ask and self.strict_ask) return .deny;
        return action;
    }
};

/// Last matching rule wins; falls back when nothing matched.
fn decideSection(section: *const Section, value: []const u8, fallback: Action) Action {
    return decideSectionOpt(section, value) orelse fallback;
}

fn decideSectionOpt(section: *const Section, value: []const u8) ?Action {
    var result: ?Action = null;
    for (section.rules.items) |r| {
        if (wildcardMatch(r.pattern, value)) result = r.action;
    }
    return result;
}

/// `*` matches any run of characters INCLUDING spaces and slashes —
/// permission patterns are command/name patterns, not path globs
/// ("git push*" must match "git push origin main").
pub fn wildcardMatch(pattern: []const u8, value: []const u8) bool {
    return matchRec(pattern, value);
}

fn matchRec(pat: []const u8, val: []const u8) bool {
    if (pat.len == 0) return val.len == 0;
    if (pat[0] == '*') {
        // Collapse consecutive stars.
        var rest = pat;
        while (rest.len > 0 and rest[0] == '*') rest = rest[1..];
        if (rest.len == 0) return true;
        var i: usize = 0;
        while (i <= val.len) : (i += 1) {
            if (matchRec(rest, val[i..])) return true;
        }
        return false;
    }
    if (val.len == 0) return false;
    if (pat[0] != val[0]) return false;
    return matchRec(pat[1..], val[1..]);
}

// ---- settings.json parsing -------------------------------------------------

/// Parse the "permission" object from an already-parsed settings root.
/// Called from Config.applySettingsValue for BOTH global and project
/// settings; the project file's rules are APPENDED (later rules win, which
/// is exactly the last-match-wins semantics — a project file overrides the
/// global one by shadowing it).
pub fn parseSettings(alloc: std.mem.Allocator, root: std.json.ObjectMap, out: *Config) void {
    const pv = root.get("permission") orelse return;
    if (pv != .object) return;
    const obj = pv.object;

    if (obj.get("tools")) |tv| {
        if (tv == .object) {
            var it = tv.object.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != .string) continue;
                if (Action.parse(e.value_ptr.string)) |a| out.tools.add(alloc, e.key_ptr.*, a);
            }
        }
    }
    if (obj.get("bash")) |bv| {
        if (bv == .object) {
            var it = bv.object.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != .string) continue;
                if (Action.parse(e.value_ptr.string)) |a| out.bash.add(alloc, e.key_ptr.*, a);
            }
        }
    }
    if (obj.get("default")) |dv| {
        if (dv == .string) {
            if (Action.parse(dv.string)) |a| out.default = a;
        }
    }
}

// ---- tests -----------------------------------------------------------------

test "wildcardMatch: prefix stars, bare star, exact" {
    try std.testing.expect(wildcardMatch("git push*", "git push origin main"));
    try std.testing.expect(wildcardMatch("git push*", "git push"));
    try std.testing.expect(!wildcardMatch("git push*", "git pull origin main"));
    try std.testing.expect(wildcardMatch("*", "anything at all"));
    try std.testing.expect(wildcardMatch("rm *", "rm -rf /tmp/x"));
    try std.testing.expect(wildcardMatch("exact", "exact"));
    try std.testing.expect(!wildcardMatch("exact", "exact "));
    try std.testing.expect(wildcardMatch("mcp_*", "mcp_playwright"));
    try std.testing.expect(!wildcardMatch("mcp_*", "web_search"));
    try std.testing.expect(wildcardMatch("*install*", "sudo npm install left-pad"));
}

test "decideTool: last match wins, wildcard names, default fallback" {
    const alloc = std.testing.allocator;
    var cfg = Config.init(alloc);
    defer cfg.deinit(alloc);

    // pi semantics: broad rules FIRST, specific overrides LATER
    // (last-declared-match-wins).
    cfg.tools.add(alloc, "*", .deny);
    cfg.tools.add(alloc, "read", .allow);
    cfg.tools.add(alloc, "web_*", .ask);

    try std.testing.expectEqual(Action.allow, cfg.decideTool("read")); // specific beats "*"
    try std.testing.expectEqual(Action.deny, cfg.decideTool("write")); // "*" fallback
    try std.testing.expectEqual(Action.ask, cfg.decideTool("web_search")); // web_* beats "*"
    try std.testing.expectEqual(Action.deny, cfg.decideTool("rm"));
    // Empty config → default allow.
    var empty_cfg = Config.init(alloc);
    defer empty_cfg.deinit(alloc);
    try std.testing.expectEqual(Action.allow, empty_cfg.decideTool("write"));
}

test "decideBash: bash section wins over tools section" {
    const alloc = std.testing.allocator;
    var cfg = Config.init(alloc);
    defer cfg.deinit(alloc);

    cfg.tools.add(alloc, "bash", .deny);
    cfg.bash.add(alloc, "*", .ask);
    cfg.bash.add(alloc, "git status*", .allow); // specific beats "*"

    try std.testing.expectEqual(Action.allow, cfg.decideBash("git status --short"));
    try std.testing.expectEqual(Action.ask, cfg.decideBash("ls -la")); // bash "*"
    // tools.bash=deny never reached: bash "*" already matched with ask.
}

test "parseSettings: full object + defaults" {
    const alloc = std.testing.allocator;
    const json =
        \\{"permission":{
        \\  "tools":{"read":"allow","edit":"ask","rm":"deny","mcp_*":"ask"},
        \\  "bash":{"git push*":"ask","*":"allow"},
        \\  "default":"deny"
        \\}}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    var cfg = Config.init(alloc);
    defer cfg.deinit(alloc);
    parseSettings(alloc, parsed.value.object, &cfg);

    try std.testing.expectEqual(Action.allow, cfg.decideTool("read"));
    try std.testing.expectEqual(Action.ask, cfg.decideTool("edit"));
    try std.testing.expectEqual(Action.deny, cfg.decideTool("rm"));
    try std.testing.expectEqual(Action.ask, cfg.decideTool("mcp_playwright"));
    // No tools rule for "bash" name → default deny (but bash section has "*").
    try std.testing.expectEqual(Action.allow, cfg.decideBash("echo hi")); // "*"
    try std.testing.expectEqual(Action.allow, cfg.decideBash("git push --force")); // also "*" (last)
    // default: "deny" applies to tools with no match.
    try std.testing.expectEqual(Action.deny, cfg.decideTool("totally_unknown"));
}

test "strict_ask: ask degrades to deny" {
    const alloc = std.testing.allocator;
    var cfg = Config.init(alloc);
    defer cfg.deinit(alloc);
    cfg.tools.add(alloc, "edit", .ask);
    cfg.strict_ask = true;
    try std.testing.expectEqual(Action.deny, cfg.resolveAsk(cfg.decideTool("edit")));
    cfg.strict_ask = false;
    try std.testing.expectEqual(Action.ask, cfg.resolveAsk(cfg.decideTool("edit")));
}

test "project settings append: later rules shadow global" {
    const alloc = std.testing.allocator;
    const global_json = "{\"permission\":{\"tools\":{\"edit\":\"deny\"}}}";
    const project_json = "{\"permission\":{\"tools\":{\"edit\":\"allow\"}}}";

    const pg = try std.json.parseFromSlice(std.json.Value, alloc, global_json, .{});
    defer pg.deinit();
    var cfg = Config.init(alloc);
    defer cfg.deinit(alloc);
    parseSettings(alloc, pg.value.object, &cfg);
    try std.testing.expectEqual(Action.deny, cfg.decideTool("edit"));

    const pp = try std.json.parseFromSlice(std.json.Value, alloc, project_json, .{});
    defer pp.deinit();
    parseSettings(alloc, pp.value.object, &cfg);
    // Both rules exist; the LAST (project) one wins.
    try std.testing.expectEqual(Action.allow, cfg.decideTool("edit"));
}
