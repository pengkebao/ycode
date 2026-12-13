//! System prompt construction (Phase D1 + D2), aligned with pi's
//! `core/system-prompt.js` + `core/resource-loader.js`.
//!
//! The prompt is built from ordered, independently replaceable sections:
//!   preamble  (raw, unwrapped)
//!   tools     <tools>…</tools>
//!   rules     <rules>…</rules>
//!   addendum  <addendum>…</addendum>          (only if append_system_prompt set)
//!   project_context <project_context>…</project_context>  (only if context files found)
//!   model     <model>…</model>                (pi 1.9.1: names the model the prompt is sent to)
//!   cwd       <cwd>…</cwd>
//!
//! Context files (AGENTS.override.md / AGENTS.md / CLAUDE.md) are discovered in
//! the agent dir (global) and the cwd ancestor chain (root → cwd).

const std = @import("std");

pub const PREAMBLE =
    \\You are a coding assistant running inside pi, a coding agent harness. Help users inspect files, run commands, and modify code.
;

/// One discovered context file (AGENTS.md / CLAUDE.md / …).
pub const ContextFile = struct {
    path: []const u8, // owned
    content: []const u8, // owned
};

/// A tool name + one-line snippet for the <tools> section.
pub const ToolSnippet = struct {
    name: []const u8,
    snippet: []const u8,
};

pub const Options = struct {
    cwd: []const u8,
    tools: []const ToolSnippet,
    append_system_prompt: []const u8 = "",
    /// Full override: replaces preamble + tools + rules (pi's `customPrompt`).
    custom_prompt: ?[]const u8 = null,
    context_files: []const ContextFile = &.{},
    /// Pre-formatted `<available_skills>` block (skills.formatForPrompt), or
    /// null when there are no visible skills. Rendered as a `<skills>` section.
    skills_block: ?[]const u8 = null,
    /// pi 1.9.1: the model the prompt is sent to. Rendered as the `<model>`
    /// section ("Some models (Qwen4) reason far less on agent turns when the
    /// prompt does not name them"). null omits the section.
    model: ?ModelRef = null,
    /// The `<codemode>` section content (buildCodemodeBlock), or null when
    /// codemode is not active. Rendered after tools/rules, before skills.
    codemode_block: ?[]const u8 = null,
};

/// The model identity for the `<model>` section (pi renderModel).
pub const ModelRef = struct {
    name: []const u8,
    id: []const u8,
    provider: []const u8,
};

/// pi renderModel: `You are powered by the model <name> (id: <id>, provider: <p>).`
/// — or `(provider: <p>)` when name == id. Caller frees.
pub fn renderModel(alloc: std.mem.Allocator, m: ModelRef) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    try out.appendSlice("You are powered by the model ");
    try out.appendSlice(m.name);
    if (std.mem.eql(u8, m.name, m.id)) {
        try out.appendSlice(" (provider: ");
        try out.appendSlice(m.provider);
    } else {
        try out.appendSlice(" (id: ");
        try out.appendSlice(m.id);
        try out.appendSlice(", provider: ");
        try out.appendSlice(m.provider);
    }
    try out.appendSlice(").");
    return out.toOwnedSlice() catch error.OutOfMemory;
}

const CONTEXT_CANDIDATES = [_][]const u8{ "AGENTS.override.md", "AGENTS.md", "CLAUDE.md" };

/// Build the rendered system prompt text. Returns an owned slice (caller frees).
pub fn buildSystemPrompt(alloc: std.mem.Allocator, opts: Options) ![]u8 {
    // Collect the wrapped sections (in order). Section content pointers must stay
    // valid until `out` is rendered, so owned section strings are freed by a defer
    // at function end (after rendering).
    var sections = std.array_list.Managed(Section).init(alloc);
    defer sections.deinit();

    var tools_str: ?[]u8 = null;
    var rules_str: ?[]u8 = null;
    var pc_str: ?[]u8 = null;
    var model_str: ?[]u8 = null;
    defer {
        if (tools_str) |s| alloc.free(s);
        if (rules_str) |s| alloc.free(s);
        if (pc_str) |s| alloc.free(s);
        if (model_str) |s| alloc.free(s);
    }

    var preamble: []const u8 = PREAMBLE;
    if (opts.custom_prompt) |cp| {
        preamble = cp;
        // custom prompt replaces tools + rules (pi behavior).
    } else {
        tools_str = try buildToolsSection(alloc, opts.tools);
        rules_str = try buildRulesSection(alloc, opts.tools);
        try sections.append(.{ .name = "tools", .content = tools_str.? });
        try sections.append(.{ .name = "rules", .content = rules_str.? });
    }

    if (opts.codemode_block) |cb| {
        try sections.append(.{ .name = "codemode", .content = cb });
    }

    if (opts.skills_block) |sb| {
        try sections.append(.{ .name = "skills", .content = sb });
    }

    if (opts.append_system_prompt.len > 0) {
        try sections.append(.{ .name = "addendum", .content = opts.append_system_prompt });
    }

    if (opts.context_files.len > 0) {
        pc_str = try buildProjectContext(alloc, opts.context_files);
        try sections.append(.{ .name = "project_context", .content = pc_str.? });
    }

    if (opts.model) |m| {
        model_str = try renderModel(alloc, m);
        try sections.append(.{ .name = "model", .content = model_str.? });
    }

    try sections.append(.{ .name = "cwd", .content = opts.cwd });

    // Render: preamble, then each section wrapped in <name>…</name>, joined by blank lines.
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    try out.appendSlice(preamble);
    for (sections.items) |s| {
        try out.appendSlice("\n\n<");
        try out.appendSlice(s.name);
        try out.appendSlice(">\n");
        try out.appendSlice(s.content);
        try out.appendSlice("\n</");
        try out.appendSlice(s.name);
        try out.appendSlice(">");
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

const Section = struct {
    name: []const u8,
    content: []const u8,
};

/// Build the full sectioned system prompt from pre-extracted tool snippets,
/// the cwd ancestor context files, and an optional skills block. Shared by
/// startup (main.zig) and `/reload` (tui.zig). Returns an owned slice
/// (caller frees).
pub fn buildFromSnippets(
    alloc: std.mem.Allocator,
    io: std.Io,
    tool_snippets: []const ToolSnippet,
    cwd: []const u8,
    agent_dir: []const u8,
    append_system_prompt: ?[]const u8,
    system_prompt_override: ?[]const u8,
    skills_block: ?[]const u8,
    model: ?ModelRef,
    codemode_block: ?[]const u8,
) ![]u8 {
    const ctx_files = try loadProjectContextFiles(alloc, io, cwd, agent_dir);
    defer {
        for (ctx_files) |cf| {
            alloc.free(cf.path);
            alloc.free(cf.content);
        }
        alloc.free(ctx_files);
    }
    return try buildSystemPrompt(alloc, .{
        .cwd = cwd,
        .tools = tool_snippets,
        .append_system_prompt = append_system_prompt orelse "",
        .custom_prompt = system_prompt_override,
        .context_files = ctx_files,
        .skills_block = skills_block,
        .model = model,
        .codemode_block = codemode_block,
    });
}

/// buildFromSnippets with project context files disabled (pi --no-context-files).
pub fn buildFromSnippetsNoContext(
    alloc: std.mem.Allocator,
    tool_snippets: []const ToolSnippet,
    cwd: []const u8,
    append_system_prompt: ?[]const u8,
    system_prompt_override: ?[]const u8,
    skills_block: ?[]const u8,
    model: ?ModelRef,
    codemode_block: ?[]const u8,
) ![]u8 {
    return try buildSystemPrompt(alloc, .{
        .cwd = cwd,
        .tools = tool_snippets,
        .append_system_prompt = append_system_prompt orelse "",
        .custom_prompt = system_prompt_override,
        .context_files = &.{},
        .skills_block = skills_block,
        .model = model,
        .codemode_block = codemode_block,
    });
}

/// Build the `<codemode>` section content (pi codemodeSection): the script
/// environment plus the tools a script may call. Returns null when `tools`
/// does not include an active "codemode" entry. Caller frees.
/// `has_models` adds a sentence about the `models.*` API (classifier + image
/// models); it is only present in the sandbox when the session registered
/// special models, so it must not be advertised otherwise.
pub fn buildCodemodeBlock(alloc: std.mem.Allocator, tools: []const ToolSnippet, has_models: bool) !?[]u8 {
    var has_codemode = false;
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, "codemode")) has_codemode = true;
    }
    if (!has_codemode) return null;
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    try out.appendSlice("Run JavaScript in a sandbox: the input is the raw body of an async function. Tools are `await tools.<name>(args)`; only what you `return` or `text()` comes back to the model, so filter, join and count inside the script. Also: `console.log()`, `exit()`, `store(key, value)`/`load(key)` across calls, and `await api(...names)` for tool discovery (api() lists every tool; names match case/punctuation-insensitively, so `tools.ECHO` works). ");
    if (has_models) {
        try out.appendSlice("`models` exposes classifier/image models: `models.getAvailableOfType(type, provider?)`, `models.getModelOfType(type, provider, id)`, `models.classify({provider,id}, {state, questions})`, and `models.generateImages({provider,id}, {input}, options?)` (type is \"classifier\" or \"image\"). ");
    }
    try out.appendSlice("Tools scripts can call:");
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, "codemode")) continue;
        try out.appendSlice("\n- ");
        try out.appendSlice(t.name);
        try out.appendSlice(": ");
        try out.appendSlice(t.snippet);
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn buildToolsSection(alloc: std.mem.Allocator, tools: []const ToolSnippet) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    if (tools.len == 0) {
        try out.appendSlice("(none)");
    } else {
        for (tools, 0..) |t, i| {
            if (i > 0) try out.append('\n');
            try out.appendSlice("- ");
            try out.appendSlice(t.name);
            try out.appendSlice(": ");
            try out.appendSlice(t.snippet);
        }
        try out.appendSlice("\n\nAdditional tools may be available.");
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn buildRulesSection(alloc: std.mem.Allocator, tools: []const ToolSnippet) ![]u8 {
    var rules = std.array_list.Managed([]const u8).init(alloc);
    defer rules.deinit();
    var seen = try std.StringArrayHashMapUnmanaged(void).init(alloc, &[_][]const u8{}, &[_]void{});
    defer seen.deinit(alloc);

    const hasBash = hasTool(tools, "bash");
    const hasGrep = hasTool(tools, "grep");
    const hasFind = hasTool(tools, "find");
    const hasLs = hasTool(tools, "ls");
    if (hasBash and !hasGrep and !hasFind and !hasLs) {
        addRuleUnique(alloc, &seen, &rules, "Use bash for file operations like ls, rg, find");
    }
    addRuleUnique(alloc, &seen, &rules, "Be concise in your responses");
    addRuleUnique(alloc, &seen, &rules, "Show file paths clearly when working with files");

    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    for (rules.items, 0..) |r, i| {
        if (i > 0) try out.append('\n');
        try out.appendSlice("- ");
        try out.appendSlice(r);
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn addRuleUnique(
    alloc: std.mem.Allocator,
    seen: *std.StringArrayHashMapUnmanaged(void),
    rules: *std.array_list.Managed([]const u8),
    r: []const u8,
) void {
    const trimmed = std.mem.trim(u8, r, " \t\n");
    if (trimmed.len == 0 or seen.contains(trimmed)) return;
    seen.put(alloc, trimmed, {}) catch return;
    rules.append(trimmed) catch return;
}

fn hasTool(tools: []const ToolSnippet, name: []const u8) bool {
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, name)) return true;
    }
    return false;
}

fn buildProjectContext(alloc: std.mem.Allocator, files: []const ContextFile) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    try out.appendSlice("Project-specific instructions and guidelines:");
    for (files) |f| {
        try out.appendSlice("\n\n<project_instructions path=\"");
        try out.appendSlice(f.path);
        try out.appendSlice("\">\n");
        try out.appendSlice(f.content);
        try out.appendSlice("\n</project_instructions>");
    }
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Discover context files: global (agent dir) first, then cwd ancestor chain
/// (root → cwd). Returns an owned slice; each ContextFile's path and content are owned.
pub fn loadProjectContextFiles(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, agent_dir: []const u8) ![]ContextFile {
    var result = std.array_list.Managed(ContextFile).init(alloc);
    errdefer result.deinit();
    var seen = try std.StringArrayHashMapUnmanaged(void).init(alloc, &[_][]const u8{}, &[_]void{});
    defer seen.deinit(alloc);

    var buf: [1 << 18]u8 = undefined; // 256 KiB, plenty for AGENTS.md

    // 1. Global context file from the agent dir.
    if (try loadContextFileFromDir(alloc, io, agent_dir, &buf)) |cf| {
        try result.append(cf);
        try seen.put(alloc, cf.path, {});
    }

    // 2. Ancestor chain from cwd up to root (collect cwd → root, then reverse).
    var ancestors = std.array_list.Managed(ContextFile).init(alloc);
    defer ancestors.deinit();

    // Build the list of ancestor dir paths (cwd → root) as owned strings.
    var dirs = std.array_list.Managed([]u8).init(alloc);
    defer {
        for (dirs.items) |d| alloc.free(d);
        dirs.deinit();
    }
    var cur = try alloc.dupe(u8, cwd);
    while (true) {
        try dirs.append(cur); // dirs now owns `cur`
        const parent = std.fs.path.dirname(cur) orelse break; // sub-slice of cur
        const fixed = std.mem.eql(u8, parent, cur); // reached "/"
        const parent_owned = try alloc.dupe(u8, parent);
        if (fixed) {
            alloc.free(parent_owned); // don't need the duplicate
            break;
        }
        cur = parent_owned; // the previous `cur` is owned by `dirs`
    }

    for (dirs.items) |dir| {
        if (try loadContextFileFromDir(alloc, io, dir, &buf)) |cf| {
            if (!seen.contains(cf.path)) {
                try seen.put(alloc, cf.path, {});
                try ancestors.append(cf);
            }
        }
    }

    // Reverse ancestors → root → cwd order.
    var i: usize = 0;
    var j: usize = ancestors.items.len;
    if (j > 0) j -= 1;
    while (i < j) : ({ i += 1; j -= 1; }) {
        const tmp = ancestors.items[i];
        ancestors.items[i] = ancestors.items[j];
        ancestors.items[j] = tmp;
    }
    for (ancestors.items) |cf| try result.append(cf);

    return result.toOwnedSlice() catch error.OutOfMemory;
}

/// Try to load the first existing context file in `dir`. Returns null if none.
fn loadContextFileFromDir(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, buf: []u8) !?ContextFile {
    for (CONTEXT_CANDIDATES) |name| {
        const path = std.fs.path.join(alloc, &.{ dir, name }) catch continue;
        const data = std.Io.Dir.cwd().readFile(io, path, buf) catch {
            alloc.free(path);
            continue;
        };
        // Strip a leading UTF-8 BOM.
        const content = if (data.len > 3 and data[0] == 0xEF and data[1] == 0xBB and data[2] == 0xBF) data[3..] else data;
        const path_owned = try alloc.dupe(u8, path);
        alloc.free(path);
        const content_owned = try alloc.dupe(u8, content);
        return .{ .path = path_owned, .content = content_owned };
    }
    return null;
}

test "buildFromSnippetsNoContext skips context files (pi --no-context-files)" {
    const alloc = std.testing.allocator;
    const sp = try buildFromSnippetsNoContext(alloc, &.{}, "/tmp/proj", null, null, null, null, null);
    defer alloc.free(sp);
    try std.testing.expect(std.mem.indexOf(u8, sp, "You are a coding assistant") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp, "<cwd>\n/tmp/proj\n</cwd>") != null);
    // No project context section without context files.
    try std.testing.expect(std.mem.indexOf(u8, sp, "<project_context>") == null);
}

test "buildSystemPrompt model section (pi 1.9.1 renderModel)" {
    const alloc = std.testing.allocator;
    // name != id → "(id: …, provider: …)"
    var opts = Options{
        .cwd = "/tmp/proj",
        .tools = &.{},
        .model = .{ .name = "GLM 5.3", .id = "glm-5.3", .provider = "zai" },
    };
    var sp = try buildSystemPrompt(alloc, opts);
    try std.testing.expect(std.mem.indexOf(u8, sp, "<model>\nYou are powered by the model GLM 5.3 (id: glm-5.3, provider: zai).\n</model>") != null);
    alloc.free(sp);
    // name == id → "(provider: …)" only
    opts.model = .{ .name = "glm-5.3", .id = "glm-5.3", .provider = "zai" };
    sp = try buildSystemPrompt(alloc, opts);
    defer alloc.free(sp);
    try std.testing.expect(std.mem.indexOf(u8, sp, "You are powered by the model glm-5.3 (provider: zai).") != null);
    // The section sits between project_context (absent here) and cwd.
    try std.testing.expect(std.mem.indexOf(u8, sp, "</model>\n\n<cwd>") != null);
}

test "buildCodemodeBlock lists tools, omitted when inactive" {
    const alloc = std.testing.allocator;
    const tools = [_]ToolSnippet{
        .{ .name = "read", .snippet = "Read a file" },
        .{ .name = "codemode", .snippet = "Run JS" },
        .{ .name = "bash", .snippet = "Run a command" },
    };
    // codemode active -> block with the other tools listed, codemode itself excluded.
    if (try buildCodemodeBlock(alloc, &tools, false)) |blk| {
        defer alloc.free(blk);
        try std.testing.expect(std.mem.indexOf(u8, blk, "Tools scripts can call:") != null);
        try std.testing.expect(std.mem.indexOf(u8, blk, "- read: Read a file") != null);
        try std.testing.expect(std.mem.indexOf(u8, blk, "- bash: Run a command") != null);
        try std.testing.expect(std.mem.indexOf(u8, blk, "codemode") == null);
    } else {
        @panic("expected a block");
    }
    // codemode not in the active set -> null.
    const no_cm = [_]ToolSnippet{.{ .name = "read", .snippet = "Read a file" }};
    try std.testing.expect(try buildCodemodeBlock(alloc, &no_cm, false) == null);
    // The block renders as a <codemode> section between rules and skills.
    const opts = Options{
        .cwd = "/tmp/proj",
        .tools = &tools,
        .codemode_block = "CM-BODY",
    };
    const sp = try buildSystemPrompt(alloc, opts);
    defer alloc.free(sp);
    try std.testing.expect(std.mem.indexOf(u8, sp, "</rules>\n\n<codemode>\nCM-BODY\n</codemode>") != null);
}

test "buildSystemPrompt basic" {
    const alloc = std.testing.allocator;
    const opts = Options{
        .cwd = "/tmp/proj",
        .tools = &.{
            .{ .name = "read", .snippet = "Read a file" },
            .{ .name = "bash", .snippet = "Run a command" },
        },
    };
    const sp = try buildSystemPrompt(alloc, opts);
    defer alloc.free(sp);
    try std.testing.expect(std.mem.indexOf(u8, sp, "You are a coding assistant") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp, "<tools>") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp, "- read: Read a file") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp, "<rules>") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp, "<cwd>\n/tmp/proj\n</cwd>") != null);
    // bash present but no grep/find/ls → bash rule added
    try std.testing.expect(std.mem.indexOf(u8, sp, "Use bash for file operations") != null);
}

test "buildSystemPrompt with context files + append" {
    const alloc = std.testing.allocator;
    const cf_path = try alloc.dupe(u8, "/x/AGENTS.md");
    const cf_content = try alloc.dupe(u8, "Always run tests.");
    const files = [_]ContextFile{.{ .path = cf_path, .content = cf_content }};
    const opts = Options{
        .cwd = "/x",
        .tools = &.{.{ .name = "grep", .snippet = "Search" }},
        .append_system_prompt = "Extra rule here.",
        .context_files = &files,
    };
    const sp = try buildSystemPrompt(alloc, opts);
    defer alloc.free(sp);
    try std.testing.expect(std.mem.indexOf(u8, sp, "<project_context>") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp, "Always run tests.") != null);
    try std.testing.expect(std.mem.indexOf(u8, sp, "<addendum>\nExtra rule here.\n</addendum>") != null);
    // grep present → no bash rule
    try std.testing.expect(std.mem.indexOf(u8, sp, "Use bash for file operations") == null);
    alloc.free(cf_path);
    alloc.free(cf_content);
}
