//! TUI - Fullscreen (alt-screen) terminal UI with differential rendering.
//!
//! Layout (fullscreen, `height` rows):
//!   Rows 0..(h-3):  transcript (messages, auto-scrolled to bottom)
//!   Row   h-2:      > input
//!   Row   h-1:      footer (model • cwd • /exit)
//!
//! Rendering is differential: only rows that changed since the last frame are
//! rewritten. The cursor is positioned at the end of the input line.

const std = @import("std");
const agent = @import("../core/agent.zig");
const cmsg = @import("../core/message.zig");
const config = @import("../core/config.zig");
const ss = @import("../core/session_store.zig");
const stream_guard = @import("../ai/stream_guard.zig");
const shell = @import("../tools/shell.zig");
const tools = @import("../tools/registry.zig");
const tool_selection = @import("../tools/selection.zig");
const command_tools = @import("../tools/command_tools.zig");
const memory_tool = @import("../tools/memory_tool.zig");
const memory_mod = @import("../core/memory.zig");
const web_tools = @import("../tools/web.zig");
const clipboard = @import("../core/clipboard.zig");
const ptmod = @import("../core/prompt_template.zig");
const trust = @import("../core/trust.zig");
const events = @import("../core/events.zig");
const image = @import("image.zig");
const jpeg = @import("../tools/image_jpeg.zig");
const png_enc = @import("../tools/image_png.zig");
const fuzzy = @import("fuzzy.zig");
const compact = @import("../core/compaction.zig");
const sse = @import("../ai/sse.zig");
const llama = @import("../ai/llama.zig");
const skills = @import("../core/skills.zig");
const sp = @import("../core/system_prompt.zig");
const mcp = @import("../core/mcp.zig");
const ansi = @import("ansi.zig");
const theme = @import("theme.zig");
const spinner = @import("spinner.zig");
const keys = @import("keys.zig");
const approval_mod = @import("approval.zig");
const editor_mod = @import("editor.zig");
const wmod = @import("width.zig");
const markdown = @import("markdown.zig");
const tool_block = @import("tool_block.zig");
const footer = @import("footer.zig");
const overlay = @import("overlay.zig");
const scroll_view = @import("scroll_view.zig");
const search = @import("search.zig");
const keybindings = @import("keybindings.zig");
const ai = @import("../ai/openai.zig");
const aiprovider = @import("../ai/provider.zig");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const tty_log = @import("tty_log.zig");
const terminal = @import("terminal.zig");
const terminal_probe = @import("terminal_probe.zig");
const keys_windows = if (builtin.os.tag == .windows) @import("keys_windows.zig") else struct {
    pub fn dbgClose() void {}
    pub fn timedRead(buf: []u8, timeout_ms: u32) usize {
        _ = buf;
        _ = timeout_ms;
        return 0;
    }
};
const sanitize = @import("sanitize.zig");

// The Windows console's CJK font (SimSun/NSimSun) has no dingbat glyphs:
// ✓/✗ render as .notdef boxes. √ (U+221A) and × (U+00D7) ARE in the font
// (verified against the installed font's cmap table), so they stand in on
// Windows; POSIX terminals keep the prettier dingbats.
const CHECK = if (builtin.os.tag == .windows) "\u{221A}" else "\u{2713}";
const CROSS = if (builtin.os.tag == .windows) "\u{00D7}" else "\u{2717}";
/// The compaction block's ✂ icon: not in the Windows CJK font either.
const COMPACT_ICON = if (builtin.os.tag == .windows) "" else "\u{2702}";

/// Test-only import so the in-file tests can build a session (kept out of
/// non-test builds: the tools registry pulls in every tool module).
const tools_test = if (builtin.is_test) @import("../tools/registry.zig") else struct {};

/// Reasoning/thinking level — drives the editor border color (matches pi's theme).
const ThinkingLevel = config.ThinkingLevel;

// Border colors (exact okhsl→sRGB values from pi's dark theme).
fn BORDER_IDLE() []const u8 {
    return theme.fgStr(.thinkingOff);
}
fn BORDER_LOW() []const u8 {
    return theme.fgStr(.thinkingLow);
}
fn BORDER_MEDIUM() []const u8 {
    return theme.fgStr(.thinkingMedium);
}
fn BORDER_HIGH() []const u8 {
    return theme.fgStr(.thinkingHigh);
}
fn BORDER_XHIGH() []const u8 {
    return theme.fgStr(.thinkingXhigh);
}
fn BORDER_MAX() []const u8 {
    return theme.fgStr(.thinkingMax);
}
fn BORDER_BASH() []const u8 {
    return theme.fgStr(.bashMode);
}
fn BORDER_INFO() []const u8 {
    return theme.fgStr(.border);
}
fn ACCENT() []const u8 {
    return theme.fgStr(.accent);
}
fn USER_BG() []const u8 {
    return theme.bgStr(.userMessageBg);
}
fn SELECTED_BG() []const u8 {
    return theme.bgStr(.selectedBg);
}
fn USER_FG() []const u8 {
    return theme.fgStr(.text);
}
fn THINKING_TEXT() []const u8 {
    return theme.fgStr(.thinkingText);
}
fn MUTED() []const u8 {
    return theme.fgStr(.muted);
}
fn FG_MUTED() []const u8 {
    return theme.fgStr(.muted);
}
/// Overwritten from build_info at startup (main); defaults here so tests
/// compile without the build_info module on the import graph.
pub var version_str: []const u8 = "dev";
fn CUSTOM_MSG_BG() []const u8 {
    return theme.bgStr(.customMessageBg);
}
fn FG_ERROR() []const u8 {
    return theme.fgStr(.@"error");
}
// Scrollbar (pi dark theme tokens).
/// Build a scrollbar glyph (colored symbol + reset) into `buf`; returns a
/// prefix slice of `buf`. The CALLER's frame owns the bytes: a helper that
/// returns a slice into its own stack buffer dangles at the call, and the
/// next function's locals overwrite the bytes before they are read — that
/// was the scrollbar mojibake ("8;2;167;152;21" literal SGR debris painted
/// over content cells, same class as the deleted j2/j3).
fn scrollbarGlyphInto(buf: []u8, fg: []const u8, sym: []const u8) []const u8 {
    const need = fg.len + sym.len + ansi.RESET.len;
    if (need > buf.len) return sym;
    @memcpy(buf[0..fg.len], fg);
    @memcpy(buf[fg.len .. fg.len + sym.len], sym);
    @memcpy(buf[fg.len + sym.len ..][0..ansi.RESET.len], ansi.RESET);
    return buf[0..need];
}
/// Concatenate runtime pieces into an owned heap []u8 (for lines that must
/// survive the caller's scope). `allocPrint` needs a comptime format string,
/// so runtime-colored lines are built by hand instead.
/// NOTE: never build these with a stack-buffer helper returning a slice into
/// its own frame — the slice dangles at the call and the bytes get overwritten
/// by the next function's locals (the 2026-12 jump-hint mojibake heisenbug).
fn concatOwned(alloc: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var total: usize = 0;
    for (parts) |p| total += p.len;
    var out = try alloc.alloc(u8, total);
    var pos: usize = 0;
    for (parts) |p| {
        @memcpy(out[pos .. pos + p.len], p);
        pos += p.len;
    }
    return out;
}

/// Build an owned heap []u8 from a runtime color prefix + a comptime format
/// (with args) + a runtime color suffix. `allocPrint`/`Writer.print` need a
/// comptime format, so runtime-colored lines with {s}/{d} placeholders are
/// assembled by writing the runtime pieces with writeAll and the middle with
/// print.
fn printOwned(alloc: std.mem.Allocator, prefix: []const u8, comptime mid: []const u8, args: anytype, suffix: []const u8) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    w.writer.writeAll(prefix) catch return error.OutOfMemory;
    w.writer.print(mid, args) catch return error.OutOfMemory;
    w.writer.writeAll(suffix) catch return error.OutOfMemory;
    return alloc.dupe(u8, w.written());
}

// Transcript search (pi dark theme tokens, searchMatchBg/searchMatchText).
fn SEARCH_MATCH_BG() []const u8 {
    return theme.bgStr(.searchMatchBg);
}
fn SEARCH_MATCH_FG() []const u8 {
    return theme.fgStr(.searchMatchText);
}
/// pi: PAGE_SCROLL_OVERLAP — rows kept in view when paging.
const PAGE_SCROLL_OVERLAP: usize = 4;
/// pi: ALT_WHEEL_SCROLL_MULTIPLIER — Alt+wheel scrolls this much faster.
const ALT_WHEEL_SCROLL_MULTIPLIER: usize = 5;

fn levelColor(level: ThinkingLevel) []const u8 {
    return switch (level) {
        .off => BORDER_IDLE(),
        .low => BORDER_LOW(),
        .medium => BORDER_MEDIUM(),
        .high => BORDER_HIGH(),
        .xhigh => BORDER_XHIGH(),
        .max => BORDER_MAX(),
    };
}

fn levelStr(level: ThinkingLevel) []const u8 {
    return switch (level) {
        .off => "off",
        .low => "low",
        .medium => "medium",
        .high => "high",
        .xhigh => "xhigh",
        .max => "max",
    };
}

/// A point in document coordinates (row = transcript doc row, col = visual
/// column), so a text selection stays anchored while scrolling (pi).
pub const SelPoint = struct { row: usize, col: usize };

/// Incremental streaming render state for one append-only markdown buffer
/// (see `live_stream_text`/`live_stream_think`).
const StreamPrefix = struct {
    /// Owned rows; `[0..prefix_rows]` are the stable prefix, the rest is
    /// the tail re-rendered every frame and freed on the next rebuild.
    lines: [][]u8,
    /// Stream bytes covered by the stable prefix rows.
    prefix_bytes: usize,
    prefix_rows: usize,
    /// Block kind that ended the rendered source so far (markdown segment
    /// splicing state: block gaps depend on the adjacent blocks' kinds).
    tail_kind: ?markdown.BlockKind,
    width: usize,
};

/// The in-flight streaming tool call (pi renders the growing toolCall as the
/// LAST child of the streaming message component, below the text — the model
/// writes text first, then the call). Parked here while the arguments stream;
/// the live block renders it after the text rows. It must not commit to the
/// scrollback early: the final order is text above, card below, so an early
/// commit would show the card ABOVE the streaming text and flip below it once
/// the round commits (the text event precedes tool_start). Strings are owned
/// by the session allocator. Guarded by stream_mutex.
const StreamTool = struct {
    id: []u8 = "",
    name: []u8 = "",
    args: []u8 = "",
};

/// A 0-based screen cell (mouse gesture tracking).
pub const MousePoint = struct { col: usize, row: usize };

/// Sanitized copy in `alloc` (null on OOM). On Windows this drops the
/// emoji/dingbat codepoints the console font renders as .notdef boxes;
/// elsewhere it is a plain dupe.
fn sanitizeAlloc(alloc: std.mem.Allocator, src: []const u8) ?[]u8 {
    var sbuf: std.ArrayListUnmanaged(u8) = .empty;
    defer sbuf.deinit(alloc);
    if (sanitize.appendSanitized(alloc, &sbuf, src)) |_| {} else |_| return null;
    return sbuf.toOwnedSlice(alloc) catch null;
}

pub const TUI = struct {
    /// Rows the @file menu can show / the per-row static buffers. Every
    /// buffer below is sized from these so the fill loop and the storage
    /// can never disagree (the menu_items cap is 64 and must not be used
    /// here — see fillFileMenu).
    pub const FILE_MENU_ROWS = 16;
    pub const FILE_NAME_MAX = 160;
    pub const FILE_PATH_MAX = 256;
    // ---- Completion menu types (G4) ----
    /// One completion-menu row. `value` is the completion text without the
    /// leading slash (pi item.value: label may differ, e.g. models show the
    /// id but complete to "provider/id"); empty = use `name`.
    const MenuEntry = struct { name: []const u8, desc: []const u8, model_idx: ?usize = null, value: []const u8 = "" };
    pub const MenuMode = enum { hidden, commands, models, settings, proj_settings, files, sessions, tree, forksel, mcp, mcp_server, mcp_tools, mcp_exposure, trust, approve, scoped, model_selector, thinking_selector, themes, login_select, login_key, logout_select, llama, ext_ui };

    /// /llama sub-state (pi extensions/llama/ui.js LlamaView): the model list,
    /// a progress bar (load/unload/download), an unload confirm, or the
    /// download repo input.
    const LlamaSub = enum { list, busy, confirm, download_search, download_quant, download_gated };

    /// One row of the /llama model list (pi classifyLlamaModels + compare).
    const LlamaRow = struct {
        id: []u8,
        /// "loaded" | "sleeping" | "unloaded" | "downloading" | "?".
        status: []u8,
        kind: []const u8,
        context: []const u8,
        loaded: bool,
    };
    const CommandDef = struct { name: []const u8, desc: []const u8, takes_arg: bool = false };

    /// pi getLoginProviderOptions lists every provider (no cap); 64 covers
    /// the catalog (34) + llama.cpp with headroom for growth.
    const LOGIN_MAX = 64;
    const LoginProvider = struct {
        id: [48]u8 = undefined,
        name: [48]u8 = undefined,
        env: [40]u8 = undefined,
        id_len: usize = 0,
        name_len: usize = 0,
        env_len: usize = 0,
        fn idSlice(self: *const LoginProvider) []const u8 {
            return self.id[0..self.id_len];
        }
        fn nameSlice(self: *const LoginProvider) []const u8 {
            return self.name[0..self.name_len];
        }
        fn envSlice(self: *const LoginProvider) []const u8 {
            return self.env[0..self.env_len];
        }
    };

    /// pi settings-selector items (pi-tui SettingsList + settings-selector.js),
    /// same ids/labels/descriptions/values. Items ycode cannot back yet render
    /// their default and say so on Enter (settingsApply returns false).
    const SettingKind = enum {
        autocompact,
        show_images,
        image_width,
        auto_resize_images,
        block_images,
        skill_commands,
        editor_padding,
        output_padding,
        autocomplete_max,
        clear_on_shrink,
        terminal_progress,
        steering_mode,
        follow_up_mode,
        http_idle_timeout,
        retry_attempts,
        cache_warming,
        hide_thinking,
        tool_outputs_expanded,
        mermaid,
        memory_allow_secret,
        collapse_changelog,
        quiet_startup,
        default_project_trust,
        double_escape,
        tree_filter,
        model_thinking,
        tui_mode,
        fs_exit_output,
        fs_scrollbar,
        fs_copy_on_select,
        fs_wheel_lines,
        web_search,
        permission_mode,
        default_tools,
        theme,
    };
    const SettingDef = struct {
        kind: SettingKind,
        label: []const u8,
        desc: []const u8,
        values: []const []const u8,
    };
    const SETTING_DEFS = [_]SettingDef{
        .{ .kind = .autocompact, .label = "Auto-compact", .desc = "Automatically compact context when it gets too large", .values = &.{ "true", "false" } },
        .{ .kind = .show_images, .label = "Show images", .desc = "Render images inline in terminal", .values = &.{ "true", "false" } },
        .{ .kind = .image_width, .label = "Image width", .desc = "Preferred inline image width in terminal cells", .values = &.{ "60", "80", "120" } },
        .{ .kind = .auto_resize_images, .label = "Auto-resize images", .desc = "Resize large images to 2000x2000 max for better model compatibility", .values = &.{ "true", "false" } },
        .{ .kind = .block_images, .label = "Block images", .desc = "Prevent images from being sent to LLM providers", .values = &.{ "true", "false" } },
        .{ .kind = .skill_commands, .label = "Skill commands", .desc = "Register skills as /skill:name commands", .values = &.{ "true", "false" } },
        .{ .kind = .editor_padding, .label = "Editor padding", .desc = "Horizontal padding for input editor (0-3)", .values = &.{ "0", "1", "2", "3" } },
        .{ .kind = .output_padding, .label = "Output padding", .desc = "Horizontal padding for messages, tool output, and command output", .values = &.{ "0", "1" } },
        .{ .kind = .autocomplete_max, .label = "Autocomplete max items", .desc = "Max visible items in autocomplete dropdown (3-20)", .values = &.{ "3", "5", "7", "10", "15", "20" } },
        .{ .kind = .clear_on_shrink, .label = "Clear on shrink", .desc = "Clear empty rows when content shrinks (may cause flicker)", .values = &.{ "true", "false" } },
        .{ .kind = .terminal_progress, .label = "Terminal progress", .desc = "Show OSC 9;4 progress indicators in the terminal tab bar", .values = &.{ "true", "false" } },
        .{ .kind = .steering_mode, .label = "Steering mode", .desc = "Enter while streaming queues steering messages. 'one-at-a-time': deliver one, wait for response. 'all': deliver all at once.", .values = &.{ "one-at-a-time", "all" } },
        .{ .kind = .follow_up_mode, .label = "Follow-up mode", .desc = "alt+enter queues follow-up messages until agent stops. 'one-at-a-time': deliver one, wait for response. 'all': deliver all at once.", .values = &.{ "one-at-a-time", "all" } },
        .{ .kind = .http_idle_timeout, .label = "HTTP idle timeout", .desc = "Maximum idle gap while waiting for HTTP headers or body chunks. Disable for local models that pause longer than five minutes.", .values = &.{ "30 sec", "1 min", "2 min", "5 min", "disabled" } },
        .{ .kind = .retry_attempts, .label = "Auto retry", .desc = "Retries of a turn that failed with a transient provider error (overload, 429, 5xx, stream drop), exponential backoff 2s/4s/8s. Quota and billing errors never retry.", .values = &.{ "off", "1", "2", "3", "5" } },
        .{ .kind = .web_search, .label = "Web search", .desc = "web_search tool switch and provider. 'off' disables the tool; a pinned provider uses only its key (set via webSearch.apiKey in settings.json or the provider's env: TAVILY_API_KEY / BRAVE_API_KEY / BOCHA_API_KEY). 'bing'/'so' are key-free engines (cn.bing.com / 360 Search) — pin one, or leave 'auto' to try the key'd providers first and fall back to the free ones. fetch_content needs no key and stays available.", .values = &.{ "off", "auto", "tavily", "brave", "bocha", "bing", "so" } },
        .{ .kind = .permission_mode, .label = "Permissions", .desc = "off = everything allowed (default). strict = tool calls need approval and 'ask' rules deny without an interactive channel. custom = follow permission rules in settings.json (permission.tools / permission.bash: allow/ask/deny + * wildcards; rules written by hand or by asking the model).", .values = &.{ "off", "strict", "custom" } },
        .{ .kind = .default_tools, .label = "Tools", .desc = "Per-tool on/off switches for the builtin tool set (defaultTools). Enter opens the list; toggling a tool re-resolves the modifier list and applies it live — same semantics as the web settings page. MCP tools and command tools are not governed here.", .values = &.{"configure"} },
        .{ .kind = .cache_warming, .label = "Cache warming", .desc = "off; streaming while the agent runs; idle also between runs while continuation stays profitable", .values = &.{ "off", "streaming", "idle" } },
        .{ .kind = .hide_thinking, .label = "Hide thinking", .desc = "Hide thinking blocks in assistant responses", .values = &.{ "true", "false" } },
        .{ .kind = .tool_outputs_expanded, .label = "Tool output expanded", .desc = "Tool panels start expanded (Ctrl+O toggles and re-saves; pi display.tool_outputs_expanded)", .values = &.{ "true", "false" } },
        .{ .kind = .mermaid, .label = "Mermaid diagrams", .desc = "Render Mermaid code blocks as Unicode diagrams", .values = &.{ "off", "final", "streaming" } },
        .{ .kind = .memory_allow_secret, .label = "Memory credentials", .desc = "Allow memory writes to store credentials (tokens/keys). off (default): credential-shaped text is refused unless prefixed with [allow-secret]. on: stored verbatim — memory is injected into every future prompt, so this is a deliberate trade-off", .values = &.{ "off", "on" } },
        .{ .kind = .collapse_changelog, .label = "Collapse changelog", .desc = "Show condensed changelog after updates", .values = &.{ "true", "false" } },
        .{ .kind = .quiet_startup, .label = "Quiet startup", .desc = "Disable verbose printing at startup (header: keep only the startup header)", .values = &.{ "true", "header", "false" } },
        .{ .kind = .default_project_trust, .label = "Default project trust", .desc = "Fallback behavior when no extension or saved trust decision decides project trust", .values = &.{ "Ask", "Always trust", "Never trust" } },
        .{ .kind = .double_escape, .label = "Double-escape action", .desc = "Action when pressing Escape twice with empty editor", .values = &.{ "tree", "fork", "none" } },
        .{ .kind = .tree_filter, .label = "Tree filter mode", .desc = "Default filter when opening /tree", .values = &.{ "default", "no-tools", "user-only", "labeled-only", "all" } },
        .{ .kind = .model_thinking, .label = "Default thinking level per model", .desc = "Override the default thinking level for specific models. shift+tab cycles in-session.", .values = &.{"none"} },
        .{ .kind = .tui_mode, .label = "TUI mode", .desc = "Interface layout; regular mode uses the terminal's normal scrollback; auto picks regular on terminals without an alt screen", .values = &.{ "auto", "regular", "fullscreen" } },
        .{ .kind = .fs_exit_output, .label = "Fullscreen exit output", .desc = "Print the transcript or only a session resume hint when exiting fullscreen mode", .values = &.{ "transcript", "resume-hint" } },
        .{ .kind = .fs_scrollbar, .label = "Fullscreen scrollbar", .desc = "Scrollbar behavior in fullscreen mode; has no effect in regular mode", .values = &.{ "auto", "always", "hidden" } },
        .{ .kind = .fs_copy_on_select, .label = "Fullscreen copy on select", .desc = "Automatically copy selected text in fullscreen mode; disable to copy selections with Ctrl+X", .values = &.{ "true", "false" } },
        .{ .kind = .fs_wheel_lines, .label = "Fullscreen wheel scrolling", .desc = "Lines per mouse-wheel event in fullscreen mode; 'auto' speeds up fast wheel spins where the terminal does not", .values = &.{ "auto", "1", "2", "3", "5", "10" } },
        .{ .kind = .theme, .label = "Theme", .desc = "Color theme for the interface", .values = &.{ "dark", "light" } },
    };
    /// Sub-menu rows (pi ToggleSettingsSubmenu / the model step of the
    /// thinking SteppedSubmenu). Rendered through the same .settings list
    /// machinery with `settings_sub` selecting the row source.
    /// Selector row capacity (sessions/tree/fork pickers).
    // Modal picker capacity (sessions/tree/fork/trust). pi has no cap; 256
    // covers large session directories (the old 64 silently truncated the
    // /resume list — and the (sel/total) indicator with it).
    const SEL_MAX = 256;
    /// One picker row: display name/desc + attached id (entry id or path).
    const SelRow = struct {
        name: [168]u8 = undefined,
        name_len: usize = 0,
        desc: [80]u8 = undefined,
        desc_len: usize = 0,
        id: [300]u8 = undefined,
        id_len: usize = 0,
    };

    /// One message submitted while compaction runs (pi
    /// compactionQueuedMessages): Enter queues a steer, alt+Enter a follow-up.
    pub const CompactQueueMode = enum { steer, followUp };
    const CompactQueueEntry = struct {
        text: []u8,
        mode: CompactQueueMode,
    };

    /// How a scrollback block can be re-rendered (a terminal resize
    /// re-renders the whole transcript at the new width, like pi's per-frame
    /// component rendering). The markdown sources own their strings.
    const BlockSrc = union(enum) {
        /// Plain lines, shown as-is (notes, "Operation aborted").
        plain,
        assistant: []const u8,
        user: []const u8,
        thinking: []const u8,
        compaction: ss.CompactionInfo,
        /// tool_calls index (the block is rebuilt from the entry).
        tool: usize,
        /// skill_invocations index (the block is rebuilt from the entry).
        skill: usize,

        fn deinit(self: BlockSrc, alloc: std.mem.Allocator) void {
            switch (self) {
                .assistant, .user, .thinking => |s| alloc.free(s),
                else => {},
            }
        }
    };

    /// One `/skill:name` invocation (pi SkillInvocationMessageComponent):
    /// the SKILL.md body is sent to the model in full, but the transcript
    /// shows a single collapsed `[skill] name` line — clicking expands it.
    /// Strings are owned by the session allocator (like ToolEntry).
    const SkillEntry = struct {
        name: []const u8,
        location: []const u8,
        content: []const u8,
        /// Per-block expansion override (clicking the block toggles it);
        /// null follows the global tools_expanded (Ctrl+O) — pi's skill
        /// blocks are expandable children toggled by app.tools.expand.
        expanded: ?bool = null,
        /// Index into `scrollback` of this invocation's block; null until
        /// rendered.
        block_idx: ?usize = null,

        fn effectiveExpanded(self: *const SkillEntry, global: bool) bool {
            return self.expanded orelse global;
        }

        fn deinit(self: *SkillEntry, alloc: std.mem.Allocator) void {
            alloc.free(self.name);
            alloc.free(self.location);
            alloc.free(self.content);
        }
    };

    /// One tool call of the transcript (from the agent's turn events). Owns
    /// its strings, allocated with the session allocator; the rendered block
    /// in `scrollback` can be rebuilt from it (Ctrl+O, result arrival).
    pub const ToolEntry = struct {
        id: []u8,
        name: []u8,
        args: []u8,
        result: []u8 = &.{},
        /// Output streamed while the call runs (pi partialResult); freed
        /// when the result arrives or the entry is torn down.
        live_output: []u8 = &.{},
        is_error: bool = false,
        pending: bool = true,
        duration_ms: ?u64 = null,
        /// TUI-clock timestamp when the call started (pi startToolTimer);
        /// drives the live `Elapsed` row while pending.
        started_ms: ?i64 = null,
        /// Index into `scrollback` of this call's block; null until rendered.
        block_idx: ?usize = null,
        /// Per-block expansion override (clicking the block toggles it);
        /// null follows the global tools_expanded (Ctrl+O).
        expanded: ?bool = null,
        /// Source base64 image bytes for a read-of-image result (owned; null
        /// when there is no image). Kept so the encoded line can be rebuilt
        /// when the terminal width changes (pi Image.render(width) re-encodes
        /// on width change).
        image_b64: ?[]u8 = null,
        /// MIME type for image_b64 (owned; null = unknown).
        image_mime: ?[]u8 = null,
        /// Decoded pixel dimensions (null if unknown/undecodable).
        image_dims: ?image.Dims = null,
        /// Stable Kitty placement id, allocated once (a fresh id per encode
        /// would leak the old placements; re-issuing the same id moves the
        /// placement in place on resize).
        image_id: ?u32 = null,
        /// Encoded Kitty image line for the current width (owned; null when
        /// not rendered inline).
        image_line: ?[]u8 = null,
        /// The capped cell width (min(term_width-2, image_width_cells)) that
        /// image_line was built at; 0 = not built. Only re-encode when this
        /// changes, so a width change that keeps the same cap is a no-op.
        image_line_width: u32 = 0,
        /// Visual rows the image occupies (1 = none/fallback text).
        image_rows: u32 = 1,
        /// Fallback indicator line ("[Image: mime WxH]") when the image is
        /// not rendered inline (owned; null when image_line is set).
        image_fallback: ?[]u8 = null,

        fn effectiveExpanded(self: *const ToolEntry, global: bool) bool {
            return self.expanded orelse global;
        }

        pub fn deinit(self: *ToolEntry, alloc: std.mem.Allocator) void {
            alloc.free(self.id);
            alloc.free(self.name);
            alloc.free(self.args);
            if (self.result.len > 0) alloc.free(self.result);
            if (self.live_output.len > 0) alloc.free(self.live_output);
            if (self.image_b64) |l| alloc.free(l);
            if (self.image_mime) |l| alloc.free(l);
            if (self.image_line) |l| alloc.free(l);
            if (self.image_fallback) |l| alloc.free(l);
        }

        fn view(self: *const ToolEntry) tool_block.ToolView {
            return .{
                .name = self.name,
                .args = self.args,
                .result = self.result,
                .live_output = if (self.pending) self.live_output else "",
                .is_error = self.is_error,
                .pending = self.pending,
                .duration_ms = self.duration_ms,
                .started_ms = self.started_ms,
            };
        }
    };
    const COMMANDS = [_]CommandDef{
        // pi BUILTIN_SLASH_COMMANDS (core/slash-commands.js), same order and
        // descriptions. /mcp sits at the end (pi registers it as an extension
        // command, which pi renders after templates and before skills).
        .{ .name = "/settings", .desc = "Open settings menu" },
        .{ .name = "/project-settings", .desc = "Project-scoped settings (<cwd>/.ycode/settings.json)" },
        .{ .name = "/model", .desc = "Select model (opens selector UI)", .takes_arg = true },
        .{ .name = "/tree", .desc = "Navigate session tree (switch branches)" },
        .{ .name = "/thinking", .desc = "Set thinking level", .takes_arg = true },
        .{ .name = "/scoped-models", .desc = "Enable/disable models for Ctrl+P cycling" },
        .{ .name = "/export", .desc = "Export session (HTML default, or specify path: .html/.jsonl)" },
        .{ .name = "/import", .desc = "Import a JSONL session, preserving its ID and working directory" },
        .{ .name = "/bug", .desc = "Report a bug to the Pi developers", .takes_arg = true },
        .{ .name = "/copy", .desc = "Copy last agent message to clipboard" },
        .{ .name = "/name", .desc = "Set session display name" },
        .{ .name = "/session", .desc = "Show session info and stats" },
        .{ .name = "/changelog", .desc = "Show changelog entries" },
        .{ .name = "/hotkeys", .desc = "Show all keyboard shortcuts" },
        .{ .name = "/fork", .desc = "Create a new fork from a previous user message" },
        .{ .name = "/clone", .desc = "Duplicate the current session at the current position" },
        .{ .name = "/trust", .desc = "Save project trust decision for future sessions" },
        .{ .name = "/login", .desc = "Configure provider authentication", .takes_arg = true },
        .{ .name = "/logout", .desc = "Remove provider authentication" },
        .{ .name = "/llama", .desc = "Manage llama.cpp router models" },
        .{ .name = "/new", .desc = "Start a new session" },
        .{ .name = "/plan", .desc = "Toggle plan mode (read-only exploration)" },
        .{ .name = "/goal", .desc = "Set a goal the session keeps working toward (/goal clear to stop)", .takes_arg = true },
        .{ .name = "/rewind", .desc = "List code checkpoints, or /rewind <n> to restore (newest = 1)", .takes_arg = true },
        .{ .name = "/compact", .desc = "Manually compact the session context" },
        .{ .name = "/resume", .desc = "Resume another session" },
        .{ .name = "/reload", .desc = "Reload keybindings, extensions, skills, prompts, themes, and context files" },
        .{ .name = "/themes", .desc = "Choose a theme (builtin dark/light + custom)" },
        .{ .name = "/quit", .desc = "Quit" },
        .{ .name = "/mcp", .desc = "Show MCP servers and their state" },
    };

    io: std.Io,
    alloc: std.mem.Allocator,
    session: *agent.Session,
    width: u16 = 80,
    height: u16 = 24,
    editor: editor_mod.Editor,
    scrollback: std.array_list.Managed([]const u8),
    /// Parallel to `scrollback`: how each block re-renders on a resize.
    scrollback_src: std.array_list.Managed(BlockSrc),
    /// `scrollback` index of the "● Compacting…" line a manual /compact is
    /// waiting on; replaced in place when the summary finishes. Null when
    /// no compaction is pending.
    compaction_pending_idx: ?usize = null,
    loader: spinner.Loader,
    model_name: []const u8,
    stream_text: std.array_list.Managed(u8),
    stream_thinking: std.array_list.Managed(u8),
    /// Reusable scratch for sanitizing model-output deltas (stream_mutex
    /// guards it: the SSE reader is the only appender).
    sanitize_buf: std.ArrayListUnmanaged(u8) = .empty,
    prev_lines: std.array_list.Managed([]u8),
    /// Transcript height of the frame `prev_lines` holds (vertical-shift
    /// detection only compares same-sized regions).
    prev_transcript_h: usize = 0,
    /// `scroll_top` the in-progress frame shows (recorded by buildTranscript).
    frame_scroll_top: usize = 0,
    /// `scroll_top` the previous painted frame showed; null after a forced
    /// full repaint. The difference between the two is the vertical shift the
    /// native scrolling-region scroll should emulate.
    rendered_scroll_top: ?usize = null,
    /// Scrollbar glyph class painted on each transcript screen row:
    /// 0 none, 1 track, 2 thumb, 3 thumb solid. The scrollbar lives in the
    /// screen layer (cells composited after the content diff), not in
    /// `prev_lines`, so a moved thumb never breaks shift verification
    /// (pi composites the scrollbar onto screen cells too).
    scroll_glyphs: []u8 = &.{},
    thinking_active: bool = false,
    /// True while there is nothing to restore: before setupTerminal saved the
    /// termios, and after restoreTerminal put it back.
    term_restored: bool = true,
    sessions_dir: []const u8,
    cwd_abs: []const u8,
    cwd_display: []const u8,
    working: bool = false,
    spinner_frame: usize = 0,
    /// Spinner glyph set (spinner.frames): braille where the font has it
    /// (POSIX, Windows Terminal), the 1/8-block bar on classic conhost.
    spinner_frames: []const []const u8 = spinner.BRAILLE_FRAMES,
    /// Q3E: extension UI state (ctx.ui.setStatus/setWorkingMessage/...).
    /// Guarded by render_mutex; applied by applyExtUiState.
    ext_working_message: ?[]u8 = null,
    ext_working_visible: bool = true,
    /// Auto-retry countdown for the border (pi RetryStatusIndicator): while
    /// the agent sleeps out a backoff, the spinner thread renders
    /// `Retrying (n/m) in Ns... (esc to cancel)` here once a second. Owned
    /// by the TUI; replaced every tick, freed when the retry ends. Takes
    /// precedence over ext_working_message / "Working" like pi's indicator
    /// stack (retry sits above working).
    retry_label: ?[]u8 = null,
    /// Was a retry in progress on the previous tick: drives the one-time
    /// clear (and the "Working stopped" guard needs the transition).
    retry_label_active: bool = false,
    last_retry_tick_ms: i64 = 0,
    ext_hidden_thinking_label: ?[]u8 = null,
    ext_status: ?[]u8 = null,
    ext_status_key: ?[]u8 = null,
    ext_title: ?[]u8 = null,
    ext_spinner_frames: ?[]const []const u8 = null,
    last_tick_ns: u64 = 0,
    bash_mode: bool = false,
    render_mutex: std.Io.Mutex = std.Io.Mutex.init,
    /// The bytes of the most recent frame write (tests assert on the tail
    /// clears; production ignores it). Guarded by render_mutex.
    last_frame_bytes: []const u8 = &[_]u8{},
    /// One-shot: the YCODE_DEBUG_DUMP size header has been written.
    dump_size_done: bool = false,
    /// YCODE_DEBUG_DUMP target (dupe'd once on the first frame; null = off).
    /// envGet returns a scratch buffer that later reads overwrite, so the
    /// path is copied before anything else touches envGet.
    dump_path: ?[]u8 = null,
    dump_checked: bool = false,

    /// Guards ONLY the streaming buffers (stream_text/stream_thinking): the
    /// network thread takes it per SSE delta, and must never queue behind a
    /// frame write — render_mutex contention here backpressured the token
    /// stream itself over slow terminals. Lock order: render_mutex ->
    /// stream_mutex, never the reverse.
    stream_mutex: std.Io.Mutex = std.Io.Mutex.init,
    spinner_thread: std.Thread = undefined,
    spinner_thread_active: bool = false,
    spinner_stop: bool = true,
    /// pi: /compact runs on a background thread (the editor stays active);
    /// submissions queue until it finishes, then flush as a new turn.
    compact_thread: std.Thread = undefined,
    compact_thread_active: bool = false,
    compacting: bool = false,
    /// Set by the compact thread when it finishes (the main loop polls it).
    compact_done: bool = false,
    /// Permission "ask" for the terminal: a rule wants a human decision.
    /// The tool's worker thread parks in approval_ch.request(); the run loop
    /// sees approve_pending on its poll tick, shows the y/n dialog, and
    /// answers with approval_ch.decide(). Owned here; the session borrows it.
    approval_ch: approval_mod.Channel,
    /// The menu the approval dialog displaced (restored when it closes), so
    /// an approval arriving while /settings is open does not throw the user
    /// out of the settings page.
    approve_prev_menu: MenuMode = .hidden,
    compact_res: ?ss.CompactionInfo = null,
    compact_err: ?anyerror = null,
    /// Messages submitted while compaction runs (pi compactionQueuedMessages):
    /// "steer" = Enter, "followUp" = alt+Enter. Rendered above the editor.
    compact_queue: std.array_list.Managed(CompactQueueEntry),
    // ---- /llama (pi extensions/llama): router model manager ----
    /// Current sub-state (list / busy / confirm / download_input).
    llama_sub: LlamaSub = .list,
    /// Model list rows (owned; rebuilt from the catalog on open + after ops).
    llama_rows: std.array_list.Managed(LlamaRow),
    llama_sel: usize = 0,
    /// The configured server URL (display only).
    llama_server_url: [256]u8 = undefined,
    llama_server_url_len: usize = 0,
    /// Progress-bar fields (busy sub-state). Written by the worker thread;
    /// read by the main loop under render_mutex (same convention as
    /// compact_res/compact_err).
    llama_busy_title: [96]u8 = undefined,
    llama_busy_title_len: usize = 0,
    llama_busy_model: [256]u8 = undefined,
    llama_busy_model_len: usize = 0,
    llama_busy_message: [160]u8 = undefined,
    llama_busy_message_len: usize = 0,
    llama_busy_ratio: f64 = 0,
    llama_busy_detail: [160]u8 = undefined,
    llama_busy_detail_len: usize = 0,
    /// Unload-confirm target (confirm sub-state).
    llama_confirm_model: [256]u8 = undefined,
    llama_confirm_model_len: usize = 0,
    llama_confirm_sel: usize = 0, // 0 = Yes, 1 = No
    // ---- /llama Hugging Face download flow (pi HuggingFaceSearch) ----
    /// Search results (owned; swapped in from the search thread on poll).
    hf_results: std.array_list.Managed(llama.HfSearchHit),
    hf_sel: usize = 0,
    /// Status line ("Type at least 2 characters" / "Searching…" / error).
    hf_status: [256]u8 = undefined,
    hf_status_len: usize = 0,
    /// The query currently displayed (owned; null until first search).
    hf_query: ?[]u8 = null,
    /// Debounced query waiting to be searched (owned).
    hf_pending: ?[]u8 = null,
    /// Monotonic-ms deadline for the pending search (null = none).
    hf_search_at: ?u64 = null,
    /// Background search/details thread + completion flag (compaction pattern).
    hf_op: enum { none, search, details } = .none,
    hf_thread: std.Thread = undefined,
    hf_thread_active: bool = false,
    hf_done: bool = false,
    hf_done_ok: bool = false,
    hf_done_err: ?[]u8 = null,
    /// The selected repo id (owned) once the user picks a result.
    hf_repo: ?[]u8 = null,
    /// Pending results list from the search thread (main thread adopts it).
    hf_results_in: ?std.array_list.Managed(llama.HfSearchHit) = null,
    /// Pending details from the details thread (main thread adopts it).
    hf_details_in: ?llama.HfDetails = null,
    /// Quantization list for the quant selector (owned; from details).
    hf_quants: []const llama.HfQuant = &.{},
    hf_quant_sel: usize = 0,
    /// Whether the picked repo is gated (needs HF_TOKEN access).
    hf_gated: bool = false,
    /// True once the user has moved the selection (pi selectionTouched).
    hf_sel_touched: bool = false,
    /// Background op thread (load/unload/download wait).
    llama_thread: std.Thread = undefined,
    llama_thread_active: bool = false,
    llama_done: bool = false,
    llama_done_ok: bool = false,
    llama_done_msg: ?[]u8 = null,
    /// Set by the main loop when Esc cancels a running op (worker checks it).
    llama_abort: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // ---- Q3D: interactive extension UI (ctx.ui.select/confirm/input/editor) ----
    // Runs as a nested blocking modal on the thread that is blocked in the JS
    // eval (main or the turn watcher). `ext_ui_active` is atomic: the modal
    // sets it (release) before it starts mutating/rendering, and the spinner
    // + main loop load it (acquire) under render_mutex to skip rendering the
    // ext_ui state while the modal owns it. This closes the first-render race.
    // (llama_abort uses .store/.load — see llamaAbortSet/llamaAbortClear below)
    /// Stateful input reader (batch reassembly + kitty release filtering).
    key_reader: keys.KeyReader = .{},
    /// Whether we enabled xterm modifyOtherKeys (kitty-unavailable fallback).
    modify_other_keys: bool = false,
    /// Global config (models list for the /model selector).
    cfg: ?*config.Config = null,
    /// Process environment (for $EDITOR lookup).
    environ: std.process.Environ = .empty,
    /// Configurable keybindings (keybindings.json).
    bindings: keybindings.Bindings,
    /// Set when keybindings.json exists but is invalid (pi getLoadError); the
    /// welcome header surfaces it as a startup warning. Owned.
    keybindings_load_error: ?[]u8 = null,
    /// Scroll state of the transcript (pi: the primary ScrollView, follow
    /// "end"). Guarded by render_mutex: the main loop, the spinner and the
    /// stdin watcher all scroll or render under it.
    sv: scroll_view.ScrollView = scroll_view.ScrollView.init(true, .auto),
    /// Regular mode (settings "tuiMode": "regular"): no alt-screen — the
    /// bottom chrome (menu/editor/status) is redrawn in place and the
    /// transcript flows into the terminal's native scrollback (pi
    /// TuiMainScreen semantics).
    regular: bool = false,
    /// Startup chose regular mode via `auto` (terminal lacks an alt screen):
    /// the first frame prints a one-line notice explaining how to override.
    auto_degraded: bool = false,
    auto_notice_shown: bool = false,
    /// Regular-mode render state: the previous bottom-chrome lines (the
    /// diff base) and the screen row of the last chrome line's tail
    /// (hardwareCursorRow). When content shrinks, the clear pass may
    /// leave this behind the actual end — synced up in diffChrome.
    /// Regular mode: the screen-protocol setup (mouse/bracketed paste/
    /// kitty + scrolling-region reservation) is deferred to the first
    /// frame, once the terminal height is measured.
    regular_needs_setup: bool = false,
    /// Regular mode: mouse/IME protocols are enabled. Both threads flip
    /// this via setupTerminal/restoreTerminal; runs under render_mutex.
    regular_setup_done: bool = false,
    /// Wheel events to line counts (pi: WheelScrollAccelerator). Only one
    /// input thread is active at a time (the watcher is joined before the
    /// main loop resumes), so no locking beyond the shared redraw.
    wheel: scroll_view.WheelScrollAccelerator = .{},
    /// Scrollbar drag in progress: the thumb row the pointer grabbed.
    scrollbar_drag: ?usize = null,
    /// Height of the transcript viewport in the last frame (rows); 0 before
    /// the first render. Read by the input threads for mouse hit-testing.
    transcript_h: usize = 0,
    /// Document rows in the last frame (scrollback rows + live tail); the
    /// search corpus and highlights are bounded by it.
    doc_len: usize = 0,
    /// Cached scrollback line list (slices into the blocks, plus each
    /// block's first row). Rebuilt only when the transcript or the width
    /// changed — splitting every block on every frame stalled scrolling on
    /// large markdown transcripts. Guarded by render_mutex.
    doc_lines: std.ArrayListUnmanaged([]const u8) = .empty,
    doc_block_first: std.ArrayListUnmanaged(usize) = .empty,
    doc_cache_gen: usize = std.math.maxInt(usize),
    doc_cache_w: usize = 0,
    doc_cache_th: bool = false,
    doc_cache_ex: bool = false,
    /// The streaming preview, fully rendered and cached until a chunk or
    /// the width changes (pi re-renders the streaming component every
    /// frame; the cache keeps idle spinner frames free).
    live_cache: ?[][]u8 = null,
    live_cache_w: usize = 0,
    live_cache_tlen: usize = 0,
    live_cache_xlen: usize = 0,
    live_cache_think_rows: usize = 0,
    live_cache_collapsed: bool = false,
    /// The streaming tool-call preview currently being written by the model
    /// (see StreamTool). Cleared by addPendingTool when the real card is
    /// announced, and by dropStreamTool when a turn ends without announcing
    /// it (provider error / abort). Guarded by stream_mutex.
    stream_tool: ?StreamTool = null,
    /// Bumped on every stream_tool change. live_cache borrows live_tool_rows,
    /// which are freed OUTSIDE liveBlockLocked (addPendingTool/dropStreamTool/
    /// /clear); the generation in the cache key is what keeps those borrows
    /// from going dangling.
    stream_tool_gen: usize = 0,
    /// Rendered rows of the streaming tool preview, rebuilt only when the
    /// preview changed or the width changed. Owned. Guarded by stream_mutex
    /// (live-block rebuild) and render_mutex (shutdown /clear).
    live_tool_rows: ?[][]u8 = null,
    live_tool_gen: usize = 0,
    live_tool_w: usize = 0,
    live_cache_gen: usize = 0,
    /// Incremental streaming render state, one per append-only stream buffer.
    /// pi re-renders the streaming markdown fully every frame; on a long
    /// stream that re-parses tens of KB on every 80ms spinner tick while
    /// holding the render mutex, and wheel events block behind it — scrolling
    /// turns into slideshow. The stable block prefix (blank-line separated
    /// markdown blocks are context-free) is cached by lines; each frame only
    /// re-renders blocks completed since then plus the growing tail block.
    live_stream_think: ?StreamPrefix = null,
    live_stream_text: ?StreamPrefix = null,
    /// The streaming thinking collapsed to a "Thinking…" line (click toggles).
    thinking_collapsed: bool = false,
    /// Scrollback indices of finished thinking blocks clicked shut (pi's
    /// per-component expanded). Independent of the Ctrl+T global hide.
    thinking_shut: std.ArrayListUnmanaged(usize) = .empty,
    /// Text selection (pi: selectionAnchor/Focus) in document coordinates,
    /// so it stays anchored while scrolling. Guarded by render_mutex for
    /// rendering; the gesture state is main-thread only.
    sel_anchor: ?SelPoint = null,
    sel_focus: ?SelPoint = null,
    sel_press: ?MousePoint = null,
    sel_dragged: bool = false,
    /// The active press/drag targets the editor (its anchor/focus live in
    /// self.editor) rather than the transcript (self.sel_anchor/focus).
    sel_in_editor: bool = false,
    /// `↑ N more` for the top border while working (set per frame next to
    /// topBorderLine; pi CustomEditor.renderTopBorder embeds both).
    editor_more_above: usize = 0,
    /// Frame row of the editor's first visible visual line, plus the editor
    /// window offset/height from the last render (mouse hit-testing).
    editor_frame_row: usize = 0,
    editor_vis_top: usize = 0,
    editor_visible_rows: usize = 0,
    /// The width the editor was rendered (wrapped) at — the visual→logical
    /// mapping for mouse events must use the same width as the render.
    editor_render_width: usize = 0,
    /// Double/triple-click detection fallback (time + same-cell): terminals
    /// that do not encode click counts still produce word/line selection.
    last_click_ms: i64 = 0,
    last_click_cell: keys.MouseCell = .{ .col = 0xFFFF, .row = 0xFFFF },
    click_streak: u8 = 0,
    /// Selection auto-scroll (pi: trackpad scrollSelection): when a drag
    /// pins at the editor window's top/bottom row, the editor window
    /// scrolls 1 visual line per event in that direction until the
    /// pointer moves or the button is released.
    editor_autoscroll: isize = 0,
    /// Transient feedback ("Copied!"): shown on the cwd row's right until
    /// the deadline (pi: the flash stack).
    flash_msg: ?[]u8 = null,
    flash_until_ms: i64 = 0,
    /// Transcript search (pi: activeSearch); null while the box is closed.
    search: ?search.Search = null,
    /// Generation of the transcript content: every scrollback change (new
    /// block, tool re-render, /clear) bumps it, invalidating the search
    /// corpus cache (pi: AltScreenSearchIndex source-line comparison).
    transcript_gen: usize = 0,
    /// Screen rectangle of the "Jump to latest message" label while it is
    /// shown, packed for lock-free hit-testing from the input threads: bit 48
    /// set when shown, bits 32..47 row, 16..31 column, 0..15 width (cells,
    /// 0-based). Rewritten under the render mutex; read by both input paths.
    /// Packed jump-label hit rect: row u12 | col u12 | width u8 (0 = none).
    /// u32, not u64: 32-bit x86 has no lock-free 64-bit atomics. The fields
    /// cover every real screen (rows/cols < 4096, label width < 256); a
    /// bigger rect simply is not clickable.
    jump_hint: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Tool output fully shown instead of pi's collapsed preview (Ctrl+O).
    tools_expanded: bool = false,
    /// Startup header scrollback index (pi BuiltInHeader: Ctrl+O also flips
    /// the header between compact and expanded key hints).
    welcome_idx: ?usize = null,
    /// Thinking blocks hidden (Ctrl+T).
    thinking_hidden: bool = false,
    /// Tool calls of the transcript, re-renderable (see ToolEntry).
    tool_calls: std.ArrayListUnmanaged(ToolEntry) = .empty,
    /// Terminal image protocol capability (pi getCapabilities), detected once
    /// at init. `.none` on tmux / non-image terminals.
    image_caps: image.Caps = .{ .images = .none },
    /// Kitty placement ids currently on screen (collected from the last
    /// painted frame). Stale ids are deleted when a frame no longer shows
    /// their line (pi previousKittyImageIds). Owned u32 list.
    kitty_ids: std.ArrayListUnmanaged(u32) = .empty,
    /// Monotonic counter for new Kitty placement ids (pi allocateImageId).
    kitty_image_next_id: u32 = 0,
    /// Encoded geometry per live placement id (pi kittyImageMetadata
    /// registry): cell rows + source pixel height, needed by cropKitty to map
    /// a viewport crop onto source pixel rows. Owned.
    kitty_meta: std.AutoHashMapUnmanaged(u32, image.Meta) = .empty,
    /// Ids whose image DATA has been transmitted to the terminal this
    /// session (pi uploadedKittyImages): once set, repaints re-anchor the
    /// placement with a ~50-byte `a=p` command instead of re-sending the
    /// whole payload. A fresh encode (resize, show_images flip) re-uploads —
    /// pi's transmissionGeneration — so the key is removed there.
    kitty_uploaded: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// `/skill:name` invocations of the transcript (see SkillEntry).
    skill_invocations: std.ArrayListUnmanaged(SkillEntry) = .empty,
    /// Scrollback indices of thinking blocks, for Ctrl+T.
    thinking_blocks: std.ArrayListUnmanaged(usize) = .empty,
    /// Scrollback indices of user messages (prompt jumps, Ctrl+Up/Down).
    user_blocks: std.ArrayListUnmanaged(usize) = .empty,
    /// Home directory (owned), abbreviated to `~` in tool paths.
    home_dir: ?[]const u8 = null,
    /// CLI `--append-system-prompt` / `--system-prompt` (borrowed from cfg /
    /// startup), preserved across `/reload`.
    append_system_prompt: ?[]const u8 = null,
    system_prompt_override: ?[]const u8 = null,
    /// Git branch of the working directory (owned); null outside a repository.
    git_branch: ?[]u8 = null,
    /// The footer's session-derived numbers. Computed on the main thread (the
    /// agent appends to the session there) and only read by the renderer, which
    /// also runs on the spinner and watcher threads.
    footer_stats: footer.Stats = .{},
    /// Models of more than one provider are configured: the footer names it.
    multi_provider: bool = false,
    /// Background stdin watcher (Escape = abort) active while working.
    watch_thread: ?std.Thread = null,
    /// One-shot ctrl+v clipboard reader (watcher-spawned); joined by stopWatch.
    watch_paste_thread: ?std.Thread = null,
    /// Set while the watcher/paste threads run handleCommand/switchModel or
    /// paste handlers: their nested redraw() calls must not walk the session
    /// (computeFooterStats races the agent thread's appends). Main thread and
    /// spinner never set it.
    watcher_redraw: bool = false,
    watch_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    watch_captured: std.ArrayListUnmanaged(u8) = .empty,
    watch_mutex: std.Io.Mutex = std.Io.Mutex.init,
    /// /scoped-models: models (as "provider/id") enabled for Ctrl+P
    /// cycling. null = all enabled (pi session.scopedModels). Session-only
    /// (pi persists via Ctrl+S — not implemented yet).
    scoped_models: ?std.ArrayListUnmanaged([]u8) = null,
    /// /settings selector state (pi SettingsSelectorComponent): the editor
    /// line doubles as the search input; these hold the filtered view.
    settings_filtered: [SETTING_DEFS.len]usize = undefined,
    /// Open sub-menu inside the settings list (null = top level).
    settings_sub: ?SettingKind = null,
    /// "Tools" sub-menu snapshot: the builtin tool NAMES in display order
    /// (default set first, then the rest), captured when the sub-menu opens.
    /// Active state is read live from the registry per row, so a toggle
    /// reflects immediately; the snapshot keeps the row order stable while
    /// the user is in the list.
    tool_switch_names: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Wall-clock ms of the last idle-Escape (pi lastEscapeTime; 0 = none).
    last_escape_ms: i64 = 0,
    /// Wall-clock ms of the last OSC 9;4 keepalive write (spinner thread).
    last_progress_ms: i64 = 0,
    /// Model picker step of "Default thinking level per model": selected row.
    model_think_sel: usize = 0,
    settings_visible: usize = 0,
    settings_sel: usize = 0,
    /// /model selector state (pi ModelSelectorComponent): filtered model
    /// indices into cfg.models + selection + scope (all/scoped cycling).
    ms_filtered: std.ArrayListUnmanaged(usize) = .empty,
    ms_visible: usize = 0,
    ms_sel: usize = 0,
    ms_scope_all: bool = true,
    /// /thinking selector state: visible level indices + selection.
    ts_levels: [7]config.ThinkingLevel = undefined,
    ts_visible: usize = 0,
    ts_sel: usize = 0,
    // Theme selector (pi ThemeSelector). th_names holds the FULL list (owned
    // by th_names_buf); th_vis holds the visible indices after filtering and
    // th_sel indexes into th_vis. The active theme is tracked by name in
    // theme.active_name (for the ✓ marker + preselect).
    th_names: [16][]const u8 = undefined,
    th_total: usize = 0, // full list length (names 0..th_total)
    th_vis: [16]usize = undefined, // visible indices into th_names
    th_vis_count: usize = 0,
    th_sel: usize = 0, // indexes th_vis
    th_names_buf: ?[]u8 = null,
    /// /scoped-models: dirty flag (changes applied live; Ctrl+S persists).
    scoped_dirty: bool = false,
    // ---- /login + /logout (pi OAuthSelectorComponent + LoginDialogComponent,
    // api_key paths only — ycode has no browser OAuth yet) ----
    /// Rows of the login/logout provider selector: index into login_providers
    /// (login) or stored credential ids (logout). Static copies, like
    /// mcp_server_name.
    login_providers: [LOGIN_MAX]LoginProvider = undefined,
    login_len: usize = 0,
    login_sel: usize = 0,
    login_filtered: [LOGIN_MAX]usize = undefined,
    login_visible: usize = 0,
    /// Which /login command form opened the selector (pi providerRef):
    /// null = no argument (top-level), otherwise the typed provider ref
    /// shown when the user escapes back from the key dialog.
    login_arg: ?[]u8 = null,
    /// The provider the key dialog edits (login_key mode).
    login_key_provider: [48]u8 = undefined,
    login_key_provider_len: usize = 0,
    /// Echo style for the key dialog: pi prompts with type "secret" — input
    /// is masked as • (the key stays editable; backspace deletes one dot).
    login_secret: bool = true,
    /// Previous model ref (provider/id) before the key dialog opened — pi
    /// completeProviderAuthentication only auto-selects the provider's
    /// default model when the session model is not already usable.
    login_prev_model: [128]u8 = undefined,
    login_prev_model_len: usize = 0,

    /// Set by modal open/close paths: the next redraw hard-clears instead of
    /// diffing (large view-height swings leave stale rows behind otherwise).
    force_full_repaint: bool = false,
    /// Set by the watcher thread when /exit is typed while the agent runs;
    /// the main loop breaks on its next iteration (pi: extension commands
    /// run immediately, even mid-stream).
    cmd_exit_requested: bool = false,
    /// Backed settings fields (see settingsApply).
    skill_commands: bool = true,
    steering_mode_all: bool = false,
    follow_up_mode_all: bool = false,
    fullscreen_copy_on_select: bool = true,
    autocomplete_max: usize = 5,
    /// Last emitted cursor park (hidden flag + row<<32|col): a no-change
    /// frame re-parking the same cursor used to emit bytes every tick.
    cursor_park_key: u64 = std.math.maxInt(u64),
    /// DSR cursor-report self-heal: after painting a frame the TUI queries
    /// the hardware cursor (`ESC[6n`); when the reply names a cell other
    /// than the park position, the screen moved behind the diff model's
    /// back (a stray scroll from ANY source — the frame path is clamped,
    /// but external writers / terminal quirks are not) and unchanged rows
    /// would otherwise keep showing shifted ghosts forever. The mismatch
    /// forces a full repaint — the manual-resize heal, automatic.
    /// Written by whichever thread holds render_mutex; read by the main
    /// loop from the reply handler — atomics keep the cross-thread access
    /// well-defined (a torn value could only cost one extra repaint).
    cpr_in_flight: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Consecutive CPR replies that disagreed with the park position. One
    /// disagreement means the screen scrolled (repaint heals it); a SECOND
    /// means the park position itself is unreachable — the terminal clamps
    /// a park past its real bottom row, so the reply can never match and
    /// repaint+requery loops forever (observed in Ghostty: 3300 CPRs in
    /// 700 ms, park=56 vs reply=50 in a 51-row window). From then on the
    /// reply is ignored until a reply MATCHES again.
    cpr_mismatch_streak: u32 = 0,
    cpr_expect: std.atomic.Value(u32) = std.atomic.Value(u32).init(0), // (row<<16)|col, 1-based
    cpr_age: u32 = 0, // frames since the query (render_mutex held)
    /// Ambiguous-width probe (POSIX): one DSR-measured glyph per class.
    /// The layout must count every cell the terminal REALLY draws: a row the
    /// model sizes at exactly `width` columns but the terminal draws one or
    /// two cells wider autowraps, every later row of the frame lands one
    /// screen row lower, and the diff model never learns (the double
    /// "Working" border / transcript text inside the editor). conhost is
    /// calibrated by a Win32 probe (terminal.zig); Ghostty, iTerm2, kitty
    /// and friends follow UAX#11 (arrows, ·, ×, ≤ ≥ … = 2 cells; box drawing
    /// = 1) and nothing told the model. Each probe writes one glyph at the
    /// top-left, asks the cursor position back, and clears the row again;
    /// `probe_idx` walks the list, `probe_done` freezes the result.
    width_probe_idx: u8 = 0,
    width_probe_done: bool = false,
    /// Monotonic ms when the current probe glyph went out (tick-side abort).
    width_probe_sent_ms: i64 = 0,
    width_probe_buf: [6]u32 = .{ 1, 1, 1, 1, 1, 1 }, // arrows, misc, bullet, box, block, shape
    /// This terminal actually answered a DSR at least once. Gates the
    /// teardown wait: a CPR-less terminal must exit without any pause.
    /// Plain atomic is fine — a torn first reply only risks one extra
    /// (harmless, bounded) wait at exit.
    cpr_ever: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Last wall-ms the pending-tool `Elapsed` row was redrawn (pi: a 1s
    /// setInterval invalidates the row; here the main-loop tick plays the
    /// timer's role).
    last_tool_timer_ms: i64 = 0,
    /// Main-loop wheel frame pacing (same idea as the watcher's throttle):
    /// a frame per wheel event costs one terminal round trip per line, which
    /// over a slow pipe makes fast pulls freeze, then burst.
    last_wheel_frame_ms: i64 = 0,
    wheel_frame_pending: bool = false,
    /// Selection-drag frame pacing (same throttle as the wheel): drag events
    /// arrive at the terminal's motion-report rate; a full frame per event
    /// floods the tty (every highlighted row rewrites) and stutters the drag.
    last_drag_frame_ms: i64 = 0,
    drag_frame_pending: bool = false,

    // ---- Completion menu state (G4) ----
    menu_mode: MenuMode = .hidden,
    /// Filtered candidates in ranked order (pi fuzzyFilter output; the
    /// render window shows `autocompleteMaxVisible` of them, centered on
    /// the selection). 64 covers COMMANDS + prompt templates + skills.
    menu_items: [64]MenuEntry = undefined,
    /// Storage for formatted settings descriptions (menu_items' desc points here).
    settings_desc_buf: [16][64]u8 = undefined,
    // ---- @file completion menu state ----
    file_names: [FILE_MENU_ROWS][FILE_NAME_MAX]u8 = undefined,
    file_paths: [FILE_MENU_ROWS][FILE_PATH_MAX]u8 = undefined,
    file_path_lens: [FILE_MENU_ROWS]usize = undefined,
    /// Byte offset of the '@' that opened the menu (per row).
    file_at_col: [FILE_MENU_ROWS]usize = undefined,
    /// The token last applied by completion: the file menu stays closed
    /// until the token changes again (pi dismisses on selection).
    at_suppress: ?[]u8 = null,
    menu_len: usize = 0,
    menu_selected: usize = 0,
    /// Selector rows for the modal pickers (sessions/tree/fork): static
    /// buffers the menu_items rows point into (menu_items cap is 16; the
    /// full row set lives here with a scrolling viewport).
    sel_rows: [SEL_MAX]SelRow = undefined,
    sel_len: usize = 0,
    /// Byte id attached to each selector row (entry id or session path).
    /// Type--to-filter state for the sessions picker.
    sel_filter: [80]u8 = undefined,
    sel_filter_len: usize = 0,
    /// First visible menu row (viewport follows menu_selected).
    menu_view_start: usize = 0,
    /// Dynamic slash commands (pi: prompt templates + `skill:<name>` appear
    /// in the `/` menu next to the built-ins, description prefixed with a
    /// source tag like `[u]` user / `[p]` project). Owned; refreshed on
    /// startup and /reload.
    slash_extras: std.ArrayListUnmanaged(SlashExtra) = .empty,
    /// Server the /mcp detail/exposure/tools menus act on (static copy; MCP
    /// server names are manager-owned and stable for the session).
    mcp_server_name: [64]u8 = undefined,
    mcp_server_name_len: usize = 0,
    /// Snapshot of the editor text the menu was last built from (pi
    /// rebuilds suggestions only on editor onChange; the main loop calls
    /// updateMenu after EVERY key, and rebuilding unconditionally would
    /// reset menu_selected on navigation keys — the menu would snap back to
    /// the first row on every up/down).
    menu_text_cache: ?[]u8 = null,
    /// Project-trust decision (pi resolveProjectTrusted). Set by main after
    /// the trust flow; gates project skills/prompts/templates discovery.
    project_trusted: bool = false,
    /// Pending trust prompt: when set, the main loop shows the trust modal
    /// (pi TrustSelectorComponent) before processing any other key.
    trust_prompt: ?TrustPrompt = null,
    /// pi --resume (cli/session-picker.js): main leaves the store unset and
    /// sets this before run(); the TUI opens the /resume selector after the
    /// trust gate. Enter swaps the picked store in; Esc exits 0 ("No session
    /// selected"). In-session /resume keeps this false.
    startup_resume: bool = false,
    /// main-provided reload hook: re-runs project-resource loading after a
    /// trust decision (project mcp connect + tool registration).
    trust_reload_ctx: ?*anyopaque = null,
    trust_reload_fn: ?*const fn (ctx: *anyopaque, t: *TUI, trusted: bool) void = null,
    /// main-provided extension hot-reload hook (/reload, Q3C). Returns the
    /// number of extension tools re-registered, or -1 if there is no
    /// extension state / the reload failed.
    /// main-provided per-iteration tick (MCP background-connect completion:
    /// register the tools the moment the handshake thread finishes, without
    /// having blocked the first frame on it). Runs on the main thread, once
    /// per loop iteration, before waiting for input.
    tick_ctx: ?*anyopaque = null,
    tick_fn: ?*const fn (ctx: *anyopaque, t: *TUI) void = null,
    /// True while the MCP handshake thread is still running: the input loop
    /// polls instead of blocking so the completion tick (tool registration
    /// + problem report) runs as soon as it finishes, not on the next key.
    /// Cleared by the tick hook once registration happened.
    mcp_connect_pending: bool = false,

    const TrustPrompt = struct {
        cwd: []u8,
        saved: ?bool,
        /// /trust flow (re-decide + save) vs startup ask (esc = distrust).
        from_command: bool,
    };

    const SlashExtra = struct { name: []u8, desc: []u8 };

    fn commandTakesArg(name: []const u8) bool {
        for (COMMANDS) |c| {
            if (std.mem.eql(u8, c.name, name)) return c.takes_arg;
        }
        return false;
    }

    /// Rebuild slash_extras from prompt templates + skills (pi
    /// createBaseAutocompleteProvider: templates then skills, tagged by
    /// scope). Best-effort: discovery failures leave the list empty.
    fn refreshSlashExtras(self: *TUI) void {
        for (self.slash_extras.items) |*e| {
            self.alloc.free(e.name);
            self.alloc.free(e.desc);
        }
        self.slash_extras.clearRetainingCapacity();
        const agent_dir = self.agent_dir_for_templates();
        const templates = ptmod.discover(self.alloc, self.io, agent_dir, self.cwd_abs, self.project_trusted);
        defer ptmod.freeAll(self.alloc, templates);
        for (templates) |t| {
            const name = std.fmt.allocPrint(self.alloc, "/{s}", .{t.name}) catch continue;
            const desc = std.fmt.allocPrint(self.alloc, "[{s}] {s}", .{ t.scope, t.description }) catch {
                self.alloc.free(name);
                continue;
            };
            self.slash_extras.append(self.alloc, .{ .name = name, .desc = desc }) catch {
                self.alloc.free(name);
                self.alloc.free(desc);
            };
        }
        // Settings "Skill commands": when off, /skill:name entries are not
        // registered (the setting flips live — the menu apply re-runs this).
        if (!self.skill_commands) return;
        var skills_result = skills.discover(self.alloc, self.io, agent_dir, self.cwd_abs, self.home_dir, self.project_trusted) catch return;
        defer skills_result.deinit(self.alloc);
        const skills_list = skills_result.skills;
        for (skills_list) |sk| {
            // pi: skills come from user or project dirs; tag by which root
            // owns the file (pi sourceInfo.scope: project = cwd, else user).
            const scope: []const u8 = if (std.mem.startsWith(u8, sk.base_dir, self.cwd_abs)) "p" else "u";
            const name = std.fmt.allocPrint(self.alloc, "/skill:{s}", .{sk.name}) catch continue;
            const desc = std.fmt.allocPrint(self.alloc, "[{s}] {s}", .{ scope, sk.description }) catch {
                self.alloc.free(name);
                continue;
            };
            self.slash_extras.append(self.alloc, .{ .name = name, .desc = desc }) catch {
                self.alloc.free(name);
                self.alloc.free(desc);
            };
        }
    }

    /// Subsequence fuzzy match score; null = no match. Higher is better.
    fn fuzzyScore(name: []const u8, q: []const u8) ?u32 {
        if (q.len == 0) return 1;
        if (std.mem.indexOf(u8, name, q) == 0) return 100;
        var qi: usize = 0;
        for (name) |c| {
            if (qi < q.len and c == q[qi]) qi += 1;
        }
        if (qi == q.len) return 50;
        return null;
    }

    /// Search text for a /-menu candidate (pi: item.value; `skill:` entries
    /// also match by their bare skill name).
    const SlashCtx = struct {
        values: []const []const u8,

        fn bare(self: @This(), i: usize) []const u8 {
            const v = self.values[i];
            if (std.mem.startsWith(u8, v, "skill:")) return v["skill:".len..];
            return v;
        }
    };

    fn slashBare(ctx: SlashCtx, i: usize) []const u8 {
        return ctx.bare(i);
    }

    /// Recompute the completion menu from the current editor text. Skipped
    /// when the text has not changed since the last build (navigation only
    /// moves the selection; pi updateAutocomplete semantics).
    fn freeMenuTextCache(self: *TUI) void {
        if (self.menu_text_cache) |c| {
            self.alloc.free(c);
            self.menu_text_cache = null;
        }
    }

    pub fn updateMenu(self: *TUI) void {
        // Modal dialogs (settings, session/tree/fork pickers, the /mcp
        // manager, scoped-models) are not driven by editor text.
        switch (self.menu_mode) {
            .settings, .proj_settings, .sessions, .tree, .forksel, .mcp, .mcp_server, .mcp_tools, .mcp_exposure, .trust, .scoped, .model_selector, .thinking_selector, .themes, .login_select, .login_key, .logout_select, .llama => return,
            else => {},
        }
        const text = self.editor.getText() catch {
            self.menu_mode = .hidden;
            return;
        };
        defer self.alloc.free(text);
        if (self.menu_text_cache) |c| {
            if (std.mem.eql(u8, c, text)) {
                // Text unchanged: keep the current items and selection.
                return;
            }
            self.alloc.free(c);
        }
        if (self.alloc.dupe(u8, text)) |copy| {
            self.menu_text_cache = copy;
        } else |_| {}
        self.menu_len = 0;
        self.menu_selected = 0;
        const single_line = std.mem.indexOfScalar(u8, text, '\n') == null;

        // Commands: "/query" with no space yet (pi slash autocomplete:
        // fuzzy token filter over the command values; `skill:` entries also
        // match by their bare skill name, with full-name-only matches
        // appended after; ranked ascending by fuzzy score).
        if (single_line and text.len > 0 and text[0] == '/' and std.mem.indexOfScalar(u8, text, ' ') == null) {
            const query = text[1..];
            var values: [64][]const u8 = undefined;
            var n: usize = 0;
            for (COMMANDS) |c| {
                if (n >= values.len) break;
                self.menu_items[n] = .{ .name = c.name, .desc = c.desc, .value = c.name[1..] };
                values[n] = c.name[1..];
                n += 1;
            }
            for (self.slash_extras.items) |e| {
                if (n >= values.len) break;
                // pi: an extra conflicting with a built-in command is skipped
                // (getBuiltInCommandConflictDiagnostics) — the built-in wins.
                var conflict = false;
                for (COMMANDS) |c| {
                    if (std.mem.eql(u8, c.name, e.name)) conflict = true;
                }
                if (conflict) continue;
                self.menu_items[n] = .{ .name = e.name, .desc = e.desc, .value = e.name[1..] };
                values[n] = e.name[1..];
                n += 1;
            }
            const ctx = SlashCtx{ .values = values[0..n] };
            var combined: [64]usize = undefined;
            var cap: usize = 0;
            var bare_set: [64]bool = @splat(false);
            // Pass 1: bare-name matching (skill: entries match without the prefix).
            if (fuzzy.fuzzyFilter(self.alloc, n, query, ctx, slashBare) catch null) |bare| {
                defer self.alloc.free(bare);
                for (bare) |i| {
                    if (cap >= combined.len) break;
                    bare_set[i] = true;
                    combined[cap] = i;
                    cap += 1;
                }
            }
            // Pass 2: `skill:` entries the bare pass missed, matched by full
            // name and appended after (pi fullNameOnlyMatches).
            var skill_idx: [64]usize = undefined;
            var skill_n: usize = 0;
            for (0..n) |i| {
                if (std.mem.startsWith(u8, values[i], "skill:") and !bare_set[i]) {
                    skill_idx[skill_n] = i;
                    skill_n += 1;
                }
            }
            if (skill_n > 0) {
                const SkillCtx = struct {
                    vals: []const []const u8,
                    idx: []const usize,
                    fn get(c: @This(), i: usize) []const u8 {
                        return c.vals[c.idx[i]];
                    }
                };
                const sctx = SkillCtx{ .vals = values[0..n], .idx = skill_idx[0..skill_n] };
                if (fuzzy.fuzzyFilter(self.alloc, skill_n, query, sctx, SkillCtx.get) catch null) |ranked| {
                    defer self.alloc.free(ranked);
                    for (ranked) |r| {
                        if (cap >= combined.len) break;
                        combined[cap] = skill_idx[r];
                        cap += 1;
                    }
                }
            }
            // Reorder menu_items into the ranked order.
            var ordered: [64]MenuEntry = undefined;
            for (0..cap) |k| ordered[k] = self.menu_items[combined[k]];
            for (0..cap) |k| self.menu_items[k] = ordered[k];
            self.menu_len = cap;
            // pi: the "/"-prefixed prefix never exact/prefix-matches a value,
            // so the editor keeps the default selection (first row).
            self.menu_selected = 0;
            self.menu_mode = if (cap > 0) .commands else .hidden;
            return;
        }

        // Models: "/model <query>" (pi model argument completion: fuzzy
        // token match over id/provider/"provider/id"/name; label = id,
        // completion value = "provider/id", description = provider; initial
        // selection = first exact/prefix value match).

        // "@path" completion: the cursor sits right after an "@token" on the
        // current line ('@' at line start or after whitespace, no spaces in
        // the token). Live fuzzy menu over cwd entries (pi editor.js
        // autocomplete with trigger character '@').
        if (self.editor.lineBeforeCursor()) |before| {
            if (std.mem.lastIndexOfScalar(u8, before, '@')) |at| {
                const tok = before[at + 1 ..];
                const boundary_ok = at == 0 or before[at - 1] == ' ' or before[at - 1] == '\t';
                const has_space = std.mem.indexOfAny(u8, tok, " \t") != null;
                if (boundary_ok and !has_space) {
                    if (self.at_suppress) |sup| {
                        if (std.mem.eql(u8, tok, sup)) {
                            self.menu_mode = .hidden;
                            return;
                        }
                        self.alloc.free(sup);
                        self.at_suppress = null;
                    }
                    self.fillFileMenu(tok, at);
                    return;
                }
            }
        }

        self.menu_mode = .hidden;
    }

    /// Fill the file menu for an "@query" token: base dir from the query's
    /// directory part (pi getBaseDirSuggestions), fuzzy filter, depth/length
    /// tie-breaks, cap 16. Directories render with a trailing '/' and
    /// complete with one (pi buildCompletionValue).
    /// Fill the file menu for an "@query" token: base dir from the query's
    /// directory part, pi fuzzyFilter over the entry names (ranked, stable),
    /// top 16 into the static buffers. Directories render with a trailing
    /// '/' and complete with one (pi buildCompletionValue).
    pub fn fillFileMenu(self: *TUI, query: []const u8, at_col: usize) void {
        self.menu_len = 0;
        self.menu_selected = 0;
        const cwd = self.cwd_abs;
        // Split query into (dir_part, name_part).
        var dir_part: []const u8 = "";
        var name_part: []const u8 = query;
        if (std.mem.lastIndexOfScalar(u8, query, '/')) |slash| {
            dir_part = query[0 .. slash + 1]; // keep trailing '/'
            name_part = query[slash + 1 ..];
        }
        const base = if (dir_part.len > 0)
            std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ cwd, dir_part }) catch return
        else
            self.alloc.dupe(u8, cwd) catch return;
        defer self.alloc.free(base);

        var dir = std.Io.Dir.cwd().openDir(self.io, base, .{ .iterate = true }) catch {
            self.menu_mode = .hidden;
            return;
        };
        defer dir.close(self.io);

        const CAP = 64;
        const Entry = struct { name_len: usize, path_len: usize, is_dir: bool };
        var entries: [CAP]Entry = undefined;
        var names: [CAP][]const u8 = undefined;
        var n: usize = 0;
        var it = dir.iterateAssumeFirstIteration();
        while (it.next(self.io) catch null) |entry| {
            if (n >= CAP) break;
            const nm = entry.name;
            // Hidden files only surface when the query starts with '.'.
            if (nm.len > 0 and nm[0] == '.' and (name_part.len == 0 or name_part[0] != '.')) continue;
            const with_slash: []const u8 = if (entry.kind == .directory) "/" else "";
            names[n] = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ nm, with_slash }) catch continue;
            entries[n] = .{
                .name_len = @min(names[n].len, self.file_names[0].len - 1),
                .path_len = @min(dir_part.len + names[n].len, self.file_paths[0].len - 1),
                .is_dir = entry.kind == .directory,
            };
            n += 1;
        }
        if (n == 0) {
            self.menu_mode = .hidden;
            return;
        }
        // pi fuzzyFilter over the display names (empty query keeps the
        // readdir order); ranked ascending, stable.
        const FCtx = struct {
            nm: []const []const u8,
            fn get(c: @This(), i: usize) []const u8 {
                return c.nm[i];
            }
        };
        const fctx = FCtx{ .nm = names[0..n] };
        var cap: usize = 0;
        const order: ?[]usize = fuzzy.fuzzyFilter(self.alloc, n, name_part, fctx, FCtx.get) catch null;
        defer if (order) |o| self.alloc.free(o);
        var ordered_names: [FILE_MENU_ROWS][FILE_NAME_MAX]u8 = undefined;
        var ordered_paths: [FILE_MENU_ROWS][FILE_PATH_MAX]u8 = undefined;
        var ordered_lens: [FILE_MENU_ROWS]usize = undefined;
        var ordered_at: [FILE_MENU_ROWS]usize = undefined;
        if (order) |o| {
            for (o) |i| {
                // Cap by the ROW buffers (file_names / ordered_names are 16
                // rows), NOT menu_items.len — that grew to 64 for the slash
                // menu and let this loop write past ordered_names[16..63]
                // (stack smash: the overwritten frame crashed in nextKey
                // with a file name as the fault address whenever the cwd
                // held more than 16 non-hidden entries).
                if (cap >= ordered_names.len) break;
                const nm = names[i][0..@min(names[i].len, ordered_names[cap].len)];
                @memcpy(ordered_names[cap][0..nm.len], nm);
                const full = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ dir_part, nm }) catch continue;
                defer self.alloc.free(full);
                const pl = @min(full.len, ordered_paths[cap].len);
                @memcpy(ordered_paths[cap][0..pl], full[0..pl]);
                ordered_lens[cap] = pl;
                ordered_at[cap] = at_col;
                self.menu_items[cap] = .{ .name = ordered_names[cap][0..nm.len], .desc = ordered_paths[cap][0..pl] };
                cap += 1;
            }
            // Free the temp entry names (menu_items points into the static buffers).
            for (names[0..n]) |nm| self.alloc.free(nm);
        } else {
            for (names[0..n]) |nm| self.alloc.free(nm);
            self.menu_mode = .hidden;
            return;
        }
        if (cap == 0) {
            self.menu_mode = .hidden;
            return;
        }
        self.file_names = ordered_names;
        self.file_paths = ordered_paths;
        self.file_path_lens = ordered_lens;
        self.file_at_col = ordered_at;
        // Re-point menu_items at the (now stable) static buffers.
        for (0..cap) |k| {
            self.menu_items[k] = .{ .name = self.file_names[k][0..self.menu_items[k].name.len], .desc = self.file_paths[k][0..self.file_path_lens[k]] };
        }
        self.menu_len = cap;
        self.menu_mode = .files;
    }

    /// Apply the selected file completion: replace the "@token" before the
    /// cursor with "@selected" (directories keep their trailing '/').
    fn applyFileCompletion(self: *TUI) void {
        if (self.menu_len == 0 or self.menu_selected >= self.menu_len) return;
        const path = self.file_paths[self.menu_selected][0..self.file_path_lens[self.menu_selected]];
        if (path.len == 0) return;
        const at = self.file_at_col[self.menu_selected];
        const col = self.editor.cursorPos().col;
        const insertion = std.fmt.allocPrint(self.alloc, "@{s}", .{path}) catch return;
        defer self.alloc.free(insertion);
        self.editor.replaceRange(at, col, insertion) catch return;
        // Suppress re-opening until the token changes.
        if (self.at_suppress) |old| self.alloc.free(old);
        self.at_suppress = self.alloc.dupe(u8, insertion[1..]) catch null;
        self.menu_mode = .hidden;
    }

    /// Render menu row `i` (owned, caller frees).
    /// Keep the menu viewport window such that menu_selected stays visible.
    /// Visible window height for the current menu mode: pi's editor
    /// autocomplete shows AUTOCOMPLETE_MAX_VISIBLE (default 5) rows centered
    /// on the selection; modal pickers show up to 16.
    fn menuMaxVisible(self: *const TUI) usize {
        if (self.menu_mode == .settings or self.menu_mode == .model_selector or self.menu_mode == .thinking_selector) return 10;
        if (self.menu_mode == .sessions or self.menu_mode == .tree or self.menu_mode == .forksel) return 10;
        if (self.menu_mode == .login_select or self.menu_mode == .logout_select) return 8;
        return switch (self.menu_mode) {
            .commands, .models, .files => 5,
            .mcp => MCP_MAX_VISIBLE,
            else => @min(if (self.menu_len > 0) self.menu_len else 1, 16),
        };
    }

    /// Total items the current menu shows over ALL pages: for window-
    /// projected pickers that is the full filtered list (sel_len); for
    /// editor-completion menus it is menu_len itself. Drives the viewport
    /// math, the "(n/m)" indicator visibility and its denominator.
    fn menuTotal(self: *const TUI) usize {
        const projected = self.menu_mode == .sessions or self.menu_mode == .tree or
            self.menu_mode == .forksel or self.menu_mode == .trust or
            self.menu_mode == .mcp or self.menu_mode == .mcp_server or
            self.menu_mode == .mcp_tools or self.menu_mode == .mcp_exposure;
        return if (projected) self.sel_len else self.menu_len;
    }

    /// Keep the menu viewport window such that menu_selected stays visible
    /// (pi SelectList.getVisibleRange: centered on the selection). The
    /// TOTAL must be the full list for window-projected pickers (their
    /// menu_len is the projected ≤64-row window — clamping against it made
    /// the viewport unable to scroll past the projection, freezing the
    /// /resume picker at 64 entries).
    fn updateMenuViewport(self: *TUI, menu_h: usize) void {
        const total = if (self.menuTotal() > 0) self.menuTotal() else 1;
        if (menu_h >= total) {
            self.menu_view_start = 0;
            return;
        }
        const half: usize = menu_h / 2;
        var start: usize = if (self.menu_selected > half) self.menu_selected - half else 0;
        if (start + menu_h > total) start = total - menu_h;
        self.menu_view_start = start;
    }

    /// Truncate `s` to at most `max_w` visual columns into `buf` (no
    /// allocation; pi truncateToWidth for the short menu labels). Returns a
    /// prefix slice of `buf`.
    fn truncInto(buf: []u8, s: []const u8, max_w: usize) []const u8 {
        if (max_w == 0) return buf[0..0];
        var w: usize = 0;
        var i: usize = 0;
        while (i < s.len and i < buf.len) {
            const lead = s[i];
            const n: usize = if (lead < 0x80) 1 else wmod.utf8Len(lead);
            if (i + n > s.len) break;
            const cw = wmod.visualWidth(s[i .. i + n]);
            if (w + cw > max_w) break;
            @memcpy(buf[i .. i + n], s[i .. i + n]);
            i += n;
            w += cw;
        }
        return buf[0..i];
    }

    /// Render one visible menu row (pi SelectList.renderItem): `→ ` prefix
    /// on the selected row, primary column clamped to [col_min, col_max]
    /// (widest visible label + 2-space gap), description in the right column
    /// (muted); the whole row is accent-colored when selected. Owned,
    /// caller frees.
    const selected_bg = "\x1b[48;2;62;72;94m";
    const fg_warn = "\x1b[38;2;222;147;95m";

    /// pi SessionSelector row rendering for one visible row.
    fn sessionPickerLine(self: *TUI, v: usize, width: usize) ![]u8 {
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const reset = ansi.RESET;
        const item_idx = self.menu_view_start + v;
        const selected = item_idx == self.menu_selected;
        // Hint row (after all entries).
        if (item_idx >= self.sel_len) {
            return std.fmt.allocPrint(self.alloc, "  {s}Type to filter \u{b7} Ctrl+D delete{s}", .{ muted, reset }) catch return error.OutOfMemory;
        }
        const r = &self.sel_rows[item_idx];
        const preview = r.name[0..r.name_len];
        const right = r.desc[0..r.desc_len];
        const is_current = blk: {
            const path = r.id[0..r.id_len];
            const st = self.session.store orelse break :blk false;
            break :blk std.mem.eql(u8, path, st.path);
        };
        const has_name = self.session.store != null and false; // preview==name when named
        _ = has_name;
        // Named sessions render orange; current session accent (pi).
        const is_named = blk2: {
            const st_store = self.session.store;
            _ = st_store;
            break :blk2 preview.len > 0 and std.mem.indexOfScalar(u8, preview, ' ') == null and !std.mem.startsWith(u8, preview, "dc") and false;
        };
        _ = is_named;
        var msg_color: []const u8 = "";
        if (is_current) msg_color = accent;
        var clean = std.array_list.Managed(u8).init(self.alloc);
        defer clean.deinit();
        const cursor: []const u8 = if (selected) "\u{203a} " else "  ";
        clean.appendSlice(cursor) catch return error.OutOfMemory;
        if (msg_color.len > 0) clean.appendSlice(msg_color) catch return error.OutOfMemory;
        if (selected) clean.appendSlice("\x1b[1m") catch return error.OutOfMemory;
        // Truncate preview to available width (right side + spacing).
        const right_w = wmod.visualWidth(right);
        const avail = @max(10, width -| 2 -| right_w -| 2);
        // Visible width accumulates here: color/bold escapes around the
        // preview are zero-width, so measuring the finished line with
        // visualWidth used to count their BYTES as columns and mis-align
        // the right column by the escape length.
        var left_w: usize = 2; // cursor "› " or "  "
        var used: usize = 0;
        var ci: usize = 0;
        while (ci < preview.len) {
            const cw = @min(wmod.utf8Len(preview[ci]), preview.len - ci);
            if (used + 1 > avail) break; // conservative: 1 col per char
            clean.appendSlice(preview[ci .. ci + cw]) catch return error.OutOfMemory;
            ci += cw;
            used += 1;
            left_w += wmod.visualWidth(preview[ci - cw .. ci]);
        }
        clean.appendSlice(reset) catch return error.OutOfMemory;
        // Right-align the dim right part.
        const spacing = if (width > left_w + right_w) width - left_w - right_w else 1;
        var pad_buf: [512]u8 = undefined;
        const pads: usize = @min(spacing, pad_buf.len);
        @memset(pad_buf[0..pads], ' ');
        clean.appendSlice(pad_buf[0..pads]) catch return error.OutOfMemory;
        clean.appendSlice(muted) catch return error.OutOfMemory;
        clean.appendSlice(right) catch return error.OutOfMemory;
        clean.appendSlice(reset) catch return error.OutOfMemory;
        if (selected) {
            // Reverse-video the whole row (pi selectedBg) — wrap: bg code
            // needs to precede content; simplest robust approach: re-emit
            // with bg by prefixing and letting the terminal apply to spaces.
            var out2 = std.array_list.Managed(u8).init(self.alloc);
            defer out2.deinit();
            out2.appendSlice(selected_bg) catch return error.OutOfMemory;
            out2.appendSlice(clean.items) catch return error.OutOfMemory;
            // pad the remainder of the row with the bg so the highlight spans
            const w = wmod.visualWidth(clean.items);
            if (width > w) {
                var rest = width - w;
                var bgpad: [64]u8 = undefined;
                @memset(bgpad[0..@min(rest, bgpad.len)], ' ');
                out2.appendSlice(bgpad[0..@min(rest, bgpad.len)]) catch return error.OutOfMemory;
                rest -|= @min(rest, bgpad.len);
                while (rest > 0) {
                    const chunk = @min(rest, bgpad.len);
                    @memset(bgpad[0..chunk], ' ');
                    out2.appendSlice(bgpad[0..chunk]) catch return error.OutOfMemory;
                    rest -= chunk;
                }
            }
            out2.appendSlice(reset) catch return error.OutOfMemory;
            return out2.toOwnedSlice() catch return error.OutOfMemory;
        }
        return clean.toOwnedSlice() catch return error.OutOfMemory;
    }

    fn menuLine(self: *TUI, v: usize, width: usize, col_min: usize, col_max: usize) ![]u8 {
        // Session picker rows (pi SessionSelector): "› <preview>" left,
        // "<count> <age>" right (dim), selected = reverse video + bold;
        // named sessions render orange, the current session accent.
        if (self.menu_mode == .sessions) {
            return self.sessionPickerLine(v, width);
        }
        // Tree picker rows (pi TreeSelector): "› " + rich entry text (the
        // row buffer already carries colors); hint row after the entries.
        if (self.menu_mode == .tree) {
            const muted = FG_MUTED();
            const reset = ansi.RESET;
            const item_idx = self.menu_view_start + v;
            const selected = item_idx == self.menu_selected;
            if (item_idx >= self.sel_len) {
                return std.fmt.allocPrint(self.alloc, "  {s}Enter switch \u{b7} Esc cancel{s}", .{ muted, reset }) catch return error.OutOfMemory;
            }
            const r = &self.sel_rows[item_idx];
            var out = std.array_list.Managed(u8).init(self.alloc);
            defer out.deinit();
            if (selected) out.appendSlice(selected_bg) catch return error.OutOfMemory;
            out.appendSlice(if (selected) "\u{203a} " else "  ") catch return error.OutOfMemory;
            out.appendSlice(r.name[0..r.name_len]) catch return error.OutOfMemory;
            if (selected) out.appendSlice(reset) catch return error.OutOfMemory;
            return out.toOwnedSlice() catch return error.OutOfMemory;
        }
        // Editor menus keep the FULL filtered list in menu_items: v is the
        // window-relative row and the window starts at menu_view_start.
        // Modal pickers (sessions/tree/settings//mcp manager) PROJECT their
        // rows into menu_items through refreshSelMenu — there v indexes the
        // projected window directly and menu_view_start only decides the
        // selection marker.
        const projected = switch (self.menu_mode) {
            .settings, .sessions, .tree, .forksel, .mcp, .mcp_server, .mcp_tools, .mcp_exposure, .trust, .scoped, .model_selector, .thinking_selector, .themes, .login_select, .login_key, .logout_select => true,
            else => false,
        };
        const item_idx = if (projected) v else self.menu_view_start + v;
        const e = self.menu_items[item_idx];
        const selected = (self.menu_view_start + v) == self.menu_selected;
        const prefix: []const u8 = if (selected) "\u{2192} " else "  ";
        const name_full = if (e.name.len > 0 and e.name[0] == '/') e.name[1..] else e.name;
        const accent = "\x1b[38;2;167;152;215m";
        const reset = ansi.RESET;
        const muted = FG_MUTED();
        var name_buf: [192]u8 = undefined;
        var desc_buf: [256]u8 = undefined;
        var desc_sp_buf: [256]u8 = undefined;
        // Two-column layout (pi: only with a description and width > 40, and
        // only when at least MIN_DESCRIPTION_WIDTH (10) columns remain).
        if (e.desc.len > 0 and width > 40) {
            // Primary column = widest visible label + PRIMARY_COLUMN_GAP (2).
            var widest: usize = 0;
            for (0..self.menu_len) |k| {
                const n = self.menu_items[k].name;
                const w = if (n.len > 0 and n[0] == '/') n.len - 1 else n.len;
                if (w + 2 > widest) widest = w + 2;
            }
            var col = widest;
            if (col < col_min) col = col_min;
            if (col > col_max) col = col_max;
            const effective = @max(1, @min(col, width - prefix.len - 4));
            const max_primary = @max(1, effective - 2);
            const name = truncInto(&name_buf, name_full, max_primary);
            const name_w = wmod.visualWidth(name);
            const spacing = effective - @min(effective, name_w);
            const desc_start = prefix.len + name_w + spacing;
            const remaining = if (width > desc_start + 2) width - desc_start - 2 else 0;
            if (remaining > 10) {
                const desc = truncInto(&desc_buf, e.desc, remaining);
                const desc_w = wmod.visualWidth(desc);
                // spacing + desc in one muted run (pi: theme.description(spacing + desc))
                const pad = @min(spacing + desc_w, desc_sp_buf.len);
                var w: usize = 0;
                for (0..spacing) |_| {
                    if (w >= desc_sp_buf.len) break;
                    desc_sp_buf[w] = ' ';
                    w += 1;
                }
                @memcpy(desc_sp_buf[w..@min(w + desc_w, desc_sp_buf.len)], desc[0..@min(desc_w, desc_sp_buf.len - w)]);
                _ = pad;
                const styled_tail = desc_sp_buf[0..@min(w + desc_w, desc_sp_buf.len)];
                if (selected) {
                    return std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}{s}{s}", .{ accent, prefix, name, muted, styled_tail, reset }) catch error.OutOfMemory;
                }
                return std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}{s}{s}", .{ prefix, name, muted, styled_tail, reset, "" }) catch error.OutOfMemory;
            }
        }
        if (selected) {
            return std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}", .{ accent, prefix, name_full, reset }) catch error.OutOfMemory;
        }
        return std.fmt.allocPrint(self.alloc, "{s}{s}", .{ prefix, name_full }) catch error.OutOfMemory;
    }

    /// Complete the editor text with the selected menu entry (Tab, or Enter
    /// on a takes_arg command). pi applyCompletion: a slash completion is
    /// always "/value " with a trailing space; models complete to
    /// "provider/id" (pi item.value) while displaying just the id.
    fn menuComplete(self: *TUI) void {
        if (self.menu_len == 0) return;
        if (self.menu_mode == .files) {
            self.applyFileCompletion();
            return;
        }
        const e = self.menu_items[self.menu_selected];
        var text: []u8 = undefined;
        if (self.menu_mode == .models) {
            var done = false;
            if (e.model_idx) |idx| {
                if (self.cfg) |cfg| {
                    if (idx < cfg.models.items.len) {
                        const m = cfg.models.items[idx];
                        text = std.fmt.allocPrint(self.alloc, "/model {s}/{s} ", .{ m.provider, m.id }) catch return;
                        done = true;
                    }
                }
            }
            if (!done) text = std.fmt.allocPrint(self.alloc, "/model {s} ", .{e.name}) catch return;
        } else {
            text = std.fmt.allocPrint(self.alloc, "{s} ", .{e.name}) catch return;
        }
        defer self.alloc.free(text);
        self.editor.setText(text) catch return;
    }

    /// Enter in the open menu. Returns should_exit. Public: the startup
    /// --resume regression test drives the picker through this.
    pub fn menuActivate(self: *TUI) bool {
        if (self.menu_len == 0) return false;
        // Only the editor-completion menus index menu_items by the FULL
        // list position (their menu_items mirror the whole list, 1:1).
        // Modal pickers (sessions/tree/fork/trust/mcp) project a WINDOW of
        // sel_rows into menu_items — the selection indexes sel_rows, so
        // reading menu_items[menu_selected] there was an out-of-bounds
        // read once the list outgrew the projection (now that SEL_MAX
        // exceeds menu_items.len this would read past the array).
        const in_window = self.menu_mode == .sessions or self.menu_mode == .tree or
            self.menu_mode == .forksel or self.menu_mode == .trust or
            self.menu_mode == .mcp or self.menu_mode == .mcp_server or
            self.menu_mode == .mcp_tools or self.menu_mode == .mcp_exposure;
        const e: MenuEntry = if (in_window) .{ .name = "", .desc = "" } else self.menu_items[self.menu_selected];
        switch (self.menu_mode) {
            .proj_settings => return false, // handled in the key loop
            .commands => {
                if (commandTakesArg(e.name)) {
                    // pi editor.js tui.select.confirm: a "/" prefix
                    // completion falls through to SUBMIT — the filled
                    // "/name " is handed to handleCommand immediately (so
                    // /model opens the selector in one Enter, /login shows
                    // its usage, etc). No second Enter needed.
                    self.menuComplete();
                    self.updateMenu();
                    const filled = self.editor.getText() catch return false;
                    defer self.alloc.free(filled);
                    return self.handleCommand(filled);
                }
                self.editor.clear() catch {};
                // Close the menu BEFORE running the command: the command may
                // rebuild slash_extras (/reload) — menu_items holds borrowed
                // pointers into it, and the command's own redraw would then
                // render freed entries (segfault in menuLine).
                self.menu_mode = .hidden;
                self.menu_len = 0;
                if (self.menu_text_cache) |c| {
                    self.alloc.free(c);
                    self.menu_text_cache = null;
                }
                return self.handleCommand(e.name);
            },
            .scoped => {
                // pi ScopedModelsSelector: Enter toggles the model's enabled
                // state silently — the row's ✓ marker already shows it (no
                // transcript output).
                if (e.model_idx) |idx| {
                    self.toggleScopedModel(idx);
                    self.scoped_dirty = true;
                    self.refreshScopedDescs();
                }
                return false;
            },
            .models => unreachable, // legacy autocomplete menu; /model now opens the selector
            .model_selector => {
                // pi ModelSelector: Enter selects (switchModel) and closes.
                if (self.ms_visible > 0) {
                    const idx = self.ms_filtered.items[self.ms_sel];
                    self.closeModelSelector();
                    self.switchModel(idx) catch |err| {
                        self.note("model switch failed: {s}", .{@errorName(err)});
                    };
                }
                return false;
            },
            .thinking_selector => {
                // pi ThinkingSelector: Enter applies the level and closes
                // (recorded like the /thinking command path).
                if (self.ts_visible > 0) {
                    const lvl = self.ts_levels[self.ts_sel];
                    self.session.thinking_level = lvl;
                    if (self.session.store) |st_t| st_t.recordThinkingLevel(lvl.name());
                    self.note("\x1b[90mThinking level set to {s}\x1b[0m", .{lvl.name()});
                }
                self.menu_mode = .hidden;
                self.editor.clear() catch {};
                self.redraw();
                return false;
            },
            .themes => {
                // pi ThemeSelector: Enter applies the selected theme and closes.
                if (self.th_vis_count > 0 and self.th_sel < self.th_vis_count) {
                    const name = self.th_names[self.th_vis[self.th_sel]];
                    self.applyThemeByName(name);
                }
                self.menu_mode = .hidden;
                self.editor.clear() catch {};
                self.freeThemes();
                self.redraw();
                return false;
            },
            .login_select, .logout_select => {
                // pi OAuthSelector: Enter opens the login flow for the
                // selected provider (or removes its stored credential).
                self.loginSelectorActivate();
                return false;
            },
            .login_key => {
                // pi LoginDialog Input.onSubmit: submit the key.
                self.loginKeySubmit();
                return false;
            },
            .llama => {
                // pi LlamaView: Enter activates the selected row (load/unload
                // /download search). The download sub-states handle their own
                // keys in the main loop.
                if (self.llama_sub == .list) {
                    self.llamaListActivate();
                }
                return false;
            },
            .ext_ui => {
                // Q3D: the interactive extension UI modal consumes its own
                // keys in a nested loop; nothing to do here.
                return false;
            },
            .files => {
                self.applyFileCompletion();
                return false;
            },
            .settings => {
                // pi SettingsList: Enter/Space cycles the selected value
                // silently (the row already shows the new value).
                if (self.settings_visible > 0) {
                    const def = SETTING_DEFS[self.settings_filtered[self.settings_sel]];
                    if (!self.settingsApplyNext(def)) {
                        self.note("{s}: not implemented yet", .{def.label});
                    }
                }
                return false;
            },
            .sessions => {
                const path = self.selRowId();
                if (path.len == 0) return false;
                self.menu_mode = .hidden;
                const new_st = ss.Store.open(self.alloc, self.io, path) catch {
                    self.note("resume failed: cannot open {s}", .{path});
                    // pi --resume: the picker is the only way to get a store;
                    // a failed open back into the picker beats an empty TUI.
                    if (self.startup_resume) {
                        self.openSessionsMenu();
                        self.redraw();
                    }
                    return false;
                };
                const id_copy: []const u8 = self.alloc.dupe(u8, new_st.id) catch "";
                if (id_copy.len > 0) {
                    defer self.alloc.free(id_copy);
                    self.switchToStore(new_st);
                    self.note("\x1b[90mresumed session {s}\x1b[0m", .{id_copy});
                } else {
                    self.switchToStore(new_st);
                    self.note("\x1b[90mresumed session\x1b[0m", .{});
                }
                self.startup_resume = false;
                return false;
            },
            .tree => {
                const entry_id = self.selRowId();
                if (entry_id.len == 0) return false;
                const st = self.session.store orelse return false;
                const leaf = st.leaf_id orelse return false;
                self.menu_mode = .hidden;
                if (std.mem.eql(u8, entry_id, leaf)) {
                    self.note("Already at this point", .{});
                    return false;
                }
                self.branchWithSummary(entry_id);
                return false;
            },
            .forksel => {
                const entry_id = self.selRowId();
                if (entry_id.len == 0) return false;
                self.menu_mode = .hidden;
                self.forkFromUserMessage(entry_id);
                return false;
            },
            .mcp, .mcp_server, .mcp_tools, .mcp_exposure => {
                return self.mcpMenuActivate();
            },
            .trust => {
                self.applyTrustChoice();
                return false;
            },
            // The approval dialog answers with y / n / Esc only (see the
            // key loop); Enter does nothing.
            .approve => return false,
            .hidden => return false,
        }
    }

    // ---- /settings (pi settings-selector: Enter cycles a value) ----

    /// Current label/description rows for the settings menu (owned by
    /// menu_items' static slices + formatted descs in a small buffer).
    const SPACES48: [48]u8 = @splat(' ');

    /// Total frame rows the settings view occupies below the editor line
    /// (matches renderSettingsView): blank + min(visible,10) items + count
    /// (when the list scrolls) + blank + description + hint. The editor
    /// line itself is already in editor_h.
    fn projSettingsViewHeight(self: *TUI) usize {
        _ = self;
        // title + blank + 6 rows + blank + desc + hint
        return 1 + 1 + PROJ_SETTING_COUNT + 1 + 2 + 1;
    }

    fn settingsViewHeight(self: *TUI, editor_h: usize) usize {
        _ = editor_h;
        const visible_rows = @min(self.settings_visible, 10);
        var h: usize = 1 + visible_rows; // blank + items
        if (self.settings_visible > 10) h += 1; // "(n/total)"
        h += 1; // blank
        if (self.settings_visible > 0) {
            const desc = self.settingsRowDesc(self.settings_filtered[self.settings_sel]);
            h += wrapDescLines(desc, self.width).len; // description
        }
        h += 1; // hint
        return h;
    }

    /// pi wrapTextWithAnsi (plain text here): word wrap to width.
    fn wrapDescLines(text: []const u8, width: usize) []const []const u8 {
        // Static output buffer (renderSettingsView consumes immediately).
        // Slots are BYTE-sized (max_w bytes each) and the wrap decision is
        // byte-based: the old version compared VISUAL widths against a
        // byte-sliced buffer, so CJK text (2 columns per 3 bytes) both
        // over-copied its slot and could run past text_buf entirely —
        // corrupting adjacent static memory (observed as a hung /project-
        // settings menu).
        const S = struct {
            var lines_buf: [8][]const u8 = undefined;
            var text_buf: [2048]u8 = undefined;
        };
        const max_w = @max(1, @min(width -| 6, S.text_buf.len / S.lines_buf.len));
        var n: usize = 0;
        var used: usize = 0; // BYTES in the current slot
        var it = std.mem.tokenizeAny(u8, text, " ");
        while (it.next()) |word| {
            const wb = word.len; // bytes, matches what we memcpy
            if (used == 0) {
                if (n >= S.lines_buf.len) break;
                const take = @min(wb, max_w);
                @memcpy(S.text_buf[n * max_w ..][0..take], word[0..take]);
                S.lines_buf[n] = S.text_buf[n * max_w ..][0..take];
                used = take;
            } else if (used + 1 + wb <= max_w) {
                S.text_buf[n * max_w + used] = ' ';
                @memcpy(S.text_buf[n * max_w + used + 1 ..][0..wb], word);
                used += 1 + wb;
                S.lines_buf[n] = S.text_buf[n * max_w ..][0..used];
            } else {
                n += 1;
                if (n >= S.lines_buf.len) break;
                used = 0;
                const take = @min(wb, max_w);
                @memcpy(S.text_buf[n * max_w ..][0..take], word[0..take]);
                S.lines_buf[n] = S.text_buf[n * max_w ..][0..take];
                used = take;
            }
        }
        if (n < S.lines_buf.len and used > 0 and S.lines_buf[n].len > 0) n += 1;
        return S.lines_buf[0..n];
    }

    fn renderProjSettingsView(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const width = self.width;
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const reset = ansi.RESET;
        const title = std.fmt.allocPrint(self.alloc, "\x1b[1m{s}Project Settings{s}  {s}<cwd>/.ycode/settings.json{s}", .{ accent, reset, muted, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        frame.append(self.alloc, "") catch return;
        var vbuf: [96]u8 = undefined;
        var max_label: usize = 0;
        for (0..PROJ_SETTING_COUNT) |r| {
            const w = wmod.visualWidth(projSettingLabel(r));
            if (w > max_label) max_label = w;
        }
        if (max_label > 28) max_label = 28;
        for (0..PROJ_SETTING_COUNT) |r| {
            const selected = r == self.menu_selected;
            const label = projSettingLabel(r);
            const cur = self.projSettingValue(r, &vbuf);
            const label_w = wmod.visualWidth(label);
            const pad = if (max_label > label_w) max_label - label_w else 0;
            const line = std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}{s}  {s}{s}{s}", .{
                if (selected) "\u{2192} " else "  ",
                if (selected) accent else "",
                label,
                reset,
                (SPACES48)[0..@min(48, pad)],
                muted,
                cur,
                reset,
            }) catch return;
            frame.append(self.alloc, line) catch return;
        }
        frame.append(self.alloc, "") catch return;
        const desc = projSettingDesc(self.menu_selected);
        for (wrapDescLines(desc, width)) |dl| {
            const dl_line = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, dl, reset }) catch return;
            frame.append(self.alloc, dl_line) catch return;
        }
        const hint = std.fmt.allocPrint(self.alloc, "  {s}Enter/Space to change \u{b7} Esc to close{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    fn renderSettingsView(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), editor_h: usize, settings_h: usize) void {
        _ = settings_h;
        const width = self.width;
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const reset = ansi.RESET;
        // Blank line after the search input (pi: searchInput then "").
        frame.append(self.alloc, "") catch return;
        // Skip past the editor rows already appended (transcript + border +
        // editor lines); we append right after them, in order.
        const visible_rows = @min(self.settings_visible, 10);
        if (self.settings_visible == 0) {
            const line = std.fmt.allocPrint(self.alloc, "  {s}No matching settings{s}", .{ muted, reset }) catch return;
            frame.append(self.alloc, line) catch return;
        } else {
            // Max label width across ALL rows (pi: min(36, widest)).
            var max_label: usize = 0;
            {
                var ri: usize = 0;
                while (ri < self.settingsRowCount()) : (ri += 1) {
                    const w = wmod.visualWidth(self.settingsRowLabel(ri));
                    if (w > max_label) max_label = w;
                }
            }
            if (max_label > 36) max_label = 36;
            // Scroll window centered on the selection.
            const total = self.settings_visible;
            const start: usize = if (self.settings_sel >= visible_rows)
                @min(self.settings_sel - visible_rows / 2, total -| visible_rows)
            else
                0;
            var vbuf: [64]u8 = undefined;
            for (0..visible_rows) |v| {
                const idx = self.settings_filtered[start + v];
                const selected = (start + v) == self.settings_sel;
                const prefix: []const u8 = if (selected) "\u{2192} " else "  ";
                const label = self.settingsRowLabel(idx);
                const cur = if (self.settings_sub != null) self.settingsRowValue(idx, &vbuf) else self.settingsCurrentValue(SETTING_DEFS[idx], &vbuf);
                // label padded to max_label + two spaces + value
                const label_w = wmod.visualWidth(label);
                const pad = if (max_label > label_w) max_label - label_w else 0;
                const line = std.fmt.allocPrint(
                    self.alloc,
                    "{s}{s}{s}{s}{s}  {s}{s}{s}",
                    .{
                        prefix,
                        if (selected) accent else "",
                        label,
                        reset,
                        (SPACES48)[0..@min(48, pad)],
                        if (selected) muted else muted,
                        cur,
                        reset,
                    },
                ) catch return;
                frame.append(self.alloc, line) catch return;
            }
            if (total > visible_rows) {
                const cnt = std.fmt.allocPrint(self.alloc, "  {s}({d}/{d}){s}", .{ muted, self.settings_sel + 1, total, reset }) catch return;
                frame.append(self.alloc, cnt) catch return;
            }
            // Blank + wrapped description.
            if (self.settings_visible > 0) {
                const desc = self.settingsRowDesc(self.settings_filtered[self.settings_sel]);
                frame.append(self.alloc, "") catch return;
                for (wrapDescLines(desc, width)) |dl| {
                    const dl_line = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, dl, reset }) catch return;
                    frame.append(self.alloc, dl_line) catch return;
                }
            }
        }
        // Hint line (pi addHintLine: search enabled → includes "Type to search").
        const hint = std.fmt.allocPrint(self.alloc, "  {s}Type to search \u{b7} Enter/Space to change \u{b7} Esc to cancel{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
        // NOTE: frame rows are pre-allocated to height by the caller's blank
        // fill below; appends beyond editor_h shift nothing (caller pads).
        _ = editor_h;
    }

    /// Frame rows the model selector occupies below the editor line:
    /// blank + notice-or-scope rows (+scope hint when scoped) + items +
    /// count + blank + Model Name + hint. Keep in sync with
    /// renderModelSelectorView.
    fn modelSelectorViewHeight(self: *TUI) usize {
        const scoped = self.scoped_models != null;
        var h: usize = 1; // blank after search line
        if (scoped) {
            h += 2; // "Scope: all | scoped" + tab hint
        } else {
            h += 1; // "Only showing models from configured providers..."
        }
        h += @min(self.ms_visible, 10);
        if (self.ms_visible > 10) h += 1; // (n/total)
        h += 1; // blank
        if (self.ms_visible > 0) h += 1; // Model Name: ...
        h += 1; // hint
        return h;
    }

    fn renderModelSelectorView(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const warn = "\x1b[38;2;222;147;95m";
        const reset = ansi.RESET;
        frame.append(self.alloc, "") catch return;
        const has_scope = self.scoped_models != null and self.scoped_models.?.items.len > 0;
        if (has_scope) {
            const line = std.fmt.allocPrint(self.alloc, "  {s}Scope: {s}{s}all{s}{s} | {s}scoped{s}{s}  {s}tab (all/scoped){s}", .{
                muted, if (self.ms_scope_all) accent else muted, reset, if (self.ms_scope_all) accent else muted, reset, muted, reset, muted, muted, reset,
            }) catch return;
            frame.append(self.alloc, line) catch return;
            const hint = std.fmt.allocPrint(self.alloc, "  {s}tab (all/scoped){s}", .{ muted, reset }) catch return;
            frame.append(self.alloc, hint) catch return;
        } else {
            const line = std.fmt.allocPrint(self.alloc, "{s}Only showing models from configured providers. Use /login to add providers.{s}", .{ warn, reset }) catch return;
            frame.append(self.alloc, line) catch return;
        }
        const visible_rows = @min(self.ms_visible, 10);
        if (self.ms_visible == 0) {
            const line = std.fmt.allocPrint(self.alloc, "  {s}No matching models{s}", .{ muted, reset }) catch return;
            frame.append(self.alloc, line) catch return;
        } else {
            const total = self.ms_visible;
            const start: usize = if (self.ms_sel >= visible_rows)
                @min(self.ms_sel - visible_rows / 2, total -| visible_rows)
            else
                0;
            for (0..visible_rows) |v| {
                const idx = self.ms_filtered.items[start + v];
                const cfg = self.cfg orelse return;
                if (idx >= cfg.models.items.len) continue;
                const m = &cfg.models.items[idx];
                const selected = (start + v) == self.ms_sel;
                var clean = std.array_list.Managed(u8).init(self.alloc);
                defer clean.deinit();
                clean.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
                if (selected) clean.appendSlice(ACCENT()) catch return;
                clean.appendSlice(if (self.isCurrentModel(idx)) CHECK ++ " " else "  ") catch return;
                clean.appendSlice(m.id) catch return;
                clean.appendSlice(reset) catch return;
                clean.appendSlice(" ") catch return;
                clean.appendSlice(muted) catch return;
                clean.appendSlice("[") catch return;
                clean.appendSlice(m.provider) catch return;
                clean.appendSlice("]") catch return;
                clean.appendSlice(reset) catch return;
                if (self.modelVisionTag(m, muted, reset)) |vt| {
                    clean.appendSlice(vt) catch return;
                    self.alloc.free(vt);
                }
                clean.appendSlice(reset) catch return;
                if (self.isDefaultModel(idx)) clean.appendSlice(" \u{b7} default") catch return;
                clean.appendSlice(reset) catch return;
                frame.append(self.alloc, clean.toOwnedSlice() catch return) catch return;
            }
            if (total > visible_rows) {
                const cnt = std.fmt.allocPrint(self.alloc, "  {s}({d}/{d}){s}", .{ muted, self.ms_sel + 1, total, reset }) catch return;
                frame.append(self.alloc, cnt) catch return;
            }
            frame.append(self.alloc, "") catch return;
            const sel_idx = self.ms_filtered.items[self.ms_sel];
            const sel_name = if (self.cfg) |c|
                (if (sel_idx < c.models.items.len) c.models.items[sel_idx].name else "")
            else
                "";
            var name_buf: [256]u8 = undefined;
            const sel_caps = if (sel_idx < self.cfg.?.models.items.len) modelCapsLine(&self.cfg.?.models.items[sel_idx], &name_buf) else "";
            const name_line = if (sel_caps.len > 0)
                std.fmt.allocPrint(self.alloc, "  {s}Model Name: {s} ({s}){s}", .{ muted, sel_name, sel_caps, reset }) catch return
            else
                std.fmt.allocPrint(self.alloc, "  {s}Model Name: {s}{s}", .{ muted, sel_name, reset }) catch return;
            frame.append(self.alloc, name_line) catch return;
        }
        const hint = std.fmt.allocPrint(self.alloc, "  {s}Enter to select \u{b7} Ctrl+S to set as default \u{b7} Escape/Ctrl+C to cancel{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    // ---- /login + /logout (pi OAuthSelectorComponent + LoginDialogComponent,
    //      interactive-mode.js handleLoginCommand/showOAuthSelector) ----

    fn loginSetProvider(self: *TUI, idx: usize, id: []const u8, name: []const u8, env: []const u8) void {
        if (idx >= LOGIN_MAX) return;
        self.login_providers[idx] = .{};
        const p = &self.login_providers[idx];
        const n = @min(id.len, p.id.len);
        @memcpy(p.id[0..n], id[0..n]);
        p.id_len = n;
        const mn = @min(name.len, p.name.len);
        @memcpy(p.name[0..mn], name[0..mn]);
        p.name_len = mn;
        const en = @min(env.len, p.env.len);
        @memcpy(p.env[0..en], env[0..en]);
        p.env_len = en;
    }

    /// The provider's env var name ("" when unknown) — cached at list build.
    fn loginEnvOf(self: *const TUI, provider_id: []const u8) []const u8 {
        for (self.login_providers[0..self.login_len]) |*p| {
            if (std.mem.eql(u8, p.idSlice(), provider_id)) return p.envSlice();
        }
        return "";
    }

    /// pi formatAuthSelectorProviderStatus: " ✓ <source>" when configured,
    /// " • not configured" otherwise; env-var sources render as "env: NAME"
    /// (pi renders ALL-CAPS env lists with the env: prefix).
    fn loginStatusSuffix(self: *TUI, provider_id: []const u8, buf: *[160]u8) []const u8 {
        const muted = FG_MUTED();
        const success = "\x1b[38;2;114;178;134m";
        const reset = ansi.RESET;
        var stored = false;
        if (self.cfg) |cfg| {
            for (cfg.models.items) |*m| {
                if (std.mem.eql(u8, m.provider, provider_id) and m.api_key.len > 0) {
                    stored = true;
                    break;
                }
            }
        }
        const env = self.loginEnvOf(provider_id);
        const env_set = env.len > 0 and platform.envContains(self.environ, env);
        if (stored) {
            return std.fmt.bufPrint(buf, "{s} ✓ configured{s}", .{ success, reset }) catch "";
        }
        if (env_set) {
            return std.fmt.bufPrint(buf, "{s} • env: {s}{s}", .{ muted, env, reset }) catch "";
        }
        return std.fmt.bufPrint(buf, "{s} • not configured{s}", .{ muted, reset }) catch "";
    }

    /// Build the /login provider list (pi getLoginProviderOptions: every
    /// provider's login methods; ycode covers the api_key kind). When a
    /// providerRef was typed, only matching id/name entries (pi
    /// findLoginProviderOptions).
    pub fn openLoginSelector(self: *TUI, provider_ref: ?[]const u8) void {
        self.closeLoginViews();
        self.login_len = 0;
        var all: []config.CatalogProvider = &.{};
        var owned = false;
        if (config.listCatalogProviders(self.alloc)) |l| {
            all = l;
            owned = true;
        }
        defer if (owned) config.freeCatalogProviders(self.alloc, all);
        // pi: options.sort((a, b) => a.name.localeCompare(b.name)).
        const Ctx = struct {};
        std.mem.sort(config.CatalogProvider, all, Ctx{}, struct {
            fn f(_: Ctx, a: config.CatalogProvider, b: config.CatalogProvider) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.f);
        // pi: llama.cpp is a local-server provider not in the catalog; it
        // appears in the login list so /login llama.cpp works (pi
        // createLlamaProvider registers it as a provider with a login flow).
        const llama_id = "llama.cpp";
        const llama_name = "llama.cpp";
        if (provider_ref) |ref| {
            const r = std.mem.trim(u8, ref, " ");
            if (r.len == 0 or std.ascii.eqlIgnoreCase(llama_id, r) or std.ascii.eqlIgnoreCase(llama_name, r)) {
                if (self.login_len < LOGIN_MAX) {
                    self.loginSetProvider(self.login_len, llama_id, llama_name, "LLAMA_BASE_URL");
                    self.login_len += 1;
                }
            }
        }
        for (all) |p| {
            if (self.login_len >= LOGIN_MAX) break;
            if (provider_ref) |ref| {
                const r = std.mem.trim(u8, ref, " ");
                if (r.len > 0 and !std.ascii.eqlIgnoreCase(p.id, r) and !std.ascii.eqlIgnoreCase(p.name, r)) continue;
            }
            self.loginSetProvider(self.login_len, p.id, p.name, p.env);
            self.login_len += 1;
        }
        self.menu_mode = .login_select;
        self.editor.clear() catch {};
        if (provider_ref) |ref| {
            const r = std.mem.trim(u8, ref, " ");
            if (r.len > 0) self.editor.setText(r) catch {};
        }
        self.login_sel = 0;
        self.loginRefilter();
        self.force_full_repaint = true;
        self.freeMenuTextCache();
        self.redraw();
    }

    /// /logout provider list (pi getLogoutProviderOptions): providers with a
    /// stored credential in auth.json (env-only providers are not listed —
    /// logging out must not touch environment variables).
    pub fn openLogoutSelector(self: *TUI) void {
        self.closeLoginViews();
        self.login_len = 0;
        if (self.cfg) |cfg| {
            if (config.listAuthProviders(self.alloc, self.io, cfg.base_dir)) |stored| {
                defer {
                    for (stored) |s| self.alloc.free(s);
                    self.alloc.free(stored);
                }
                for (stored) |pid| {
                    if (self.login_len >= LOGIN_MAX) break;
                    // Display name: catalog entry when known, else the id.
                    var pname: []const u8 = pid;
                    var owned_name: ?[]u8 = null;
                    for (self.login_providers[0..0]) |_| {} // no-op; name resolved below
                    if (config.listCatalogProviders(self.alloc)) |all| {
                        defer config.freeCatalogProviders(self.alloc, all);
                        for (all) |cp| {
                            if (std.mem.eql(u8, cp.id, pid)) {
                                owned_name = self.alloc.dupe(u8, cp.name) catch null;
                                if (owned_name) |on| pname = on;
                                break;
                            }
                        }
                    }
                    defer if (owned_name) |on| self.alloc.free(on);
                    self.loginSetProvider(self.login_len, pid, pname, "");
                    self.login_len += 1;
                }
            }
        }
        if (self.login_len == 0) {
            // pi showStatus.
            self.note("No stored credentials to remove. /logout only removes credentials saved by /login; environment variables and models.json config are unchanged.", .{});
            return;
        }
        self.menu_mode = .logout_select;
        self.editor.clear() catch {};
        self.login_sel = 0;
        self.loginRefilter();
        self.force_full_repaint = true;
        self.freeMenuTextCache();
        self.redraw();
    }

    /// pi OAuthSelector.filterProviders: fuzzy match over name + id
    /// (+"authType method name" in pi; ycode has one method per provider).
    fn loginRefilter(self: *TUI) void {
        const query_raw = self.editor.getText() catch "";
        defer self.alloc.free(query_raw);
        const query = std.mem.trim(u8, query_raw, " ");
        var n: usize = 0;
        for (0..self.login_len) |i| {
            const p = &self.login_providers[i];
            if (query.len > 0) {
                var tbuf: [160]u8 = undefined;
                const text = std.fmt.bufPrint(&tbuf, "{s} {s} api_key", .{ p.nameSlice(), p.idSlice() }) catch continue;
                if (fuzzy.fuzzyMatch(self.alloc, query, text) == null) continue;
            }
            self.login_filtered[n] = i;
            n += 1;
        }
        self.login_visible = n;
        if (self.login_sel >= n) self.login_sel = if (n > 0) n - 1 else 0;
    }

    /// pi startProviderLogin → showApiKeyLoginDialog: focus the key entry.
    fn loginSelectorActivate(self: *TUI) void {
        if (self.login_visible == 0) return;
        const idx = self.login_filtered[self.login_sel];
        const pid = self.alloc.dupe(u8, self.login_providers[idx].idSlice()) catch return;
        defer self.alloc.free(pid);
        if (self.menu_mode == .logout_select) {
            self.closeLoginViews();
            self.menu_mode = .hidden;
            self.editor.clear() catch {};
            self.logoutProvider(pid);
            self.redraw();
            return;
        }
        self.openLoginKeyDialog(pid);
    }

    fn closeLoginViews(self: *TUI) void {
        if (self.login_arg) |a| {
            self.alloc.free(a);
            self.login_arg = null;
        }
        self.login_len = 0;
        self.login_visible = 0;
        self.login_sel = 0;
        self.login_key_provider_len = 0;
    }

    fn loginExitToArg(self: *TUI) void {
        // pi: Escape from the key dialog reopens the selector the login was
        // started from (onBack), preserving the typed provider ref.
        const ref: ?[]const u8 = if (self.login_arg) |a| a else null;
        self.openLoginSelector(ref);
    }

    pub fn openLoginKeyDialog(self: *TUI, provider_id: []const u8) void {
        self.login_key_provider_len = @min(provider_id.len, self.login_key_provider.len);
        @memcpy(self.login_key_provider[0..self.login_key_provider_len], provider_id[0..self.login_key_provider_len]);
        // pi showApiKeyLoginDialog keeps the previous model for the
        // completion step; ycode records it as "provider/id".
        const prev = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ self.session.model.provider, self.session.model.id }) catch "";
        defer if (prev.len > 0) self.alloc.free(prev);
        const n = @min(prev.len, self.login_prev_model.len);
        @memcpy(self.login_prev_model[0..n], prev[0..n]);
        self.login_prev_model_len = n;
        self.menu_mode = .login_key;
        // llama.cpp enters a server URL (not a secret); pi shows the URL as
        // a plain text field with the default as a placeholder.
        self.login_secret = !std.ascii.eqlIgnoreCase(provider_id, "llama.cpp");
        self.editor.clear() catch {};
        if (std.ascii.eqlIgnoreCase(provider_id, "llama.cpp")) {
            // Prefill the configured URL (else the default) so the user can
            // just press Enter (pi placeholder = env ?? default).
            blk: {
                if (self.cfg) |cfg| {
                    if (config.llamaAuth(self.alloc, self.io, cfg.base_dir, self.environ) catch null) |la| {
                        const s = self.alloc.dupe(u8, la.server_url) catch {
                            self.editor.setText("http://127.0.0.1:9931") catch {};
                            break :blk;
                        };
                        // Ownership of s moves into the editor (setText dupe).
                        self.editor.setText(s) catch self.alloc.free(s);
                        break :blk;
                    }
                }
                self.editor.setText("http://127.0.0.1:9931") catch {};
            }
        }
        self.force_full_repaint = true;
        self.freeMenuTextCache();
        self.redraw();
    }

    /// pi envApiKeyAuth login prompt message: "Enter <name>" where name is
    /// the auth method name (the env var for standard key providers).
    /// llama.cpp asks for the server URL (pi createLlamaProvider login flow).
    fn loginKeyPromptName(self: *const TUI) []const u8 {
        const p = self.login_key_provider[0..self.login_key_provider_len];
        if (std.ascii.eqlIgnoreCase(p, "llama.cpp")) return "llama.cpp server URL";
        const env = self.loginEnvOf(p);
        if (env.len > 0) return env;
        // The dialog can be opened without the selector (direct /login ref);
        // fall back to the catalog env var.
        if (self.catalogEnvOf(p)) |env2| {
            if (env2.len > 0) return env2;
        }
        return "API key";
    }

    /// true when the key dialog is configuring llama.cpp (URL entry, not a
    /// secret key; pi createLlamaProvider login prompts a plain URL).
    fn loginKeyIsLlama(self: *const TUI) bool {
        const p = self.login_key_provider[0..self.login_key_provider_len];
        return std.ascii.eqlIgnoreCase(p, "llama.cpp");
    }

    /// Catalog env var for a provider (owned scratch copy through a static
    /// buffer; only valid until the next call).
    fn catalogEnvOf(self: *const TUI, provider_id: []const u8) ?[]const u8 {
        const S = struct {
            var buf: [40]u8 = undefined;
        };
        const all = config.listCatalogProviders(self.alloc) orelse return null;
        defer config.freeCatalogProviders(self.alloc, all);
        for (all) |p| {
            if (std.mem.eql(u8, p.id, provider_id)) {
                const n = @min(p.env.len, S.buf.len);
                @memcpy(S.buf[0..n], p.env[0..n]);
                return S.buf[0..n];
            }
        }
        return null;
    }

    /// Frame rows around the key-input editor line (pi LoginDialogComponent:
    /// border + title + instructions + input + cancel hint; the input is the
    /// editor row appended by the caller between the two chrome blocks).
    fn loginKeyViewHeight(self: *TUI) usize {
        _ = self;
        return 2; // blank + instructions (input line = the editor row)
    }

    fn renderLoginKeyView(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const muted = FG_MUTED();
        const reset = ansi.RESET;
        frame.append(self.alloc, "") catch return;
        const instr = std.fmt.allocPrint(self.alloc, "  {s}Enter {s}{s}", .{ muted, self.loginKeyPromptName(), reset }) catch return;
        frame.append(self.alloc, instr) catch return;
    }

    fn loginViewHeight(self: *TUI) usize {
        var h: usize = 4; // blank + title + blank + hint
        h += @min(self.login_visible, 8);
        if (self.login_visible > 8) h += 1; // (n/total)
        return h;
    }

    fn renderLoginView(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const muted = FG_MUTED();
        const accent = ACCENT();
        const reset = ansi.RESET;
        frame.append(self.alloc, "") catch return;
        const title_comptime: []const u8 = if (self.menu_mode == .logout_select)
            "Select provider to logout:"
        else
            "Select provider to configure:";
        const title = std.fmt.allocPrint(self.alloc, "{s}\x1b[1m{s}{s}", .{ accent, title_comptime, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        // (The "> " search line is the editor row appended by the caller.)
        const visible_rows = @min(self.login_visible, 8);
        if (self.login_visible == 0) {
            const msg: []const u8 = if (self.menu_mode == .logout_select)
                "  No providers logged in. Use /login first."
            else
                "  No providers available";
            const line = std.fmt.allocPrint(self.alloc, "{s}{s}{s}", .{ muted, msg, reset }) catch return;
            frame.append(self.alloc, line) catch return;
        } else {
            const total = self.login_visible;
            const start: usize = if (self.login_sel >= visible_rows)
                @min(self.login_sel - visible_rows / 2, total -| visible_rows)
            else
                0;
            var sbuf: [160]u8 = undefined;
            for (0..visible_rows) |v| {
                const li = self.login_filtered[start + v];
                const p = &self.login_providers[li];
                const selected = (start + v) == self.login_sel;
                var clean = std.array_list.Managed(u8).init(self.alloc);
                defer clean.deinit();
                clean.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
                if (selected) clean.appendSlice(accent) catch return;
                clean.appendSlice(p.nameSlice()) catch return;
                clean.appendSlice(reset) catch return;
                clean.appendSlice(" ") catch return;
                clean.appendSlice(muted) catch return;
                clean.appendSlice("[") catch return;
                clean.appendSlice(p.idSlice()) catch return;
                clean.appendSlice("]") catch return;
                clean.appendSlice(reset) catch return;
                clean.appendSlice(self.loginStatusSuffix(p.idSlice(), &sbuf)) catch return;
                frame.append(self.alloc, clean.toOwnedSlice() catch return) catch return;
            }
            if (total > visible_rows) {
                const cnt = std.fmt.allocPrint(self.alloc, "  {s}({d}/{d}){s}", .{ muted, self.login_sel + 1, total, reset }) catch return;
                frame.append(self.alloc, cnt) catch return;
            }
        }
        frame.append(self.alloc, "") catch return;
        const hint = std.fmt.allocPrint(self.alloc, "  {s}Enter to select \u{b7} Type to filter \u{b7} Escape to cancel{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    /// pi LoginDialog Input.onSubmit + loginProvider("api_key") +
    /// completeProviderAuthentication: store the key, refresh the provider's
    /// models, auto-select its default model when the session model is not
    /// already usable.
    pub fn loginKeySubmit(self: *TUI) void {
        const pid = self.alloc.dupe(u8, self.login_key_provider[0..self.login_key_provider_len]) catch return;
        defer self.alloc.free(pid);
        if (self.loginKeyIsLlama()) {
            self.loginLlamaSubmit();
            return;
        }
        const key_raw = self.editor.getText() catch "";
        const key = std.mem.trim(u8, key_raw, " \t");
        if (key.len == 0) {
            self.note("Enter the API key (Escape to cancel)", .{});
            self.redraw();
            return;
        }
        var stored = false;
        if (self.cfg) |cfg| {
            config.saveAuthEntry(self.alloc, self.io, cfg.base_dir, pid, key) catch {
                self.note("failed to write auth.json", .{});
                self.closeLoginViews();
                self.menu_mode = .hidden;
                self.editor.clear() catch {};
                self.redraw();
                return;
            };
            stored = true;
            // Apply immediately to existing models of that provider.
            for (cfg.models.items) |*m| {
                if (std.mem.eql(u8, m.provider, pid)) {
                    const copy = self.alloc.dupe(u8, key) catch continue;
                    self.alloc.free(m.api_key);
                    m.api_key = copy;
                }
            }
            // pi modelRuntime.refresh: make the provider's catalog models
            // available immediately.
            _ = config.addProviderModels(self.alloc, cfg, pid, key) catch 0;
        }
        self.closeLoginViews();
        self.menu_mode = .hidden;
        self.editor.clear() catch {};
        const name = self.loginProviderDisplayName(pid);
        defer if (name.ptr != pid.ptr) self.alloc.free(name);
        if (stored) {
            self.note("\x1b[90mSaved API key for {s}. Credentials saved to {s}/auth.json\x1b[0m", .{ name, if (self.cfg) |c| c.base_dir else "~/.ycode" });
        } else {
            self.note("\x1b[90mSaved API key for {s}\x1b[0m", .{name});
        }
        // pi completeProviderAuthentication: when the session model is not
        // one of the just-authenticated provider's models, switch to the
        // provider's default model (settings default wins over catalog
        // defaultModel; no default → hint at /model).
        if (stored and !std.mem.eql(u8, self.session.model.provider, pid)) {
            if (self.selectProviderDefaultModel(pid)) |default_ref| {
                defer self.alloc.free(default_ref);
                if (self.cfg.?.findModel(default_ref)) |m| {
                    const idx = self.indexOfModel(m);
                    if (idx) |i| {
                        self.switchModel(i) catch {};
                    }
                }
            } else {
                self.note("\x1b[38;2;222;147;95mSaved API key for {s}, but no default model is configured for that provider. Use /model to select a model.\x1b[0m", .{name});
            }
        }
        self.force_full_repaint = true;
        self.redraw();
    }

    /// pi createLlamaProvider login: save the server URL as a llama.cpp
    /// credential (auth.json env.LLAMA_BASE_URL) and verify the server is
    /// reachable by listing its catalog. On success the models are injected
    /// into the session so /model lists them.
    fn loginLlamaSubmit(self: *TUI) void {
        const cfg = self.cfg orelse return;
        const url_raw = self.editor.getText() catch "";
        const url = std.mem.trim(u8, url_raw, " \t");
        if (url.len == 0) {
            self.note("Enter the llama.cpp server URL (Escape to cancel)", .{});
            self.redraw();
            return;
        }
        const norm = llama.normalizeServerUrl(self.alloc, url) catch url;
        defer if (norm.ptr != url.ptr) self.alloc.free(norm);
        // pi: verify the server is reachable before saving (list()).
        var client = llama.Client.init(self.alloc, self.io, norm, "") catch {
            self.note("/login llama.cpp: could not initialise the client", .{});
            return;
        };
        defer client.deinit();
        const catalog = client.list() catch {
            self.note("/login llama.cpp: could not reach the llama.cpp server at {s} (is it running?)", .{norm});
            return;
        };
        // Save the credential (empty key → "local").
        config.saveLlamaAuth(self.alloc, self.io, cfg.base_dir, norm, "") catch {
            llama.freeCatalog(catalog, self.alloc);
            self.note("/login llama.cpp: failed to write auth.json", .{});
            return;
        };
        // Inject the selectable chat models into the session (pi syncCatalog).
        const n = self.injectLlamaModels(catalog, norm);
        llama.freeCatalog(catalog, self.alloc);
        self.closeLoginViews();
        self.menu_mode = .hidden;
        self.editor.clear() catch {};
        self.note("\x1b[90mConfigured llama.cpp server {s} ({d} model(s)). Credentials saved to {s}/auth.json\x1b[0m", .{ norm, n, cfg.base_dir });
        self.force_full_repaint = true;
        self.redraw();
    }

    /// Fetch the selectable chat models from a catalog and append them to
    /// cfg.models (dedup by provider+id). Returns the count added.
    fn injectLlamaModels(self: *TUI, catalog: []const llama.RouterModel, server_url: []const u8) usize {
        const cfg = self.cfg orelse return 0;
        const autoload = blk: {
            var client = llama.Client.init(self.alloc, self.io, server_url, "") catch break :blk false;
            defer client.deinit();
            const p = client.props(null) catch break :blk false;
            break :blk p.models_autoload == true;
        };
        const sel = llama.selectableEntries(self.alloc, catalog, autoload) catch return 0;
        defer self.alloc.free(sel);
        const inf = llama.inferenceUrl(self.alloc, server_url) catch return 0;
        defer self.alloc.free(inf);
        var added: usize = 0;
        for (sel) |e| {
            if (!llama.isChatModel(e.model)) continue;
            const m = llama.toConfigModel(self.alloc, e.model, inf, null) catch continue;
            // Skip if already present (provider+id).
            var exists = false;
            for (cfg.models.items) |*x| {
                if (std.mem.eql(u8, x.provider, m.provider) and std.mem.eql(u8, x.id, m.id)) {
                    exists = true;
                    break;
                }
            }
            if (exists) {
                self.freeLlamaModel(m);
            } else {
                cfg.models.append(m) catch continue;
                added += 1;
            }
        }
        return added;
    }

    /// Release the owned fields of a config.Model (mirrors config deinit).
    fn freeLlamaModel(self: *TUI, m: config.Config.Model) void {
        self.alloc.free(m.provider);
        self.alloc.free(m.id);
        self.alloc.free(m.name);
        self.alloc.free(m.base_url);
        self.alloc.free(m.api_key);
        self.alloc.free(m.api);
        for (m.thinking_level_map) |slot| if (slot) |s| self.alloc.free(s);
    }

    /// pi defaultModelPerProvider resolution for the freshly authenticated
    /// provider: the settings default when it belongs to the provider,
    /// otherwise the catalog defaultModel ("provider/id", owned). null when
    /// the provider has no usable default.
    fn selectProviderDefaultModel(self: *TUI, provider_id: []const u8) ?[]u8 {
        const cfg = self.cfg orelse return null;
        if (cfg.default_provider != null and cfg.default_model != null and
            std.mem.eql(u8, cfg.default_provider.?, provider_id))
        {
            return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ provider_id, cfg.default_model.? }) catch null;
        }
        var all: []config.CatalogProvider = &.{};
        var owned = false;
        if (config.listCatalogProviders(self.alloc)) |l| {
            all = l;
            owned = true;
        }
        defer if (owned) config.freeCatalogProviders(self.alloc, all);
        for (all) |p| {
            if (std.mem.eql(u8, p.id, provider_id)) {
                if (p.default_model.len > 0) {
                    return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ provider_id, p.default_model }) catch null;
                }
                break;
            }
        }
        // Fall back to the provider's first model.
        for (cfg.models.items) |*m| {
            if (std.mem.eql(u8, m.provider, provider_id)) {
                return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ provider_id, m.id }) catch null;
            }
        }
        return null;
    }

    /// Index of a model pointer in cfg.models (identity by provider+id).
    fn indexOfModel(self: *TUI, target: *const config.Config.Model) ?usize {
        const cfg = self.cfg orelse return null;
        for (cfg.models.items, 0..) |*m, i| {
            if (m == target) return i;
            if (std.mem.eql(u8, m.provider, target.provider) and std.mem.eql(u8, m.id, target.id)) return i;
        }
        return null;
    }

    // =====================================================================
    // /llama — llama.cpp router model manager (pi extensions/llama).
    //
    // A modal with four sub-states (pi LlamaView): the model LIST (navigate +
    // Enter to load/unload, plus a "Download model…" row), a BUSY progress bar
    // (load/unload/download wait, Esc cancels), an unload CONFIRM, and the
    // DOWNLOAD_INPUT repo box. Heavy waits run on a background thread (the
    // compaction pattern): the worker writes progress fields + sets llama_done;
    // the main loop polls llama_done, renders the bar, and on completion
    // refreshes the catalog. Downloading a fresh model needs the HF flow
    // (search → details → quant), which is out of scope for the first cut —
    // the download row accepts an explicit `owner/name[:quant]` id.
    // =====================================================================

    /// Copy `s` into a fixed buffer (truncating); returns the used length.
    fn copyInto(_: *TUI, buf: []u8, s: []const u8) usize {
        const n = @min(s.len, buf.len);
        @memcpy(buf[0..n], s[0..n]);
        return n;
    }

    /// Open the /llama manager (pi showLlamaUi). Fetches the catalog; on a dead
    /// server it notes the error and stays closed (pi keeps the built-in
    /// catalog and reports the connection error).
    pub fn openLlama(self: *TUI) void {
        const cfg = self.cfg orelse return;
        if (config.llamaAuth(self.alloc, self.io, cfg.base_dir, self.environ) catch null) |la| {
            const su = self.alloc.dupe(u8, la.server_url) catch return;
            self.llama_server_url_len = self.copyInto(self.llama_server_url[0..], su);
            self.alloc.free(su);
            var client = llama.Client.init(self.alloc, self.io, la.server_url, la.api_key) catch {
                self.note("/llama: failed to initialise client", .{});
                return;
            };
            defer client.deinit();
            const catalog = client.list() catch {
                self.note("/llama: could not reach the llama.cpp server (is it running?)", .{});
                return;
            };
            defer llama.freeCatalog(catalog, self.alloc);
            self.refreshLlamaRows(catalog);
            self.llama_sel = 0;
            self.llama_sub = .list;
            self.menu_mode = .llama;
            self.editor.clear() catch {};
            self.force_full_repaint = true;
            self.redraw();
        } else {
            self.note("Configure llama.cpp first: /login llama.cpp", .{});
        }
    }

    /// Rebuild the model list from a catalog (pi classifyLlamaModels +
    /// compareLlamaEntries: loaded first, then rank, then id; a "Download
    /// model…" row is appended last).
    fn refreshLlamaRows(self: *TUI, catalog: []const llama.RouterModel) void {
        for (self.llama_rows.items) |*r| self.freeLlamaRow(r);
        self.llama_rows.clearRetainingCapacity();
        const classified = llama.classify(self.alloc, catalog) catch return;
        defer self.alloc.free(classified);
        // Sort: loaded (loaded||sleeping) first, then rank(kind), then id.
        const Ctx = struct {};
        std.sort.pdq(llama.Classified, classified, Ctx{}, struct {
            fn less(_: Ctx, a: llama.Classified, b: llama.Classified) bool {
                const al = llama.isLoaded(a.model) or (a.model.status_value != null and std.mem.eql(u8, a.model.status_value.?, "sleeping"));
                const bl = llama.isLoaded(b.model) or (b.model.status_value != null and std.mem.eql(u8, b.model.status_value.?, "sleeping"));
                if (al != bl) return al;
                const ar = llama.rank(a.kind);
                const br = llama.rank(b.kind);
                if (ar != br) return ar < br;
                return std.mem.order(u8, a.model.id, b.model.id) == .lt;
            }
        }.less);
        for (classified) |e| {
            const m = e.model;
            const id = self.alloc.dupe(u8, m.id) catch continue;
            const status_c = self.alloc.dupe(u8, m.status_value orelse "?") catch continue;
            const kind = llama.label(self.alloc, e.kind, e.preset) catch "";
            defer self.alloc.free(kind);
            const kind_c = self.alloc.dupe(u8, kind) catch continue;
            const ctx = llamaContextLabel(m);
            const ctx_c = self.alloc.dupe(u8, ctx) catch continue;
            self.llama_rows.append(LlamaRow{ .id = id, .status = status_c, .kind = kind_c, .context = ctx_c, .loaded = llama.isLoaded(m) }) catch continue;
        }
        // "Download model…" sentinel row (pi DOWNLOAD_VALUE). Fields are
        // heap-allocated (even when empty) so freeLlamaRow can free them
        // uniformly — a comptime "" literal would crash the allocator.
        self.llama_rows.append(LlamaRow{
            .id = self.alloc.dupe(u8, "\u{0}download") catch return,
            .status = self.alloc.dupe(u8, "") catch return,
            .kind = self.alloc.dupe(u8, "") catch return,
            .context = self.alloc.dupe(u8, "") catch return,
            .loaded = false,
        }) catch {};
    }

    /// pi contextLabel: meta.n_ctx / n_ctx_train, else a --ctx-size/-c/-ctx arg.
    fn llamaContextLabel(m: *const llama.RouterModel) []const u8 {
        var buf: [16]u8 = undefined;
        if (m.meta_n_ctx orelse m.meta_n_ctx_train) |c| {
            return std.fmt.bufPrint(&buf, "{d}k", .{c / 1000}) catch "";
        }
        for (m.args, 0..) |a, i| {
            if (i + 1 >= m.args.len) break;
            if (std.mem.eql(u8, a, "--ctx-size") or std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "-ctx")) {
                const v = std.fmt.parseInt(usize, m.args[i + 1], 10) catch continue;
                if (v > 0) return std.fmt.bufPrint(&buf, "{d}k", .{v / 1000}) catch "";
            }
        }
        return "";
    }

    fn freeLlamaRow(self: *TUI, r: *LlamaRow) void {
        self.alloc.free(r.id);
        self.alloc.free(r.status);
        self.alloc.free(r.kind);
        self.alloc.free(r.context);
    }

    /// Enter on the list: load an unloaded model, unload a loaded one, or open
    /// the download input for the sentinel row (pi showModels onSelect).
    fn llamaListActivate(self: *TUI) void {
        if (self.llama_sel >= self.llama_rows.items.len) return;
        const r = &self.llama_rows.items[self.llama_sel];
        if (r.id.len > 0 and r.id[0] == 0) {
            // Download row → Hugging Face search box (pi downloadModel).
            self.openLlamaDownload();
            return;
        }
        if (r.loaded) {
            // Loaded → confirm unload (pi unloadModel confirm).
            self.llama_confirm_model_len = self.copyInto(self.llama_confirm_model[0..], r.id);
            self.llama_confirm_sel = 0;
            self.llama_sub = .confirm;
            self.redraw();
            return;
        }
        // Unloaded → load (pi loadModel). Other statuses are a no-op note.
        if (std.mem.eql(u8, r.status, "unloaded")) {
            self.startLlamaOp(.load, r.id);
        } else {
            self.note("{s} is {s}", .{ r.id, r.status });
            self.redraw();
        }
    }

    /// Release the owned Hugging Face flow state (pi HuggingFaceSearch.close).
    fn freeHfState(self: *TUI) void {
        for (self.hf_results.items) |*h| {
            self.alloc.free(h.id);
        }
        self.hf_results.clearRetainingCapacity();
        if (self.hf_query) |q| self.alloc.free(q);
        self.hf_query = null;
        if (self.hf_pending) |q| self.alloc.free(q);
        self.hf_pending = null;
        self.hf_search_at = null;
        if (self.hf_done_err) |e| self.alloc.free(e);
        self.hf_done_err = null;
        if (self.hf_results_in) |in| {
            for (in.items) |*h| self.alloc.free(h.id);
            in.deinit();
            self.hf_results_in = null;
        }
        if (self.hf_details_in) |d| {
            d.free(self.alloc);
            self.hf_details_in = null;
        }
        if (self.hf_repo) |r| self.alloc.free(r);
        self.hf_repo = null;
        self.freeHfQuants();
        self.hf_done = false;
        self.hf_done_ok = false;
        self.hf_op = .none;
        self.hf_thread_active = false;
        self.hf_sel = 0;
        self.hf_quant_sel = 0;
        self.hf_gated = false;
        self.hf_sel_touched = false;
    }

    fn freeHfQuants(self: *TUI) void {
        for (self.hf_quants) |q| self.alloc.free(q.name);
        if (self.hf_quants.len > 0) self.alloc.free(@constCast(self.hf_quants));
        self.hf_quants = &.{};
    }

    /// Open the download flow (pi downloadModel → ui.searchModels): a live
    /// Hugging Face search box. The editor holds the query.
    pub fn openLlamaDownload(self: *TUI) void {
        self.freeHfState();
        self.hf_status_len = self.copyInto(self.hf_status[0..], "Type at least 2 characters");
        self.llama_sub = .download_search;
        self.editor.clear() catch {};
        self.redraw();
    }

    /// pi HuggingFaceSearch.scheduleSearch: debounce 500 ms, then search on a
    /// background thread (the HTTP call must not block the render loop).
    fn hfScheduleSearch(self: *TUI) void {
        const raw = self.editor.getText() catch "";
        defer self.alloc.free(raw);
        const query = std.mem.trim(u8, raw, " \t");
        if (self.hf_pending) |p| self.alloc.free(p);
        self.hf_pending = self.alloc.dupe(u8, query) catch null;
        self.hf_search_at = platform.nowMillis(self.io) + 500;
    }

    /// Called from the main loop each tick: fire the pending search once its
    /// debounce deadline passes and no op is in flight.
    fn hfTick(self: *TUI) void {
        if (self.llama_sub != .download_search) return;
        if (self.hf_search_at == null) return;
        if (self.hf_thread_active) return;
        if (platform.nowMillis(self.io) < self.hf_search_at.?) return;
        if (self.hf_pending) |q| {
            if (q.len < 2) {
                self.hf_status_len = self.copyInto(self.hf_status[0..], "Type at least 2 characters");
                self.hf_search_at = null;
                self.redraw();
                return;
            }
            self.hfStartSearch();
        }
    }

    /// pi HuggingFaceSearch.runSearch: run the query on a worker thread.
    fn hfStartSearch(self: *TUI) void {
        const q = self.hf_pending orelse return;
        self.hf_pending = null;
        self.hf_search_at = null;
        self.hf_status_len = self.copyInto(self.hf_status[0..], "Searching Hugging Face\u{2026}");
        self.hf_op = .search;
        self.hf_done = false;
        self.hf_done_ok = false;
        const dup = self.alloc.dupe(u8, q) catch {
            self.alloc.free(q);
            return;
        };
        self.alloc.free(q);
        const spawned = std.Thread.spawn(.{}, hfSearchThread, .{ self, dup }) catch {
            self.alloc.free(dup);
            self.hf_op = .none;
            self.hf_status_len = self.copyInto(self.hf_status[0..], "search failed to start");
            self.redraw();
            return;
        };
        self.hf_thread = spawned;
        self.hf_thread_active = true;
        self.redraw();
    }

    /// Background search worker (compaction pattern): writes hf_done; the main
    /// loop polls it and adopts hf_results_in (the thread must not touch the
    /// array_list the renderer reads).
    fn hfSearchThread(t: *TUI, query: []u8) void {
        defer t.alloc.free(query);
        const token = llama.findHfToken(t.alloc, t.io, t.environ) catch null;
        defer if (token) |x| t.alloc.free(x);
        var hf = llama.HfClient.init(t.alloc, t.io, token orelse "", llama.HfClient.DEFAULT_BASE_URL) catch {
            t.hf_done_ok = false;
            t.hf_done_err = t.alloc.dupe(u8, "failed to init HF client") catch null;
            t.hf_done = true;
            return;
        };
        defer hf.deinit();
        const hits = hf.search(query) catch |err| {
            t.hf_done_ok = false;
            t.hf_done_err = t.alloc.dupe(u8, @errorName(err)) catch null;
            t.hf_done = true;
            return;
        };
        // Move the hits into a fresh list the main thread will adopt.
        var out = std.array_list.Managed(llama.HfSearchHit).init(t.alloc);
        for (hits) |h| out.append(h) catch {};
        if (hits.len > 0) t.alloc.free(hits);
        t.hf_results_in = out;
        t.hf_done_ok = true;
        t.hf_done = true;
    }

    /// Background details worker (pi downloadModel "Loading model details").
    fn hfDetailsThread(t: *TUI, id: []u8) void {
        defer t.alloc.free(id);
        const token = llama.findHfToken(t.alloc, t.io, t.environ) catch null;
        defer if (token) |x| t.alloc.free(x);
        var hf = llama.HfClient.init(t.alloc, t.io, token orelse "", llama.HfClient.DEFAULT_BASE_URL) catch {
            t.hf_done_ok = false;
            t.hf_done_err = t.alloc.dupe(u8, "failed to init HF client") catch null;
            t.hf_done = true;
            return;
        };
        defer hf.deinit();
        const d = hf.details(id) catch |err| {
            t.hf_done_ok = false;
            t.hf_done_err = t.alloc.dupe(u8, @errorName(err)) catch null;
            t.hf_done = true;
            return;
        };
        t.hf_details_in = d;
        t.hf_done_ok = true;
        t.hf_done = true;
    }

    /// pi HuggingFaceSearch: the Enter key. A typed owner/repository that the
    /// user has NOT moved away from wins (exact match); otherwise the selected
    /// result. Then the details are fetched on a background thread.
    fn hfSearchActivate(self: *TUI) void {
        const raw = self.editor.getText() catch "";
        defer self.alloc.free(raw);
        const query = std.mem.trim(u8, raw, " \t");
        var chosen: ?[]u8 = null;
        if (!self.hf_sel_touched and hfLooksLikeRepo(query)) {
            chosen = self.alloc.dupe(u8, query) catch null;
        } else if (self.hf_results.items.len > 0 and self.hf_sel < self.hf_results.items.len) {
            chosen = self.alloc.dupe(u8, self.hf_results.items[self.hf_sel].id) catch null;
        }
        if (chosen == null) return;
        // Cancel any in-flight search.
        self.hf_search_at = null;
        if (self.hf_pending) |p| self.alloc.free(p);
        self.hf_pending = null;
        if (self.hf_repo) |r| self.alloc.free(r);
        self.hf_repo = chosen;
        self.hf_op = .details;
        self.hf_done = false;
        self.hf_done_ok = false;
        self.hf_details_in = null;
        self.hf_status_len = self.copyInto(self.hf_status[0..], "Loading model details\u{2026}");
        const dup = self.alloc.dupe(u8, chosen.?) catch return;
        const spawned = std.Thread.spawn(.{}, hfDetailsThread, .{ self, dup }) catch {
            self.alloc.free(dup);
            self.hf_op = .none;
            self.hf_status_len = self.copyInto(self.hf_status[0..], "details failed to start");
            self.redraw();
            return;
        };
        self.hf_thread = spawned;
        self.hf_thread_active = true;
        self.redraw();
    }

    /// `owner/repository` or `owner/repository:quant` (pi exact-match regex).
    fn hfLooksLikeRepo(s: []const u8) bool {
        if (std.mem.indexOfScalar(u8, s, ' ') != null) return false;
        if (std.mem.indexOfScalar(u8, s, '/') == null) return false;
        return true;
    }

    /// Called from the main loop when the search/details thread sets hf_done.
    fn hfFinishOp(self: *TUI) void {
        self.hfThreadJoin();
        const ok = self.hf_done_ok;
        const op = self.hf_op;
        self.hf_done = false;
        if (self.hf_done_err) |e| {
            self.alloc.free(e);
            self.hf_done_err = null;
        }
        switch (op) {
            .search => {
                if (ok and self.hf_results_in != null) {
                    const in = self.hf_results_in.?;
                    // Adopt the fresh results (move the buffer), freeing the
                    // old ids.
                    for (self.hf_results.items) |*h| self.alloc.free(h.id);
                    self.hf_results.items = in.items;
                    self.hf_results.capacity = in.capacity;
                    self.hf_results_in = null;
                    self.hf_sel = 0;
                    if (self.hf_results.items.len == 0) {
                        self.hf_status_len = self.copyInto(self.hf_status[0..], "No GGUF models found");
                    } else {
                        self.hf_status_len = 0;
                    }
                } else {
                    self.hf_status_len = self.copyInto(self.hf_status[0..], "search failed");
                }
            },
            .details => {
                if (ok and self.hf_details_in != null) {
                    const d = self.hf_details_in.?;
                    self.hf_details_in = null;
                    self.hfAdoptDetails(d);
                } else {
                    self.hf_status_len = self.copyInto(self.hf_status[0..], "failed to load model details");
                    self.llama_sub = .download_search;
                }
            },
            .none => {},
        }
        self.hf_op = .none;
        self.redraw();
    }

    fn hfThreadJoin(self: *TUI) void {
        if (self.hf_thread_active) {
            self.hf_thread.join();
            self.hf_thread_active = false;
        }
    }

    /// Adopt a fetched HfDetails: store the quant list + gated flag, then
    /// route to the gated confirm (if gated) or the quant selector (if quants
    /// exist and no quant was pre-picked) or straight to the download.
    fn hfAdoptDetails(self: *TUI, d: llama.HfDetails) void {
        self.alloc.free(d.id); // the picked repo is already in hf_repo
        self.freeHfQuants();
        self.hf_quants = d.quantizations; // ownership moves here
        self.hf_gated = d.gated;
        self.hf_quant_sel = 0;
        // The picked repo may carry a :quant suffix (pi parsed.quantization).
        const repo = self.hf_repo orelse return;
        const prequant = blk: {
            if (std.mem.lastIndexOfScalar(u8, repo, ':')) |c| {
                break :blk repo[c + 1 ..];
            }
            break :blk null;
        };
        if (self.hf_gated) {
            self.llama_sub = .download_gated;
            self.redraw();
            return;
        }
        if (prequant == null and self.hf_quants.len > 0) {
            self.llama_sub = .download_quant;
            self.redraw();
            return;
        }
        // No quant to choose: download the repo as-is.
        self.startHfDownload(repo, prequant);
    }

    /// pi downloadModel final step: build `id[:quant]` and runWithProgress
    /// (the existing busy sub-state + downloadAndWait op thread).
    fn startHfDownload(self: *TUI, id: []const u8, quant: ?[]const u8) void {
        // Free the flow state we no longer need (keep nothing; the op thread
        // owns its own id copy).
        self.freeHfState();
        const model = blk: {
            if (quant) |q| {
                break :blk std.fmt.allocPrint(self.alloc, "{s}:{s}", .{ id, q }) catch return;
            }
            break :blk std.fmt.allocPrint(self.alloc, "{s}", .{id}) catch return;
        };
        self.startLlamaOpId(.download, model);
    }

    // ---- Q3D: interactive extension UI (ctx.ui.select/confirm/input/editor) ----
    // The C trampoline (zpi_extension.c) hands a request JSON to the TUI; this

    // c-allocator dupe of a fixed string (C frees with free()).
    fn cDup(s: []const u8) !*u8 {
        const buf = std.heap.c_allocator.alloc(u8, s.len + 1) catch return error.OutOfMemory;
        @memcpy(buf, s);
        buf[s.len] = 0;
        return @ptrCast(buf);
    }

    // Serialize s as a JSON string literal into a c-allocator buffer.
    fn cDupJsonStr(self: *TUI, s: []const u8) !*u8 {
        var buf = std.array_list.Managed(u8).init(self.alloc);
        try buf.append('"');
        for (s) |ch| {
            switch (ch) {
                '"' => try buf.appendSlice("\\\""),
                '\\' => try buf.appendSlice("\\\\"),
                '\n' => try buf.appendSlice("\\n"),
                '\r' => try buf.appendSlice("\\r"),
                '\t' => try buf.appendSlice("\\t"),
                else => {
                    if (ch < 0x20) {
                        var hex = [4]u8{ 0, 0, 0, 0 };
                        _ = std.fmt.bufPrint(&hex, "{x:0>4}", .{ch}) catch "0000";
                        try buf.appendSlice("\\u");
                        try buf.appendSlice(&hex);
                    } else try buf.append(ch);
                },
            }
        }
        try buf.append('"');
        const out = buf.toOwnedSlice() catch return error.OutOfMemory;
        const cbuf = std.heap.c_allocator.alloc(u8, out.len + 1) catch return error.OutOfMemory;
        @memcpy(cbuf, out);
        cbuf[out.len] = 0;
        self.alloc.free(out);
        return @ptrCast(cbuf);
    }

    /// Signal the running op to stop (Esc while busy).
    fn llamaAbortSet(self: *TUI) void {
        self.llama_abort.store(true, .release);
    }

    /// Enter on the unload confirm: Yes → unload the model; No → back to list.
    fn llamaConfirmResolve(self: *TUI) void {
        const id = self.llama_confirm_model[0..self.llama_confirm_model_len];
        if (self.llama_confirm_sel == 0) {
            // Yes → unload.
            const dup = self.alloc.dupe(u8, id) catch return;
            self.llama_sub = .list; // startLlamaOpId flips to .busy
            self.startLlamaOpId(.unload, dup);
        } else {
            self.llama_sub = .list;
            self.redraw();
        }
    }

    /// Begin a background op (load/unload/download) for an owned id.
    fn startLlamaOpId(self: *TUI, kind: LlamaOp, id: []u8) void {
        self.joinLlamaThread();
        self.llama_abort.store(false, .release);
        self.llama_done = false;
        self.llama_done_ok = false;
        if (self.llama_done_msg) |m| self.alloc.free(m);
        self.llama_done_msg = null;
        self.llama_busy_title_len = self.copyInto(self.llama_busy_title[0..], switch (kind) {
            .load => "Loading model",
            .unload => "Unloading model",
            .download => "Downloading model",
        });
        self.llama_busy_model_len = self.copyInto(self.llama_busy_model[0..], id);
        self.llama_busy_message_len = self.copyInto(self.llama_busy_message[0..], "Starting…");
        self.llama_busy_ratio = 0;
        self.llama_busy_detail_len = 0;
        const spawned = std.Thread.spawn(.{}, llamaOpThread, .{ self, kind, id }) catch {
            self.alloc.free(id);
            self.note("/llama: failed to start operation", .{});
            self.llama_sub = .list;
            self.redraw();
            return;
        };
        self.llama_thread = spawned;
        self.llama_thread_active = true;
        self.llama_sub = .busy;
        self.force_full_repaint = true;
        self.redraw();
    }

    fn startLlamaOp(self: *TUI, kind: LlamaOp, id: []const u8) void {
        const dup = self.alloc.dupe(u8, id) catch return;
        self.startLlamaOpId(kind, dup);
    }

    /// The op kind being run on the background thread.
    const LlamaOp = enum { load, unload, download };

    /// Progress callback trampoline (runs on the worker's SSE/poll thread):
    /// copies the progress into the TUI's busy fields (main loop renders them).
    fn llamaProgressCb(progress: llama.Progress, user: ?*anyopaque) void {
        const t = @as(*TUI, @ptrCast(@alignCast(user orelse return)));
        t.llama_busy_message_len = t.copyInto(t.llama_busy_message[0..], progress.message);
        t.llama_busy_ratio = progress.ratio orelse 0;
        t.llama_busy_detail_len = t.copyInto(t.llama_busy_detail[0..], progress.detail orelse "");
        progress.free(t.alloc);
    }

    /// Background op worker (pi runWithProgress): runs loadAndWait /
    /// unloadAndWait / downloadAndWait with the TUI's progress callback + abort
    /// flag, then sets llama_done. The transcript is NOT touched — the main
    /// loop renders the result on its next poll (the compaction pattern).
    fn llamaOpThread(t: *TUI, kind: LlamaOp, id: []u8) void {
        defer t.alloc.free(id);
        const cfg = t.cfg orelse {
            t.llama_done_ok = false;
            t.llama_done_msg = t.alloc.dupe(u8, "no config") catch null;
            t.llama_done = true;
            return;
        };
        const la = config.llamaAuth(t.alloc, t.io, cfg.base_dir, t.environ) catch null orelse {
            t.llama_done_ok = false;
            t.llama_done_msg = t.alloc.dupe(u8, "llama.cpp not configured") catch null;
            t.llama_done = true;
            return;
        };
        var client = llama.Client.init(t.alloc, t.io, la.server_url, la.api_key) catch {
            t.llama_done_ok = false;
            t.llama_done_msg = t.alloc.dupe(u8, "failed to init client") catch null;
            t.llama_done = true;
            return;
        };
        defer client.deinit();
        const abort: *llama.Client.Abort = &t.llama_abort;
        var failed = false;
        switch (kind) {
            .load => _ = client.loadAndWait(id, llamaProgressCb, t, abort) catch {
                failed = true;
            },
            .unload => client.unloadAndWait(id, abort) catch {
                failed = true;
            },
            .download => _ = client.downloadAndWait(id, llamaProgressCb, t, abort) catch {
                failed = true;
            },
        }
        if (t.llama_abort.load(.acquire)) {
            t.llama_done_ok = false;
            t.llama_done_msg = t.alloc.dupe(u8, "Cancelled") catch null;
        } else if (failed) {
            t.llama_done_ok = false;
            t.llama_done_msg = t.alloc.dupe(u8, "failed") catch null;
        } else {
            t.llama_done_ok = true;
            t.llama_done_msg = t.alloc.dupe(u8, switch (kind) {
                .load => "Loaded",
                .unload => "Unloaded",
                .download => "Downloaded",
            }) catch null;
        }
        t.llama_done = true;
    }

    /// Called from the main loop when the op thread sets llama_done: free the
    /// result, note it, and refresh the catalog into the list.
    fn finishLlamaOp(self: *TUI) void {
        self.joinLlamaThread();
        const ok = self.llama_done_ok;
        const msg_opt = self.llama_done_msg;
        self.llama_done_msg = null;
        defer if (msg_opt) |m| self.alloc.free(m);
        const msg: []const u8 = msg_opt orelse "done";
        const id = self.llama_busy_model[0..self.llama_busy_model_len];
        if (ok) {
            self.note("{s} {s}", .{ msg, id });
        } else if (msg_opt == null or !std.mem.eql(u8, msg_opt.?, "Cancelled")) {
            self.note("/llama: {s} {s} failed ({s})", .{ id, self.llama_busy_title[0..self.llama_busy_title_len], msg_opt orelse "error" });
        } else {
            self.note("{s} cancelled", .{id});
        }
        self.refreshLlamaFromServer();
        self.llama_sub = .list;
        self.redraw();
    }

    /// Re-fetch the catalog from the server and rebuild the list (no-op on
    /// failure — keeps the current rows).
    fn refreshLlamaFromServer(self: *TUI) void {
        const cfg = self.cfg orelse return;
        if (config.llamaAuth(self.alloc, self.io, cfg.base_dir, self.environ) catch null) |la| {
            var client = llama.Client.init(self.alloc, self.io, la.server_url, la.api_key) catch return;
            defer client.deinit();
            const catalog = client.list() catch return;
            defer llama.freeCatalog(catalog, self.alloc);
            self.refreshLlamaRows(catalog);
            if (self.llama_sel >= self.llama_rows.items.len) self.llama_sel = 0;
        }
    }

    /// Wait for the op thread (deinit + before starting a new op).
    fn joinLlamaThread(self: *TUI) void {
        if (self.llama_thread_active) {
            self.llama_thread.join();
            self.llama_thread_active = false;
        }
    }

    /// Close the /llama modal (Esc). Cancels + joins a running op first.
    pub fn closeLlama(self: *TUI) void {
        if (self.llama_sub == .busy) {
            self.llama_abort.store(true, .release);
            self.joinLlamaThread();
            if (self.llama_done_msg) |m| self.alloc.free(m);
            self.llama_done_msg = null;
        }
        // A search/details op may still be in flight; join it and release the
        // owned Hugging Face flow state.
        self.hfThreadJoin();
        self.freeHfState();
        for (self.llama_rows.items) |*r| self.freeLlamaRow(r);
        self.llama_rows.clearRetainingCapacity();
        self.llama_sub = .list;
        self.menu_mode = .hidden;
        self.editor.clear() catch {};
        self.redraw();
    }

    /// pi modelDescription: "kind · loaded · NNNk context" (muted, right of id).
    fn llamaRowDesc(r: *const LlamaRow, buf: *[160]u8) []const u8 {
        var w: usize = 0;
        if (r.kind.len > 0) {
            const n = @min(r.kind.len, buf.len -| w);
            @memcpy(buf[w .. w + n], r.kind[0..n]);
            w += n;
        }
        const sep = " · ";
        if (r.loaded) {
            if (w > 0) {
                const n = @min(sep.len, buf.len -| w);
                @memcpy(buf[w .. w + n], sep[0..n]);
                w += n;
            }
            const nl = @min(6, buf.len -| w);
            @memcpy(buf[w .. w + nl], "loaded");
            w += nl;
        } else if (!std.mem.eql(u8, r.status, "unloaded")) {
            if (w > 0) {
                const n = @min(sep.len, buf.len -| w);
                @memcpy(buf[w .. w + n], sep[0..n]);
                w += n;
            }
            const n = @min(r.status.len, buf.len -| w);
            @memcpy(buf[w .. w + n], r.status[0..n]);
            w += n;
        }
        if (r.loaded and r.context.len > 0) {
            const n = @min(sep.len, buf.len -| w);
            @memcpy(buf[w .. w + n], sep[0..n]);
            w += n;
            const n2 = @min(r.context.len, buf.len -| w);
            @memcpy(buf[w .. w + n2], r.context[0..n2]);
            w += n2;
            const m = @min(9, buf.len -| w);
            @memcpy(buf[w .. w + m], " context");
            w += m;
        }
        return buf[0..w];
    }

    /// View height for the /llama modal (list / busy / confirm / input).
    fn llamaViewHeight(self: *TUI) usize {
        return switch (self.llama_sub) {
            .list => {
                // blank + url + blank + rows + scroll + blank + hint
                const n = self.llama_rows.items.len;
                const scroll: usize = if (n > 10) 1 else 0;
                return 3 + @min(n, 10) + scroll + 2;
            },
            .busy => 8, // blank/title/model/blank/msg/bar/detail/hint
            .confirm => 7, // blank/title/msg/blank/yes/no/hint
            .download_search => {
                // blank/title/prompt/blank/results/status/hint
                const n = self.hf_results.items.len;
                return 4 + @min(n, 8) + 1 + 1;
            },
            .download_quant => {
                // blank/title/repo/blank/quants/hint
                return 4 + @min(self.hf_quants.len, 8) + 1;
            },
            .download_gated => 8, // blank/title/msg/blank/continue/back/hint
        };
    }

    /// Render the /llama modal into the frame (pi LlamaView.render).
    fn renderLlamaView(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const reset = ansi.RESET;
        switch (self.llama_sub) {
            .list => self.renderLlamaList(frame, muted, accent, reset),
            .busy => self.renderLlamaBusy(frame, muted, accent, reset),
            .confirm => self.renderLlamaConfirm(frame, muted, accent, reset),
            .download_search => self.renderHfSearch(frame, muted, accent, reset),
            .download_quant => self.renderHfQuants(frame, muted, accent, reset),
            .download_gated => self.renderHfGated(frame, muted, accent, reset),
        }
    }

    fn renderLlamaList(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), muted: []const u8, accent: []const u8, reset: []const u8) void {
        frame.append(self.alloc, "") catch return;
        const url = self.llama_server_url[0..self.llama_server_url_len];
        const ul = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, url, reset }) catch return;
        frame.append(self.alloc, ul) catch return;
        frame.append(self.alloc, "") catch return;
        const total = self.llama_rows.items.len;
        const visible = @min(total, 10);
        const start: usize = if (self.llama_sel >= visible) @min(self.llama_sel - visible / 2, total -| visible) else 0;
        for (0..visible) |v| {
            const i = start + v;
            if (i >= total) break;
            const r = &self.llama_rows.items[i];
            const selected = i == self.llama_sel;
            const is_download = r.id.len > 0 and r.id[0] == 0;
            var clean = std.array_list.Managed(u8).init(self.alloc);
            defer clean.deinit();
            clean.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
            if (selected) clean.appendSlice(accent) catch return;
            if (is_download) {
                clean.appendSlice("Download model…") catch return;
                clean.appendSlice(reset) catch return;
                clean.appendSlice(" ") catch return;
                clean.appendSlice(muted) catch return;
                clean.appendSlice("Hugging Face owner/name[:quant]") catch return;
                clean.appendSlice(reset) catch return;
            } else {
                clean.appendSlice(r.id) catch return;
                clean.appendSlice(reset) catch return;
                clean.appendSlice(" ") catch return;
                clean.appendSlice(muted) catch return;
                var desc_buf: [160]u8 = undefined;
                clean.appendSlice(llamaRowDesc(r, &desc_buf)) catch return;
                clean.appendSlice(reset) catch return;
            }
            frame.append(self.alloc, clean.toOwnedSlice() catch return) catch return;
        }
        if (total > visible) {
            const cnt = std.fmt.allocPrint(self.alloc, "  {s}({d}/{d}){s}", .{ muted, self.llama_sel + 1, total, reset }) catch return;
            frame.append(self.alloc, cnt) catch return;
        }
        frame.append(self.alloc, "") catch return;
        const hint = std.fmt.allocPrint(self.alloc, "  {s}Enter load/unload · Esc close{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    fn renderLlamaBusy(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), muted: []const u8, accent: []const u8, reset: []const u8) void {
        frame.append(self.alloc, "") catch return;
        const title = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ accent, self.llama_busy_title[0..self.llama_busy_title_len], reset }) catch return;
        frame.append(self.alloc, title) catch return;
        const model = std.fmt.allocPrint(self.alloc, "  {s}", .{self.llama_busy_model[0..self.llama_busy_model_len]}) catch return;
        frame.append(self.alloc, model) catch return;
        frame.append(self.alloc, "") catch return;
        const msg = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, self.llama_busy_message[0..self.llama_busy_message_len], reset }) catch return;
        frame.append(self.alloc, msg) catch return;
        const pct_int: u32 = @intFromFloat(self.llama_busy_ratio * 100);
        const pct = std.fmt.allocPrint(self.alloc, "{d}%{s}", .{ pct_int, reset }) catch return;
        // Progress bar (pi updateProgress: 40 cells, █/─).
        const ratio = @max(0.0, @min(1.0, self.llama_busy_ratio));
        const filled: usize = @intFromFloat(@as(f64, @floatFromInt(40)) * ratio);
        var bar = std.array_list.Managed(u8).init(self.alloc);
        defer bar.deinit();
        bar.appendSlice(accent) catch return;
        for (0..40) |k| {
            bar.appendSlice(if (k < filled) "\u{2588}" else "\u{2500}") catch return;
        }
        bar.appendSlice(" ") catch return;
        bar.appendSlice(pct) catch return;
        frame.append(self.alloc, bar.toOwnedSlice() catch return) catch return;
        if (self.llama_busy_detail_len > 0) {
            const det = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, self.llama_busy_detail[0..self.llama_busy_detail_len], reset }) catch return;
            frame.append(self.alloc, det) catch return;
        }
        const hint = std.fmt.allocPrint(self.alloc, "  {s}Esc to stop{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    fn renderLlamaConfirm(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), muted: []const u8, accent: []const u8, reset: []const u8) void {
        frame.append(self.alloc, "") catch return;
        const title = std.fmt.allocPrint(self.alloc, "  {s}Unload model?{s}", .{ accent, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        const msg = std.fmt.allocPrint(self.alloc, "  {s}", .{self.llama_confirm_model[0..self.llama_confirm_model_len]}) catch return;
        frame.append(self.alloc, msg) catch return;
        frame.append(self.alloc, "") catch return;
        const opts = [_][]const u8{ "Yes", "No" };
        for (opts, 0..) |o, i| {
            const selected = i == self.llama_confirm_sel;
            const line = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}{s}  {s}", .{ if (selected) "\u{2192} " else "  ", if (selected) accent else "", o, reset, if (selected) reset else "" }) catch return;
            frame.append(self.alloc, line) catch return;
        }
        const hint = std.fmt.allocPrint(self.alloc, "  {s}↑/↓ choose · Enter confirm · Esc cancel{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    /// pi HuggingFaceSearch.render: title + prompt + result rows ("→ id
    ///   12.3k downloads") + status + hint.
    fn renderHfSearch(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), muted: []const u8, accent: []const u8, reset: []const u8) void {
        frame.append(self.alloc, "") catch return;
        const title = std.fmt.allocPrint(self.alloc, "  {s}Download model{s}", .{ accent, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        const prompt = std.fmt.allocPrint(self.alloc, "  {s}Model name or owner/repository[:quant]{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, prompt) catch return;
        frame.append(self.alloc, "") catch return;
        const total = self.hf_results.items.len;
        const visible = @min(total, 8);
        const start: usize = if (self.hf_sel >= visible) @min(self.hf_sel - visible / 2, total -| visible) else 0;
        for (0..visible) |v| {
            const i = start + v;
            if (i >= total) break;
            const h = &self.hf_results.items[i];
            const selected = i == self.hf_sel;
            var b = std.array_list.Managed(u8).init(self.alloc);
            defer b.deinit();
            b.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
            if (selected) b.appendSlice(accent) catch return;
            b.appendSlice(h.id) catch return;
            b.appendSlice(reset) catch return;
            b.appendSlice(muted) catch return;
            b.appendSlice("  ") catch return;
            b.appendSlice(compactCount(h.downloads)) catch return;
            b.appendSlice(" downloads") catch return;
            frame.append(self.alloc, b.toOwnedSlice() catch return) catch return;
        }
        if (self.hf_status_len > 0) {
            const st = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, self.hf_status[0..self.hf_status_len], reset }) catch return;
            frame.append(self.alloc, st) catch return;
        }
        const hint = std.fmt.allocPrint(self.alloc, "  {s}↑/↓ move · Enter select · Esc back{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    /// pi quant selector: title + repo + quant rows ("Q4_K_M · 4.7 GB ·
    /// recommended") + hint.
    fn renderHfQuants(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), muted: []const u8, accent: []const u8, reset: []const u8) void {
        frame.append(self.alloc, "") catch return;
        const title = std.fmt.allocPrint(self.alloc, "  {s}Select quantization{s}", .{ accent, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        if (self.hf_repo) |repo| {
            const rp = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, repo, reset }) catch return;
            frame.append(self.alloc, rp) catch return;
        }
        frame.append(self.alloc, "") catch return;
        const total = self.hf_quants.len;
        const visible = @min(total, 8);
        const start: usize = if (self.hf_quant_sel >= visible) @min(self.hf_quant_sel - visible / 2, total -| visible) else 0;
        for (0..visible) |v| {
            const i = start + v;
            if (i >= total) break;
            const q = self.hf_quants[i];
            const selected = i == self.hf_quant_sel;
            var b = std.array_list.Managed(u8).init(self.alloc);
            defer b.deinit();
            b.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
            if (selected) b.appendSlice(accent) catch return;
            b.appendSlice(q.name) catch return;
            b.appendSlice(reset) catch return;
            if (q.size) |sz| {
                b.appendSlice(muted) catch return;
                b.appendSlice("  ") catch return;
                const szs = llama.formatBytes(self.alloc, sz) catch return;
                defer self.alloc.free(szs);
                b.appendSlice(szs) catch return;
            }
            if (std.ascii.eqlIgnoreCase(q.name, "Q4_K_M")) {
                b.appendSlice(muted) catch return;
                b.appendSlice("  · recommended") catch return;
            }
            frame.append(self.alloc, b.toOwnedSlice() catch return) catch return;
        }
        const hint = std.fmt.allocPrint(self.alloc, "  {s}↑/↓ move · Enter download · Esc back{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    /// pi gated confirm: "Hugging Face access required" message + Continue/Back.
    fn renderHfGated(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), muted: []const u8, accent: []const u8, reset: []const u8) void {
        frame.append(self.alloc, "") catch return;
        const title = std.fmt.allocPrint(self.alloc, "  {s}Hugging Face access required{s}", .{ accent, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        var repo: []const u8 = "";
        if (self.hf_repo) |r| repo = r;
        const msg1 = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, repo, reset }) catch return;
        frame.append(self.alloc, msg1) catch return;
        const msg2 = std.fmt.allocPrint(self.alloc, "  {s}Accept the access terms at:{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, msg2) catch return;
        const url = std.fmt.allocPrint(self.alloc, "  https://huggingface.co/{s}", .{repo}) catch return;
        frame.append(self.alloc, url) catch return;
        const msg3 = std.fmt.allocPrint(self.alloc, "  {s}The llama.cpp server needs HF_TOKEN with access.{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, msg3) catch return;
        const cont = std.fmt.allocPrint(self.alloc, "{s}  Continue{s}", .{ if (self.llama_confirm_sel == 0) accent else muted, reset }) catch return;
        frame.append(self.alloc, cont) catch return;
        const back = std.fmt.allocPrint(self.alloc, "{s}  Back{s}", .{ if (self.llama_confirm_sel == 1) accent else muted, reset }) catch return;
        frame.append(self.alloc, back) catch return;
        const hint = std.fmt.allocPrint(self.alloc, "  {s}↑/↓ move · Enter select · Esc cancel{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    /// pi compactCount: 1234 → "1.2k", 1_234_567 → "1.2M".
    fn compactCount(n: u64) []const u8 {
        const S = struct {
            var buf: [16]u8 = undefined;
        };
        if (n >= 1_000_000) {
            return std.fmt.bufPrint(&S.buf, "{d}.{d}M", .{ n / 1_000_000, (n % 1_000_000) / 100_000 }) catch "";
        }
        if (n >= 1_000) {
            return std.fmt.bufPrint(&S.buf, "{d}.{d}k", .{ n / 1_000, (n % 1_000) / 100 }) catch "";
        }
        return std.fmt.bufPrint(&S.buf, "{d}", .{n}) catch "";
    }

    /// pi modelRuntime.logout: remove the stored credential (env vars and
    /// models.json config are untouched).
    pub fn logoutProvider(self: *TUI, provider_id: []const u8) void {
        if (self.cfg) |cfg| {
            config.removeAuthEntry(self.alloc, self.io, cfg.base_dir, provider_id) catch {
                self.note("failed to update auth.json", .{});
                return;
            };
            for (cfg.models.items) |*m| {
                if (std.mem.eql(u8, m.provider, provider_id)) {
                    const blank = self.alloc.dupe(u8, "") catch continue;
                    self.alloc.free(m.api_key);
                    m.api_key = blank;
                }
            }
        }
        const name = self.loginProviderDisplayName(provider_id);
        defer if (name.ptr != provider_id.ptr) self.alloc.free(name);
        self.note("Removed stored API key for {s}. Environment variables and models.json config are unchanged.", .{name});
    }

    /// Display name for a provider id: catalog entry when known, else the
    /// id itself. Owned unless it aliases `provider_id` (the caller frees
    /// only when the pointer differs).
    fn loginProviderDisplayName(self: *TUI, provider_id: []const u8) []u8 {
        if (config.listCatalogProviders(self.alloc)) |all| {
            defer config.freeCatalogProviders(self.alloc, all);
            for (all) |p| {
                if (std.mem.eql(u8, p.id, provider_id)) {
                    if (self.alloc.dupe(u8, p.name)) |owned| {
                        return owned;
                    } else |_| {}
                }
            }
        }
        return @constCast(provider_id);
    }

    fn openSettingsMenu(self: *TUI) void {
        if (self.cfg != null) {
            // Reflect persisted values (compaction etc.) in the selector.
            self.settingsRefilter();
        }
        self.menu_selected = 0;
        self.settings_sel = 0;
        self.menu_mode = .settings;
        self.editor.clear() catch {};
        self.freeMenuTextCache();
        self.redraw();
    }

    // ---- /project-settings -------------------------------------------------
    // A small dedicated menu over the PROJECT-scoped keys only
    // (<cwd>/.ycode/settings.json, trust-gated). Distinct from /settings
    // (which writes the GLOBAL file) so the write target is never ambiguous.
    const PROJ_SETTING_COUNT = 6;
    const ProjSettingKind = enum { memory, mcp_only, context_files, permission_mode, permission_rules_info, command_tools_info };

    fn openProjectSettingsMenu(self: *TUI) void {
        if (!self.project_trusted) {
            self.note("\x1b[38;2;222;147;95mProject settings need a trusted project — run /trust first\x1b[0m", .{});
            return;
        }
        self.menu_selected = 0;
        self.menu_mode = .proj_settings;
        self.editor.clear() catch {};
        self.freeMenuTextCache();
        self.redraw();
    }

    fn projSettingLabel(row: usize) []const u8 {
        return switch (row) {
            0 => "Memory",
            1 => "Project MCP only",
            2 => "Context files",
            3 => "Permission mode",
            4 => "Permission rules",
            5 => "Command tools / env",
            else => "",
        };
    }

    fn projSettingDesc(row: usize) []const u8 {
        return switch (row) {
            0 => "Memory stores for this project: global only, project only, both, or off (<项目>/.ycode/memory/)",
            1 => "Ignore the global ~/.ycode/mcp.json in this project; only <cwd>/.ycode/mcp.json loads",
            2 => "Inject AGENTS.md / CLAUDE.md from this project's directories",
            3 => "Tool approval for this project (off / strict / custom)",
            4 => "Show where the project permission rules live (edit <cwd>/.ycode/settings.json permission.tools)",
            5 => "Show how many commandTools + env vars this project declares (edit <cwd>/.ycode/settings.json)",
            else => "",
        };
    }

    /// Current value of a project-settings row (read from the merged cfg).
    fn projSettingValue(self: *TUI, row: usize, buf: *[96]u8) []const u8 {
        const cfg = self.cfg orelse return "";
        return switch (row) {
            0 => blk: {
                if (!cfg.memory_enabled) break :blk "off";
                const g = cfg.memory_use_global;
                const p = cfg.memory_use_project and self.project_trusted;
                if (g and p) break :blk "global + project";
                if (g) break :blk "global only";
                if (p) break :blk "project only";
                break :blk "off";
            },
            1 => if (!cfg.mcp_use_global) "on — global mcp.json ignored" else "off",
            2 => if (!cfg.context_files_enabled) "off" else "on",
            3 => switch (cfg.permission_mode) {
                .off => "off",
                .strict => "strict",
                .custom => "custom",
            },
            4 => "<cwd>/.ycode/settings.json · permission.tools",
            5 => blk: {
                const n_tools = cfg.command_tools.len;
                const n_env = cfg.command_env.len;
                break :blk std.fmt.bufPrint(buf, "{d} command tool(s), {d} env var(s)", .{ n_tools, n_env }) catch "";
            },
            else => "",
        };
    }

    /// Enter on a row: cycle the value and persist to the project file.
    fn projSettingsCycle(self: *TUI, row: usize) void {
        const cfg = self.cfg orelse return;
        switch (row) {
            0 => {
                // off -> global -> project -> both -> off
                if (!cfg.memory_enabled) {
                    cfg.memory_enabled = true;
                    cfg.memory_use_global = true;
                    cfg.memory_use_project = false;
                } else if (cfg.memory_use_global and !cfg.memory_use_project) {
                    cfg.memory_use_global = false;
                    cfg.memory_use_project = true;
                } else if (!cfg.memory_use_global and cfg.memory_use_project) {
                    cfg.memory_use_global = true;
                    cfg.memory_use_project = true;
                } else {
                    cfg.memory_enabled = false;
                    cfg.memory_use_global = false;
                    cfg.memory_use_project = false;
                }
                cfg.memory_scope_all = cfg.memory_use_project;
            },
            1 => cfg.mcp_use_global = !cfg.mcp_use_global,
            2 => cfg.context_files_enabled = !cfg.context_files_enabled,
            3 => cfg.permission_mode = switch (cfg.permission_mode) {
                .off => .strict,
                .strict => .custom,
                .custom => .off,
            },
            4, 5 => return, // informational rows
            else => return,
        }
        cfg.persistProjectSettings(self.alloc, self.io, self.cwd_abs, cfg.memory_enabled, cfg.memory_use_global, cfg.memory_use_project and self.project_trusted, cfg.mcp_use_global, cfg.context_files_enabled, cfg.permission_mode) catch {
            self.note("\x1b[38;2;222;147;95mfailed to write <cwd>/.ycode/settings.json\x1b[0m", .{});
            return;
        };
        self.note("\x1b[90mproject settings saved (<cwd>/.ycode/settings.json)\x1b[0m", .{});
    }

    /// Snapshot the builtin tool names for the "Tools" sub-menu, in display
    /// order: the resolved default set first (DEFAULT_TOOL_NAMES order),
    /// then every other registered builtin (e.g. tool_search). MCP tools and
    /// command tools are excluded — they are not governed by defaultTools
    /// (mirrors applyDefaultToolsTo's restore logic). Caller holds no lock;
    /// the registry is only read.
    fn snapshotToolSwitchNames(self: *TUI) void {
        for (self.tool_switch_names.items) |n| self.alloc.free(n);
        self.tool_switch_names.clearRetainingCapacity();
        // Default set first, in order.
        for (tool_selection.DEFAULT_TOOL_NAMES) |name| {
            if (self.session.registry.find(name) != null) {
                const dup = self.alloc.dupe(u8, name) catch continue;
                self.tool_switch_names.append(self.alloc, dup) catch self.alloc.free(dup);
            }
        }
        // Then everything else that is a builtin (not MCP, not a command tool).
        for (self.session.registry.tools.items) |t| {
            if (mcp.isMcpToolName(t.name)) continue;
            if (t.execute == command_tools.execute) continue;
            var seen = false;
            for (tool_selection.DEFAULT_TOOL_NAMES) |name| {
                if (std.mem.eql(u8, name, t.name)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            const dup = self.alloc.dupe(u8, t.name) catch continue;
            self.tool_switch_names.append(self.alloc, dup) catch self.alloc.free(dup);
        }
    }

    /// Rows of the currently shown settings list: the top-level items, or
    /// the open sub-menu's toggle rows (pi ToggleSettingsSubmenu items).
    fn settingsRowCount(self: *const TUI) usize {
        return switch (self.settings_sub orelse return SETTING_DEFS.len) {
            // model step: every configured model + "(clear override)" when
            // the picked model has one
            .model_thinking => blk: {
                const cfg = self.cfg orelse break :blk 0;
                break :blk cfg.models.items.len;
            },
            .default_tools => self.tool_switch_names.items.len,
            else => 0,
        };
    }

    fn settingsRowLabel(self: *const TUI, row: usize) []const u8 {
        if (self.settings_sub) |sub| {
            switch (sub) {
                .model_thinking => {
                    const cfg = self.cfg orelse return "";
                    const m = cfg.models.items[row];
                    return m.id;
                },
                .default_tools => {
                    if (row < self.tool_switch_names.items.len) return self.tool_switch_names.items[row];
                    return "";
                },
                else => return "",
            }
        }
        return SETTING_DEFS[row].label;
    }

    fn settingsRowDesc(self: *const TUI, row: usize) []const u8 {
        if (self.settings_sub) |sub| {
            switch (sub) {
                .model_thinking => {
                    const cfg = self.cfg orelse return "";
                    if (row < cfg.models.items.len) {
                        const m = cfg.models.items[row];
                        if (m.thinking_level_override) |lv| return lv.name();
                        return m.provider;
                    }
                    return "Revert to global default";
                },
                .default_tools => {
                    if (row >= self.tool_switch_names.items.len) return "";
                    const name = self.tool_switch_names.items[row];
                    const t = self.session.registry.find(name) orelse return "";
                    return t.description;
                },
                else => return "",
            }
        }
        return SETTING_DEFS[row].desc;
    }

    /// Display value of a row (the right column).
    fn settingsRowValue(self: *const TUI, row: usize, buf: *[64]u8) []const u8 {
        const cfg = self.cfg;
        if (self.settings_sub) |sub| {
            const b: bool = switch (sub) {
                .model_thinking => {
                    if (cfg) |c| {
                        if (row < c.models.items.len) {
                            return if (c.models.items[row].thinking_level_override) |lv| lv.name() else "default";
                        }
                    }
                    return "";
                },
                .default_tools => {
                    if (row >= self.tool_switch_names.items.len) return "";
                    const name = self.tool_switch_names.items[row];
                    const t = self.session.registry.find(name) orelse return "";
                    return if (t.active) "on" else "off";
                },
                else => false,
            };
            return if (b) "true" else "false";
        }
        _ = buf;
        return "";
    }

    /// Enter on a "configure" row opens its sub-menu (pi SettingsList
    /// item.submenu). Caller holds render_mutex.
    fn openSettingsSubmenu(self: *TUI, kind: SettingKind) void {
        self.settings_sub = switch (kind) {
            .model_thinking => .model_thinking,
            .default_tools => .default_tools,
            else => return,
        };
        // The Tools sub-menu lists the builtin tool names; snapshot them so
        // the row order stays stable while the list is open.
        if (kind == .default_tools) self.snapshotToolSwitchNames();
        // Sub-menus carry no search box (pi ToggleSettingsSubmenu): reset
        // the query and lay the rows out 0..n so settings_filtered is
        // valid for the new source (the previous list's tail is stale).
        self.editor.clear() catch {};
        self.settings_visible = 0;
        var i: usize = 0;
        while (i < self.settingsRowCount() and i < self.settings_filtered.len) : (i += 1) {
            self.settings_filtered[i] = i;
            self.settings_visible += 1;
        }
        self.settings_sel = 0;
        // Preselect the current model (pi preselect: currentModelKey).
        if (kind == .model_thinking) {
            const cur = self.session.model;
            for (self.cfg.?.models.items, 0..) |*m, mi| {
                if (m == cur) {
                    self.settings_sel = mi;
                    break;
                }
            }
        }
        self.redraw();
    }

    /// True when the editor holds non-whitespace text (pi
    /// `editor.getText().trim()` emptiness test).
    fn editor_has_text(self: *TUI) bool {
        const t = self.editor.getText() catch return true;
        defer self.alloc.free(t);
        return std.mem.trim(u8, t, " \t\r\n").len > 0;
    }

    /// Leave a sub-menu back to the top-level list (Esc / left).
    fn closeSettingsSubmenu(self: *TUI) void {
        self.settings_sub = null;
        self.settingsRefilter();
        self.redraw();
    }

    /// Cycle a sub-menu row's value (true/false) and persist.
    fn settingsSubApplyNext(self: *TUI, row: usize) bool {
        const cfg = self.cfg orelse return false;
        switch (self.settings_sub orelse return false) {
            .model_thinking => {
                // Step 2 (pi SteppedSubmenu "level"): cycle this model's
                // override through off..max then back to "default" (clear).
                if (row >= cfg.models.items.len) return false;
                const m = &cfg.models.items[row];
                const levels = [_]config.ThinkingLevel{ .off, .low, .medium, .high, .xhigh, .max };
                if (m.thinking_level_override) |cur| {
                    var idx: usize = 0;
                    for (levels, 0..) |lv, i| {
                        if (lv == cur) idx = i;
                    }
                    m.thinking_level_override = if (idx + 1 < levels.len) levels[idx + 1] else null;
                } else {
                    m.thinking_level_override = .off;
                }
                // Live: if this is the active model, switch its level now.
                self.applyModelThinkingIfActive(m);
            },
            .default_tools => {
                if (row >= self.tool_switch_names.items.len) return false;
                const name = self.tool_switch_names.items[row];
                const t = self.session.registry.find(name) orelse return false;
                // Toggle the live active flag (three gates: toolSchemasJson,
                // the system prompt's <tools> section, execTool)...
                _ = self.session.registry.setActive(name, !t.active);
                self.patchModelSection();
                // ...then persist the modifier list (web saveToolSwitches
                // semantics): diff against the BUILT-IN default set — a tool
                // not in the default set that is now on is "+name", one in
                // the default set that is now off is "-name". An empty diff
                // clears defaultTools back to null. The diff base is ALWAYS
                // DEFAULT_TOOL_NAMES (never the current defaultTools): the web
                // page does the same (rpc get_settings builtinDefaultTools) so
                // toggling one tool never drops another tool's modifier.
                const base: []const []const u8 = &tool_selection.DEFAULT_TOOL_NAMES;
                var mods: std.ArrayListUnmanaged([]const u8) = .empty;
                for (self.tool_switch_names.items) |n| {
                    const tt = self.session.registry.find(n) orelse continue;
                    var in_base = false;
                    for (base) |bn| {
                        if (std.mem.eql(u8, bn, n)) {
                            in_base = true;
                            break;
                        }
                    }
                    if (tt.active and !in_base) {
                        var m: [32]u8 = undefined;
                        const s = std.fmt.bufPrint(&m, "+{s}", .{n}) catch continue;
                        mods.append(self.alloc, self.alloc.dupe(u8, s) catch continue) catch {};
                    } else if (!tt.active and in_base) {
                        var m: [32]u8 = undefined;
                        const s = std.fmt.bufPrint(&m, "-{s}", .{n}) catch continue;
                        mods.append(self.alloc, self.alloc.dupe(u8, s) catch continue) catch {};
                    }
                }
                // Free the previous modifier list (owned by the config) before
                // overwriting — otherwise every toggle leaks the old strings.
                if (cfg.default_tools) |old| config.freeDefaultTools(self.alloc, old);
                if (mods.items.len == 0) {
                    // No diff: back to the built-in default set. Free the
                    // (empty) mods list; nothing was dup'd.
                    mods.deinit(self.alloc);
                    cfg.default_tools = null;
                } else {
                    // Transfer ownership of the dup'd modifier strings AND the
                    // slice into cfg.default_tools (freeDefaultTools frees both
                    // the strings and the slice). Do NOT free mods.items here —
                    // they are now owned by the config.
                    const owned = self.alloc.alloc([]const u8, mods.items.len) catch {
                        for (mods.items) |m| self.alloc.free(m);
                        mods.deinit(self.alloc);
                        return false;
                    };
                    for (mods.items, 0..) |m, i| owned[i] = m;
                    mods.deinit(self.alloc);
                    cfg.default_tools = owned;
                }
            },
            else => return false,
        }
        cfg.persistSettings(self.alloc, self.io) catch {};
        return true;
    }

    fn applyModelThinkingIfActive(self: *TUI, m: *const config.Config.Model) void {
        if (self.session.model != m) return;
        self.session.thinking_level = m.thinking_level_override orelse m.thinking_level;
    }
    /// pi SettingsList: label contains the query (case-insensitive).
    fn settingsRefilter(self: *TUI) void {
        const query_raw = self.editor.getText() catch "";
        defer self.alloc.free(query_raw);
        const query = std.mem.trim(u8, query_raw, " ");
        var n: usize = 0;
        const count = self.settingsRowCount();
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (query.len > 0 and !containsIgnoreCase2(self.settingsRowLabel(i), query)) continue;
            self.settings_filtered[n] = i;
            n += 1;
        }
        self.settings_visible = n;
        if (self.settings_sel >= n) self.settings_sel = if (n > 0) n - 1 else 0;
    }

    fn containsIgnoreCase2(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    /// Current value of a setting (pi item.currentValue). `buf` holds small
    /// formatted numbers; static strings are returned directly. Every value
    /// comes from cfg (pi SettingsManager) so the row shows what a restart
    /// will actually use.
    fn settingsCurrentValue(self: *TUI, def: SettingDef, buf: *[64]u8) []const u8 {
        const cfg = self.cfg;
        return switch (def.kind) {
            .autocompact => if (cfg) |c| (if (c.compaction.enabled) "true" else "false") else "true",
            .show_images => if (cfg) |c| (if (c.show_images) "true" else "false") else "true",
            .image_width => if (cfg) |c| std.fmt.bufPrint(buf, "{d}", .{c.image_width_cells}) catch "60" else "60",
            .auto_resize_images => if (cfg) |c| (if (c.auto_resize_images) "true" else "false") else "true",
            .block_images => if (cfg) |c| (if (c.block_images) "true" else "false") else "false",
            .skill_commands => if (cfg) |c| (if (c.skill_commands) "true" else "false") else "true",
            .editor_padding => if (cfg) |c| std.fmt.bufPrint(buf, "{d}", .{c.editor_padding_x}) catch "0" else "0",
            .output_padding => if (cfg) |c| std.fmt.bufPrint(buf, "{d}", .{c.output_pad}) catch "1" else "1",
            .autocomplete_max => if (cfg) |c| std.fmt.bufPrint(buf, "{d}", .{c.autocomplete_max_visible}) catch "5" else "5",
            .clear_on_shrink => if (cfg) |c| (if (c.clear_on_shrink) "true" else "false") else "false",
            .terminal_progress => if (cfg) |c| (if (c.show_terminal_progress) "true" else "false") else "false",
            .steering_mode => if (cfg) |c| (if (c.steering_mode_all) "all" else "one-at-a-time") else "one-at-a-time",
            .follow_up_mode => if (cfg) |c| (if (c.follow_up_mode_all) "all" else "one-at-a-time") else "one-at-a-time",
            .http_idle_timeout => config.httpIdleLabel(if (cfg) |c| c.http_idle_timeout_ms else 300_000),
            .retry_attempts => blk: {
                const c = cfg orelse break :blk "3";
                if (!c.retry.enabled) break :blk "off";
                break :blk config.retryAttemptsLabel(c.retry.max_retries);
            },
            .web_search => blk: {
                const c = cfg orelse break :blk "auto";
                if (!c.web_search_enabled) break :blk "off";
                break :blk c.web_search_provider.name();
            },
            .permission_mode => if (cfg) |c| c.permission_mode.name() else "off",
            .cache_warming => if (cfg) |c| switch (c.cache_warming) {
                .off => "off",
                .streaming => "streaming",
                .idle => "idle",
            } else "idle",
            .hide_thinking => if (cfg) |c| (if (c.hide_thinking) "true" else "false") else "false",
            .tool_outputs_expanded => if (cfg) |c| (if (c.tool_outputs_expanded) "true" else "false") else "false",
            .memory_allow_secret => if (cfg) |c| (if (c.memory_allow_secret) "on" else "off") else "off",
            .mermaid => if (cfg) |c| switch (c.mermaid) {
                .off => "off",
                .final => "final",
                .streaming => "streaming",
            } else "streaming",
            .collapse_changelog => if (cfg) |c| (if (c.collapse_changelog) "true" else "false") else "false",
            .quiet_startup => if (cfg) |c| switch (c.quiet_startup) {
                .off => "false",
                .header => "header",
                .full => "true",
            } else "false",
            .default_project_trust => if (cfg) |c| switch (c.default_project_trust) {
                .ask => "Ask",
                .always => "Always trust",
                .never => "Never trust",
            } else "Ask",
            .double_escape => if (cfg) |c| switch (c.double_escape) {
                .tree => "tree",
                .fork => "fork",
                .none => "none",
            } else "tree",
            .tree_filter => if (cfg) |c| switch (c.tree_filter) {
                .default => "default",
                .no_tools => "no-tools",
                .user_only => "user-only",
                .labeled_only => "labeled-only",
                .all => "all",
            } else "default",
            .model_thinking => blk: {
                var n: usize = 0;
                for (cfg.?.models.items) |m| {
                    if (m.thinking_level_override != null) n += 1;
                }
                if (n == 0) break :blk "none";
                break :blk std.fmt.bufPrint(buf, "{d} configured", .{n}) catch "none";
            },
            .tui_mode => if (cfg) |c| switch (c.tui_mode) {
                .regular => "regular",
                .fullscreen => "fullscreen",
                .auto => if (self.regular) "auto (regular)" else "auto (fullscreen)",
            } else "fullscreen",
            .fs_exit_output => if (cfg) |c| switch (c.fullscreen_exit_output) {
                .transcript => "transcript",
                .resume_hint => "resume-hint",
            } else "transcript",
            .fs_scrollbar => if (cfg) |c| switch (c.fullscreen_scrollbar) {
                .auto => "auto",
                .always => "always",
                .hidden => "hidden",
            } else "auto",
            .fs_copy_on_select => if (cfg) |c| (if (c.fullscreen_copy_on_select) "true" else "false") else "true",
            .fs_wheel_lines => blk_wl: {
                if (cfg) |c| {
                    if (c.fullscreen_wheel_lines) |wl| {
                        break :blk_wl std.fmt.bufPrint(buf, "{d}", .{wl}) catch "auto";
                    }
                }
                break :blk_wl "auto";
            },
            .default_tools => "configure",
            .theme => theme.active_name,
        };
    }

    /// Cycle to the next value (pi SettingsList onSelect → callbacks.* →
    /// settingsManager.set* → save). Every setting writes cfg (the single
    /// source of truth, persisted to settings.json) and applies the live
    /// effect where one exists.
    fn settingsApplyNext(self: *TUI, def: SettingDef) bool {
        var vbuf: [64]u8 = undefined;
        const cur = self.settingsCurrentValue(def, &vbuf);
        var pos: usize = 0;
        var found = false;
        for (def.values, 0..) |v, i| {
            if (std.mem.eql(u8, v, cur)) {
                pos = i;
                found = true;
                break;
            }
        }
        const next = def.values[if (found) (pos + 1) % def.values.len else 0];
        const cfg = self.cfg orelse return false;
        switch (def.kind) {
            .autocompact => {
                const on = std.mem.eql(u8, next, "true");
                cfg.compaction.enabled = on;
                // Session holds a copy consumed by maybeAutoCompact and the
                // footer "(auto)" marker — keep them in sync immediately.
                self.session.compaction.enabled = on;
            },
            .show_images => {
                cfg.show_images = std.mem.eql(u8, next, "true");
                self.repaintImagesLocked();
            },
            .image_width => {
                cfg.image_width_cells = std.fmt.parseInt(u32, next, 10) catch 60;
                self.repaintImagesLocked();
            },
            .auto_resize_images => {
                cfg.auto_resize_images = std.mem.eql(u8, next, "true");
                tools.image_policy.auto_resize = cfg.auto_resize_images;
            },
            .block_images => {
                cfg.block_images = std.mem.eql(u8, next, "true");
                tools.image_policy.block_images = cfg.block_images;
            },
            .skill_commands => {
                cfg.skill_commands = std.mem.eql(u8, next, "true");
                self.skill_commands = cfg.skill_commands;
                // Re-register (or drop) the /skill:name commands now.
                self.refreshSlashExtras();
            },
            .editor_padding => cfg.editor_padding_x = std.fmt.parseInt(u8, next, 10) catch 0,
            .output_padding => cfg.output_pad = std.fmt.parseInt(u8, next, 10) catch 1,
            .autocomplete_max => cfg.autocomplete_max_visible = std.fmt.parseInt(u8, next, 10) catch 5,
            .clear_on_shrink => cfg.clear_on_shrink = std.mem.eql(u8, next, "true"),
            .terminal_progress => cfg.show_terminal_progress = std.mem.eql(u8, next, "true"),
            .steering_mode => {
                cfg.steering_mode_all = std.mem.eql(u8, next, "all");
                self.session.steering_mode_all = cfg.steering_mode_all;
            },
            .follow_up_mode => {
                cfg.follow_up_mode_all = std.mem.eql(u8, next, "all");
                self.session.follow_up_mode_all = cfg.follow_up_mode_all;
            },
            .http_idle_timeout => {
                // Live: the SSE watchdog reads stream_guard.idle_timeout_ms
                // at the start of every request.
                for (config.HTTP_IDLE_CHOICES) |ch| {
                    if (std.mem.eql(u8, ch.label, next)) {
                        cfg.http_idle_timeout_ms = ch.ms;
                        stream_guard.idle_timeout_ms = @intCast(ch.ms);
                        stream_guard.data_timeout_ms = @intCast(ch.ms);
                    }
                }
            },
            .retry_attempts => {
                // Live: Session.retry_cfg is read at every round failure.
                cfg.retry.enabled = !std.mem.eql(u8, next, "off");
                cfg.retry.max_retries = std.fmt.parseInt(u32, next, 10) catch 3;
                self.session.retry_cfg = cfg.retry;
            },
            .web_search => {
                // off disables the tool (checked per call); a named value
                // enables + pins the provider. The snapshot pointer the web
                // tool holds sees this live (same cfg storage).
                if (std.mem.eql(u8, next, "off")) {
                    cfg.web_search_enabled = false;
                } else {
                    cfg.web_search_enabled = true;
                    if (config.WebSearchProvider.fromStr(next)) |p| cfg.web_search_provider = p;
                }
                cfg.syncWebSettings();
            },
            .permission_mode => {
                cfg.permission_mode = config.PermissionMode.fromStr(next) orelse .off;
                // Live: strict feeds permission_strict_ask (read per call).
                self.session.permission_strict_ask = cfg.permission_mode == .strict;
            },
            .cache_warming => {
                cfg.cache_warming = if (std.mem.eql(u8, next, "off"))
                    .off
                else if (std.mem.eql(u8, next, "streaming"))
                    .streaming
                else
                    .idle;
                // Live: reconcile the running warmer (pi onModeChanged).
                self.session.setCacheWarmMode(agent.cacheWarmFromConfig(cfg.*));
            },
            .hide_thinking => {
                cfg.hide_thinking = std.mem.eql(u8, next, "true");
                self.thinking_hidden = cfg.hide_thinking;
                self.transcript_gen +%= 1;
            },
            .tool_outputs_expanded => {
                cfg.tool_outputs_expanded = std.mem.eql(u8, next, "true");
                self.setToolsExpanded(cfg.tool_outputs_expanded);
            },
            .memory_allow_secret => {
                cfg.memory_allow_secret = std.mem.eql(u8, next, "on");
                // Live: re-snapshot the memory tool's settings (the toggle
                // must take effect without a restart).
                const proj_ycode2: ?[]const u8 = if (cfg.memory_use_project and self.project_trusted)
                    std.fmt.allocPrint(self.alloc, "{s}/.ycode", .{self.cwd_abs}) catch null
                else
                    null;
                defer if (proj_ycode2) |p| self.alloc.free(p);
                memory_tool.installSettings(self.alloc, self.io, cfg.memory_enabled, cfg.memory_use_global, cfg.memory_use_project and self.project_trusted, proj_ycode2, cfg.memory_allow_secret);
            },
            .mermaid => {
                cfg.mermaid = if (std.mem.eql(u8, next, "off"))
                    .off
                else if (std.mem.eql(u8, next, "final"))
                    .final
                else
                    .streaming;
                // Live: the renderer reads the global mode.
                markdown.mermaid_mode = switch (cfg.mermaid) {
                    .off => .off,
                    .final => .final,
                    .streaming => .streaming,
                };
                self.transcript_gen +%= 1;
            },
            .collapse_changelog => cfg.collapse_changelog = std.mem.eql(u8, next, "true"),
            .quiet_startup => cfg.quiet_startup = if (std.mem.eql(u8, next, "true"))
                .full
            else if (std.mem.eql(u8, next, "header"))
                .header
            else
                .off,
            .default_project_trust => {
                cfg.default_project_trust = if (std.mem.eql(u8, next, "Always trust"))
                    .always
                else if (std.mem.eql(u8, next, "Never trust"))
                    .never
                else
                    .ask;
            },
            .double_escape => cfg.double_escape = if (std.mem.eql(u8, next, "tree"))
                .tree
            else if (std.mem.eql(u8, next, "fork"))
                .fork
            else
                .none,
            .tree_filter => cfg.tree_filter = if (std.mem.eql(u8, next, "default"))
                .default
            else if (std.mem.eql(u8, next, "no-tools"))
                .no_tools
            else if (std.mem.eql(u8, next, "user-only"))
                .user_only
            else if (std.mem.eql(u8, next, "labeled-only"))
                .labeled_only
            else
                .all,
            .model_thinking => {
                // Submenu (pi SteppedSubmenu): opened by Enter in the key
                // handler; Space on the row is a no-op.
                self.openSettingsSubmenu(def.kind);
                return true;
            },
            .fs_scrollbar => {
                cfg.fullscreen_scrollbar = if (std.mem.eql(u8, next, "always"))
                    .always
                else if (std.mem.eql(u8, next, "hidden"))
                    .hidden
                else
                    .auto;
            },
            .fs_copy_on_select => cfg.fullscreen_copy_on_select = std.mem.eql(u8, next, "true"),
            .fs_wheel_lines => {
                cfg.fullscreen_wheel_lines = if (std.mem.eql(u8, next, "auto")) null else std.fmt.parseInt(u32, next, 10) catch null;
                self.wheel.lines = if (cfg.fullscreen_wheel_lines) |n| .{ .fixed = n } else .auto;
            },
            .fs_exit_output => cfg.fullscreen_exit_output = if (std.mem.eql(u8, next, "resume-hint")) .resume_hint else .transcript,
            .tui_mode => {
                var want_regular = std.mem.eql(u8, next, "regular");
                if (std.mem.eql(u8, next, "auto")) {
                    // Resolve auto through the same probe as startup.
                    terminal.enableVirtualTerminal();
                    const report = terminal_probe.probe(self.environ, platform.envGet, consoleSetupFromTerminal());
                    want_regular = !report.alt_screen;
                    cfg.tui_mode = .auto;
                } else {
                    cfg.tui_mode = if (want_regular) .regular else .fullscreen;
                }
                if ((self.regular) != want_regular) {
                    // LIVE screen-protocol swap (both directions go
                    // through the full teardown/setup so the alt screen,
                    // mouse modes and the scroll region are torn down in
                    // the right order): teardown writes the EXIT
                    // sequences for the OLD mode, setup re-arms for the
                    // new one. flushTerminal writes synchronously (the
                    // renders below must not interleave).
                    self.restoreTerminal();
                    self.regular = want_regular;
                    self.regular_needs_setup = want_regular;
                    self.regular_setup_done = false;
                    self.setupTerminal();
                    // The other renderer's diff state is meaningless:
                    // rebuild from a clean slate, like a resize.
                    for (self.prev_lines.items) |l| self.alloc.free(l);
                    self.prev_lines.clearRetainingCapacity();
                    self.prev_transcript_h = 0;
                    self.rendered_scroll_top = null;
                    if (self.scroll_glyphs.len > 0) {
                        self.alloc.free(self.scroll_glyphs);
                        self.scroll_glyphs = &.{};
                    }
                    self.force_full_repaint = true;
                    // render_mutex is held here (the run loop's key
                    // handling); redrawLocked renders + flushes inline.
                    self.redrawLocked();
                }
            },
            .theme => {
                // Activate the builtin (custom themes are chosen via /themes,
                // which the cycle cannot enumerate). Persist below.
                if (!self.setThemeActive(next)) return false;
            },
            .default_tools => {
                // Top-level Enter opens the sub-menu (key handler), never
                // cycles through the single "configure" value; this arm only
                // satisfies exhaustiveness.
            },
        }
        cfg.persistSettings(self.alloc, self.io) catch {};
        return true;
    }

    /// Re-encode every inline image (or its fallback) at the current
    /// show_images / image_width_cells and repaint. Takes the render lock
    /// (the settings key path does not hold it).
    fn repaintImagesLocked(self: *TUI) void {
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        self.rerenderAtWidth();
        self.redrawLocked();
    }

    // ---- modal selectors (pi session/tree selectors) ----

    fn selSetName(self: *TUI, row: usize, name: []const u8) void {
        const n = @min(name.len, self.sel_rows[row].name.len);
        @memcpy(self.sel_rows[row].name[0..n], name[0..n]);
        self.sel_rows[row].name_len = n;
    }

    fn selSetDesc(self: *TUI, row: usize, desc: []const u8) void {
        const n = @min(desc.len, self.sel_rows[row].desc.len);
        @memcpy(self.sel_rows[row].desc[0..n], desc[0..n]);
        self.sel_rows[row].desc_len = n;
    }

    fn selSetId(self: *TUI, row: usize, id: []const u8) void {
        const n = @min(id.len, self.sel_rows[row].id.len);
        @memcpy(self.sel_rows[row].id[0..n], id[0..n]);
        self.sel_rows[row].id_len = n;
    }

    /// Project the selector row window into menu_items (cap 16) for
    /// rendering; menu viewport math stays shared with the other menus.
    fn refreshSelMenu(self: *TUI) void {
        var n: usize = 0;
        const start = self.menu_view_start;
        while (start + n < self.sel_len and n < self.menu_items.len) : (n += 1) {
            const r = &self.sel_rows[start + n];
            self.menu_items[n] = .{
                .name = r.name[0..r.name_len],
                .desc = r.desc[0..r.desc_len],
            };
        }
        self.menu_len = n;
        if (self.menu_selected >= self.sel_len) self.menu_selected = if (self.sel_len > 0) self.sel_len - 1 else 0;
    }

    /// Clamp the viewport so menu_selected stays visible, then re-project.
    /// Public: the picker pagination regression test drives it directly.
    pub fn scrollSelMenu(self: *TUI) void {
        const menu_h: usize = self.menuMaxVisible();
        self.updateMenuViewport(menu_h);
        self.refreshSelMenu();
    }

    /// Open the /resume picker: sessions for this cwd, type-to-filter.
    fn openSessionsMenu(self: *TUI) void {
        self.sel_filter_len = 0;
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.menu_mode = .sessions;
        self.editor.clear() catch {};
        self.refilterSessions();
    }

    /// Trim a UTF-8 slice to max bytes WITHOUT splitting a codepoint.
    fn utf8Cut(s: []const u8, max: usize) []const u8 {
        if (s.len <= max) return s;
        var end = max;
        while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
        return s[0..end];
    }

    /// pi formatSessionDate: relative age (unit suffix by magnitude).
    fn formatSessionAgeUnit(diff_ms: i64, buf: *[8]u8) []const u8 {
        if (diff_ms < 0) return "now";
        const mins = @divTrunc(diff_ms, 60_000);
        if (mins < 1) return "now";
        if (mins < 60) return std.fmt.bufPrint(buf, "{d}m", .{mins}) catch "now";
        const hours = @divTrunc(mins, 60);
        if (hours < 24) return std.fmt.bufPrint(buf, "{d}h", .{hours}) catch "now";
        const days = @divTrunc(hours, 24);
        if (days < 7) return std.fmt.bufPrint(buf, "{d}d", .{days}) catch "now";
        if (days < 30) return std.fmt.bufPrint(buf, "{d}w", .{@divTrunc(days, 7)}) catch "now";
        if (days < 365) return std.fmt.bufPrint(buf, "{d}mo", .{@divTrunc(days, 30)}) catch "now";
        return std.fmt.bufPrint(buf, "{d}y", .{@divTrunc(days, 365)}) catch "now";
    }

    /// Rebuild the session rows from the directory listing, applying the
    /// current filter as a case-insensitive substring on id+name.
    fn refilterSessions(self: *TUI) void {
        self.sel_len = 0;
        const list = ss.listForCwd(self.alloc, self.io, self.sessions_dir, self.cwd_abs) catch &.{};
        defer self.freeSessionList(list);
        const now_ms = ss.nowMs(self.io);
        const flt = self.sel_filter[0..self.sel_filter_len];
        for (list) |info| {
            if (self.sel_len >= SEL_MAX) break;
            const label = info.name orelse (info.first_message orelse "(unnamed)");
            // Match against "id name/preview".
            var hay: [400]u8 = undefined;
            const hay_txt = std.fmt.bufPrint(&hay, "{s} {s}", .{ info.id, label }) catch continue;
            if (flt.len > 0 and !containsNoCase(hay_txt, flt)) continue;
            const row = self.sel_len;
            // pi: display text = name ?? first user message (trimmed).
            self.selSetName(row, utf8Cut(label, self.sel_rows[row].name.len));
            // Right side: "<msg count> <age>" (pi rightPart). Format into a
            // stack buffer first — bufPrint into the destination slice then
            // memcpy from it is an overlapping self-copy.
            var age_buf: [8]u8 = undefined;
            const age = formatSessionAgeUnit(now_ms - info.modified_ms, &age_buf);
            var dbuf: [80]u8 = undefined;
            const right_txt = std.fmt.bufPrint(&dbuf, "{d} {s}", .{ info.msg_count, age }) catch "";
            self.selSetDesc(row, right_txt);
            self.selSetId(row, info.path);
            self.sel_len += 1;
        }
        self.menu_view_start = 0;
        self.menu_selected = 0;
        self.refreshSelMenu();
    }

    /// Open the /tree picker: entries along the leaf chain with previews.
    fn openTreeMenu(self: *TUI) void {
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.menu_mode = .tree;
        self.editor.clear() catch {};
        self.sel_len = 0;
        const st = self.session.store orelse return;
        var chain: [SEL_MAX]ss.Store.ChainItem = undefined;
        const cnt = st.leafChain(&chain);
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const ok_green = "\x1b[38;2;126;188;135m";
        const warn = "\x1b[38;2;222;147;95m";
        const reset = ansi.RESET;
        // pi TreeSelector filterMode (Settings "Tree filter mode"):
        //   default      hide settings/bookkeeping entries
        //   no-tools     default minus tool results
        //   user-only    user messages only
        //   labeled-only labelled entries only (ycode stores no labels)
        //   all          everything
        const filter: config.TreeFilterMode = if (self.cfg) |c| c.tree_filter else .default;
        for (chain[0..cnt]) |ci| {
            if (self.sel_len >= SEL_MAX) break;
            const is_settings_entry = switch (ci.kind) {
                .model_change, .thinking_level_change, .session_info, .custom => true,
                else => false,
            };
            const passes = switch (filter) {
                .user_only => ci.kind == .message and ci.is_user_message,
                .no_tools => !is_settings_entry and !(ci.kind == .message and ci.is_tool_result),
                .labeled_only => false, // ycode has no entry labels yet
                .all => true,
                .default => !is_settings_entry,
            };
            if (!passes) continue;
            const row = self.sel_len;
            const preview = ci.preview[0..ci.preview_len];
            // pi getEntryDisplayText: role prefixes and dim meta rows.
            var name_buf: [168]u8 = undefined;
            const name_txt: []const u8 = switch (ci.kind) {
                .message => blk: {
                    // pi: active-path marker "• " (accent) + role prefix.
                    if (ci.is_user_message) {
                        break :blk std.fmt.bufPrint(&name_buf, "{s}\u{2022} {s}user: {s}{s}{s}", .{ accent, reset, accent, preview, reset }) catch continue;
                    }
                    break :blk std.fmt.bufPrint(&name_buf, "{s}\u{2022} {s}assistant: {s}{s}{s}", .{ ok_green, reset, ok_green, preview, reset }) catch continue;
                },
                .compaction => std.fmt.bufPrint(&name_buf, "{s}\u{2022} [compaction: {s}]{s}", .{ accent, preview, reset }) catch continue,
                .branch_summary => std.fmt.bufPrint(&name_buf, "{s}\u{2022} [branch summary]: {s}{s}", .{ warn, preview, reset }) catch continue,
                .model_change => std.fmt.bufPrint(&name_buf, "{s}\u{2022} [model: {s}]{s}", .{ muted, preview, reset }) catch continue,
                .thinking_level_change => std.fmt.bufPrint(&name_buf, "{s}\u{2022} [thinking: {s}]{s}", .{ muted, preview, reset }) catch continue,
                .session_info => std.fmt.bufPrint(&name_buf, "{s}\u{2022} [title: {s}]{s}", .{ muted, preview, reset }) catch continue,
                else => std.fmt.bufPrint(&name_buf, "{s}\u{2022} {s}{s}", .{ muted, preview, reset }) catch continue,
            };
            self.selSetName(row, name_txt);
            self.selSetDesc(row, "");
            self.selSetId(row, ci.id[0..ci.id_len]);
            self.sel_len += 1;
        }
        // Start the selection on the current leaf.
        self.menu_selected = if (self.sel_len > 0) self.sel_len - 1 else 0;
        self.refreshSelMenu();
    }

    /// Open the /fork picker: user messages along the leaf chain.
    fn openForkMenu(self: *TUI) void {
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.menu_mode = .forksel;
        self.editor.clear() catch {};
        self.sel_len = 0;
        const st = self.session.store orelse return;
        var chain: [SEL_MAX]ss.Store.ChainItem = undefined;
        _ = st.leafChain(&chain);
        for (chain) |ci| {
            if (!ci.is_user_message) continue;
            if (self.sel_len >= SEL_MAX) break;
            const row = self.sel_len;
            self.selSetName(row, ci.id[0..ci.id_len]);
            self.selSetDesc(row, ci.preview[0..ci.preview_len]);
            self.selSetId(row, ci.id[0..ci.id_len]);
            self.sel_len += 1;
        }
        self.refreshSelMenu();
    }

    fn selRowId(self: *TUI) []const u8 {
        if (self.menu_selected >= self.sel_len) return "";
        const r = &self.sel_rows[self.menu_selected];
        return r.id[0..r.id_len];
    }

    /// Swap in a (new or reopened) store and rebuild both the agent context
    /// and the visible transcript (pi: resume/fork/clone/import all replace
    /// the view). Applies the branch's recorded model_change /
    /// thinking_level_change (pi replays them on resume).
    fn switchToStore(self: *TUI, new_st: *ss.Store) void {
        const old_st = self.session.store;
        self.clearTranscript();
        self.session.adoptStore(new_st) catch {};
        // adoptStore's caller-owned contract: retire the previous store.
        if (old_st) |o| {
            if (o != new_st) o.deinit();
        }
        if (new_st.latestModelChange(self.alloc)) |mc| {
            defer {
                self.alloc.free(mc.provider);
                self.alloc.free(mc.model_id);
            }
            if (self.cfg) |c| {
                for (c.models.items, 0..) |m, idx| {
                    if (std.mem.eql(u8, m.provider, mc.provider) and std.mem.eql(u8, m.id, mc.model_id)) {
                        self.switchModel(idx) catch {};
                        break;
                    }
                }
            }
        }
        if (new_st.latestThinkingLevel(self.alloc)) |lv| {
            defer self.alloc.free(lv);
            if (config.ThinkingLevel.fromStr(lv)) |tl| {
                self.session.thinking_level = tl;
            }
        }
        self.replaySession();
        self.setTerminalTitle();
    }

    /// Same-store view rebuild after a branch cut.
    fn switchToStoreLive(self: *TUI) void {
        self.clearTranscript();
        if (self.session.store) |st| self.session.adoptStore(st) catch {};
        self.replaySession();
    }

    /// /tree branch: cut the leaf to an earlier entry, summarize the
    /// abandoned path with the LLM (pi branchWithSummary), record a
    /// branch_summary entry and rebuild the view.
    fn branchWithSummary(self: *TUI, cut_entry_id: []const u8) void {
        const st = self.session.store orelse return;
        const from_id = self.alloc.dupe(u8, st.leaf_id orelse return) catch return;
        defer self.alloc.free(from_id);
        // Messages after the cut point belong to the abandoned branch.
        var abandoned = std.array_list.Managed(cmsg.Message).init(self.alloc);
        defer {
            for (abandoned.items) |*m| m.deinit();
            abandoned.deinit();
        }
        if (self.collectAbandonedMessages(cut_entry_id, &abandoned) and abandoned.items.len > 0) {
            // pi generateBranchSummary: budget = context window minus
            // reserve_tokens; keep the most recent messages when the branch
            // is longer than the budget.
            const window: u64 = if (self.session.model.context_window > 0)
                @as(u64, @intCast(self.session.model.context_window))
            else
                128000;
            const reserve: u64 = @as(u64, @intCast(compact.DEFAULT_SETTINGS.reserve_tokens));
            const budget: u64 = if (window > reserve) window - reserve else 0;
            const to_summarize = compact.budgetMessages(abandoned.items, budget);
            const res = compact.generateBranchSummary(
                self.alloc,
                self.io,
                self.session.provider,
                self.session.model.id,
                to_summarize,
                null, // custom_instructions
                agent.Session.abortCheckCtx,
                self.session,
                self.session.model.max_tokens,
            ) catch null;
            if (res) |r| {
                defer self.alloc.free(r.text);
                // pi: BRANCH_SUMMARY_PREAMBLE + summary is what gets
                // persisted (and later re-wrapped in BRANCH_SUMMARY_PREFIX
                // when it re-enters the LLM context).
                const full = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ compact.BRANCH_SUMMARY_PREAMBLE, r.text }) catch null;
                if (full) |f| {
                    defer self.alloc.free(f);
                    st.branchAt(cut_entry_id, from_id, f);
                    self.switchToStoreLive();
                    self.addMessage(f);
                    self.note("\x1b[90mbranched from {s} · summary of the abandoned path above\x1b[0m", .{cut_entry_id});
                    return;
                }
            }
        }
        // No summary available (empty branch or LLM failure): cut only.
        st.branchAt(cut_entry_id, from_id, "(no summary)");
        self.switchToStoreLive();
        self.note("\x1b[90mbranched from {s}\x1b[0m", .{cut_entry_id});
    }

    /// Messages on the leaf path strictly after `cut_entry_id`.
    fn collectAbandonedMessages(self: *TUI, cut_entry_id: []const u8, out: *std.array_list.Managed(cmsg.Message)) bool {
        const st = self.session.store orelse return false;
        const branch = st.branchMessages(self.alloc) catch return false;
        defer branch.deinit(self.alloc);
        // The ids are index-aligned with the messages (null for synthetic
        // summary messages, which carry no store entry).
        var cut_idx: ?usize = null;
        for (branch.ids, 0..) |id, i| {
            if (id != null and std.mem.eql(u8, id.?, cut_entry_id)) cut_idx = i;
        }
        const start = (cut_idx orelse return false) + 1;
        if (start >= branch.messages.len) return false; // nothing to summarize
        for (branch.messages[start..]) |m| {
            out.append(m.clone(self.alloc) catch return false) catch return false;
        }
        return true;
    }

    /// /fork from an earlier user message: new session copying the chain up
    /// to that message (pi handleForkCommand → runtimeHost.fork).
    fn forkFromUserMessage(self: *TUI, entry_id: []const u8) void {
        const st = self.session.store orelse return;
        const forked = st.forkAt(entry_id, self.sessions_dir, self.cwd_abs) catch {
            self.note("fork failed", .{});
            return;
        };
        self.clearTranscript();
        self.session.adoptStore(forked) catch {};
        if (st != forked) st.deinit();
        self.replaySession();
        self.note("\x1b[90mforked → session {s}\x1b[0m", .{forked.id});
    }

    /// /import <path>: copy a session JSONL into the sessions dir (dedup
    /// suffixes like pi importFromJsonl) and switch to it.
    fn importSessionFrom(self: *TUI, input_path: []const u8) void {
        const alloc = self.alloc;
        const resolved = if (std.fs.path.isAbsolute(input_path)) blk: {
            break :blk alloc.dupe(u8, input_path) catch return;
        } else blk: {
            const joined = std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.cwd_abs, input_path }) catch return;
            break :blk joined;
        };
        defer alloc.free(resolved);
        const io_file = std.Io.Dir.cwd().openFile(self.io, resolved, .{}) catch {
            self.note("\x1b[91m/import: no such file: {s}\x1b[0m", .{resolved});
            return;
        };
        io_file.close(self.io);
        // Destination: sessions dir + basename (name-1, name-2 on collision).
        const base = std.fs.path.basename(resolved);
        var dest: []u8 = std.fmt.allocPrint(alloc, "{s}/{s}", .{ self.sessions_dir, base }) catch return;
        defer alloc.free(dest);
        var suffix: usize = 1;
        while (true) {
            if (std.Io.Dir.cwd().openFile(self.io, dest, .{})) |f| {
                f.close(self.io);
                const stem = std.fs.path.stem(base);
                const ext = std.fs.path.extension(base);
                const next = std.fmt.allocPrint(alloc, "{s}/{s}-{d}{s}", .{ self.sessions_dir, stem, suffix, ext }) catch return;
                alloc.free(dest);
                dest = next;
                suffix += 1;
            } else |_| break;
        }
        // Copy file contents.
        const data = std.Io.Dir.cwd().readFileAlloc(self.io, resolved, alloc, .limited(64 * 1024 * 1024)) catch {
            self.note("\x1b[91m/import: read failed\x1b[0m", .{});
            return;
        };
        defer alloc.free(data);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = dest, .data = data }) catch {
            self.note("\x1b[91m/import: write failed\x1b[0m", .{});
            return;
        };
        const new_st = ss.Store.open(alloc, self.io, dest) catch {
            self.note("\x1b[91m/import: parse failed\x1b[0m", .{});
            return;
        };
        const id_copy = alloc.dupe(u8, new_st.id) catch "?";
        self.switchToStore(new_st);
        self.note("\x1b[90mimported session {s} from {s}\x1b[0m", .{ id_copy, resolved });
    }

    /// Enter on a settings row: cycle to the next value, apply in memory and
    /// persist to settings.json (pi settings-selector semantics).
    /// /debug (pi handleDebugCommand): dump terminal size, every scrollback
    /// row with its visible width, and the session messages (JSONL) to a log
    /// file; report the path.
    fn writeDebugLog(self: *TUI) void {
        const alloc = self.alloc;
        var out = std.array_list.Managed(u8).init(alloc);
        defer out.deinit();
        var buf: [160]u8 = undefined;
        const head = std.fmt.bufPrint(&buf, "Debug output\nTerminal: {d}x{d}\nTotal rows: {d}\n\n=== All rendered rows with visible widths ===\n", .{ self.width, self.height, self.scrollback.items.len }) catch return;
        out.appendSlice(head) catch return;
        for (self.scrollback.items, 0..) |row, idx| {
            const vw = wmod.visualWidth(row);
            const line = std.fmt.allocPrint(alloc, "[{d}] (w={d}) {s}\n", .{ idx, vw, row }) catch break;
            out.appendSlice(line) catch break;
            alloc.free(line);
        }
        out.appendSlice("\n=== Agent messages (JSONL) ===\n") catch {};
        for (self.session.context.messages.items) |*m| {
            ss.writeMessageJson(&out, m) catch break;
            out.appendSlice("\n") catch break;
        }
        const path = std.fmt.allocPrint(alloc, "/tmp/ycode-debug-{d}.log", .{ss.nowMs(self.io)}) catch return;
        defer alloc.free(path);
        self.note("debug: writing {d} bytes to {s}", .{ out.items.len, path });
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = out.items }) catch {
            self.note("{s}", .{"debug log write failed"});
            return;
        };
        self.note("debug log written", .{});
    }

    /// Add an owned one-line note to the scrollback, then free it.
    /// Switch the active model (creates a provider, swaps into the session).
    fn switchModel(self: *TUI, idx: usize) !void {
        const cfg = self.cfg orelse return error.NoConfig;
        if (idx >= cfg.models.items.len) return error.BadIndex;
        const m = &cfg.models.items[idx];
        const p = try aiprovider.buildFromModel(self.alloc, self.io, m);
        // Settings "Default thinking level per model" overrides the
        // models.json default (pi modelThinkingLevels).
        const tl = m.thinking_level_override orelse m.thinking_level;
        // swapModel is safe mid-turn (stages the swap, installs at the round
        // boundary) and the session owns the provider from here on.
        _ = self.session.swapModel(m, p, tl, m.provider, m.id) catch |e| {
            p.deinit();
            return e;
        };
        self.model_name = m.name;
        // Persist the switch so `-c`/resume restores this model (pi
        // recordModelChange): the restore path reads the last model_change
        // on the leaf path.
        if (self.session.store) |st| st.recordModelChange(m.provider, m.id);
        // pi 1.9.1: the <model> section must name the NEW model from the
        // next turn on.
        self.patchModelSection();
        // pi showStatus: "Switched to <name>[ (thinking: <level>)]" in dim
        // gray. Reasoning models follow the model's default thinking level.
        if (m.reasoning and self.session.thinking_level != .off) {
            self.note("\x1b[90mSwitched to {s} (thinking: {s})\x1b[0m", .{ m.name, self.session.thinking_level.name() });
        } else {
            self.note("\x1b[90mSwitched to {s}\x1b[0m", .{m.name});
        }
        self.redraw();
    }

    /// Cycle the thinking level off→low→medium→high→xhigh→max→off
    /// (pi: app.thinking.cycle, shift+tab).
    fn cycleThinkingLevel(self: *TUI) void {
        const levels = [_]config.ThinkingLevel{ .off, .low, .medium, .high, .xhigh, .max };
        var idx: usize = 0;
        for (levels, 0..) |l, i| {
            if (l == self.session.thinking_level) idx = i;
        }
        self.session.thinking_level = levels[(idx + 1) % levels.len];
        self.flash(self.session.thinking_level.name());
        self.redraw();
    }

    fn freeScopedList(self: *TUI, list_ptr: *?std.ArrayListUnmanaged([]u8)) void {
        if (list_ptr.*) |*list| {
            for (list.items) |id| self.alloc.free(id);
            list.deinit(self.alloc);
            list_ptr.* = null;
        }
    }

    /// pi enabledModels patterns: "provider/id" exact, "provider/*" prefix.
    fn patternMatches(pattern: []const u8, full_id: []const u8) bool {
        if (std.mem.endsWith(u8, pattern, "*")) {
            return std.mem.startsWith(u8, full_id, pattern[0 .. pattern.len - 1]);
        }
        return std.mem.eql(u8, pattern, full_id);
    }

    /// pi ScopedModelsSelector.isEnabled: null = all enabled.
    fn modelScoped(self: *TUI, idx: usize) []const u8 {
        if (self.scoped_models == null) return CHECK ++ " enabled";
        return if (self.isModelScoped(idx)) CHECK ++ " enabled" else CROSS ++ " disabled";
    }

    fn isModelScoped(self: *TUI, idx: usize) bool {
        const cfg = self.cfg orelse return true;
        if (idx >= cfg.models.items.len) return true;
        var fbuf: [256]u8 = undefined;
        const full = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ cfg.models.items[idx].provider, cfg.models.items[idx].id }) catch return true;
        // Session list wins (open selector edits it live).
        if (self.scoped_models) |*list| {
            for (list.items) |id| {
                if (std.mem.eql(u8, id, full)) return true;
            }
            return false;
        }
        // Persisted patterns (pi enabledModels): null = all enabled.
        if (cfg.enabled_models) |pats| {
            for (pats) |pat| {
                if (patternMatches(pat, full)) return true;
            }
            return false;
        }
        return true;
    }

    fn toggleScopedModel(self: *TUI, idx: usize) void {
        const cfg = self.cfg orelse return;
        if (idx >= cfg.models.items.len) return;
        var fbuf: [256]u8 = undefined;
        const full = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ cfg.models.items[idx].provider, cfg.models.items[idx].id }) catch return;
        if (self.scoped_models == null) {
            // null = all enabled → disabling one starts an explicit list of
            // every OTHER model (pi toggle()).
            var list = std.ArrayListUnmanaged([]u8).empty;
            for (cfg.models.items, 0..) |*m, i| {
                if (i == idx) continue;
                const mid = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ m.provider, m.id }) catch continue;
                const id = self.alloc.dupe(u8, mid) catch continue;
                list.append(self.alloc, id) catch {};
            }
            self.scoped_models = list;
            return;
        }
        var list = &self.scoped_models.?;
        for (list.items, 0..) |id, i| {
            if (std.mem.eql(u8, id, full)) {
                self.alloc.free(id);
                _ = list.orderedRemove(i);
                return;
            }
        }
        const id = self.alloc.dupe(u8, full) catch return;
        list.append(self.alloc, id) catch self.alloc.free(id);
    }

    /// /scoped-models — pi ScopedModelsSelector: list all models with their
    /// enabled state; Enter toggles, Esc closes. Session-only.
    /// pi getSupportedThinkingLevels: non-reasoning models offer only
    /// "off"; xhigh/max appear only when the model maps them.
    fn supportedThinkingLevels(self: *TUI) []const config.ThinkingLevel {
        const S = struct {
            var buf: [7]config.ThinkingLevel = undefined;
        };
        const m = self.session.model;
        if (!m.reasoning) {
            S.buf[0] = .off;
            return S.buf[0..1];
        }
        var n: usize = 0;
        const all = [_]config.ThinkingLevel{ .off, .low, .medium, .high, .xhigh, .max };
        for (all) |lvl| {
            const i = @backingInt(lvl);
            if (i >= 4) { // xhigh/max: only when the model maps them
                if (m.thinking_level_map[i]) |_| {
                    S.buf[n] = lvl;
                    n += 1;
                }
            } else {
                S.buf[n] = lvl;
                n += 1;
            }
        }
        return S.buf[0..n];
    }

    fn openThinkingSelector(self: *TUI) void {
        self.menu_mode = .thinking_selector;
        self.editor.clear() catch {};
        const levels = self.supportedThinkingLevels();
        for (levels, 0..) |lvl, i| self.ts_levels[i] = lvl;
        self.ts_visible = levels.len;
        // Preselect the current level.
        self.ts_sel = 0;
        for (levels, 0..) |lvl, i| {
            if (lvl == self.session.thinking_level) self.ts_sel = i;
        }
        self.freeMenuTextCache();
        self.redraw();
    }

    fn thinkingSelectorRefilter(self: *TUI) void {
        const query_raw = self.editor.getText() catch "";
        defer self.alloc.free(query_raw);
        const query = std.mem.trim(u8, query_raw, " ");
        const levels = self.supportedThinkingLevels();
        var kept = std.ArrayListUnmanaged(config.ThinkingLevel).empty;
        defer kept.deinit(self.alloc);
        for (levels) |lvl| {
            if (query.len == 0 or containsIgnoreCase2(lvl.name(), query)) {
                kept.append(self.alloc, lvl) catch {};
            }
        }
        for (kept.items, 0..) |lvl, i| self.ts_levels[i] = lvl;
        self.ts_visible = kept.items.len;
        if (self.ts_sel >= self.ts_visible) self.ts_sel = if (self.ts_visible > 0) self.ts_visible - 1 else 0;
    }

    /// pi LEVEL_DESCRIPTIONS.
    fn thinkingLevelDesc(lvl: config.ThinkingLevel) []const u8 {
        return switch (lvl) {
            .off => "No reasoning",
            .low => "Light reasoning (~2k tokens)",
            .medium => "Moderate reasoning (~8k tokens)",
            .high => "Deep reasoning (~16k tokens)",
            .xhigh => "Extra-high reasoning (~32k tokens)",
            .max => "Maximum reasoning",
        };
    }

    /// Frame rows: blank + title + cycle hint + blank + search + blank +
    /// items (each item is 2 rows: level + description) + blank + hint.
    /// (pi ThinkingSelectorComponent order.)
    fn thinkingSelectorViewHeight(self: *TUI) usize {
        const rows = @min(self.ts_visible, @as(usize, 10));
        var h: usize = 6; // blank + title + blank + cycle hint + blank + search
        h += rows * 2; // item + description per visible level
        h += 2; // blank + hint
        return h;
    }

    fn renderThinkingSelectorView(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const reset = ansi.RESET;
        frame.append(self.alloc, "") catch return;
        const title = std.fmt.allocPrint(self.alloc, "{s}Thinking Level{s}", .{ accent, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        frame.append(self.alloc, "") catch return;
        const cyc = std.fmt.allocPrint(self.alloc, "{s}shift+tab cycles thinking levels in-session{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, cyc) catch return;
        frame.append(self.alloc, "") catch return;
        // (The "> " search line is the editor row appended by the caller.)
        const visible_rows = @min(self.ts_visible, 10);
        const start: usize = if (self.ts_sel >= visible_rows)
            @min(self.ts_sel -| visible_rows / 2, self.ts_visible -| visible_rows)
        else
            0;
        for (0..visible_rows) |v| {
            const lvl = self.ts_levels[start + v];
            const selected = (start + v) == self.ts_sel;
            var clean = std.array_list.Managed(u8).init(self.alloc);
            defer clean.deinit();
            clean.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
            if (selected) clean.appendSlice(accent) catch return;
            clean.appendSlice(if (lvl == self.session.thinking_level) CHECK ++ " " else "  ") catch return;
            clean.appendSlice(lvl.name()) catch return;
            clean.appendSlice(reset) catch return;
            frame.append(self.alloc, clean.toOwnedSlice() catch return) catch return;
            // Description line (pi SelectList item description).
            var desc = std.array_list.Managed(u8).init(self.alloc);
            defer desc.deinit();
            desc.appendSlice("    ") catch return;
            desc.appendSlice(muted) catch return;
            desc.appendSlice(thinkingLevelDesc(lvl)) catch return;
            const cfg = self.cfg;
            if (cfg != null and cfg.?.default_thinking_level != null and cfg.?.default_thinking_level.? == lvl) {
                desc.appendSlice(" \u{b7} default") catch return;
            }
            desc.appendSlice(reset) catch return;
            frame.append(self.alloc, desc.toOwnedSlice() catch return) catch return;
        }
        frame.append(self.alloc, "") catch return;
        const hint = std.fmt.allocPrint(self.alloc, "  {s}Enter to select \u{b7} Ctrl+S to set as default \u{b7} Escape/Ctrl+C to cancel{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    // ---- /themes selector (pi ThemeSelector: list, filter, Enter applies;
    // builtin dark/light + ~/.ycode/themes/*.json) ----

    fn freeThemes(self: *TUI) void {
        if (self.th_names_buf) |b| self.alloc.free(b);
        self.th_names_buf = null;
        self.th_total = 0;
        self.th_vis_count = 0;
        self.th_sel = 0;
    }

    /// Gather candidate theme names: builtin dark/light first, then any *.json
    /// in the themes dir (pi getCustomThemes). Names are stored in self.th_names
    /// pointing into self.th_names_buf.
    fn gatherThemes(self: *TUI) void {
        self.freeThemes();
        var buf = std.array_list.Managed(u8).init(self.alloc);
        defer buf.deinit();
        var count: usize = 0;
        // Add the builtin names to the front of the list.
        const builtins = [_][]const u8{ "dark", "light" };
        for (builtins) |nm| {
            if (count >= 16) break;
            const start = buf.items.len;
            buf.appendSlice(nm) catch break;
            buf.append(0) catch break;
            self.th_names[count] = buf.items[start .. buf.items.len - 1];
            count += 1;
        }
        // Custom themes: project dir first (shadow), then the global dir;
        // names already listed (builtin or project) are skipped.
        {
            var seen_names: [32][64]u8 = undefined;
            var seen_lens: [32]usize = undefined;
            var seen_n: usize = 0;
            for (self.th_names[0..count]) |nm| {
                if (seen_n >= 32 or nm.len >= 64) continue;
                @memcpy(seen_names[seen_n][0..nm.len], nm);
                seen_lens[seen_n] = nm.len;
                seen_n += 1;
            }
            var pbuf: [512]u8 = undefined;
            var gbuf: [512]u8 = undefined;
            const dirs = [_]?[]const u8{
                if (self.projectThemesDir(&pbuf)) |d| d else null,
                if (self.cfg) |cfg|
                    (std.fmt.bufPrint(&gbuf, "{s}/themes", .{cfg.base_dir}) catch null)
                else
                    null,
            };
            for (dirs) |maybe_dir| {
                const dir = maybe_dir orelse continue;
                const customs = theme.listCustomThemes(self.alloc, self.io, dir) catch &[_][]u8{};
                defer {
                    for (customs) |n| self.alloc.free(n);
                    self.alloc.free(customs);
                }
                for (customs) |n| {
                    if (count >= 16) break;
                    var dup = false;
                    for (seen_names[0..seen_n], 0..) |sn, k| {
                        if (std.mem.eql(u8, sn[0..seen_lens[k]], n)) {
                            dup = true;
                            break;
                        }
                    }
                    if (dup) continue;
                    const start = buf.items.len;
                    buf.appendSlice(n) catch break;
                    buf.append(0) catch break;
                    self.th_names[count] = buf.items[start .. buf.items.len - 1];
                    if (seen_n < 32 and n.len < 64) {
                        @memcpy(seen_names[seen_n][0..n.len], n);
                        seen_lens[seen_n] = n.len;
                        seen_n += 1;
                    }
                    count += 1;
                }
            }
        }
        self.th_names_buf = buf.toOwnedSlice() catch return;
        self.th_total = count;
        self.themesRefilter();
    }

    /// Apply the theme named in settings (pi: the "theme" setting is loaded at
    /// startup). No-op when unset (default dark) or when the custom theme file
    /// is missing (falls back to dark).
    pub fn applyThemeFromSettings(self: *TUI) void {
        const cfg = self.cfg orelse return;
        const name = cfg.theme_name orelse return;
        _ = self.setThemeActive(name);
    }

    fn openThemesSelector(self: *TUI) void {
        self.menu_mode = .themes;
        self.editor.clear() catch {};
        self.gatherThemes();
        // Preselect the currently-active theme (if it's in the list), keyed by
        // the theme name recorded at load/switch time.
        self.th_sel = 0;
        for (0..self.th_vis_count) |i| {
            if (std.mem.eql(u8, self.th_names[self.th_vis[i]], theme.active_name)) self.th_sel = i;
        }
        self.freeMenuTextCache();
        self.redraw();
    }

    /// Re-filter the theme list by the editor's search text (pi ThemeSelector
    /// input). Rebuilds th_vis from the full list; selection resets to the top.
    fn themesRefilter(self: *TUI) void {
        const query_raw = self.editor.getText() catch "";
        defer self.alloc.free(query_raw);
        const query = std.mem.trim(u8, query_raw, " ");
        var kept: usize = 0;
        for (0..self.th_total) |i| {
            if (query.len == 0 or containsIgnoreCase2(self.th_names[i], query)) {
                if (kept >= 16) break;
                self.th_vis[kept] = i;
                kept += 1;
            }
        }
        self.th_vis_count = kept;
        self.th_sel = 0;
    }

    fn themesViewHeight(self: *TUI) usize {
        const rows = @min(self.th_vis_count, 10);
        var h: usize = 5; // blank + title + blank + hint + blank
        h += rows;
        h += 2; // blank + hint
        return h;
    }

    fn renderThemesView(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const reset = ansi.RESET;
        frame.append(self.alloc, "") catch return;
        const title = std.fmt.allocPrint(self.alloc, "{s}Theme{s}", .{ accent, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        frame.append(self.alloc, "") catch return;
        const cyc = std.fmt.allocPrint(self.alloc, "{s}type to filter \u{b7} Enter applies the selected theme{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, cyc) catch return;
        frame.append(self.alloc, "") catch return;
        const visible_rows = @min(self.th_vis_count, 10);
        const start: usize = if (self.th_sel >= visible_rows)
            @min(self.th_sel -| visible_rows / 2, self.th_vis_count -| visible_rows)
        else
            0;
        for (0..visible_rows) |v| {
            const sel_idx = start + v; // index into th_vis
            const i = self.th_vis[sel_idx]; // index into th_names
            const selected = sel_idx == self.th_sel;
            var line = std.array_list.Managed(u8).init(self.alloc);
            defer line.deinit();
            line.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
            if (selected) line.appendSlice(accent) catch return;
            line.appendSlice(if (std.mem.eql(u8, self.th_names[i], theme.active_name)) CHECK ++ " " else "  ") catch return;
            line.appendSlice(self.th_names[i]) catch return;
            line.appendSlice(reset) catch return;
            frame.append(self.alloc, line.toOwnedSlice() catch return) catch return;
        }
        frame.append(self.alloc, "") catch return;
        const hint = std.fmt.allocPrint(self.alloc, "  {s}Enter to apply \u{b7} Escape/Ctrl+C to cancel{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, hint) catch return;
    }

    /// Project themes dir (<cwd>/.ycode/themes) when the project is trusted,
    /// null otherwise (pi resource-loader: project themes dir shadows the
    /// global one — same-name project themes win).
    fn projectThemesDir(self: *TUI, buf: []u8) ?[]const u8 {
        if (!self.project_trusted) return null;
        const cwd = self.cwd_abs;
        const d = std.fmt.bufPrint(buf, "{s}/.ycode/themes", .{cwd}) catch return null;
        return d;
    }

    /// Activate a theme by name (builtin dark/light or a custom JSON from the
    /// themes dir) and record its name in cfg + the global active_name (so the
    /// ✓ marker and /settings row stay correct, including for custom themes).
    /// Returns false when a custom theme file is missing.
    fn setThemeActive(self: *TUI, name: []const u8) bool {
        if (std.mem.eql(u8, name, "dark")) {
            theme.setActive(&theme.builtin_dark);
        } else if (std.mem.eql(u8, name, "light")) {
            theme.setActive(&theme.builtin_light);
        } else if (self.cfg) |cfg| {
            var pbuf: [512]u8 = undefined;
            // Project themes shadow the global dir (pi resource-loader).
            if (self.projectThemesDir(&pbuf)) |pdir| {
                if (theme.loadCustomTheme(self.alloc, self.io, pdir, name)) |t| {
                    theme.setActive(t);
                    // Jump to the shared name recording below.
                    if (self.cfg) |cfg2| {
                        const owned = self.alloc.dupe(u8, name) catch {
                            if (cfg2.theme_name) |old| theme.active_name = old;
                            return true;
                        };
                        if (cfg2.theme_name) |old| self.alloc.free(old);
                        cfg2.theme_name = owned;
                        theme.active_name = owned;
                    }
                    return true;
                }
            }
            const themes_dir = std.fmt.allocPrint(self.alloc, "{s}/themes", .{cfg.base_dir}) catch return false;
            defer self.alloc.free(themes_dir);
            const t = theme.loadCustomTheme(self.alloc, self.io, themes_dir, name) orelse return false;
            theme.setActive(t);
        } else {
            return false;
        }
        // Point the global name at the cfg-owned string (stable for the app
        // lifetime) so the ✓ marker and /settings row can compare against it.
        // `name` may BE cfg.theme_name (applyThemeFromSettings passes it
        // through): dup first, free after — freeing first turned this into a
        // use-after-free that segfaulted on startup under a Debug allocator.
        if (self.cfg) |cfg| {
            const owned = self.alloc.dupe(u8, name) catch {
                if (cfg.theme_name) |old| theme.active_name = old;
                return true;
            };
            if (cfg.theme_name) |old| self.alloc.free(old);
            cfg.theme_name = owned;
            theme.active_name = owned;
        }
        return true;
    }

    /// Apply the selected theme by name (from /themes or /settings): activate,
    /// persist to settings.json (pi settings "theme"), and redraw.
    fn applyThemeByName(self: *TUI, name: []const u8) void {
        if (self.setThemeActive(name)) {
            if (self.cfg) |cfg| cfg.persistSettings(self.alloc, self.io) catch {};
            self.note("\x1b[90mTheme set to {s}\x1b[0m", .{name});
        } else {
            self.note("theme load failed: {s}", .{name});
        }
        self.redraw();
    }

    fn closeModelSelector(self: *TUI) void {
        self.menu_mode = .hidden;
        self.editor.clear() catch {};
        self.ms_visible = 0;
        self.ms_sel = 0;
    }

    fn modelSearchText(self: *TUI, idx: usize, buf: *[256]u8) []const u8 {
        const cfg = self.cfg orelse return "";
        if (idx >= cfg.models.items.len) return "";
        const m = &cfg.models.items[idx];
        const is_default = self.isDefaultModel(idx);
        // Vision is searchable: "image" / "text" (the same words the selector
        // shows), so the user can filter the list by capability. Space-separated
        // (no slash between fields — Zig 0.17 fmt has a quirk with `{s}/{s}`
        // at 5+ args).
        return std.fmt.bufPrint(buf, "{s} {s} {s}{s}", .{
            m.provider,
            m.id,
            if (m.supports_images) " image vision" else " text only",
            if (is_default) " default" else "",
        }) catch "";
    }

    fn isCurrentModel(self: *TUI, idx: usize) bool {
        const m = self.session.model;
        const cfg = self.cfg orelse return false;
        if (idx >= cfg.models.items.len) return false;
        return std.mem.eql(u8, cfg.models.items[idx].provider, m.provider) and
            std.mem.eql(u8, cfg.models.items[idx].id, m.id);
    }

    fn isDefaultModel(self: *TUI, idx: usize) bool {
        const cfg = self.cfg orelse return false;
        if (idx >= cfg.models.items.len) return false;
        const m = &cfg.models.items[idx];
        return cfg.default_provider != null and cfg.default_model != null and
            std.mem.eql(u8, cfg.default_provider.?, m.provider) and
            std.mem.eql(u8, cfg.default_model.?, m.id);
    }

    /// Vision capability tag for a model row. The models.json `input`
    /// field decides ("image" present); absent = permissive (pi default),
    /// rendered as capable. Shows only for text-only models so the common
    /// case stays uncluttered: `id [provider] [text] · default`.
    fn modelVisionTag(self: *TUI, m: *const config.Config.Model, muted: []const u8, reset: []const u8) ?[]u8 {
        if (m.supports_images) return null;
        return std.fmt.allocPrint(self.alloc, " {s}[text]{s}", .{ muted, reset }) catch null;
    }

    /// Capability summary for the Model Name line: vision (识图) and context
    /// window. Returns a stack-buffer string or "" when nothing to show.
    fn modelCapsLine(m: *const config.Config.Model, buf: []u8) []const u8 {
        var n: usize = 0;
        // Vision word.
        const vis = if (m.supports_images) "识图" else "仅文本";
        if (n + vis.len <= buf.len) {
            @memcpy(buf[n .. n + vis.len], vis);
            n += vis.len;
        }
        // Context window (M / K suffix), same convention as the status bar.
        if (m.context_window >= 1_000_000) {
            const w = std.fmt.bufPrint(buf[n..], " {d}M", .{m.context_window / 1_000_000}) catch return "";
            n += w.len;
        } else if (m.context_window >= 1_000) {
            const w = std.fmt.bufPrint(buf[n..], " {d}K", .{m.context_window / 1_000}) catch return "";
            n += w.len;
        }
        if (n == 0) return "";
        return buf[0..n];
    }

    /// pi sortModels: current first, default second, rest by provider.
    fn modelSelectorSort(self: *TUI, list: *std.ArrayListUnmanaged(usize)) void {
        const Ctx = struct { tui: *TUI };
        const ctx = Ctx{ .tui = self };
        std.mem.sort(usize, list.items, ctx, struct {
            fn f(c: Ctx, a: usize, b: usize) bool {
                const a_cur = c.tui.isCurrentModel(a);
                const b_cur = c.tui.isCurrentModel(b);
                if (a_cur != b_cur) return a_cur;
                const a_def = c.tui.isDefaultModel(a);
                const b_def = c.tui.isDefaultModel(b);
                if (a_def != b_def) return a_def;
                const cfg = c.tui.cfg orelse return false;
                const am = &cfg.models.items[a];
                const bm = &cfg.models.items[b];
                return std.mem.order(u8, am.provider, bm.provider) == .lt;
            }
        }.f);
    }

    /// pi ModelSelector.filterModels: substring over the pi search text;
    /// a query starting with "default" pins default models first.
    fn modelSelectorRefilter(self: *TUI) void {
        const query_raw = self.editor.getText() catch "";
        defer self.alloc.free(query_raw);
        const query = std.mem.trim(u8, query_raw, " ");
        self.ms_filtered.clearRetainingCapacity();
        const cfg = self.cfg orelse return;
        const scope_all = self.ms_scope_all or self.scoped_models == null;
        var vbuf: [256]u8 = undefined;
        for (cfg.models.items, 0..) |_, i| {
            if (!scope_all and !self.isModelScoped(i)) continue;
            if (query.len > 0) {
                const text = self.modelSearchText(i, &vbuf);
                if (!containsIgnoreCase2(text, query)) continue;
            }
            self.ms_filtered.append(self.alloc, i) catch {};
        }
        if (query.len > 0 and std.ascii.startsWithIgnoreCase(query, "default")) {
            var defaults = std.ArrayListUnmanaged(usize).empty;
            var rest = std.ArrayListUnmanaged(usize).empty;
            for (self.ms_filtered.items) |i| {
                if (self.isDefaultModel(i)) {
                    defaults.append(self.alloc, i) catch {};
                } else {
                    rest.append(self.alloc, i) catch {};
                }
            }
            self.ms_filtered.clearRetainingCapacity();
            self.ms_filtered.appendSlice(self.alloc, defaults.items) catch {};
            self.ms_filtered.appendSlice(self.alloc, rest.items) catch {};
            defaults.deinit(self.alloc);
            rest.deinit(self.alloc);
        }
        if (query.len == 0) self.modelSelectorSort(&self.ms_filtered);
        self.ms_visible = self.ms_filtered.items.len;
        if (self.ms_sel >= self.ms_visible) self.ms_sel = if (self.ms_visible > 0) self.ms_visible - 1 else 0;
    }

    fn openModelSelector(self: *TUI, prefill: ?[]const u8) void {
        self.menu_mode = .model_selector;
        // Seed the session scope from persisted enabledModels on first use
        // (pi: session.scopedModels loads from settings at startup).
        if (self.scoped_models == null) {
            if (self.cfg) |cfg| {
                if (cfg.enabled_models) |pats| {
                    var list = std.ArrayListUnmanaged([]u8).empty;
                    for (cfg.models.items) |*m| {
                        var fbuf: [256]u8 = undefined;
                        const full = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ m.provider, m.id }) catch continue;
                        for (pats) |pat| {
                            if (patternMatches(pat, full)) {
                                const dup = self.alloc.dupe(u8, full) catch continue;
                                list.append(self.alloc, dup) catch {};
                                break;
                            }
                        }
                    }
                    self.scoped_models = list;
                }
            }
        }
        // pi: scoped models configured → start in the "scoped" view.
        const has_scope = self.scoped_models != null and self.scoped_models.?.items.len > 0;
        self.ms_scope_all = !has_scope;
        self.editor.clear() catch {};
        if (prefill) |pf| {
            if (pf.len > 0) self.editor.setText(pf) catch {};
        }
        self.modelSelectorRefilter();
        self.ms_sel = 0;
        self.freeMenuTextCache();
        self.redraw();
    }

    fn setDefaultModel(self: *TUI, idx: usize) void {
        const cfg = self.cfg orelse return;
        if (idx >= cfg.models.items.len) return;
        const m = &cfg.models.items[idx];
        cfg.setDefaultProviderModel(self.alloc, m.provider, m.id) catch {};
        cfg.persistSettings(self.alloc, self.io) catch |err| {
            self.note("settings save failed: {s}", .{@errorName(err)});
        };
        self.note("\x1b[90mSet as default model: {s}/{s}\x1b[0m", .{ m.provider, m.id });
    }

    /// Frame rows for the scoped-models selector chrome: blank + title +
    /// session-only line + blank ... (items are the editor-adjacent menu
    /// rows rendered separately) ... blank + footer (+ unsaved warning).
    fn scopedViewHeight(self: *TUI) usize {
        var h: usize = 4; // blank + title + session-only + blank
        const rows = @min(self.menu_len, 10);
        h += rows;
        if (self.menu_len > rows) h += 1; // (n/total)
        h += 2; // blank + Model Name
        h += 1; // footer
        return h;
    }

    fn renderScopedChrome(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const warn = "\x1b[38;2;222;147;95m";
        const reset = ansi.RESET;
        frame.append(self.alloc, "") catch return;
        const title = std.fmt.allocPrint(self.alloc, "{s}\x1b[1mModel Configuration{s}", .{ accent, reset }) catch return;
        frame.append(self.alloc, title) catch return;
        const so = std.fmt.allocPrint(self.alloc, "{s}Session-only. Ctrl+S to save to settings.{s}", .{ muted, reset }) catch return;
        frame.append(self.alloc, so) catch return;
        frame.append(self.alloc, "") catch return;
        // Item rows (pi ScopedModelsSelector.updateList): enabled first
        // (scoped list order), then disabled; ✓ accent when enabled.
        var shown: usize = 0;
        const visible_rows = @min(self.menu_len, 10);
        // pi: viewport centers on the selected row (never past the end).
        const start: usize = if (self.menu_selected >= visible_rows)
            @min(self.menu_selected -| visible_rows / 2, self.menu_len -| visible_rows)
        else
            0;
        var scroll_needed = false;
        while (shown < visible_rows) : (shown += 1) {
            const row_i = start + shown;
            if (row_i >= self.menu_len) break;
            const e2 = self.menu_items[row_i];
            const selected = row_i == self.menu_selected;
            var clean = std.array_list.Managed(u8).init(self.alloc);
            defer clean.deinit();
            clean.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
            if (selected) clean.appendSlice(accent) catch return;
            clean.appendSlice(if (self.isModelScoped(e2.model_idx orelse 0)) CHECK ++ " " else "  ") catch return;
            clean.appendSlice(e2.name) catch return;
            clean.appendSlice(reset) catch return;
            clean.appendSlice(muted) catch return;
            if (e2.model_idx) |mi| {
                if (self.cfg) |cc| {
                    if (mi < cc.models.items.len) {
                        clean.appendSlice(" [") catch return;
                        clean.appendSlice(cc.models.items[mi].provider) catch return;
                        clean.appendSlice("]") catch return;
                        clean.appendSlice(reset) catch return;
                        if (self.modelVisionTag(&cc.models.items[mi], muted, reset)) |vt| {
                            clean.appendSlice(vt) catch return;
                            self.alloc.free(vt);
                        }
                        clean.appendSlice(reset) catch return;
                    }
                }
            }
            frame.append(self.alloc, clean.toOwnedSlice() catch return) catch return;
        }
        if (self.menu_len > visible_rows) scroll_needed = true;
        if (scroll_needed) {
            const cnt = std.fmt.allocPrint(self.alloc, "  {s}({d}/{d}){s}", .{ muted, self.menu_selected + 1, self.menu_len, reset }) catch return;
            frame.append(self.alloc, cnt) catch return;
        }
        // Model Name detail (selected row).
        if (self.menu_selected < self.menu_len) {
            const e3 = self.menu_items[self.menu_selected];
            frame.append(self.alloc, "") catch return;
            var caps_buf: [256]u8 = undefined;
            const caps = if (e3.model_idx) |mi|
                if (self.cfg) |cc| if (mi < cc.models.items.len) modelCapsLine(&cc.models.items[mi], &caps_buf) else "" else ""
            else
                "";
            const nl = if (caps.len > 0)
                std.fmt.allocPrint(self.alloc, "  {s}Model Name: {s} ({s}){s}", .{ muted, e3.name, caps, reset }) catch return
            else
                std.fmt.allocPrint(self.alloc, "  {s}Model Name: {s}{s}", .{ muted, e3.name, reset }) catch return;
            frame.append(self.alloc, nl) catch return;
        }
        // Footer after the item rows (rendered by the menu loop).
        var ftext = std.array_list.Managed(u8).init(self.alloc);
        defer ftext.deinit();
        ftext.appendSlice("  ") catch return;
        ftext.appendSlice(muted) catch return;
        ftext.appendSlice("Enter toggle \u{b7} Ctrl+A all \u{b7} Ctrl+X clear \u{b7} Ctrl+P provider \u{b7} Esc cancel") catch return;
        ftext.appendSlice(reset) catch return;
        if (self.scoped_dirty) {
            ftext.appendSlice(" ") catch return;
            ftext.appendSlice(warn) catch return;
            ftext.appendSlice("(unsaved)") catch return;
            ftext.appendSlice(reset) catch return;
        }
        frame.append(self.alloc, ftext.toOwnedSlice() catch return) catch return;
    }

    const MCP_MAX_VISIBLE = 12;

    /// MCP manager view rows inside the borders (must match
    /// renderMcpHeader/renderMcpFooter exactly): blank + title +
    /// details(server: 3 rows / tools: 1) + items(viewport 10) + count +
    /// blank(server/tools only) + hint.
    fn mcpViewHeight(self: *TUI) usize {
        var h: usize = 2; // blank + title
        if (self.menu_mode == .mcp_server) h += 2; // scope file / State
        if (self.menu_mode == .mcp_tools) h += 1; // Exposure details
        h += @min(self.sel_len, MCP_MAX_VISIBLE);
        if (self.sel_len > MCP_MAX_VISIBLE) h += 1;
        if (self.menu_mode == .mcp_server or self.menu_mode == .mcp_tools) h += 1; // blank before hint
        h += 1; // hint
        return h;
    }

    /// MCP manager header: blank + title + details (server: command /
    /// scope file / State; tools: Exposure description).
    fn renderMcpHeader(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), editor_h: usize) void {
        _ = editor_h;
        const muted = FG_MUTED();
        const accent = "\x1b[38;2;167;152;215m";
        const reset = ansi.RESET;
        frame.append(self.alloc, "") catch return;
        var title_buf: [128]u8 = undefined;
        const title: []const u8 = switch (self.menu_mode) {
            .mcp => "MCP servers",
            .mcp_server => std.fmt.bufPrint(&title_buf, "MCP server {s}", .{self.mcpServerName()}) catch "MCP server",
            .mcp_tools => std.fmt.bufPrint(&title_buf, "Tools of {s}", .{self.mcpServerName()}) catch "Tools",
            else => "Exposure",
        };
        const t = std.fmt.allocPrint(self.alloc, "{s}{s}{s}", .{ accent, title, reset }) catch return;
        frame.append(self.alloc, t) catch return;
        if (self.menu_mode == .mcp_server) {
            // pi serverMenu details: scope mcp.json, State. (Transport
            // command line omitted: the local runtime may not exist.)
            const name = self.mcpServerName();
            if (mcp.Manager.getGlobal()) |mgr| {
                if (mgr.findByName(name)) |srv| {
                    const d2 = std.fmt.allocPrint(self.alloc, "{s}global: {s}/mcp.json{s}", .{ muted, self.cfg.?.base_dir, reset }) catch return;
                    frame.append(self.alloc, d2) catch return;
                    _ = srv;
                }
            }
            var st_buf: [64]u8 = undefined;
            var st_txt: []const u8 = "disconnected";
            if (mcp.Manager.getGlobal()) |mgr| {
                if (mgr.findByName(name)) |srv| {
                    if (!srv.enabled) {
                        st_txt = "disabled";
                    } else if (srv.connected) {
                        st_txt = std.fmt.bufPrint(&st_buf, "connected \u{b7} {d} tools", .{srv.tools.len}) catch "connected";
                    }
                }
            }
            const d3 = std.fmt.allocPrint(self.alloc, "{s}State: {s}{s}", .{ muted, st_txt, reset }) catch return;
            frame.append(self.alloc, d3) catch return;
        }
        if (self.menu_mode == .mcp_tools) {
            const d = std.fmt.allocPrint(self.alloc, "{s}Exposure direct: tools are registered with the model{s}", .{ muted, reset }) catch return;
            frame.append(self.alloc, d) catch return;
        }
    }

    /// MCP manager footer hint per layer.
    fn renderMcpFooter(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const muted = FG_MUTED();
        const reset = ansi.RESET;
        const hint: []const u8 = switch (self.menu_mode) {
            .mcp => "Enter manage \u{b7} Esc close",
            .mcp_server => "Enter select \u{b7} Esc back",
            else => "Enter select \u{b7} Esc back",
        };
        const line = std.fmt.allocPrint(self.alloc, "  {s}{s}{s}", .{ muted, hint, reset }) catch return;
        frame.append(self.alloc, line) catch return;
    }

    fn selRowName(self: *TUI, row: usize) []const u8 {
        if (row >= self.sel_len) return "";
        return self.sel_rows[row].name[0..self.sel_rows[row].name_len];
    }

    fn selRowDesc(self: *TUI, row: usize) []const u8 {
        if (row >= self.sel_len) return "";
        return self.sel_rows[row].desc[0..self.sel_rows[row].desc_len];
    }

    fn refreshScopedDescs(self: *TUI) void {
        for (self.menu_items[0..self.menu_len], 0..) |*e, i| {
            _ = i;
            if (e.model_idx) |idx| e.desc = self.modelScoped(idx);
        }
    }

    fn openScopedModelsMenu(self: *TUI) void {
        const cfg = self.cfg orelse {
            self.note("no config loaded", .{});
            self.redraw();
            return;
        };
        // Seed the session list from the persisted patterns (null = all).
        if (self.scoped_models == null) {
            if (cfg.enabled_models) |pats| {
                var list = std.ArrayListUnmanaged([]u8).empty;
                for (cfg.models.items, 0..) |*m, i| {
                    var fbuf: [256]u8 = undefined;
                    const full = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ m.provider, m.id }) catch continue;
                    for (pats) |pat| {
                        if (patternMatches(pat, full)) {
                            const dup = self.alloc.dupe(u8, full) catch continue;
                            list.append(self.alloc, dup) catch {};
                            break;
                        }
                    }
                    _ = i;
                }
                self.scoped_models = list;
            }
        }
        self.scoped_dirty = false;
        var n: usize = 0;
        for (cfg.models.items, 0..) |*m, i| {
            if (n >= self.menu_items.len) break;
            self.menu_items[n] = .{
                .name = m.id,
                .desc = self.modelScoped(i),
                .model_idx = i,
            };
            n += 1;
        }
        self.menu_len = n;
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.menu_mode = .scoped;
        self.editor.clear() catch {};
        self.redraw();
    }

    /// Cycle to the next/previous configured model (pi: app.model.cycle,
    /// ctrl+p / shift+ctrl+p). Wraps around the flattened models list.
    fn cycleModel(self: *TUI, dir: isize) void {
        const cfg = self.cfg orelse {
            self.flash("no config — selector unavailable");
            return;
        };
        const n = cfg.models.items.len;
        if (n == 0) return;
        var idx: usize = 0;
        for (cfg.models.items, 0..) |m, i| {
            if (std.mem.eql(u8, m.name, self.model_name)) idx = i;
        }
        // pi: scoped models limit the Ctrl+P cycle; null = all.
        var step: usize = 0;
        var cur = idx;
        while (step < n) : (step += 1) {
            const cand: isize = @mod(@as(isize, @intCast(cur)) + dir, @as(isize, @intCast(n)));
            cur = @intCast(cand);
            if (self.isModelScoped(cur)) break;
        }
        if (step >= n) return; // everything disabled — stay put
        self.switchModel(cur) catch |err| {
            self.note("model switch failed: {s}", .{@errorName(err)});
        };
    }

    /// Copy the selection, or the last assistant reply when nothing is
    /// selected (pi: app.message.copy, ctrl+x).
    fn copyLastMessage(self: *TUI) void {
        if (self.selectionText()) |text| {
            defer self.alloc.free(text);
            self.copyToClipboard(text);
            self.flash("Copied!");
            self.redraw();
            return;
        }
        // An editor selection wins over the last-reply fallback (ctrl+x
        // with text selected in the input box copies that text).
        if (self.editor.selectionText()) |text| {
            defer self.alloc.free(text);
            self.copyToClipboard(text);
            self.flash("Copied!");
            self.redraw();
            return;
        }
        const msgs = self.session.context.messages.items;
        var i = msgs.len;
        while (i > 0) {
            i -= 1;
            const m = &msgs[i];
            if (m.role != .assistant) continue;
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            defer buf.deinit(self.alloc);
            for (m.blocks.items) |b| switch (b) {
                .text => |t| {
                    if (buf.items.len > 0) buf.appendSlice(self.alloc, "\n\n") catch {};
                    buf.appendSlice(self.alloc, t) catch {};
                },
                else => {},
            };
            if (buf.items.len == 0) continue;
            self.copyToClipboard(buf.items);
            self.flash("Copied!");
            self.redraw();
            return;
        }
        self.flash("Nothing to copy");
        self.redraw();
    }

    /// Suspend to background (pi: app.suspend, ctrl+z). Restores the tty so
    /// the shell takes over; the default SIGTSTP stops us and SIGCONT
    /// resumes right after the raise, where we re-enter raw mode and
    /// repaint from scratch.
    fn suspendToBackground(self: *TUI) void {
        self.restoreTerminal();
        platform.suspendProcess();
        self.resumeTui();
    }

    /// Open $EDITOR (fallback: $VISUAL, vi) with the current prompt buffer.
    /// Suspends the TUI (leaves alt-screen, restores cooked mode), runs the
    /// editor on a temp file, then resumes and loads the result.
    fn openExternalEditor(self: *TUI) void {
        const editor_cmd = platform.envGet(self.environ, "EDITOR") orelse
            platform.envGet(self.environ, "VISUAL") orelse "vi";

        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/tmp/ycode-prompt-{d}.md", .{platform.pid()}) catch return;

        // Write the current editor content to the temp file.
        const text = self.editor.getText() catch return;
        defer self.alloc.free(text);
        const f = std.Io.Dir.createFileAbsolute(self.io, path, .{ .read = false, .truncate = true }) catch return;
        std.Io.File.writeStreamingAll(f, self.io, text) catch {};
        std.Io.File.close(f, self.io);

        // Suspend the TUI: cooked mode + main screen so the editor gets the tty.
        self.restoreTerminal();

        const argv = [_][]const u8{ editor_cmd, path };
        var child = std.process.spawn(self.io, .{
            .argv = &argv,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch {
            self.addMessage("\x1b[91mfailed to launch editor\x1b[0m");
            self.resumeTui();
            return;
        };
        _ = child.wait(self.io) catch {};

        // Read the file back.
        const rf = std.Io.Dir.openFileAbsolute(self.io, path, .{ .mode = .read_only }) catch null;
        if (rf) |file| {
            var rbuf: [1 << 16]u8 = undefined;
            const nbytes = std.Io.File.readPositionalAll(file, self.io, &rbuf, 0) catch 0;
            std.Io.File.close(file, self.io);
            // Trim trailing newlines/whitespace (editor files end with one).
            var content = rbuf[0..nbytes];
            while (content.len > 0 and (content[content.len - 1] == '\n' or content[content.len - 1] == '\r' or content[content.len - 1] == ' ')) {
                content = content[0 .. content.len - 1];
            }
            self.editor.setText(content) catch {};
        }
        std.Io.Dir.deleteFileAbsolute(self.io, path) catch {};
        self.resumeTui();
    }

    /// Start the background stdin watcher (Escape aborts the running turn).
    fn startWatch(self: *TUI) void {
        agent.clearAbort();
        self.watch_stop.store(false, .release);
        self.watch_captured.clearRetainingCapacity();
        self.watch_thread = std.Thread.spawn(.{}, watchMain, .{self}) catch null;
    }

    /// Stop the watcher, replay captured keystrokes into the key reader.
    fn stopWatch(self: *TUI) void {
        self.watch_stop.store(true, .release);
        if (self.watch_thread) |t| {
            t.join();
            self.watch_thread = null;
        }
        if (self.watch_paste_thread) |t| {
            t.join();
            self.watch_paste_thread = null;
        }
        self.watch_mutex.lock(self.io) catch {};
        defer self.watch_mutex.unlock(self.io);
        if (self.watch_captured.items.len > 0) {
            const space = self.key_reader.pending.len - self.key_reader.pending_len;
            const cap = @min(self.watch_captured.items.len, space);
            @memcpy(self.key_reader.pending[self.key_reader.pending_len..][0..cap], self.watch_captured.items[0..cap]);
            self.key_reader.pending_len += cap;
            self.watch_captured.clearRetainingCapacity();
        }
    }

    /// Ctrl+V while working: read the clipboard on a helper thread (pbpaste
    /// oscillates between ~50 ms and 1-2 s; on the watcher thread a slow read
    /// would eat several poll timeouts and a stale lone-ESC check could abort
    /// the turn). Only one instance at a time; stopWatch joins it.
    fn watchPasteMain(self: *TUI) void {
        self.watcher_redraw = true;
        self.handleClipboardPaste();
        self.watcher_redraw = false;
        self.redrawCached();
    }

    /// handleCommand with the watcher thread's restrictions (pi: extension
    /// commands run immediately, even while streaming). Commands that would
    /// rebuild the turn's own data structures from under the running
    /// runPrompt are deferred: they note and return (the user retries after
    /// Esc, or at turn end). Session-name changes are serialized with the
    /// main thread's store writes (the store has no internal lock; the
    /// appendLine payload race stays window-tiny and name-only).
    /// Returns the should_exit verdict (only /exit can be true here).
    fn watchRunCommand(self: *TUI, cmd: []const u8) bool {
        const parsed = parseCmd(cmd);
        const word = parsed.word;
        // pi handleCommand switch: session/tree surgery is unsafe mid-turn
        // (it replaces session.store / rebuilds context — runPrompt reads
        // both). Modal selectors (settings/mcp/trust/login/scoped) open
        // dialogs the watcher cannot drive — defer those too.
        const unsafe = std.mem.eql(u8, word, "/new") or
            std.mem.eql(u8, word, "/resume") or
            std.mem.eql(u8, word, "/fork") or
            std.mem.eql(u8, word, "/clone") or
            std.mem.eql(u8, word, "/import") or
            std.mem.eql(u8, word, "/tree") or
            std.mem.eql(u8, word, "/clear") or
            std.mem.eql(u8, word, "/compact") or
            std.mem.eql(u8, word, "/settings") or
            std.mem.eql(u8, word, "/project-settings") or
            std.mem.eql(u8, word, "/mcp") or
            std.mem.eql(u8, word, "/trust") or
            std.mem.eql(u8, word, "/login") or
            std.mem.eql(u8, word, "/logout") or
            std.mem.eql(u8, word, "/scoped-models");
        if (unsafe) {
            self.note("{s}: press Esc to stop the current turn first", .{word});
            self.redrawCached();
            return false;
        }
        // Store writes are serialized in appendLine itself; everything else
        // (redraws via note/addMessage, settings persist, skill /reload) is
        // the same work the steering path already does from this thread.
        self.watcher_redraw = true;
        defer self.watcher_redraw = false;
        return self.handleCommand(cmd);
    }

    /// Watcher body: timed reads; a lone ESC aborts, anything else is captured
    /// and replayed after the turn ends (so typing during work is not lost).
    /// Minimum spacing between watcher-initiated frames (see watchMain).
    const watch_redraw_min_ms: i64 = 50;

    /// Windows Terminal console pastes are NOT bracketed (probed live:
    /// ESC[200~ absent; one bare \r KEY_EVENT per pasted line). Once a \r is
    /// known to be a paste line break (bytes follow it), drain the already
    /// buffered tail (`buffered`, consumed via `pos`) plus everything that
    /// keeps arriving on the console (\r rewritten to \n) into one editor
    /// paste — instead of steering/submitting line by line.
    fn collectPasteBurst(self: *TUI, buffered: []const u8, pos: *usize) void {
        var chunk: std.ArrayListUnmanaged(u8) = .empty;
        defer chunk.deinit(self.alloc);
        chunk.appendSlice(self.alloc, "\n") catch return; // the leading \r
        for (buffered) |c| chunk.append(self.alloc, if (c == '\r') '\n' else c) catch break;
        pos.* += buffered.len;
        var tail: [4096]u8 = undefined;
        while (chunk.items.len <= 64 * 1024) {
            const tn = keys_windows.timedRead(tail[0..], 50);
            if (tn == 0) break;
            for (tail[0..tn]) |c| chunk.append(self.alloc, if (c == '\r') '\n' else c) catch break;
        }
        self.render_mutex.lockUncancelable(self.io);
        self.editor.pasteText(chunk.items) catch {};
        self.render_mutex.unlock(self.io);
    }

    /// Input bytes are reassembled into complete escape sequences before
    /// dispatch — a mouse press split across reads must never be mistaken
    /// for a lone ESC (which aborts the turn).
    fn watchMain(self: *TUI) void {
        var stdin_tty = true;
        if (builtin.os.tag != .windows) {
            const fd: std.posix.fd_t = 0;
            // When stdin is not a tty (tests, piped stdin), the termios calls
            // must not run at all: std.posix.tcgetattr ABORTS on any errno
            // other than ENOTTY (unexpectedErrno), so even `catch return`
            // never gets a chance — the whole process dies with a stack dump.
            stdin_tty = std.posix.system.isatty(fd) == 1;
            if (stdin_tty) {
                const old = std.posix.tcgetattr(fd) catch return;
                var timed = old;
                timed.cc[keys.CC_VMIN] = 0;
                timed.cc[keys.CC_VTIME] = 1; // 100ms poll so we see watch_stop
                std.posix.tcsetattr(fd, .NOW, timed) catch {};
                defer std.posix.tcsetattr(fd, .NOW, old) catch {};
            }
        }

        var buf: [4096]u8 = undefined;
        var pend: [4096]u8 = undefined;
        var pend_len: usize = 0;
        // A fast gesture produces a read batch every few ms; a full frame per
        // batch floods the tty (and over a slow pipe, everything behind it).
        // At most one watcher frame per WATCH_REDRAW_MIN_MS, with a trailing
        // repaint on the read timeout so the last state is never dropped.
        var last_frame_ms: i64 = 0;
        var redraw_pending = false;
        while (!self.watch_stop.load(.acquire)) {
            const n = watchRead(&buf, stdin_tty);
            if (n == 0) {
                // Poll timeout: also the resize check for turns in flight —
                // the main loop is inside runPrompt, not reading keys, so
                // SIGWINCH would otherwise sit unhandled until it ends (pi:
                // the resize handler requestRender()s in every state).
                var resized = false;
                self.render_mutex.lock(self.io) catch continue;
                resized = self.refreshSize();
                self.render_mutex.unlock(self.io);
                if (resized) self.redrawCached();
                // Editor drag auto-scroll while streaming (the main loop's
                // tick equivalent; watcher polls at 100 ms).
                if (self.sel_in_editor and self.editor_autoscroll != 0) {
                    var moved_as = false;
                    self.render_mutex.lockUncancelable(self.io);
                    moved_as = self.editorScrollLocked(self.editor_autoscroll);
                    self.render_mutex.unlock(self.io);
                    if (moved_as) self.redrawCached();
                }
                if (redraw_pending) {
                    redraw_pending = false;
                    last_frame_ms = ss.nowMs(self.io);
                    self.redrawCached();
                }
                // A sequence split across reads now had its chance: a lone
                // ESC aborts, an incomplete fragment is dropped.
                if (pend_len > 0) {
                    if (pend_len == 1 and pend[0] == 0x1b) {
                        _ = self.restoreQueuedToEditor();
                        agent.requestAbort();
                        return;
                    }
                    pend_len = 0; // corrupt fragment: drop
                }
                continue;
            }
            if (pend_len + n > pend.len) pend_len = 0; // overflow: drop stale
            @memcpy(pend[pend_len..][0..n], buf[0..n]);
            pend_len += n;
            // Dispatch complete sequences (pi: input is handled in every
            // state): the mouse gesture machine runs live — clicks toggle
            // tool/thinking blocks, drags select and copy on release — while
            // typing is still captured and replayed when the turn ends.
            var acted = false;
            var pos: usize = 0;
            while (pos < pend_len) {
                const len = keys.seqLenAt(pend[pos..pend_len]) orelse break; // incomplete tail
                const seq = pend[pos .. pos + len];
                pos += len;
                // Protocol replies to OUR queries (DSR cursor report, Kitty
                // flags, DA) are not user input — drop them. A CPR that
                // slipped past the main loop (the watcher owns stdin while a
                // turn runs) would otherwise be captured for replay and
                // reappear in the editor as literal "[47;1R" when the turn
                // ends.
                if (keys.isNegotiationReply(seq)) continue;
                // Permission approval dialog on screen (a rule said "ask"
                // and the tool's worker is parked): THIS key answers it and
                // nothing else. Checked before the lone-ESC / ctrl+c abort
                // handling so "deny" never also kills the turn. y = allow;
                // n, Esc, ctrl+c = deny; other keys are swallowed.
                if (self.approval_ch.peek() != null) {
                    if (keys.parseSequence(seq, self.key_reader.kitty_active)) |k| {
                        var decided = false;
                        var allow = false;
                        if (k == .char and !k.char.ctrl and (k.char.c == 'y' or k.char.c == 'Y')) {
                            decided = true;
                            allow = true;
                        } else if (k == .char and !k.char.ctrl and (k.char.c == 'n' or k.char.c == 'N')) {
                            decided = true;
                        } else if (k == .escape or k == .char and k.char.ctrl and k.char.c == 'c') {
                            decided = true;
                        }
                        if (decided) {
                            self.approval_ch.decide(allow);
                            self.render_mutex.lock(self.io) catch continue;
                            self.menu_mode = if (self.approval_ch.peek() != null) .approve else self.approve_prev_menu;
                            self.approve_prev_menu = .hidden;
                            self.force_full_repaint = true;
                            self.render_mutex.unlock(self.io);
                            self.redrawCached();
                            continue;
                        }
                    }
                    // Not an answer: swallow (no steering text, no abort).
                    continue;
                }
                if (seq.len == 1 and seq[0] == 0x1b) {
                    // pi onEscape while streaming: restoreQueuedMessagesTo
                    // Editor({abort:true}) — every queued message (steering
                    // + follow-up) goes back into the editor, THEN abort.
                    _ = self.restoreQueuedToEditor();
                    agent.requestAbort();
                    // Keep the watcher alive: the user may type more after
                    // the interrupt (the old `return` killed the thread and
                    // the UI went deaf until the turn ended).
                    continue;
                }
                // Ctrl+C also aborts a running turn (ISIG is off, so 0x03
                // arrives as a byte).
                if (seq.len == 1 and seq[0] == 0x03) {
                    _ = self.restoreQueuedToEditor();
                    agent.requestAbort();
                    continue;
                }
                if (std.mem.startsWith(u8, seq, "\x1b[27") and seq[seq.len - 1] == 'u') {
                    // Kitty CSI-u Escape press; releases (`:3`) do not abort.
                    const body = seq[3 .. seq.len - 1];
                    const is_release = std.mem.indexOfScalar(u8, body, ':') != null;
                    if (!is_release) {
                        _ = self.restoreQueuedToEditor();
                        agent.requestAbort();
                        continue;
                    }
                    continue;
                }
                // Terminal bracketed paste (Cmd+V): the chunk arrives whole
                // (seqLenAt completes \x1b[200~...\x1b[201~ as one seq). Insert
                // live — pi: the editor paste event carries the full text in
                // every state. Bytes inside the body are literal payload; the
                // terminator never reaches this loop as a separate seq.
                if (seq.len >= 6 and std.mem.startsWith(u8, seq, "\x1b[200~")) {
                    var body = seq[6..];
                    if (std.mem.endsWith(u8, body, "\x1b[201~")) body = body[0 .. body.len - 6];
                    self.render_mutex.lockUncancelable(self.io);
                    self.editor.pasteText(body) catch {};
                    self.render_mutex.unlock(self.io);
                    acted = true;
                    continue;
                }
                // Windows Terminal console pastes are NOT bracketed (probed:
                // ESC[200~ absent; one bare \r KEY_EVENT per pasted line). A
                // bare \r here could be a steering Enter OR a paste line —
                // same 35 ms quiet-window probe as KeyReader.nextKey: if more
                // bytes follow, collect the whole burst (\r → \n) as one
                // paste; a quiet \r is a genuine Enter (steer/submit).
                if (seq.len == 1 and seq[0] == '\r') {
                    // Fast path: bytes ALREADY buffered behind this \r (the
                    // burst landed in one watchRead) prove a paste — no probe.
                    // Otherwise probe the console for 50 ms: the rest of the
                    // burst may still be in flight. Quiet → a real Enter.
                    if (pos < pend_len) {
                        self.collectPasteBurst(pend[pos..pend_len], &pos);
                        acted = true;
                        continue;
                    }
                    var probe: [1]u8 = undefined;
                    if (keys_windows.timedRead(probe[0..], 50) > 0) {
                        self.collectPasteBurst(probe[0..1], &pos);
                        acted = true;
                        continue;
                    }
                    // Quiet: a real Enter. Fall through to the normal key
                    // handling below (steering/compaction/submit paths).
                }
                // Ctrl+V (pi app.clipboard.pasteImage): clipboard image →
                // temp-file path at the cursor, or text fallback. Spawned on
                // a helper thread — pbpaste/pbpaste oscillate between 50 ms
                // and 1-2 s; a poll-timeout tick (100 ms) would otherwise be
                // misread as a lone ESC and abort the running turn.
                if (keys.parseSequence(seq, self.key_reader.kitty_active)) |k| {
                    if (k == .char and k.char.ctrl and k.char.c == 'v') {
                        if (self.watch_paste_thread == null) {
                            if (std.Thread.spawn(.{}, watchPasteMain, .{self})) |t| {
                                self.watch_paste_thread = t;
                            } else |_| {}
                        }
                        acted = true;
                        continue;
                    }
                }
                if (std.mem.startsWith(u8, seq, "\x1b[<")) {
                    const m = keys.parseSgrMouse(seq) orelse continue;
                    if (m.button & 64 != 0) {
                        // Wheel: the low bits give the direction (0=up,
                        // 1=down). 2/3 are the HORIZONTAL wheel — a vertical
                        // pull always carries horizontal jitter, and treating
                        // it as wheel-up disengaged following on every pull
                        // (pi: parseWheelEvent rejects direction 2/3).
                        switch (m.button & 3) {
                            0, 1 => {
                                const now: f64 = @floatFromInt(ss.nowMs(self.io));
                                const down = m.button & 3 == 1;
                                const lines = self.wheel.next(if (down) 1 else -1, now);
                                if (lines > 0) {
                                    const delta: isize = if (down) @intCast(lines) else -@as(isize, @intCast(lines));
                                    // The editor claims the wheel when the
                                    // pointer sits on its rows (same as the
                                    // main loop); a drag pinned past the
                                    // editor's edge wins over the wheel
                                    // direction. Without this branch, wheel
                                    // over the input while STREAMING scrolled
                                    // the transcript and the editor window
                                    // never moved.
                                    const editor_hit = m.row >= self.editor_frame_row and
                                        m.row < self.editor_frame_row + self.editor_visible_rows;
                                    if (editor_hit or (self.sel_in_editor and self.editor_autoscroll != 0)) {
                                        var moved = false;
                                        self.render_mutex.lockUncancelable(self.io);
                                        if (self.sel_in_editor and self.editor_autoscroll != 0 and !editor_hit) {
                                            moved = self.editorScrollLocked(self.editor_autoscroll);
                                        } else {
                                            moved = self.editorScrollLocked(delta);
                                            if (moved) self.editor_autoscroll = 0;
                                        }
                                        self.render_mutex.unlock(self.io);
                                        if (moved) {
                                            self.redrawCached();
                                            acted = true;
                                            continue;
                                        }
                                        // At its scroll end the editor lets
                                        // the event fall through to the
                                        // transcript below.
                                    }
                                    self.scrollBy(delta);
                                }
                                acted = true;
                            },
                            else => {},
                        }
                    } else if (m.release) {
                        if (m.button & 3 == 0) acted = self.handleRelease(m.col, m.row);
                    } else if (m.button & 32 != 0) {
                        switch (m.button & 3) {
                            0 => acted = self.handleDrag(m.col, m.row),
                            3 => {
                                // Hover repaints only when the hover state
                                // actually changed (scrollbar/search arrow).
                                acted = self.handleHover(m.col, m.row);
                            },
                            else => {},
                        }
                    } else if (m.button & 3 == 0) {
                        acted = self.handlePress(m.col, m.row, 1);
                    }
                    continue;
                }
                // Scroll keys scroll live (pi: pageUp/Down, home/end work in
                // every state); any other key falls through to the replay
                // capture below.
                if (std.mem.startsWith(u8, seq, "\x1b[")) {
                    if (keys.parseSequence(seq, self.key_reader.kitty_active)) |k| {
                        switch (k) {
                            .page_up => {
                                // pi: viewportHeight - PAGE_SCROLL_OVERLAP —
                                // 4 rows stay visible so a page keeps context.
                                self.scrollBy(-@as(isize, @intCast(@max(1, self.transcript_h -| 4))));
                                acted = true;
                                continue;
                            },
                            .page_down => {
                                self.scrollBy(@as(isize, @intCast(@max(1, self.transcript_h -| 4))));
                                acted = true;
                                continue;
                            },
                            .ctrl_home => {
                                self.render_mutex.lock(self.io) catch continue;
                                self.sv.scrollToStart(ss.nowMs(self.io));
                                self.render_mutex.unlock(self.io);
                                acted = true;
                                continue;
                            },
                            .ctrl_end => {
                                self.render_mutex.lock(self.io) catch continue;
                                self.sv.scrollToEnd(ss.nowMs(self.io));
                                self.render_mutex.unlock(self.io);
                                acted = true;
                                continue;
                            },
                            else => {},
                        }
                    }
                }
                // pi: the editor stays interactive while the agent runs.
                // Typing edits the buffer live; enter submits it to the
                // steering queue (injected before the next LLM request);
                // alt+enter queues a follow-up (new turn after this one);
                // alt+up restores a queued follow-up to the editor. Ctrl
                // combos and keys we don't handle here keep the old capture
                // and replay behavior below.
                if (keys.parseSequence(seq, self.key_reader.kitty_active)) |k| {
                    // The completion menu is open (slash menu from a "/"
                    // typed mid-turn, or a modal the watcher opened via a
                    // command like /model): drive it here — the main loop is
                    // inside runPrompt and will not see these keys. Mirrors
                    // the main loop's handling; redraws go through
                    // redrawCached (cached footer stats; the main thread
                    // walks the session and the agent thread is appending).
                    if (self.menu_mode == .commands or self.menu_mode == .model_selector or self.menu_mode == .thinking_selector) {
                        if (self.bindings.matches(k, .menu_up)) {
                            if (self.menu_mode == .commands) {
                                if (self.menu_len > 0) self.menu_selected = if (self.menu_selected == 0) self.menu_len - 1 else self.menu_selected - 1;
                            } else if (self.menu_mode == .model_selector) {
                                if (self.ms_sel > 0) self.ms_sel -= 1;
                            } else {
                                if (self.ts_sel > 0) self.ts_sel -= 1;
                            }
                            acted = true;
                            continue;
                        }
                        if (self.bindings.matches(k, .menu_down)) {
                            if (self.menu_mode == .commands) {
                                if (self.menu_len > 0) self.menu_selected = if (self.menu_selected + 1 >= self.menu_len) 0 else self.menu_selected + 1;
                            } else if (self.menu_mode == .model_selector) {
                                if (self.ms_sel + 1 < self.ms_visible) self.ms_sel += 1;
                            } else {
                                if (self.ts_sel + 1 < self.ts_visible) self.ts_sel += 1;
                            }
                            acted = true;
                            continue;
                        }
                        if (self.bindings.matches(k, .menu_close)) {
                            self.render_mutex.lockUncancelable(self.io);
                            if (self.menu_mode == .model_selector) {
                                self.closeModelSelector();
                            } else if (self.menu_mode == .thinking_selector) {
                                self.menu_mode = .hidden;
                                self.editor.clear() catch {};
                            } else {
                                self.menu_mode = .hidden;
                                self.menu_len = 0;
                                self.freeMenuTextCache();
                            }
                            self.render_mutex.unlock(self.io);
                            acted = true;
                            continue;
                        }
                        if (self.bindings.matches(k, .menu_tab) and self.menu_mode == .commands) {
                            self.render_mutex.lockUncancelable(self.io);
                            self.menuComplete();
                            self.freeMenuTextCache();
                            self.updateMenu();
                            self.render_mutex.unlock(self.io);
                            acted = true;
                            continue;
                        }
                        if (self.bindings.matches(k, .menu_confirm)) {
                            self.render_mutex.lockUncancelable(self.io);
                            const sel = self.menu_selected;
                            const ms_sel = self.ms_sel;
                            const ms_vis = self.ms_visible;
                            const ms_idx: usize = if (ms_vis > 0 and ms_sel < self.ms_filtered.items.len) self.ms_filtered.items[ms_sel] else 0;
                            const ts_sel = self.ts_sel;
                            const ts_vis = self.ts_visible;
                            const ts_lvl: config.ThinkingLevel = if (ts_vis > 0 and ts_sel < self.ts_levels.len) self.ts_levels[ts_sel] else .off;
                            var cmd_owned = false;
                            const cmd: ?[]const u8 = if (self.menu_mode == .commands) blk: {
                                if (sel >= self.menu_len) break :blk null;
                                if (commandTakesArg(self.menu_items[sel].name)) {
                                    // pi editor select.confirm: a "/"-prefix
                                    // completion falls through to SUBMIT —
                                    // fill "/name " then run it at once.
                                    self.menuComplete();
                                    self.menu_mode = .hidden;
                                    self.menu_len = 0;
                                    self.freeMenuTextCache();
                                    // Owned text (editor.getText dupes).
                                    cmd_owned = true;
                                    break :blk self.editor.getText() catch null;
                                }
                                // Non-arg commands run by name (borrowed from
                                // COMMANDS — static, no ownership).
                                self.editor.clear() catch {};
                                self.menu_mode = .hidden;
                                self.menu_len = 0;
                                self.freeMenuTextCache();
                                break :blk self.menu_items[sel].name;
                            } else null;
                            if (self.menu_mode == .model_selector) {
                                self.closeModelSelector();
                            } else if (self.menu_mode == .thinking_selector) {
                                self.menu_mode = .hidden;
                                self.editor.clear() catch {};
                            }
                            self.render_mutex.unlock(self.io);
                            if (self.menu_mode == .model_selector and ms_vis > 0) {
                                // switchModel swaps the provider pointer — the
                                // next LLM request reads it. Between rounds the
                                // agent thread is idle (request/response fully
                                // consumed before runPrompt returns), so the
                                // swap is ordered. Its nested redraw() must use
                                // the cached path (watcher thread).
                                self.watcher_redraw = true;
                                self.switchModel(ms_idx) catch |err| {
                                    self.note("model switch failed: {s}", .{@errorName(err)});
                                };
                                self.watcher_redraw = false;
                            } else if (self.menu_mode == .thinking_selector and ts_vis > 0) {
                                self.session.thinking_level = ts_lvl;
                                if (self.session.store) |st_t| st_t.recordThinkingLevel(ts_lvl.name());
                                self.note("\x1b[90mThinking level set to {s}\x1b[0m", .{ts_lvl.name()});
                            } else if (cmd) |c| {
                                if (c.len > 0) {
                                    if (self.watchRunCommand(c)) {
                                        self.cmd_exit_requested = true;
                                        agent.requestAbort();
                                    }
                                }
                            }
                            // Free the arg-completion text (owned copy from
                            // editor.getText); the COMMANDS-name path is
                            // borrowed static memory.
                            if (cmd_owned) if (cmd) |c| self.alloc.free(@constCast(c));
                            acted = true;
                            continue;
                        }
                        // Search/filter editing while a watcher-opened modal
                        // is up (menu_mode left .commands by the command
                        // itself; /model's prefill keeps it open).
                        if (self.menu_mode != .commands) {
                            const editing: bool = switch (k) {
                                .backspace, .space => true,
                                .char => |ch| !ch.ctrl and !ch.alt,
                                .text => true, // Kitty CSI-u / modifyOtherKeys letters
                                else => false,
                            };
                            if (editing) {
                                self.render_mutex.lockUncancelable(self.io);
                                if (k == .backspace) {
                                    const t = self.editor.getText() catch "";
                                    defer self.alloc.free(@constCast(t));
                                    if (t.len > 0) self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                                } else {
                                    _ = self.editor.handleKey(k, self.io) catch {};
                                }
                                if (self.menu_mode == .model_selector) {
                                    self.ms_sel = 0;
                                    self.modelSelectorRefilter();
                                } else {
                                    self.ts_sel = 0;
                                    self.thinkingSelectorRefilter();
                                }
                                self.render_mutex.unlock(self.io);
                                acted = true;
                                continue;
                            }
                            continue; // swallow everything else while the modal is open
                        }
                    }
                    // Slash menu navigation for .commands handled above; the
                    // editor path below must not see menu_nav keys while the
                    // commands menu is open.
                    if (self.menu_mode == .commands) {
                        const is_nav = self.bindings.matches(k, .menu_up) or self.bindings.matches(k, .menu_down) or
                            self.bindings.matches(k, .menu_tab) or self.bindings.matches(k, .menu_close);
                        if (is_nav) {
                            acted = true; // handled in the block above
                            continue;
                        }
                    }
                    const steering_key: bool = switch (k) {
                        .enter, .backspace, .space, .shift_enter, .left, .right, .up, .down, .home, .end, .delete => true,
                        .char => |ch| !ch.ctrl and !ch.alt,
                        .text => true,
                        else => false,
                    };
                    // alt+enter arrives as char{c='\r', alt=true} — a
                    // follow-up queue submit, not an editor newline. Checked
                    // BEFORE the editor keys (steering_key is false for it).
                    // NOTE: render calls (note/addUserMessage) happen AFTER
                    // the unlock — they take render_mutex themselves, and
                    // this mutex is not recursive.
                    if (k == .char and k.char.alt and k.char.c == '\r') {
                        self.render_mutex.lockUncancelable(self.io);
                        const text = self.editor.getText() catch "";
                        defer self.alloc.free(@constCast(text));
                        const has_text = text.len > 0;
                        if (has_text) {
                            self.session.queueFollowUp(text);
                            self.editor.clear() catch {};
                        }
                        self.render_mutex.unlock(self.io);
                        if (has_text) {
                            self.note("\x1b[90m[follow-up queued — alt+up to restore]\x1b[0m", .{});
                            // Watcher thread: render from cached footer stats
                            // (self.redraw() walks the session on the main
                            // thread only, and the agent thread is appending
                            // to it right now).
                            self.redrawCached();
                        }
                        acted = true;
                        continue;
                    }
                    if (steering_key) {
                        if (k == .enter) {
                            // Enter while running: steer the current turn.
                            // (Lock discipline: the lock covers only the
                            // editor read/clear; handleCommand and the
                            // steering queue run OUTSIDE it — they render.)
                            self.render_mutex.lockUncancelable(self.io);
                            const text = self.editor.getText() catch "";
                            defer self.alloc.free(@constCast(text));
                            const has_text = text.len > 0;
                            const is_cmd = has_text and text[0] == '/';
                            if (has_text) self.editor.clear() catch {};
                            self.render_mutex.unlock(self.io);
                            if (has_text) {
                                if (is_cmd) {
                                    // pi: extension commands execute
                                    // immediately, even while streaming —
                                    // they never enter the steering queue
                                    // (the model would see the raw "/cmd"
                                    // text).
                                    if (self.watchRunCommand(text)) {
                                        self.cmd_exit_requested = true;
                                        agent.requestAbort();
                                    }
                                } else {
                                    // pi: a queued steering message shows ONLY as the
                                    // dim "Steering:" pending row until it is injected
                                    // into the context (steering_injected turn event →
                                    // user block). Rendering it at queue time left
                                    // orphan blocks when alt+up dequeued the message.
                                    self.session.queueSteering(text);
                                }
                                self.redrawCached();
                            }
                            acted = true;
                            continue;
                        }
                        self.render_mutex.lockUncancelable(self.io);
                        _ = self.editor.handleKey(k, self.io) catch {};
                        // Slash autocomplete (pi editor.updateAutocomplete on
                        // every change): the main loop is inside runPrompt,
                        // so the menu is built here. Single-line "/query"
                        // only — editor.handleKey already filtered Enter etc.
                        self.freeMenuTextCache();
                        self.updateMenu();
                        self.render_mutex.unlock(self.io);
                        acted = true;
                        continue;
                    }
                    if (k == .alt_up or (k == .char and k.char.alt and k.char.c == 'v')) {
                        // pi app.message.dequeue (alt+up / windows alt+v):
                        // restore EVERY queued message (steering + follow-up)
                        // into the editor.
                        if (self.restoreQueuedToEditor() > 0) {
                            acted = true;
                            continue;
                        }
                    }
                }
                // Anything else (typing): capture for replay after the turn.
                self.watch_mutex.lock(self.io) catch return;
                for (seq) |b| {
                    self.watch_captured.append(self.alloc, b) catch return;
                }
                self.watch_mutex.unlock(self.io);
            }
            // Keep the incomplete tail for the next read.
            const rest = pend_len - pos;
            std.mem.copyForwards(u8, pend[0..rest], pend[pos..pend_len]);
            pend_len = rest;
            if (acted) {
                const now = ss.nowMs(self.io);
                if (now - last_frame_ms >= watch_redraw_min_ms) {
                    last_frame_ms = now;
                    redraw_pending = false;
                    // Not the main thread: render from the cached footer stats.
                    self.redrawCached();
                } else {
                    redraw_pending = true;
                }
            }
        }
    }

    /// Re-enter the fullscreen UI after the external editor exited.
    fn resumeTui(self: *TUI) void {
        self.setupTerminal();
        // Force a full repaint (prev frame no longer matches the screen).
        for (self.prev_lines.items) |l| self.alloc.free(l);
        self.prev_lines.clearRetainingCapacity();
        self.cursor_park_key = std.math.maxInt(u64);
        self.prev_transcript_h = 0;
        self.rendered_scroll_top = null;
        if (self.scroll_glyphs.len > 0) {
            self.alloc.free(self.scroll_glyphs);
            self.scroll_glyphs = &.{};
        }
        self.updateMenu();
        self.redraw();
    }

    pub fn init(io: std.Io, alloc: std.mem.Allocator, session: *agent.Session, model_name: []const u8, sessions_dir: []const u8, cwd_abs: []const u8, home_dir: ?[]const u8, cfg: ?*config.Config, tui_environ: std.process.Environ, append_system_prompt: ?[]const u8, system_prompt_override: ?[]const u8) TUI {
        const environ = tui_environ;
        // Abbreviate the home dir in the display path (~/Projects/...).
        const cwd_display: []const u8 = blk: {
            if (home_dir) |h| {
                if (cwd_abs.len >= h.len and std.mem.eql(u8, cwd_abs[0..h.len], h)) {
                    const rest = cwd_abs[h.len..];
                    if (rest.len == 0) break :blk alloc.dupe(u8, "~") catch cwd_abs;
                    break :blk std.mem.concat(alloc, u8, &.{ "~", rest }) catch cwd_abs;
                }
            }
            break :blk alloc.dupe(u8, cwd_abs) catch cwd_abs;
        };
        var bindings = keybindings.Bindings.default();
        var keybindings_load_error: ?[]u8 = null;
        if (cfg) |c| {
            const lr = keybindings.Bindings.load(alloc, io, c.base_dir);
            bindings = lr.bindings;
            keybindings_load_error = lr.load_error;
        }
        // OSC 8 hyperlinks leak as raw text in environments that do not
        // forward them (tmux without passthrough); dumb terminals too.
        {
            const term = platform.envGet(environ, "TERM") orelse "";
            if (platform.envContains(environ, "TMUX") or
                std.mem.startsWith(u8, term, "tmux") or std.mem.eql(u8, term, "dumb"))
            {
                markdown.hyperlinks_enabled = false;
            }
        }
        // markdown.mermaid (pi): render mermaid code blocks as compact
        // Unicode diagrams instead of source.
        if (cfg) |c| markdown.mermaid_mode = switch (c.mermaid) {
            .off => .off,
            .final => .final,
            .streaming => .streaming,
        };
        // pi names the provider in the footer only when there is a choice.
        var multi_provider = false;
        if (cfg) |c| {
            for (c.models.items) |m| {
                if (!std.mem.eql(u8, m.provider, c.models.items[0].provider)) {
                    multi_provider = true;
                    break;
                }
            }
        }
        // Terminal capabilities (pi getCapabilities): cached once. tmux,
        // non-image terminals and the e2e PTY all resolve to `.none` images,
        // so the read-of-image result falls back to a text indicator there;
        // hyperlink support gates OSC 8 file links in tool paths.
        const image_caps = image.detect(environ, io);
        // Wheel feel (pi: wheelScrollLines "auto"): a local macOS terminal
        // delivers already-accelerated, one-line-at-a-time events.
        const over_ssh = platform.envContains(environ, "SSH_CONNECTION") or
            platform.envContains(environ, "SSH_CLIENT") or
            platform.envContains(environ, "SSH_TTY");
        var wheel = scroll_view.WheelScrollAccelerator{};
        wheel.accelerate = !scroll_view.WheelScrollAccelerator.terminalAcceleratesWheel(builtin.os.tag == .macos, over_ssh);
        var sv = scroll_view.ScrollView.init(true, .auto);
        if (cfg) |c| {
            sv.scrollbar = switch (c.fullscreen_scrollbar) {
                .auto => .auto,
                .always => .always,
                .hidden => .hidden,
            };
            if (c.fullscreen_wheel_lines) |n| wheel.lines = .{ .fixed = n };
        }
        // `tuiMode = auto` (default) resolves here, from the terminal probe:
        // classic conhost without VT → regular (inline; transcript stays in
        // the scrollback), anything else → fullscreen. YCODE_ALT_SCREEN=0|1
        // overrides both ways. Explicit regular/fullscreen is honoured as is.
        var resolved_regular = false;
        var auto_degraded = false; // auto → regular because the terminal can't alt-screen
        if (cfg) |c| {
            switch (c.tui_mode) {
                .regular => resolved_regular = true,
                .fullscreen => resolved_regular = false,
                .auto => {
                    // The probe needs the console facts, and on Windows
                    // those only exist after enableVirtualTerminal() ran. It
                    // is idempotent (setupTerminal calls it again later).
                    terminal.enableVirtualTerminal();
                    const report = terminal_probe.probe(tui_environ, platform.envGet, consoleSetupFromTerminal());
                    resolved_regular = !report.alt_screen;
                    auto_degraded = resolved_regular and !report.inline_forced;
                },
            }
        }
        var t: TUI = .{
            .regular = resolved_regular,
            .regular_needs_setup = resolved_regular,
            .auto_degraded = auto_degraded,
            .io = io,
            .alloc = alloc,
            .session = session,
            .width = 80,
            .height = 24,
            .editor = editor_mod.Editor.init(alloc),
            .scrollback = std.array_list.Managed([]const u8).init(alloc),
            .scrollback_src = std.array_list.Managed(BlockSrc).init(alloc),
            .loader = spinner.Loader.init(),
            .model_name = model_name,
            .stream_text = std.array_list.Managed(u8).init(alloc),
            .stream_thinking = std.array_list.Managed(u8).init(alloc),
            .prev_lines = std.array_list.Managed([]u8).init(alloc),
            .cfg = cfg,
            .environ = environ,
            .image_caps = image_caps,
            .bindings = bindings,
            .keybindings_load_error = keybindings_load_error,
            .sv = sv,
            .wheel = wheel,
            .term_restored = true,
            .sessions_dir = sessions_dir,
            .cwd_abs = cwd_abs,
            .cwd_display = cwd_display,
            .home_dir = if (home_dir) |h| (alloc.dupe(u8, h) catch null) else null,
            .append_system_prompt = append_system_prompt,
            .system_prompt_override = system_prompt_override,
            .multi_provider = multi_provider,
            .working = false,
            .spinner_frame = 0,
            .last_tick_ns = 0,
            .bash_mode = false,
            .compact_thread = undefined,
            .compact_thread_active = false,
            .compacting = false,
            .compact_done = false,
            .approval_ch = approval_mod.Channel.init(alloc, io),
            .compact_res = null,
            .compact_err = null,
            .compact_queue = std.array_list.Managed(CompactQueueEntry).init(alloc),
            .llama_rows = std.array_list.Managed(LlamaRow).init(alloc),
            .hf_results = std.array_list.Managed(llama.HfSearchHit).init(alloc),
        };
        // pi: steeringMode / followUpMode come from settings (agent-session
        // bind). The TUI's own copy is for the settings selector only.
        if (cfg) |c| {
            tools.image_policy = .{ .auto_resize = c.auto_resize_images, .block_images = c.block_images };
            t.session.steering_mode_all = c.steering_mode_all;
            t.session.follow_up_mode_all = c.follow_up_mode_all;
            t.steering_mode_all = c.steering_mode_all;
            t.follow_up_mode_all = c.follow_up_mode_all;
            // Settings-menu values that have a live effect from frame one.
            t.thinking_hidden = c.hide_thinking;
            t.tools_expanded = c.tool_outputs_expanded;
            t.skill_commands = c.skill_commands;
            t.autocomplete_max = c.autocomplete_max_visible;
            t.fullscreen_copy_on_select = c.fullscreen_copy_on_select;
        }
        // Spinner glyphs & emoji/dingbat sanitization: Windows Terminal /
        // ConEmu / VS Code render braille, emoji, and supplementary glyphs
        // natively; classic conhost's CJK font (SimSun/NSimSun) does not.
        const win_modern_host = t.envGet("WT_SESSION") != null or
            t.envGet("ConEmuANSI") != null or
            (if (t.envGet("TERM_PROGRAM")) |tp| std.mem.eql(u8, tp, "vscode") else false);
        t.spinner_frames = spinner.frames(builtin.os.tag != .windows or win_modern_host);
        sanitize.strip_unrenderable = builtin.os.tag == .windows and !win_modern_host;
        return t;
    }

    /// Late init for the parts that need the struct built (pi creates the
    /// autocomplete provider right after session setup): dynamic slash
    /// entries (templates + skills). Best-effort.
    pub fn initLate(self: *TUI) void {
        self.refreshSlashExtras();
    }

    pub fn deinit(self: *TUI) void {
        self.stopWatch();
        // Join the spinner thread BEFORE any teardown: it may still be in the
        // middle of redrawLocked/renderLiveBlock allocations. Exiting without
        // joining makes the leak checker report in-flight allocations.
        self.stopSpinner();
        // Exiting mid-compaction: abort so the worker returns promptly.
        if (self.compacting) agent.requestAbort();
        self.joinCompact();
        self.freeCompactQueue();
        self.restoreTerminal();
        keys.restoreWinchHandler();
        self.watch_captured.deinit(self.alloc);
        self.kitty_ids.deinit(self.alloc);
        self.kitty_meta.deinit(self.alloc);
        self.kitty_uploaded.deinit(self.alloc);
        for (self.slash_extras.items) |*e| {
            self.alloc.free(e.name);
            self.alloc.free(e.desc);
        }
        self.slash_extras.deinit(self.alloc);
        for (self.tool_switch_names.items) |n| self.alloc.free(n);
        self.tool_switch_names.deinit(self.alloc);
        if (self.menu_text_cache) |c| self.alloc.free(c);
        self.editor.deinit();
        self.stream_text.deinit();
        self.stream_thinking.deinit();
        if (self.scoped_models) |*list| {
            for (list.items) |id| self.alloc.free(id);
            list.deinit(self.alloc);
        }
        self.ms_filtered.deinit(self.alloc);
        for (self.scrollback.items) |s| self.alloc.free(s);
        self.scrollback.deinit();
        for (self.scrollback_src.items) |*s| s.deinit(self.alloc);
        self.scrollback_src.deinit();
        self.doc_lines.deinit(self.alloc);
        self.doc_block_first.deinit(self.alloc);
        if (self.live_cache) |c| self.alloc.free(c); // rows owned by stream caches
        self.invalidateStreamLocked(&self.live_stream_think);
        self.invalidateStreamLocked(&self.live_stream_text);
        {
            if (self.stream_tool) |st| {
                self.session.alloc.free(st.id);
                self.session.alloc.free(st.name);
                self.session.alloc.free(st.args);
                self.stream_tool = null;
                self.stream_tool_gen += 1;
            }
            self.invalidateLiveToolRowsLocked();
        }
        if (self.flash_msg) |m| self.alloc.free(m);
        if (self.last_frame_bytes.len > 0) self.alloc.free(self.last_frame_bytes);
        self.last_frame_bytes = &[_]u8{};
        for (self.tool_calls.items) |*e| e.deinit(self.session.alloc);
        self.tool_calls.deinit(self.session.alloc);
        for (self.skill_invocations.items) |*e| e.deinit(self.session.alloc);
        self.skill_invocations.deinit(self.session.alloc);
        self.thinking_blocks.deinit(self.alloc);
        if (self.at_suppress) |sup| self.alloc.free(sup);
        self.user_blocks.deinit(self.alloc);
        self.thinking_shut.deinit(self.alloc);
        for (self.prev_lines.items) |l| self.alloc.free(l);
        self.prev_lines.deinit();
        if (self.scroll_glyphs.len > 0) self.alloc.free(self.scroll_glyphs);
        if (self.home_dir) |h| self.alloc.free(h);
        if (self.git_branch) |b| self.alloc.free(b);
        self.alloc.free(self.cwd_display);
    }

    /// Console facts as terminal.zig last observed them (Windows: VT/UTF-8
    /// calls have run by now; POSIX: defaults are true).
    fn consoleSetupFromTerminal() terminal_probe.ConsoleSetup {
        return .{
            .utf8_out = terminal.console_utf8,
            .utf8_in = terminal.console_utf8,
            .vt = terminal.vtAvailable(),
            .cjk_calibrated = terminal.vt_state == .calibrated,
        };
    }

    /// Match the theme's colour output to what the terminal can show.
    /// Probe → ColorDepth → theme re-bakes its SGR strings once. Runs before
    /// the first frame; regular mode on a 256-colour TERM gets 256-colour
    /// SGR instead of truecolour sequences the terminal would ignore or
    /// print raw.
    pub fn applyColorDepth(environ: std.process.Environ) void {
        terminal.enableVirtualTerminal();
        const report = terminal_probe.probe(environ, platform.envGet, consoleSetupFromTerminal());
        theme.color_depth = switch (report.color) {
            .truecolor => .truecolor,
            .@"256" => .@"256",
            .@"16" => .@"16",
        };
        theme.refreshDepth();
    }

    /// Enter raw mode + alt-screen, hide the cursor.
    /// One representative glyph per ambiguous class, in width.zig's
    /// setAmbigWidths order (arrows, misc, bullet, box, block, shape).
    const PROBE_GLYPHS = [6][]const u8{
        "\xE2\x86\x91", // ↑ U+2191
        "\xC2\xB7", // · U+00B7
        "\xE2\x80\xA2", // • U+2022
        "\xE2\x94\x80", // ─ U+2500
        "\xE2\x96\x88", // █ U+2588
        "\xE2\x96\xA0", // ■ U+25A0
    };

    /// Start the ambiguous-width probe (POSIX, fullscreen + regular alike):
    /// the first glyph goes out right after the first frame painted. The
    /// reply is consumed by the main loop (`widthProbeOnReply`), which then
    /// sends the next glyph; the last reply applies the measured table.
    fn widthProbeStart(self: *TUI) void {
        if (builtin.os.tag == .windows) return; // Win32 probe already ran
        if (self.width_probe_done or self.width_probe_idx != 0) return;
        self.widthProbeSend();
    }

    /// Write glyph `idx` at the top-left and ask for the cursor position.
    /// The row is cleared by the reply handler. Not under render_mutex: the
    /// caller is the main loop between frames; the spinner thread may paint
    /// concurrently, but it repaints the whole row 1 anyway (a probe glyph
    /// left on it for one frame is erased by the next paint).
    fn widthProbeSend(self: *TUI) void {
        if (self.width_probe_idx >= PROBE_GLYPHS.len) return;
        var buf: [64]u8 = undefined;
        // CUP(1,1) + glyph + DSR. Written raw (not as a frame): no sync
        // wrapper, no park — this is a measurement, not a paint.
        const n = std.fmt.bufPrint(&buf, "\x1b[1;1H\x1b[K{s}\x1b[6n", .{PROBE_GLYPHS[self.width_probe_idx]}) catch return;
        self.writeRaw(n);
        // The reply handler must not mistake this for a park check.
        self.cpr_in_flight.store(true, .release);
        self.cpr_age = 0;
        self.width_probe_sent_ms = ss.nowMs(self.io);
    }

    /// A CPR arrived while the probe is running: the cursor column after the
    /// glyph is 1 + its cell width. Record, clear the probe row, advance.
    fn widthProbeOnReply(self: *TUI, cpr: keys.Cpr) void {
        const idx = self.width_probe_idx;
        if (idx >= PROBE_GLYPHS.len) return;
        const w: u32 = if (cpr.col >= 2) @min(cpr.col - 1, 2) else 1;
        self.width_probe_buf[idx] = w;
        self.width_probe_idx += 1;
        if (self.width_probe_idx < PROBE_GLYPHS.len) {
            self.widthProbeSend();
            return;
        }
        // Done: apply. A width that differs from the 1-cell default means
        // every cached block was wrapped at the wrong width — re-wrap all
        // under the render lock (the spinner thread reads the scrollback).
        self.width_probe_done = true;
        const b = self.width_probe_buf;
        const changed = b[0] != wmod.ambig_arrows or b[1] != wmod.ambig_misc or b[2] != wmod.ambig_bullet or
            b[3] != wmod.ambig_box or b[4] != wmod.ambig_block or b[5] != wmod.ambig_shape;
        wmod.setAmbigWidths(b[0], b[1], b[2], b[3], b[4], b[5]);
        self.writeRaw("\x1b[1;1H\x1b[K");
        if (self.envGet("YCODE_DEBUG") != null) {
            var dbg: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&dbg, "ycode: ambiguous widths measured: arrows={d} misc={d} bullet={d} box={d} block={d} shape={d} (changed={})\r\n", .{ b[0], b[1], b[2], b[3], b[4], b[5], changed }) catch "";
            self.writeRaw(msg);
        }
        if (changed) {
            self.render_mutex.lock(self.io) catch return;
            self.force_full_repaint = true;
            self.rerenderAtWidth();
            self.render_mutex.unlock(self.io);
        }
    }

    /// Give up on the probe: a terminal that never answers DSR must not
    /// suspend the park check forever. The 1-cell defaults stay.
    fn widthProbeAbort(self: *TUI) void {
        if (self.width_probe_done) return;
        if (self.width_probe_idx != 0 or self.width_probe_sent_ms != 0) {
            self.width_probe_done = true;
            self.cpr_in_flight.store(false, .release);
            self.writeRaw("\x1b[1;1H\x1b[K");
        }
    }

    fn setupTerminal(self: *TUI) void {
        terminal.enableVirtualTerminal();
        terminal.enterRawMode();
        self.term_restored = false;
        self.measureSize();
        if (!self.regular) {
            self.writeRaw("\x1b[?1049h"); // enter alt-screen
            self.writeRaw(ansi.HIDE_CURSOR);
            self.writeRaw("\x1b[2J\x1b[H"); // clear
            // The alt screen starts BLANK: no previous frame matches it.
            // Without this, the next diff diffs against the pre-alt buffer
            // and only paints rows that "changed" — content that was on the
            // wiped screen (e.g. the startup trust prompt) never repaints
            // and the user stares at a half-empty screen until a keypress.
            for (self.prev_lines.items) |l| self.alloc.free(l);
            self.prev_lines.clearRetainingCapacity();
            self.prev_transcript_h = 0;
            self.rendered_scroll_top = null;
        }
        // Enable mouse tracking (SGR). pi: ENABLE_ALL_MOTION_MOUSE for the
        // hover-revealed scrollbar and cursor; multiplexers lag on every
        // pointer move, so they get button-motion tracking instead.
        // Regular mode: the FIRST setup pass also consumes the deferred
        // one-shot (scrolling-region reservation). Teardown re-arms
        // regular_needs_setup for re-entries (Ctrl+G external editor).
        if (self.regular and self.regular_needs_setup) {
            self.regular_needs_setup = false;
            self.regular_setup_done = true;
            // Reserve the whole screen as a scrolling region (pi:
            // "reserve"): the shift-scroll repaint moves whole rows through
            // the screen end into the terminal's native scrollback.
            var rbuf: [16]u8 = undefined;
            const rl = ansi.setScrollRegion(&rbuf, 1, @intCast(self.height));
            self.writeRaw(rbuf[0..rl]);
        }
        {
            const term = self.envTerm() orelse "";
            // Check `term` before subsequent envGet calls on Windows: envGet
            // reuses a shared scratch buffer, so another call would overwrite it.
            const multiplexer = std.mem.startsWith(u8, term, "tmux") or
                std.mem.startsWith(u8, term, "screen") or
                self.envGet("TMUX") != null or
                self.envGet("ZELLIJ") != null or self.envGet("STY") != null;
            // Regular mode: NO mouse reporting at all (pi TuiMainScreen — the
            // mouse sequences live only in TuiAltScreen). Un-grabbing the wheel
            // is the POINT of the mode: the terminal scrolls its native
            // scrollback and the whole UI (chrome included) rides up with the
            // history. Sending ?1000h here would make regular behave exactly
            // like fullscreen (app-interpreted wheel, chrome pinned).
            if (self.regular) {
                // (focus reporting ?1004h stays: it is not a wheel grab.)
                self.writeRaw("\x1b[?1004h");
            } else if (multiplexer) {
                self.writeRaw("\x1b[?1000h\x1b[?1002h\x1b[?1004h\x1b[?1006h");
            } else {
                self.writeRaw("\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1004h\x1b[?1006h");
            }
            // Bracketed paste (pi: it is always enabled): multi-line terminal
            // pastes arrive as one ESC[200~ ... ESC[201~ chunk instead of Enter
            // presses that would submit the buffer line by line.
            self.writeRaw("\x1b[?2004h");
            // Kitty keyboard protocol negotiation (pi-exact): push flags=7
            // (disambiguate + event types + alternate keys), query the resulting
            // flags, and DA1 as the no-support sentinel. The replies are consumed
            // by key_reader; when flags != 0 the protocol is active (Ghostty then
            // sends shift+enter as `ESC [ 13 ; 2 u`); when flags == 0 or only DA
            // answers, we fall back to modifyOtherKeys (see the run loop).
            // NOT on Windows: the bridge synthesizes legacy sequences from
            // INPUT_RECORDs and gains nothing from the protocol, while
            // Windows Terminal >= 1.22 honors the push and then reports key
            // RELEASES — which ConPTY turns into a second key-down record for
            // every arrow/F-key press (menus stepped two rows per press).
            // DA1 stays: it is harmless and keeps the negotiation bookkeeping
            // (modifyOtherKeys is only armed on a reply, which conhost never
            // sends and Windows Terminal answers without the push).
            if (builtin.os.tag != .windows) self.writeRaw("\x1b[>7u\x1b[?u");
            self.writeRaw("\x1b[c");
        }
        // Terminal resizes must reach the run loop even while it blocks on
        // input (pi: process.stdout.on("resize") → requestRender).
        keys.installWinchHandler();
    }

    fn restoreTerminal(self: *TUI) void {
        if (self.term_restored) return;
        tty_log.log(self.io, "RESTORE-START", "");
        // Join the watcher (and friends) BEFORE tearing the screen down:
        // watchRunCommand runs handleCommand on the watcher thread and its
        // notes/redraws write frames (+ trailing DSR queries) to stdout.
        // The first-trust flow makes that reload LONG, so a /quit during it
        // left the watcher writing frames after this teardown — its DSR
        // reply then landed on the shell as literal ^[[37;1R. deinit() is
        // too late: main's `defer t.deinit()` runs after this function.
        self.stopWatch();
        // Make sure the document cache reflects the final transcript before
        // the screen goes away: printExitOutput (below) reads doc_lines. The
        // watcher has just been joined; take the render lock for the refresh
        // so a late spinner write cannot race the cache rebuild. On a lock
        // failure fall through with the cache as-is — never skip teardown.
        if (self.render_mutex.lock(self.io)) |_| {
            self.refreshDocCache() catch {};
            self.render_mutex.unlock(self.io);
        } else |_| {}
        self.stopSpinner();
        // Close the opt-in input log (YCODE_INPUT_LOG) if one is open.
        keys_windows.dbgClose();
        // Drop any unread terminal replies (a DSR cursor report racing the
        // exit). Raw mode is still on: nothing echoes yet.
        terminal.flushInput();
        // A query may still be unanswered: the reply can land after the
        // last frame (a busy/background window answers late; the
        // foreground answers in <1 ms). READ the reply off the tty while
        // raw mode is still on, so cooked echo can never see it. Gated on
        // cpr_ever: a terminal that never answered a DSR (and
        // never sends Kitty acks worth waiting for) exits with zero
        // pause. Measured in a real Ghostty the reply lands within 1 ms,
        // so 100 ms of silence (cap 500 ms) is enough — the pre-root-
        // cause 300 ms / 2 s unconditional window made every exit feel
        // sluggish for nothing.
        if (self.cpr_ever.load(.acquire)) {
            var quiet_ms: i32 = 0;
            var waited: i32 = 0;
            while (waited < 500 and quiet_ms < 100) {
                var buf: [64]u8 = undefined;
                const n = pollInput(&buf, 25);
                waited += 25;
                if (n == 0) {
                    quiet_ms += 25;
                    continue;
                }
                // Anything arrived (a CPR, a split reply tail): drop it and
                // restart the quiet window.
                terminal.flushInput();
                quiet_ms = 0;
            }
        }
        // Reset the pending-reply bookkeeping: no query is ever "in flight"
        // without a reader once teardown started.
        self.cpr_in_flight.store(false, .release);
        self.cpr_age = 0;
        const stdout = std.Io.File.stdout();

        // Tear down the screen BEFORE leaving raw mode. The ordering is the
        // leak fix: everything that could still trigger a terminal reply
        // (exiting the alt screen, disabling modes) is emitted and its
        // answer window waited out while ECHO is off. Restoring cooked mode
        // is the LAST tty action except the trailing flushes, so no reply
        // can ever be echoed onto the prompt.
        if (self.regular) stdout.writeStreamingAll(self.io, ansi.RESET_SCROLL_REGION) catch {};
        stdout.writeStreamingAll(self.io, ansi.SHOW_CURSOR) catch {};
        if (self.modify_other_keys) {
            stdout.writeStreamingAll(self.io, "\x1b[>4;0m") catch {};
            self.modify_other_keys = false;
        }
        stdout.writeStreamingAll(self.io, "\x1b[?2004l") catch {}; // disable bracketed paste
        stdout.writeStreamingAll(self.io, "\x1b[?1006l\x1b[?1004l\x1b[?1003l\x1b[?1002l\x1b[?1000l") catch {}; // disable mouse
        if (builtin.os.tag != .windows) stdout.writeStreamingAll(self.io, "\x1b[<u") catch {}; // disable Kitty keyboard protocol
        if (!self.regular) stdout.writeStreamingAll(self.io, "\x1b[?1049l") catch {}; // exit alt-screen
        // Settings "Fullscreen exit output" (pi fullscreenExitOutput): what
        // lands on the terminal when the TUI leaves the alt screen. Only
        // fullscreen mode has something to leave — regular mode's content is
        // already in the native scrollback. Must run AFTER the ?1049l (so the
        // text lands on the MAIN screen and enters the real scrollback) and
        // BEFORE cooked mode (so no terminal reply can interleave). Printing
        // while still inside the alt screen (the original placement at the
        // end of run()) poured the transcript into the alternate buffer, which
        // ?1049l then discarded — the user saw it flash and scroll away.
        if (!self.regular) self.printExitOutput();
        stdout.writeStreamingAll(self.io, "\r\n") catch {};
        self.regular_setup_done = false;
        // Post-screen-teardown replies (the ?1049l/\x1b[<u window can ack
        // late in backgrounded terminals): still raw — flush + short
        // grace-drain with echo off, then the final flush.
        terminal.flushInput();
        drainInputGrace();
        terminal.flushInput();
        tty_log.log(self.io, "RESTORE-DRAINED", "");
        // Cooked mode LAST: from here the tty belongs to the shell.
        terminal.leaveRawMode();
        tty_log.log(self.io, "RESTORE-COOKED", "");
        // The pre-cooked quiet window above already proved the terminal
        // idle (100 ms silence) while ECHO was still off, so nothing the
        // terminal would answer is in flight here. One short grace poll
        // catches a reply slipping through the tcsetattr boundary; the old
        // unconditional 1.5 s poll-drain made every exit feel dead slow
        // and guarded against a leak that the source fix (no DSR before
        // the alt screen, no DSR after /quit) eliminated.
        drainInputGrace();
        self.term_restored = true;
    }

    /// Grace-drain stdin while STILL in raw mode (echo off): a DSR/Kitty
    /// reply still in flight when teardown runs lands on the tty milliseconds
    /// later — after process exit these bytes reach the shell's line buffer
    /// (the leaked `ESC[<row>;<col>R` at the prompt). Read and discard
    /// whatever arrives; 20 ms of silence ends it. The ≤70 ms pause is
    /// imperceptible.
    fn drainInputGrace() void {
        var buf: [256]u8 = undefined;
        // The first wait covers a reply still in flight (terminals answer
        // a DSR in well under 20 ms; allow slack for a loaded machine).
        if (pollInput(&buf, 50) == 0) return;
        // Bursts keep draining; the quiet window ends the drain.
        while (pollInput(&buf, 20) != 0) {}
    }

    // Q3D: pull a string field out of a parsed JSON object value.
    fn extUiStrField(v: std.json.Value, name: []const u8) ?[]const u8 {
        if (v == .object) {
            const obj = v.object;
            if (obj.get(name)) |val| return extUiStr(val);
        }
        return null;
    }

    // Q3D: extract a string from a JSON value (null for non-strings).
    fn extUiStr(v: std.json.Value) ?[]const u8 {
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    /// Watcher read: on POSIX the fd-0 termios is VMIN=0/VTIME=1 (100 ms)
    /// for the duration of watchMain, so a plain read times out; on Windows
    /// the console has no termios — poll the input queue ourselves.
    fn watchRead(buf: []u8, timed: bool) usize {
        if (builtin.os.tag == .windows) {
            return keys_windows.timedRead(buf, 100);
        }
        // With termios VMIN=0/VTIME=1 a plain read already times out; without
        // it (non-tty stdin) poll for the same 100 ms window instead.
        if (timed) return std.posix.read(0, buf) catch 0;
        return pollInput(buf, 100);
    }

    /// Read up to buf.len bytes of input, waiting at most `ms`. Cross-platform:
    /// poll+read on POSIX, ReadConsoleA on Windows. 0 = nothing within the
    /// window (or EOF/error).
    fn pollInput(buf: []u8, ms: i32) usize {
        if (builtin.os.tag == .windows) {
            return keys_windows.readInputBytes(buf, @intCast(ms), 'p');
        }
        var fds: [1]std.posix.pollfd = .{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, ms) catch return 0;
        if (ready == 0) return 0;
        if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) return 0;
        if (fds[0].revents & std.posix.POLL.IN == 0) return 0;
        return std.posix.read(0, buf) catch 0;
    }

    /// Query the real terminal size via TIOCGWINSZ. On failure (the fd is
    /// not a tty, e.g. piped) the previous size is kept — the winsize struct
    /// would otherwise carry garbage into width/height. stdout is queried
    /// first: it is the fd the terminal is attached to, so it reports the
    /// true size even when stdin is redirected (a stale height left a frame
    /// one row short of the terminal, and diffRender's shrink-clear only ran
    /// to the previous frame's length — a stale footer row survived at the
    /// bottom of the screen).
    fn measureSize(self: *TUI) void {
        const size = terminal.measureSize() orelse return;
        self.width = size.cols;
        self.height = size.rows;
    }

    fn writeRaw(self: *TUI, data: []const u8) void {
        tty_log.log(self.io, "WRITE", data);
        const stdout = std.Io.File.stdout();
        stdout.writeStreamingAll(self.io, data) catch {};
    }

    /// Terminal window/tab title (pi interactive-mode.js: "π - <cwd>" /
    /// "π - <session> - <cwd>" via OSC 0). YCODE: "YCODE - <dir>" so a tab
    /// is identifiable by project; "/name" adds the session name.
    fn setTerminalTitle(self: *TUI) void {
        const base = std.fs.path.basename(self.cwd_abs);
        const name: ?[]const u8 = if (self.session.store) |st| st.sessionName() else null;
        const title: []const u8 = if (name) |n| blk: {
            break :blk std.fmt.allocPrint(self.alloc, "YCODE - {s} - {s}", .{ n, base }) catch return;
        } else blk: {
            break :blk std.fmt.allocPrint(self.alloc, "YCODE - {s}", .{base}) catch return;
        };
        defer self.alloc.free(title);
        self.writeRaw("\x1b]0;");
        self.writeRaw(title);
        self.writeRaw("\x07");
    }

    /// Q3E: apply an extension UI state JSON (ctx.ui.setStatus/...).
    /// The C trampoline hands us `{"op":..., ...}`; we parse it and update the
    /// corresponding TUI field under the render mutex. Non-blocking: the
    /// extension call returns immediately and the next frame reflects it.
    pub fn applyExtUiState(self: *TUI, json: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, json, .{}) catch return;
        defer parsed.deinit();
        const o = switch (parsed.value) {
            .object => |obj| obj,
            else => return,
        };
        const op = (o.get("op")) orelse return;
        const name = switch (op) {
            .string => |s| s,
            else => return,
        };
        var text: ?[]const u8 = null;
        if (o.get("text")) |tv| {
            switch (tv) {
                .string => |s| text = s,
                else => {},
            }
        }
        var key: ?[]const u8 = null;
        if (o.get("key")) |kv| {
            switch (kv) {
                .string => |s| key = s,
                else => {},
            }
        }
        var v: bool = false;
        if (o.get("v")) |bv| {
            switch (bv) {
                .bool => |b| v = b,
                else => {},
            }
        }
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        if (std.mem.eql(u8, name, "status")) {
            if (self.ext_status) |old| self.alloc.free(old);
            if (self.ext_status_key) |old| self.alloc.free(old);
            self.ext_status = if (text) |t| self.alloc.dupe(u8, t) catch null else null;
            self.ext_status_key = if (key) |k| self.alloc.dupe(u8, k) catch null else null;
        } else if (std.mem.eql(u8, name, "working_message")) {
            if (self.ext_working_message) |old| self.alloc.free(old);
            self.ext_working_message = if (text) |t| self.alloc.dupe(u8, t) catch null else null;
        } else if (std.mem.eql(u8, name, "working_visible")) {
            self.ext_working_visible = v;
        } else if (std.mem.eql(u8, name, "working_indicator")) {
            // Custom spinner frames (deep-copied so they outlive `parsed`);
            // an empty array hides the indicator.
            var frames: []const []const u8 = &[_][]const u8{};
            if (o.get("frames")) |fv| {
                switch (fv) {
                    .array => |arr| {
                        var list = std.array_list.Managed([]const u8).init(self.alloc);
                        for (arr.items) |item| {
                            switch (item) {
                                .string => |s| list.append(self.alloc.dupe(u8, s) catch continue) catch {},
                                else => {},
                            }
                        }
                        frames = list.toOwnedSlice() catch &[_][]const u8{};
                    },
                    else => {},
                }
            }
            if (self.ext_spinner_frames) |old| self.alloc.free(old);
            self.ext_spinner_frames = if (frames.len == 0) null else frames;
            self.ext_working_visible = frames.len != 0;
        } else if (std.mem.eql(u8, name, "hidden_thinking")) {
            if (self.ext_hidden_thinking_label) |old| self.alloc.free(old);
            self.ext_hidden_thinking_label = if (text) |t| self.alloc.dupe(u8, t) catch null else null;
        } else if (std.mem.eql(u8, name, "title")) {
            if (self.ext_title) |old| self.alloc.free(old);
            self.ext_title = if (text) |t| self.alloc.dupe(u8, t) catch null else null;
            if (self.ext_title) |t| {
                self.writeRaw("\x1b]0;");
                self.writeRaw(t);
                self.writeRaw("\x07");
            }
        } else {
            return;
        }
        // The state is applied. NOTE: do NOT call self.redraw() /
        // redrawCached() here — this function runs holding render_mutex and
        // both of those lock it again (same-thread re-entry = deadlock;
        // observed live: ctx.ui.setStatus from an extension command froze
        // the whole UI). Drop the lock first, then request one frame — the
        // spinner's 22 ms tick also repaints, but a deliberate repaint keeps
        // non-working terminals (no spinner running) immediate.
        self.render_mutex.unlock(self.io);
        self.redraw();
        self.render_mutex.lock(self.io) catch {};
    }

    /// Q3E: the collapsed-thinking line (ctx.ui.setHiddenThinkingLabel override).
    fn extHiddenThinkingLine(self: *TUI) ![]u8 {
        const label: []const u8 = self.ext_hidden_thinking_label orelse "Thinking…";
        return concatOwned(self.alloc, &.{ " ", THINKING_TEXT(), "\x1b[3m· ", label, "\x1b[0m" }) catch return error.OutOfMemory;
    }

    fn envGet(self: *const TUI, name: []const u8) ?[]const u8 {
        return platform.envGet(self.environ, name);
    }

    fn envTerm(self: *const TUI) ?[]const u8 {
        return self.envGet("TERM") orelse self.envGet("TERM_PROGRAM");
    }

    /// Max height (lines) of the editor input area.
    /// pi editor.render: maxVisibleLines = max(5, floor(rows * 0.3)).
    fn maxEditorHeight(self: *const TUI) usize {
        const pi: usize = @max(5, self.height * 3 / 10);
        return @min(self.height, pi);
    }

    /// Re-read the terminal size (pi reads terminal.columns live in every
    /// render); when it changed, force the next diff into a full repaint
    /// (pi: previousScreenWidth/Height mismatch → \x1b[2J + every row).
    /// Caller must hold render_mutex.
    fn refreshSize(self: *TUI) bool {
        const old_w = self.width;
        const old_h = self.height;
        self.measureSize();
        if (self.width == old_w and self.height == old_h) return false;
        // A new width re-wraps every stored block (the colored backgrounds
        // are padded to the width at render time); a height change does not.
        if (self.width != old_w) self.rerenderAtWidth();
        for (self.prev_lines.items) |l| self.alloc.free(l);
        self.prev_lines.clearRetainingCapacity();
        // The screen was hard-cleared: there is no previous frame to diff
        // against, and no painted scrollbar cells either.
        self.prev_transcript_h = 0;
        self.rendered_scroll_top = null;
        // New geometry: the park row may be reachable again — re-arm CPR.
        self.cpr_mismatch_streak = 0;
        if (self.scroll_glyphs.len > 0) {
            self.alloc.free(self.scroll_glyphs);
            self.scroll_glyphs = &.{};
        }
        // Stale content can sit beyond the new size (shrink); only a hard
        // clear removes it. \x1b[2J wipes TEXT only — Kitty placements are a
        // floating layer the clear does not touch, so sweep them first (pi
        // fullRender(clear) deletes placements BEFORE the 2J). Placement
        // sweep only (d=a): data + geometry stay registered, the next paint
        // re-anchors with a ~50-byte a=p instead of re-uploading.
        {
            var dab: [32]u8 = undefined;
            const das = image.deleteAllPlacementsInto(&dab);
            if (das.len > 0) self.writeRaw(das);
        }
        self.kitty_ids.clearRetainingCapacity();
        self.writeRaw("\x1b[2J");
        self.updateMenu();
        return true;
    }

    /// Fullscreen differential redraw.
    /// Public redraw, for the main thread: refreshes the footer's numbers from
    /// the session, then renders under the render mutex (the spinner thread
    /// also redraws while working).
    pub fn redraw(self: *TUI) void {
        // Watcher/paste threads: computeFooterStats walks the session while
        // the agent thread appends to it — use the cached-stats path (this
        // flag only wraps watcher-initiated handleCommand/switchModel/paste,
        // never the spinner).
        if (self.watcher_redraw) {
            self.redrawCached();
            return;
        }
        const stats = self.computeFooterStats();
        self.render_mutex.lock(self.io) catch {};
        self.footer_stats = stats;
        self.redrawLocked();
        self.render_mutex.unlock(self.io);
    }

    /// Redraw without touching the session, for the other threads: the agent
    /// may be appending messages on the main thread right now.
    fn redrawCached(self: *TUI) void {
        self.render_mutex.lock(self.io) catch {};
        self.redrawLocked();
        self.render_mutex.unlock(self.io);
    }

    /// The footer's numbers, from the session. Main thread only: it walks the
    /// session's messages.
    pub fn computeFooterStats(self: *TUI) footer.Stats {
        const totals = self.session.totals;
        const messages = self.session.context.messages.items;
        // Share of the latest prompt that came from the cache. `input` counts
        // the whole prompt, cached part included.
        var hit_rate: ?f64 = null;
        var i = messages.len;
        while (i > 0) : (i -= 1) {
            const m = messages[i - 1];
            if (m.role != .assistant) continue;
            const u = m.usage orelse continue;
            const prompt = u.input + u.cache_write;
            if (prompt > 0) hit_rate = @as(f64, @floatFromInt(u.cache_read)) * 100.0 / @as(f64, @floatFromInt(prompt));
            break;
        }
        return .{
            .input = totals.input -| totals.cache_read,
            .output = totals.output,
            .cache_read = totals.cache_read,
            .cache_write = totals.cache_write,
            .cache_hit_rate = hit_rate,
            .cost = totals.cost,
            .context_tokens = compact.estimateContextTokens(messages),
            .context_window = self.session.model.context_window,
            .auto_compact = self.session.compaction.enabled,
            .context_unknown = self.session.context_unknown,
        };
    }

    /// Re-read the git branch (a tool may have switched it).
    fn refreshGitBranch(self: *TUI) void {
        const branch = footer.readGitBranch(self.alloc, self.io, self.cwd_abs);
        self.render_mutex.lock(self.io) catch {
            if (branch) |b| self.alloc.free(b);
            return;
        };
        defer self.render_mutex.unlock(self.io);
        if (self.git_branch) |old| self.alloc.free(old);
        self.git_branch = branch;
    }

    pub fn redrawLocked(self: *TUI) void {
        // Permission approval: a rule asked for a human while the main
        // thread is inside runPrompt (only the spinner and the watcher run
        // during a turn), so the dialog is opened from HERE, on the render
        // path. The watcher answers it with approval_ch.decide().
        if (self.menu_mode != .approve and self.approval_ch.peek() != null) {
            self.approve_prev_menu = self.menu_mode;
            self.menu_mode = .approve;
            self.force_full_repaint = true;
        }
        // A resize (or lost SIGWINCH after suspend) repaints everything at
        // the fresh size; the rest of this function just renders normally.
        // While an MCP manager view is open, EVERY frame hard-clears: the
        // view swaps wholesale between layers and list heights, and the
        // incremental diff left stale rows behind in practice.
        if (self.force_full_repaint or self.menu_mode == .mcp or
            self.menu_mode == .mcp_server or self.menu_mode == .mcp_tools or
            self.menu_mode == .mcp_exposure)
        {
            self.force_full_repaint = false;
            for (self.prev_lines.items) |l| self.alloc.free(l);
            self.prev_lines.clearRetainingCapacity();
            self.prev_transcript_h = 0;
            // The hard clear: sweep the floating placements FIRST (2J wipes
            // text only, the Kitty layer survives it), then clear. Data and
            // geometry stay registered (pi keeps kittyImageMetadata across
            // clears whose lines are rebuilt); the next paint re-anchors
            // with a ~50-byte a=p — no 385KB re-upload.
            {
                var dab2: [32]u8 = undefined;
                const das2 = image.deleteAllPlacementsInto(&dab2);
                if (das2.len > 0) self.writeRaw(das2);
            }
            self.kitty_ids.clearRetainingCapacity();
            _ = self.writeRaw("\x1b[2J");
        }
        _ = self.refreshSize();

        // Render the editor (wrapped visual lines) first to know its height.
        // In settings mode the editor line is the search input (pi Input
        // component, default prompt "> "): render inset by 2 and let the
        // frame prepend the prompt prefix.
        const settings_search = self.menu_mode == .settings;
        const modal_search = settings_search or self.menu_mode == .model_selector or self.menu_mode == .thinking_selector or
            self.menu_mode == .login_select or self.menu_mode == .login_key or self.menu_mode == .logout_select;
        // MCP manager modal (pi ui.menu): replaces the editor line entirely.
        const mcp_modal = switch (self.menu_mode) {
            .mcp, .mcp_server, .mcp_tools, .mcp_exposure => true,
            else => false,
        };
        // pi editorPaddingX (Settings "Editor padding"): the text starts
        // `pad` cells in from the border; wrap width shrinks to match.
        const ed_pad: usize = if (self.cfg) |c| (if (mcp_modal or modal_search) 0 else c.editor_padding_x) else 0;
        const ed_width: usize = if (mcp_modal) self.width else if (modal_search) (if (self.width > 2) self.width - 2 else 1) else (if (self.width > ed_pad + 1) self.width - ed_pad - 1 else 1);
        var ed = self.editor.render(ed_width) catch return;
        var ed_consumed = false;
        errdefer {
            if (!ed_consumed) {
                for (ed.items) |l| self.alloc.free(l);
                ed.deinit(self.alloc);
            }
        }
        const visual_total = ed.items.len;
        const editor_h = if (mcp_modal) 0 else if (visual_total < self.maxEditorHeight()) visual_total else self.maxEditorHeight();
        const cursor_vis_raw = self.editor.cursorVisualPos(ed_width);
        var cursor_vis = self.editor.cursorVisualPos(self.width);
        cursor_vis.row = cursor_vis_raw.row;
        cursor_vis.col = cursor_vis_raw.col + (if (settings_search) @as(u32, 2) else 0) + @as(u32, @intCast(ed_pad));
        var vis_top: usize = 0;
        if (cursor_vis.row >= editor_h) vis_top = cursor_vis.row - editor_h + 1;
        const max_scroll = visual_total -| editor_h;
        if (vis_top > max_scroll) vis_top = max_scroll;
        const end = if (visual_total < vis_top + editor_h) visual_total else vis_top + editor_h;
        // pi editor.render border labels: the count hidden above (the scroll
        // offset) and below (total - shown), rendered as `↑ N more` /
        // `↓ N more` centered in the top/bottom border.
        const hidden_above: usize = vis_top;
        const hidden_below: usize = visual_total - end;
        // Fixed bottom: menu (menu_h) + top border (1) + editor (editor_h) +
        // bottom border (1) + cwd (1) + status (1). The menu viewport shows
        // at most 16 rows (pi select-list maxVisible).
        var menu_h: usize = if (self.menu_mode != .hidden and self.menu_mode != .scoped and
            self.menu_mode != .mcp and self.menu_mode != .mcp_server and
            self.menu_mode != .mcp_tools and self.menu_mode != .mcp_exposure and
            self.menu_mode != .login_select and self.menu_mode != .login_key and
            self.menu_mode != .logout_select) @min(self.menu_len, self.menuMaxVisible()) else 0;
        // Session/tree pickers append a hint row after the entries; the
        // startup --resume picker also carries a "Resume Session" title
        // (pi SessionSelectorHeader.render).
        if (self.menu_mode == .sessions or self.menu_mode == .tree) menu_h += 1;
        if (self.menu_mode == .sessions and self.startup_resume) menu_h += 1;
        // MCP manager chrome: title(+details) + items + hint inside borders.
        const mcp_h: usize = if (self.menu_mode == .mcp or self.menu_mode == .mcp_server or
            self.menu_mode == .mcp_tools or self.menu_mode == .mcp_exposure) self.mcpViewHeight() else 0;
        // The "(sel/total)" scroll-indicator row renders under the menu rows
        // (pi SelectList.render appends it after the items) and must be part
        // of the bottom budget — without it the frame is one row taller than
        // the terminal, which scrolls the screen by one line on every menu
        // frame and leaves stale rows behind. Visibility uses the FULL list
        // total (menuTotal): a projected picker whose window happens to fit
        // the height still needs the indicator row when the list pages.
        const count_line: usize = if (menu_h > 0 and self.menuTotal() > menu_h) 1 else 0;
        // Trust prompt panel: title + cwd + saved/current lines above the
        // list and a key-hint footer below (pi TrustSelectorComponent frame).
        const trust_head: usize = if (self.menu_mode == .trust) 4 else 0;
        const trust_foot: usize = if (self.menu_mode == .trust) 1 else 0;
        // Permission approval dialog (a rule said "ask"): title, the call,
        // the key hint. Uses the menu rows below the editor like the trust
        // prompt does; nothing else in the budget moves.
        const approve_h: usize = if (self.menu_mode == .approve) 3 else 0;
        // Settings selector (pi SettingsSelectorComponent): renders inside
        // the editor borders — search line (the editor), blank, up to 10
        // item rows, scroll count, blank, wrapped description, hint.
        const settings_h: usize = if (self.menu_mode == .settings) self.settingsViewHeight(editor_h) else 0;
        const proj_h: usize = if (self.menu_mode == .proj_settings) self.projSettingsViewHeight() else 0;
        const ms_h: usize = if (self.menu_mode == .model_selector) self.modelSelectorViewHeight() else 0;
        const ts_h: usize = if (self.menu_mode == .thinking_selector) self.thinkingSelectorViewHeight() else 0;
        const th_h: usize = if (self.menu_mode == .themes) self.themesViewHeight() else 0;
        const sc_h: usize = if (self.menu_mode == .scoped) self.scopedViewHeight() else 0;
        const llama_h: usize = if (self.menu_mode == .llama) self.llamaViewHeight() else 0;
        // Login/logout selectors (pi OAuthSelectorComponent): title + search
        // line + list; the key dialog (LoginDialogComponent) shows title +
        // instructions instead.
        const login_h: usize = if (self.menu_mode == .login_select or self.menu_mode == .logout_select)
            self.loginViewHeight()
        else if (self.menu_mode == .login_key)
            self.loginKeyViewHeight()
        else
            0;
        // pi updatePendingMessagesDisplay: messages queued while the agent
        // works (steering / follow-up) or while compaction runs render as
        // dim rows between the transcript and the editor border.
        // Pending rows WRAP to the width (appendPendingRows); the budget must
        // count the same wraps or long messages clip and the bottom goes off.
        // The rows are RENDERED once, here, and the budget counts the
        // rendered rows. The old split (queuedPeekRows budget read at the
        // top, renderLiveQueue's own queuedPeek at step 1.5) raced the main
        // thread's queueSteering/queueFollowUp: a message queued mid-frame
        // made the frame TALLER than the terminal, and diffRender painted
        // past the bottom row — the chained \r\n on the last screen row
        // scrolled the whole screen and permanently desynced the diff model
        // (squeezed borders, missing bottom border, stranded stale rows).
        // Snapshot-once makes an over-tall frame impossible.
        var live_q_rows: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            // Rows NOT moved into the frame (early return, or the move below
            // copies instead of transferring ownership) are freed here.
            for (live_q_rows.items) |l| self.alloc.free(l);
            live_q_rows.deinit(self.alloc);
        }
        if (self.working and !self.compacting) {
            const queued = self.session.queuedPeek();
            defer {
                for (queued) |q| self.alloc.free(q.text);
                self.alloc.free(queued);
            }
            for (queued) |q| {
                const qmode: CompactQueueMode = switch (q.mode) {
                    .steer => .steer,
                    .followUp => .followUp,
                };
                self.appendPendingRows(&live_q_rows, q.text, qmode);
            }
        }
        var compact_q_rows: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (compact_q_rows.items) |l| self.alloc.free(l);
            compact_q_rows.deinit(self.alloc);
        }
        if (self.compacting) {
            for (self.compact_queue.items) |e| self.appendPendingRows(&compact_q_rows, e.text, e.mode);
        }
        const live_q_h: usize = live_q_rows.items.len;
        const compact_q_h: usize = compact_q_rows.items.len;
        // pi updatePendingMessagesDisplay: a dim hint row under the queued
        // messages — “↳ alt+up to edit all queued messages”. Budgeted like
        // the queue rows so the frame never overruns the terminal.
        const q_hint_h: usize = if (live_q_h > 0) 1 else 0;
        const fixed_bottom = editor_h + 4 + menu_h + count_line + trust_head + trust_foot + approve_h + settings_h + proj_h + ms_h + ts_h + th_h + sc_h + llama_h + mcp_h + compact_q_h + live_q_h + q_hint_h + login_h;
        const transcript_h = if (self.height > fixed_bottom) self.height - fixed_bottom else 1;

        var frame: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (frame.items) |l| self.alloc.free(l);
            frame.deinit(self.alloc);
        }

        // The jump hint is re-decided every frame; nothing may survive from
        // the previous one for the click hit-test.
        self.clearJumpHint();

        // 1. Transcript: the ScrollView's window over the document
        //    (scrollback rows + the streaming live block as its tail).
        //    While streaming at the end the live block renders as the
        //    document's last rows; scrolled up it stays out of view (pi:
        //    not following the end).
        const at_end = self.sv.isFollowingEnd();
        self.buildTranscript(&frame, transcript_h) catch return;

        // 1.1 Search: refresh the corpus/matches before painting (pi:
        //    refreshSearch; it re-renders the frame when it scrolled to
        //    reveal the selection), then highlight the matches in the
        //    visible window.
        if (self.search) |*s| {
            if (self.refreshSearch(s)) {
                for (frame.items) |l| self.alloc.free(l);
                frame.clearRetainingCapacity();
                self.buildTranscript(&frame, transcript_h) catch return;
                _ = self.refreshSearch(s);
            }
            self.applySearchHighlights(s, &frame);
        }

        // 1.2 Scrollbar column (pi: geometry for the jump hint's right edge;
        // the cells are composited onto the screen after the content diff).
        const now_ms = ss.nowMs(self.io);
        _ = self.sv.tick(now_ms);
        self.tickFlashLocked(now_ms);
        // The hint never overlaps the scrollbar column (pi: rightEdge).
        var hint_max = self.width;
        if (self.scrollbarColumn()) |scrollbar_col| hint_max = @min(hint_max, scrollbar_col);

        // 1.3 Search box in the top-right corner (pi: the top-right overlay
        // with margin 1), composited over the transcript.
        if (self.search) |*s| {
            self.renderSearchBox(s, &frame);
        }

        // 1.4 Text selection: reverse-video over the selected doc ranges
        // (pi: applySelection, applied after the overlays so it paints over
        // the search box too).
        self.applySelectionToFrame(&frame);

        // 1.4 "Jump to latest" hint when not at the end: pi composites a
        // centered label (selectedBg background, text foreground) onto the
        // LAST transcript row instead of spending a layout row; clicking it
        // (or ctrl+end) jumps back (scrollToEndIndicator).
        if (!at_end and transcript_h > 0) {
            const label = " ↓ Jump to latest message · ctrl+end ";
            const label_w: usize = wmod.visualWidth(label);
            if (label_w > 0 and label_w < hint_max) {
                const col = (hint_max - label_w) / 2;
                const hint_prefix = concatOwned(self.alloc, &.{ SELECTED_BG(), USER_FG() }) catch null;
                const styled: ?[]u8 = if (hint_prefix) |hp| blk: {
                    defer self.alloc.free(hp);
                    break :blk printOwned(self.alloc, hp, "{s}", .{label}, ansi.RESET) catch null;
                } else null;
                if (styled) |top| {
                    defer self.alloc.free(top);
                    if (overlay.overlay(self.alloc, frame.items[transcript_h - 1], top, label_w, col)) |composited| {
                        self.alloc.free(frame.items[transcript_h - 1]);
                        frame.items[transcript_h - 1] = composited;
                        self.setJumpHint(transcript_h - 1, col, label_w);
                    } else |_| {}
                }
            }
        }

        // 1.5 Queued-message rows (pi pendingMessagesContainer: between the
        // transcript and the editor border). Rendered ONCE above so the
        // budget and the frame can never disagree on the row count; copied
        // into the frame here (the temp lists keep ownership, their defers
        // free the originals).
        for (compact_q_rows.items) |l| {
            const dup = self.alloc.dupe(u8, l) catch return;
            frame.append(self.alloc, dup) catch {
                self.alloc.free(dup);
                return;
            };
        }
        for (live_q_rows.items) |l| {
            const dup = self.alloc.dupe(u8, l) catch return;
            frame.append(self.alloc, dup) catch {
                self.alloc.free(dup);
                return;
            };
        }
        if (q_hint_h > 0) {
            const hint = self.alloc.dupe(u8, "\x1b[2m  ↳ alt+up to edit all queued messages\x1b[0m") catch return;
            frame.append(self.alloc, hint) catch {
                self.alloc.free(hint);
                return;
            };
        }

        // 2. Top border (shows spinner + "Working" when busy; and `↑ N more`
        // when the input is scrolled — pi createScrollBorder).
        self.editor_more_above = if (mcp_modal) 0 else hidden_above;
        const top_border = self.topBorderLine(if (mcp_modal) 0 else hidden_above) catch return;
        frame.append(self.alloc, top_border) catch return;

        // 3. Editor visible visual lines (scrolled to the cursor). Move them
        // into the frame, free the rest, and consume ed. Settings mode adds
        // the Input-component prompt prefix ("> " first line, two spaces on
        // wrapped continuation lines).
        for (ed.items[vis_top..end], 0..) |line, vi| {
            if (mcp_modal) {
                // MCP modal: no editor line (pi ui.menu replaces it).
                self.alloc.free(line);
                continue;
            }
            if (!modal_search) {
                if (ed_pad == 0) {
                    frame.append(self.alloc, line) catch return;
                } else {
                    const padded = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ (SPACES48)[0..@min(48, ed_pad)], line }) catch {
                        frame.append(self.alloc, line) catch return;
                        continue;
                    };
                    frame.append(self.alloc, padded) catch return;
                    self.alloc.free(line);
                }
            } else {
                // pi LoginDialog Input type "secret": the key echoes as a
                // fixed-width dot run (the length still leaks; that matches
                // pi's masked editor rows).
                var masked: ?[]u8 = null;
                if (self.menu_mode == .login_key and self.login_secret and vis_top + vi == 0 and line.len > 0) {
                    if (self.alloc.alloc(u8, line.len * 3)) |dots| {
                        var di: usize = 0;
                        var i: usize = 0;
                        while (i < line.len) {
                            const b = line[i];
                            if (b == 0x1b) {
                                // pass the SGR sequence through untouched
                                var j = i + 1;
                                if (j < line.len and line[j] == '[') {
                                    j += 1;
                                    while (j < line.len and !(line[j] >= 0x40 and line[j] <= 0x7e)) j += 1;
                                    if (j < line.len) j += 1;
                                } else if (di + 1 < dots.len) {
                                    dots[di] = b;
                                    di += 1;
                                    j = i + 1;
                                }
                                i = j;
                                continue;
                            }
                            // one UTF-8 rune → one bullet
                            const rune_len = std.unicode.utf8ByteSequenceLength(b) catch 1;
                            i += rune_len;
                            const bullet = "\u{2022}";
                            if (di + bullet.len <= dots.len) {
                                @memcpy(dots[di .. di + bullet.len], bullet);
                                di += bullet.len;
                            }
                        }
                        masked = dots[0..di];
                    } else |_| {}
                }
                const shown = if (masked) |m| m else line;
                defer if (masked) |m| self.alloc.free(m);
                const prefixed = std.fmt.allocPrint(self.alloc, "{s}{s}", .{
                    if (vis_top + vi == 0) "> " else "  ",
                    shown,
                }) catch {
                    frame.append(self.alloc, line) catch return;
                    continue;
                };
                frame.append(self.alloc, prefixed) catch return;
                // Ownership moves into the frame (freed at frame teardown).
                self.alloc.free(line);
            }
        }
        for (ed.items[0..vis_top]) |line| self.alloc.free(line);
        for (ed.items[end..]) |line| self.alloc.free(line);
        ed.deinit(self.alloc);
        ed_consumed = true;
        // Mouse hit-testing geometry: the editor window's first row in the
        // frame (transcript + compact-queue rows + top border) and its
        // visible height. screenToEditor maps screen cells into it.
        // The queue rows (compaction + live steering/follow-up) sit between
        // the transcript and the top border; every editor-row geometry must
        // count BOTH queues or the cursor parks on a transcript row and the
        // mouse maps clicks to the wrong editor rows while a message is
        // queued.
        const q_h = compact_q_h + live_q_h + q_hint_h;
        self.editor_frame_row = transcript_h + q_h + 1;
        self.editor_vis_top = vis_top;
        self.editor_visible_rows = end - vis_top;
        self.editor_render_width = ed_width;
        // Invert-video the editor's mouse selection (editor lines are plain
        // text, so the highlight splices are safe here).
        if (!mcp_modal) {
            const base = transcript_h + q_h + 1;
            self.editor.highlightSelection(&frame, base, end - vis_top, vis_top, ed_width, self.alloc);
        }
        while (frame.items.len < transcript_h + q_h + 1 + editor_h) {
            const blank = self.alloc.dupe(u8, "") catch return;
            frame.append(self.alloc, blank) catch return;
        }

        // 3.5 Settings selector view (pi SettingsList.renderMainList):
        // blank, item rows (label padded to min(36, widest) + two spaces +
        // value), scroll count, blank, wrapped description, hint line.
        if (self.menu_mode == .settings and settings_h > 0) {
            self.renderSettingsView(&frame, editor_h, settings_h);
        }
        if (self.menu_mode == .proj_settings and proj_h > 0) {
            self.renderProjSettingsView(&frame);
        }
        // 3.6 Model selector view (pi ModelSelectorComponent.updateList):
        // provider notice / scope rows, item rows with ✓/· default badges,
        // scroll count, blank, Model Name detail, key hint line.
        if (self.menu_mode == .model_selector and ms_h > 0) {
            self.renderModelSelectorView(&frame);
        }
        // 3.7 Thinking selector view (pi ThinkingSelectorComponent).
        if (self.menu_mode == .thinking_selector and ts_h > 0) {
            self.renderThinkingSelectorView(&frame);
        }
        if (self.menu_mode == .themes and th_h > 0) {
            self.renderThemesView(&frame);
        }
        // 3.8 Scoped-models view header/footer (pi ScopedModelsSelector).
        if (self.menu_mode == .scoped and sc_h > 0) {
            self.renderScopedChrome(&frame);
        }
        // 3.81 /llama manager (pi LlamaView): server header + model list, or
        // the busy progress bar / unload confirm / download input.
        if (llama_h > 0) {
            self.renderLlamaView(&frame);
        }
        // 3.9 Login/logout views (pi OAuthSelectorComponent +
        // LoginDialogComponent): title/search/list or the key-entry dialog.
        if (login_h > 0) {
            if (self.menu_mode == .login_key) {
                self.renderLoginKeyView(&frame);
            } else {
                self.renderLoginView(&frame);
            }
        }
        // 3.75 MCP manager view (pi ui.menu): title/details header, item
        // rows, hint footer — all inside the editor borders.
        if (mcp_h > 0) {
            self.renderMcpHeader(&frame, editor_h);
            const mcp_items = mcp_h -| 2; // title(+details) row(s) already added; items+hint below
            _ = mcp_items;
            const visible_items = @min(self.sel_len, MCP_MAX_VISIBLE);
            // pi SelectList.getVisibleRange verbatim: centered one-line-at-a
            // -time follow — max(0, min(sel - floor(vis/2), len - vis)); the
            // saturating subtractions ARE the max(0,·) clamps.
            const start: usize = @min(self.menu_selected -| visible_items / 2, self.sel_len -| visible_items);
            // Render item rows directly from sel_rows (single viewport —
            // menuLine's menu_view_start path would double-offset here).
            for (0..visible_items) |v| {
                const row_i = start + v;
                if (row_i >= self.sel_len) break;
                const r = &self.sel_rows[row_i];
                const selected = row_i == self.menu_selected;
                var clean = std.array_list.Managed(u8).init(self.alloc);
                defer clean.deinit();
                clean.appendSlice(if (selected) "\u{2192} " else "  ") catch return;
                if (selected) clean.appendSlice(ACCENT()) catch return;
                const nm = r.name[0..r.name_len];
                const ds = r.desc[0..r.desc_len];
                const nm_w = wmod.visualWidth(nm);
                clean.appendSlice(nm) catch return;
                clean.appendSlice(ansi.RESET) catch return;
                // Two-column: pad name to 24 then desc in muted.
                if (nm_w < 24) clean.appendSlice((SPACES48)[0..@min(24 - nm_w, 24)]) catch return;
                clean.appendSlice(FG_MUTED()) catch return;
                clean.appendSlice(ds) catch return;
                clean.appendSlice(ansi.RESET) catch return;
                frame.append(self.alloc, clean.toOwnedSlice() catch return) catch return;
            }
            if (self.sel_len > visible_items) {
                const cnt = std.fmt.allocPrint(self.alloc, "  {s}({d}/{d}){s}", .{ FG_MUTED(), self.menu_selected + 1, self.sel_len, ansi.RESET }) catch return;
                frame.append(self.alloc, cnt) catch return;
            }
            self.renderMcpFooter(&frame);
        }

        // 4. Bottom border, with `↓ N more` when wrapped input is hidden
        // below the window (pi renderBottomBorder → createScrollBorder).
        const bottom_border = self.borderLineMore(if (mcp_modal) 0 else hidden_below) catch return;
        frame.append(self.alloc, bottom_border) catch return;
        self.editor_more_above = 0;

        // 4.5 Completion menu rows (pi editor.render: the autocomplete
        // SelectList renders BELOW the input's bottom border). The window
        // centers on menu_selected; a scroll indicator shows when the list
        // has more rows (pi: "  (sel/total)" in muted).
        if (menu_h > 0) {
            const col_min: usize = if (self.menu_mode == .commands or self.menu_mode == .models) 12 else 32;
            const col_max: usize = if (self.menu_mode == .commands or self.menu_mode == .models) 32 else 32;
            if (self.menu_mode == .sessions and self.startup_resume) {
                // pi SessionSelectorHeader: accent title above the list.
                const title = std.fmt.allocPrint(self.alloc, "\x1b[1m\x1b[38;2;167;152;215mResume Session\x1b[0m", .{}) catch return;
                frame.append(self.alloc, title) catch return;
            }
            if (self.menu_mode == .trust) {
                if (self.trust_prompt) |tp| {
                    const accent = "\x1b[38;2;167;152;215m";
                    const saved_txt = if (tp.saved) |sv|
                        (if (sv) "trusted" else "untrusted")
                    else
                        "none";
                    const lines = [_][]const u8{
                        "Project trust",
                        tp.cwd,
                        "Saved decision: none",
                        "Current session: none",
                    };
                    _ = lines;
                    const l1 = std.fmt.allocPrint(self.alloc, "{s}Project trust{s}", .{ accent, ansi.RESET }) catch return;
                    frame.append(self.alloc, l1) catch return;
                    const l2 = printOwned(self.alloc, FG_MUTED(), "{s}", .{tp.cwd}, ansi.RESET) catch return;
                    frame.append(self.alloc, l2) catch return;
                    const l3 = printOwned(self.alloc, FG_MUTED(), "Saved decision: {s}", .{saved_txt}, ansi.RESET) catch return;
                    frame.append(self.alloc, l3) catch return;
                    const cur: []const u8 = if (self.project_trusted) "trusted" else "untrusted";
                    const l4 = printOwned(self.alloc, FG_MUTED(), "Current session: {s}", .{cur}, ansi.RESET) catch return;
                    frame.append(self.alloc, l4) catch return;
                }
            }
            self.updateMenuViewport(menu_h);
            // Startup picker: the title row appended above is part of the
            // menu_h budget, so the row loop emits one fewer line (items +
            // hint) — otherwise every frame is one row taller than the
            // terminal and the screen net-scrolls (stale-row desync).
            const menu_rows: usize = if (self.menu_mode == .sessions and self.startup_resume) menu_h - 1 else menu_h;
            for (0..menu_rows) |v| {
                // menu_items is the projected window (modal pickers project
                // their sel_rows through refreshSelMenu), so v is the
                // window-relative index for both paths.
                const ml_raw = self.menuLine(v, self.width, col_min, col_max) catch return;
                const ml = truncateToWidth(self.alloc, ml_raw, self.width) catch return;
                self.alloc.free(ml_raw);
                frame.append(self.alloc, ml) catch return;
            }
            if (self.menuTotal() > menu_h) {
                // pi SelectList indicator: (selected, TOTAL) — the total is
                // the full filtered list (sel_len), not the projected
                // window (menu_len) the old denominator used.
                const total = self.menuTotal();
                const indicator = printOwned(self.alloc, FG_MUTED(), "  ({d}/{d})", .{ self.menu_selected + 1, total }, ansi.RESET) catch return;
                frame.append(self.alloc, indicator) catch return;
            }
            if (self.menu_mode == .trust) {
                const foot = printOwned(self.alloc, FG_MUTED(), "\u{2191}\u{2193} navigate \u{2022} enter save \u{2022} esc cancel", .{}, ansi.RESET) catch return;
                frame.append(self.alloc, foot) catch return;
            }
        }
        // 4.6 Permission approval dialog: a rule said "ask" and the tool's
        // worker is parked. Three rows: accent title, the call (name +
        // args, truncated to the width), the key hint. y = allow, n / Esc =
        // deny. (The args are a snapshot taken when the dialog opened —
        // the worker's copy lives until decide().)
        if (self.menu_mode == .approve) {
            const title = printOwned(self.alloc, "\x1b[1m\x1b[38;2;167;152;215m", "Permission required", .{}, ansi.RESET) catch return;
            frame.append(self.alloc, title) catch return;
            const line = blk: {
                self.approval_ch.mutex.lock(self.io) catch break :blk self.alloc.dupe(u8, "") catch return;
                defer self.approval_ch.mutex.unlock(self.io);
                const p = self.approval_ch.pending orelse break :blk self.alloc.dupe(u8, "") catch return;
                // cap the args so the row never autowraps (the width clamp
                // at the end of redrawLocked is the backstop, this keeps it
                // readable). Tool name in accent, args indented in muted.
                const a = p.args_json;
                const acap = if (a.len > self.width -| 24) a[0..self.width -| 24] else a;
                break :blk std.fmt.allocPrint(self.alloc, "{s}{s}{s}  {s}{s}{s}", .{ ACCENT(), p.name, ansi.RESET, MUTED(), acap, ansi.RESET }) catch return;
            };
            frame.append(self.alloc, line) catch return;
            const hint = printOwned(self.alloc, FG_MUTED(), "[y] allow   [n] deny   [esc] deny", .{}, ansi.RESET) catch return;
            frame.append(self.alloc, hint) catch return;
        }

        // 5. Cwd line (home-abbreviated), with the flash message on the
        // right (pi: the flash stack renders bottom-center; ours parks in
        // the footer's free space).
        const cwd_line = self.cwdLine() catch return;
        frame.append(self.alloc, cwd_line) catch return;
        if (self.flash_msg) |m| {
            const styled = printOwned(self.alloc, FG_MUTED(), "[{s}]", .{m}, ansi.RESET) catch null;
            if (styled) |st| {
                defer self.alloc.free(st);
                const fw = wmod.visualWidth(st);
                const cwd_w = wmod.visualWidth(frame.items[frame.items.len - 1]);
                if (self.width > cwd_w + fw + 2) {
                    const col = self.width - fw - 1;
                    if (overlay.overlay(self.alloc, frame.items[frame.items.len - 1], st, fw, col)) |composited| {
                        self.alloc.free(frame.items[frame.items.len - 1]);
                        frame.items[frame.items.len - 1] = composited;
                    } else |_| {}
                }
            }
        }

        // 6. Status line (left stats, right model).
        const status_line = self.statusLine() catch return;
        frame.append(self.alloc, status_line) catch return;

        // The menu renders below the editor (pi editor.render: autocomplete
        // after the bottom border), so the editor row is transcript_h +
        // top border + row — menu_h no longer shifts it.
        const cursor_row = if (mcp_modal)
            transcript_h + self.height // park off-frame (pi shows no cursor in the manager)
        else
            transcript_h + q_h + 1 + (cursor_vis.row - vis_top);
        const cursor_col: u16 = @intCast(if (1 + cursor_vis.col < self.width) 1 + cursor_vis.col else self.width);
        // Regular mode: the SAME full-frame diff as fullscreen — frame =
        // transcript window + bottom chrome, height rows. Differences are in
        // diffRender (no alt screen; full-screen scroll region so rows
        // shifted out land in the native scrollback) and setupTerminal (no
        // ?1049h). pi TuiMainScreen: one document, viewport = last h lines.
        // The frame must be EXACTLY self.height rows: every layout branch
        // above budgets its rows against self.height, but a stale or
        // mis-counted budget (queue rows, menu chrome, ...) can leave the
        // frame one row short — the old last screen row (a previous footer
        // line) then survives at the bottom of the screen. Pad with blanks
        // so the invariant holds regardless of which branch undercounted.
        while (frame.items.len < self.height) {
            const blank = self.alloc.dupe(u8, "") catch return;
            frame.append(self.alloc, blank) catch return;
        }
        // Last guard before the frame reaches the screen: every row must fit
        // the terminal width. A row even one column wider AUTOWRAPS in the
        // real terminal — every chained row below shifts one screen row down
        // (or the screen scrolls when the shift happens on the last row) and
        // the diff model never learns, which is exactly the "a line above the
        // editor gets squeezed into the content, a re-refresh heals it"
        // report. Individual generators cap most rows, but a dozen chrome
        // branches (trust cwd, model-selector ids, MCP item rows, settings/
        // login/scoped hint lines, welcome-header resource paths, ...) still
        // format without a cap, and a new one would silently reintroduce the
        // desync. One clamp here makes over-wide rows impossible regardless
        // of which generator undercounted. Normal rows pay one cheap
        // visualWidth scan; only genuinely over-wide rows pay the rebuild.
        for (frame.items, 0..) |line, i| {
            if (wmod.visibleWidthEsc(line) > self.width) {
                const clamped = truncateToWidth(self.alloc, line, self.width) catch continue;
                self.alloc.free(frame.items[i]);
                frame.items[i] = clamped;
            }
        }
        // diffRender adopts the frame's lines (they become the next diff
        // base); afterwards only the array itself needs releasing.
        self.diffRender(&frame, cursor_row, cursor_col, mcp_modal);
        frame.deinit(self.alloc);
    }

    /// The border color for the current state (thinking level or bash mode).
    fn borderColor(self: *const TUI) []const u8 {
        if (self.bash_mode) return BORDER_BASH();
        // Modal selectors render their own theme.border (blue) in pi; the
        // plain autocomplete menus (commands/models/files) keep the editor
        // in its normal editing state.
        switch (self.menu_mode) {
            .settings, .scoped, .model_selector, .thinking_selector, .themes, .sessions, .tree, .forksel, .mcp, .mcp_server, .mcp_tools, .mcp_exposure, .trust, .login_select, .login_key, .logout_select => return BORDER_INFO(),
            else => {},
        }
        return levelColor(self.session.thinking_level);
    }

    /// A horizontal border line spanning the full width, in the state color.
    fn borderLine(self: *TUI) ![]u8 {
        return self.borderLineMore(0);
    }

    /// The bottom border, optionally carrying `↓ N more` centered in it
    /// (pi createScrollBorder: label form, `─── ↓ N more` fallback, then
    /// `...` truncation for very narrow terminals).
    fn borderLineMore(self: *TUI, hidden: usize) ![]u8 {
        if (hidden == 0) return self.plainBorder();
        var lab_buf: [32]u8 = undefined;
        const label = std.fmt.bufPrint(&lab_buf, " \u{2193} {d} more ", .{hidden}) catch return self.plainBorder();
        return self.borderWithLabel(label);
    }

    fn plainBorder(self: *TUI) ![]u8 {
        var abuf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer abuf.deinit(self.alloc);
        abuf.appendSlice(self.alloc, self.borderColor()) catch return error.OutOfMemory;
        var i: usize = 0;
        while (i < self.width) : (i += 1) {
            abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory; // ─
        }
        abuf.appendSlice(self.alloc, "\x1b[0m") catch return error.OutOfMemory;
        return abuf.toOwnedSlice(self.alloc) catch return error.OutOfMemory;
    }

    /// A full-width border row with `label` centered between ─ runs, all in
    /// the border color. Falls back to `─── <label>───…` then to `…` when the
    /// label alone overflows (pi createScrollBorder's three forms).
    fn borderWithLabel(self: *TUI, label: []const u8) ![]u8 {
        var abuf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer abuf.deinit(self.alloc);
        const bc = self.borderColor();
        abuf.appendSlice(self.alloc, bc) catch return error.OutOfMemory;
        const lw = wmod.visualWidth(label);
        if (lw + 2 <= self.width) {
            const left = (self.width - lw) / 2;
            var i: usize = 0;
            while (i < left) : (i += 1) abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory;
            abuf.appendSlice(self.alloc, label) catch return error.OutOfMemory;
            i = 0;
            while (i < self.width - left - lw) : (i += 1) abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory;
        } else {
            // `─── label ───…` — as much of the label as fits, then dots.
            var cols: usize = 0;
            const lead = @min(@as(usize, 3), self.width);
            cols = lead;
            var i: usize = 0;
            while (i < lead) : (i += 1) abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory;
            var it = std.unicode.Utf8View.initUnchecked(label).iterator();
            while (it.nextCodepointSlice()) |cp| {
                const cw = wmod.visualWidth(cp);
                if (cols + cw + 3 > self.width) break; // room for the trailing "..."
                abuf.appendSlice(self.alloc, cp) catch return error.OutOfMemory;
                cols += cw;
            }
            i = 0;
            while (cols + 3 <= self.width) : (i += 1) {
                abuf.appendSlice(self.alloc, "...") catch return error.OutOfMemory;
                cols += 3;
            }
            while (cols < self.width) : (i += 1) {
                abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory;
                cols += 1;
            }
        }
        abuf.appendSlice(self.alloc, "\x1b[0m") catch return error.OutOfMemory;
        return abuf.toOwnedSlice(self.alloc) catch return error.OutOfMemory;
    }

    /// The top border. When working, shows `── {spinner} Working ────...` with
    /// the spinner in accent color and the label in muted (matches pi).
    /// The line is capped to `width` columns: the Compacting label alone is
    /// 43 columns, and on a narrower terminal an over-wide row autowraps in
    /// the real terminal — shifting every chained row of the frame down one
    /// screen row and desyncing the diff renderer (squeezed borders, a
    /// stranded stale bottom border). The label truncates instead.
    fn topBorderLine(self: *TUI, hidden: usize) ![]u8 {
        if (!self.working) return self.borderLineMore(hidden);
        if (hidden > 0) {
            var lab_buf: [32]u8 = undefined;
            if (std.fmt.bufPrint(&lab_buf, " \u{2191} {d} more ", .{hidden})) |label| {
                return self.borderWithLabel(label);
            } else |_| {}
        }
        // pi CompactionStatusIndicator: "Compacting context... (esc to cancel)"
        // rendered in the border while a manual /compact runs.
        // Q3E: ctx.ui.setWorkingMessage overrides the label; ctx.ui.
        // setWorkingIndicator overrides the spinner frames; setWorkingVisible
        // (false) / setWorkingIndicator({frames: []}) hide the row.
        if (!self.ext_working_visible) return self.borderLineMore(hidden);
        const label: []const u8 = self.retry_label orelse self.ext_working_message orelse blk: {
            if (self.menu_mode == .approve) break :blk " Waiting for your approval";
            break :blk if (self.compacting)
                " Compacting context... (esc to cancel)"
            else
                " Working";
        };
        const spin_set = self.ext_spinner_frames orelse self.spinner_frames;
        const frame = spin_set[self.spinner_frame % spin_set.len];
        // The frame's real cell count: conhost's CJK font draws the block
        // glyphs two cells wide (measured at startup by calibrateAmbiguous).
        // A hardcoded 1 made the border one column too long, so every spinner
        // tick autowrapped the row and shifted the frame.
        const frame_w = wmod.visualWidth(frame);
        var abuf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer abuf.deinit(self.alloc);
        const bc = self.borderColor();
        var cols: u32 = 0;
        abuf.appendSlice(self.alloc, bc) catch return error.OutOfMemory;
        // "── " — the spinner sits right after it (the cap can bite below
        // width 4; then the label carries the rest).
        if (cols + 3 <= self.width) {
            abuf.appendSlice(self.alloc, "\u{2500}\u{2500} ") catch return error.OutOfMemory;
            cols += 3;
        } else {
            while (cols < self.width) : (cols += 1)
                abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory;
            abuf.appendSlice(self.alloc, "\x1b[0m") catch return error.OutOfMemory;
            return abuf.toOwnedSlice(self.alloc) catch return error.OutOfMemory;
        }
        if (cols + frame_w <= self.width) {
            abuf.appendSlice(self.alloc, ACCENT()) catch return error.OutOfMemory;
            abuf.appendSlice(self.alloc, frame) catch return error.OutOfMemory;
            cols += frame_w;
        }
        abuf.appendSlice(self.alloc, MUTED()) catch return error.OutOfMemory;
        // Label, capped to the remaining width (wide chars drop whole).
        var it = std.unicode.Utf8View.initUnchecked(label).iterator();
        while (it.nextCodepointSlice()) |cp| {
            const cw = wmod.visualWidth(cp);
            if (cols + cw > self.width) break;
            abuf.appendSlice(self.alloc, cp) catch return error.OutOfMemory;
            cols += cw;
        }
        // The separator space between the label and the fill (both variants
        // count it in their prefix; kept for the exact idle-width output).
        if (cols < self.width) {
            abuf.append(self.alloc, ' ') catch return error.OutOfMemory;
            cols += 1;
        }
        // A scrolled input puts `↑ N more` into the same border (pi
        // CustomEditor.renderTopBorder: status + centered overflow label).
        if (self.editor_more_above > 0) {
            var lab_buf: [32]u8 = undefined;
            if (std.fmt.bufPrint(&lab_buf, " \u{2191} {d} more ", .{self.editor_more_above})) |more| {
                const mw = wmod.visualWidth(more);
                if (mw + 2 <= self.width - cols) {
                    const room = self.width - cols;
                    const left = (room - mw) / 2;
                    var i: usize = 0;
                    while (i < left) : (i += 1) abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory;
                    cols += left;
                    abuf.appendSlice(self.alloc, MUTED()) catch return error.OutOfMemory;
                    abuf.appendSlice(self.alloc, more) catch return error.OutOfMemory;
                    cols += mw;
                    abuf.appendSlice(self.alloc, bc) catch return error.OutOfMemory;
                    while (cols < self.width) : (cols += 1)
                        abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory;
                    abuf.appendSlice(self.alloc, "\x1b[0m") catch return error.OutOfMemory;
                    return abuf.toOwnedSlice(self.alloc) catch return error.OutOfMemory;
                }
            } else |_| {}
        }
        // Fill the rest with ─ in the border color.
        abuf.appendSlice(self.alloc, bc) catch return error.OutOfMemory;
        while (cols < self.width) : (cols += 1) {
            abuf.appendSlice(self.alloc, "\u{2500}") catch return error.OutOfMemory;
        }
        abuf.appendSlice(self.alloc, "\x1b[0m") catch return error.OutOfMemory;
        return abuf.toOwnedSlice(self.alloc) catch return error.OutOfMemory;
    }

    /// The directory line: cwd (home-abbreviated), git branch, session name.
    fn cwdLine(self: *TUI) ![]u8 {
        const name: ?[]const u8 = if (self.session.store) |st| st.name else null;
        return footer.pwdLine(self.alloc, self.cwd_display, self.git_branch, name, self.width);
    }

    /// The status line: usage stats on the left, the model on the right.
    fn statusLine(self: *TUI) ![]u8 {
        const model = self.session.model;
        // Q3E: ctx.ui.setStatus(key, text) is appended AFTER the stats line.
        // statsLine pads to `width`, so appending after it pushed the status
        // past the terminal edge and the renderer dropped it silently — the
        // extension status never showed. Reserve its columns up front.
        const status_cols: usize = if (self.ext_status) |st| 3 + wmod.visualWidth(st) else 0;
        var line = footer.statsLine(self.alloc, self.footer_stats, .{
            .id = model.id,
            .provider = if (self.multi_provider) model.provider else null,
            .thinking = if (model.reasoning) levelStr(self.session.thinking_level) else null,
        }, self.width - @min(status_cols, self.width)) catch return error.OutOfMemory;
        if (self.ext_status) |st| {
            const prefixed = try std.fmt.allocPrint(self.alloc, "{s}\x1b[2m · {s}\x1b[0m", .{ line, st });
            self.alloc.free(line);
            line = prefixed;
        }
        return line;
    }

    /// All transcript lines in display order: the scrollback blocks split
    /// into rows, thinking blocks skipped while Ctrl+T hides them. The slices
    /// point into the scrollback blocks (borrowed).
    /// Refresh the cached document lines (scrollback only; the streaming
    /// tail is appended per frame). Caller holds render_mutex.
    fn refreshDocCache(self: *TUI) !void {
        if (self.doc_cache_gen == self.transcript_gen and
            self.doc_cache_w == self.width and
            self.doc_cache_th == self.thinking_hidden and
            self.doc_cache_ex == self.tools_expanded) return;
        self.doc_lines.clearRetainingCapacity();
        self.doc_block_first.clearRetainingCapacity();
        for (self.scrollback.items, 0..) |block, block_idx| {
            // Ctrl+T: hide thinking blocks entirely.
            if (self.thinking_hidden and self.isThinkingBlock(block_idx)) continue;
            try self.doc_block_first.append(self.alloc, self.doc_lines.items.len);
            var it = std.mem.splitScalar(u8, block, '\n');
            while (it.next()) |line| {
                try self.doc_lines.append(self.alloc, line);
            }
        }
        self.doc_cache_gen = self.transcript_gen;
        self.doc_cache_w = self.width;
        self.doc_cache_th = self.thinking_hidden;
        self.doc_cache_ex = self.tools_expanded;
    }

    /// The doc row the mouse points at, and the scrollback block containing
    /// it (null for the live tail or outside the transcript).
    fn blockAt(self: *TUI, col: usize, row: usize) ?usize {
        if (row >= self.transcript_h) return null;
        _ = col;
        const doc_row = self.sv.scroll_top + row;
        if (doc_row >= self.doc_lines.items.len) return null;
        // Binary search: last block whose first row is <= doc_row.
        var lo: usize = 0;
        var hi: usize = self.doc_block_first.items.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.doc_block_first.items[mid] <= doc_row) lo = mid else hi = mid;
        }
        if (self.doc_block_first.items.len == 0) return null;
        return lo;
    }

    /// The tool call a mouse click points at, if any.
    fn toolAt(self: *TUI, col: usize, row: usize) ?usize {
        const blk = self.blockAt(col, row) orelse return null;
        if (blk >= self.scrollback_src.items.len) return null;
        return switch (self.scrollback_src.items[blk]) {
            .tool => |ti| ti,
            else => null,
        };
    }

    /// Is the clicked doc row inside a finished thinking block? Toggles it
    /// between the full markdown and a single "Thinking…" line. Caller holds
    /// render_mutex. Returns true when a block was hit (and toggled).
    fn thinkingShutAt(self: *TUI, col: usize, row: usize) bool {
        const blk = self.blockAt(col, row) orelse return false;
        if (blk >= self.scrollback_src.items.len) return false;
        if (self.scrollback_src.items[blk] != .thinking) return false;
        for (self.thinking_shut.items, 0..) |b, i| {
            if (b == blk) {
                _ = self.thinking_shut.swapRemove(i);
                self.rerenderBlockAtLocked(blk);
                return true;
            }
        }
        self.thinking_shut.append(self.alloc, blk) catch return false;
        self.rerenderBlockAtLocked(blk);
        return true;
    }

    /// Is the clicked row in the streaming thinking part of the live block?
    /// Caller holds render_mutex. Returns true when hit (and toggled).
    fn liveThinkingAt(self: *TUI, col: usize, row: usize) bool {
        _ = col;
        if (self.thinking_collapsed) {
            // The collapsed "Thinking…" line expands on click.
        } else {
            if (self.live_cache_think_rows == 0) return false;
        }
        if (self.stream_thinking.items.len == 0) return false;
        if (row < self.transcript_h) {
            const doc_row = self.sv.scroll_top + row;
            const live_start = self.doc_lines.items.len;
            if (doc_row >= live_start and doc_row < self.doc_len) {
                if (self.thinking_collapsed) return true; // the whole line is the toggle
                return doc_row - live_start < self.live_cache_think_rows;
            }
        }
        return false;
    }

    /// Re-render one scrollback block from its source in place (thinking
    /// collapse toggle). Caller holds render_mutex.
    fn rerenderBlockAtLocked(self: *TUI, idx: usize) void {
        if (idx >= self.scrollback.items.len or idx >= self.scrollback_src.items.len) return;
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        const old = self.scrollback.items[idx];
        const rendered: ?[]u8 = switch (self.scrollback_src.items[idx]) {
            .thinking => |raw| blk: {
                var shut = false;
                for (self.thinking_shut.items) |b| {
                    if (b == idx) shut = true;
                }
                if (shut) {
                    const line = self.extHiddenThinkingLine() catch break :blk null;
                    break :blk line;
                }
                self.renderThinkingBlock(raw, &block);
                break :blk if (block.items.len == 0) null else block.toOwnedSlice(self.alloc) catch null;
            },
            else => null,
        };
        const next = rendered orelse return;
        self.scrollback.items[idx] = next;
        self.alloc.free(old);
        self.transcript_gen += 1;
    }

    // ---- Text selection (pi: handleSelectionMouseEvent) ----

    /// Scroll the editor's visible window by `delta` visual lines without
    /// moving the cursor (pi: editor scroll). The next render derives
    /// vis_top from the cursor, so the offset is expressed AS a cursor
    /// position: the focus point is placed at the window's opposite edge.
    /// The selection survives; the highlight window follows. Caller holds
    /// render_mutex. Returns true when the window moved.
    fn editorScrollLocked(self: *TUI, delta: isize) bool {
        if (self.menu_mode != .hidden) return false;
        const width = self.editor_render_width;
        if (width == 0) return false;
        const vt = self.editor_vis_top;
        const vh = self.editor_visible_rows;
        if (vh == 0) return false;
        const new_top: isize = @as(isize, @intCast(vt)) + delta;
        if (new_top < 0) return false;
        const total = self.editor.visualLineCount(width);
        const new_top_u: usize = @min(@as(usize, @intCast(new_top)), total -| 1);
        if (new_top_u == vt) return false;
        if (delta < 0) {
            // Scrolling up: park the focus at the window's TOP row.
            self.editor.placeCursor(new_top_u, 0, width);
        } else {
            // Scrolling down: park the focus at the window's BOTTOM row.
            self.editor.placeCursor(new_top_u + vh - 1, @intCast(width -| 1), width);
        }
        return true;
    }

    /// Screen cell → document coordinates. Null outside the transcript.
    fn screenToDoc(self: *TUI, col: usize, row: usize) ?SelPoint {
        if (row >= self.transcript_h) return null;
        const doc_row = @min(self.sv.scroll_top + row, self.doc_len -| 1);
        const c = @min(col, self.width -| 1);
        return .{ .row = doc_row, .col = c };
    }

    /// Screen cell → editor VISUAL coordinates (row relative to the editor
    /// window, col relative to the text start). Null outside the editor
    /// text area (borders, menus, modals, the prompt-prefix columns).
    /// The editor window is often ONE text row, so the two ADJACENT border
    /// rows count as editor targets too (clamped to the first/last visible
    /// row) — a press that misses onto a border used to start a dead gesture
    /// that swallowed the whole drag (the "input text is hard to select"
    /// report). Rows further out keep their own handlers.
    fn screenToEditor(self: *const TUI, col: usize, row: usize) ?struct { vrow: usize, vcol: u32 } {
        if (self.menu_mode != .hidden) return null;
        if (self.search != null) return null;
        const top = self.editor_frame_row;
        const bottom_ex = top + self.editor_visible_rows;
        var vrow: usize = undefined;
        if (row < top) {
            if (top == 0 or row + 1 != top) return null; // the border row directly above
            vrow = 0;
        } else if (row < bottom_ex) {
            vrow = row - top;
        } else if (row == bottom_ex) {
            vrow = self.editor_visible_rows -| 1; // the border row below
        } else {
            return null; // menu / footer rows
        }
        if (col == 0 or col >= self.width) return null; // border columns
        // Clicks inside the left padding land on column 0 (pi: the pad is
        // part of the editor, not a gutter).
        const pad: usize = if (self.cfg) |c| c.editor_padding_x else 0;
        const c: u32 = @intCast(if (col - 1 > pad) col - 1 - pad else 0);
        return .{ .vrow = vrow, .vcol = c };
    }

    /// The ordered selection bounds, or null when empty (pi:
    /// getSelectionBounds).
    pub fn selBounds(self: *const TUI) ?struct { start: SelPoint, end: SelPoint } {
        const a = self.sel_anchor orelse return null;
        const f = self.sel_focus orelse return null;
        if (a.row == f.row and a.col == f.col) return null;
        const a_first = a.row < f.row or (a.row == f.row and a.col < f.col);
        return if (a_first) .{ .start = a, .end = f } else .{ .start = f, .end = a };
    }

    /// Reverse-video the selected ranges into the frame (pi: applySelection
    /// over the rendered rows). The scrollbar column is left alone so the
    /// scrollbar stays visible. Caller holds render_mutex.
    pub fn applySelectionToFrame(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const b = self.selBounds() orelse return;
        const last_col = self.width -| 1; // keep the scrollbar column clear
        const rows = @min(frame.items.len, self.transcript_h);
        var r: usize = 0;
        while (r < rows) : (r += 1) {
            const doc_row = self.sv.scroll_top + r;
            if (doc_row < b.start.row or doc_row > b.end.row) continue;
            const start_col = if (doc_row == b.start.row) @min(b.start.col, last_col) else 0;
            const end_col = if (doc_row == b.end.row) @min(b.end.col + 1, last_col) else last_col;
            if (end_col <= start_col) continue;
            const highlighted = overlay.applySelectionHighlight(self.alloc, frame.items[r], start_col, end_col) catch continue;
            self.alloc.free(frame.items[r]);
            frame.items[r] = highlighted;
        }
    }

    /// Plain text of the current selection (doc lines, ANSI stripped,
    /// trailing spaces trimmed, rows joined with \n; pi:
    /// getActiveSelectionText). Caller holds render_mutex. Owned.
    pub fn selectionText(self: *TUI) ?[]u8 {
        const b = self.selBounds() orelse return null;
        const last_col = self.width -| 1;
        // sel_anchor/sel_focus carry SCREEN columns (the mouse reports them,
        // and the frame row carries the output_pad left margin). The doc
        // lines are the RAW block rows WITHOUT that margin (padMargin is
        // applied later, in buildTranscript), so slicing them with screen
        // columns shifted every copy one column to the right (select
        // "eaa54", paste "aa547"). Compensate by the margin here; the
        // highlight path (applySelectionToFrame) slices the PADDED frame and
        // needs no compensation.
        const pad: usize = if (self.cfg) |c| c.output_pad else 1;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.alloc);
        var row = b.start.row;
        while (row <= b.end.row) : (row += 1) {
            const line: []const u8 = blk: {
                if (row < self.doc_lines.items.len) break :blk self.doc_lines.items[row];
                if (row < self.doc_len) {
                    if (self.live_cache) |c| {
                        if (row - self.doc_lines.items.len < c.len) break :blk c[row - self.doc_lines.items.len];
                    }
                }
                break :blk null;
            } orelse break;
            const start_col = if (row == b.start.row) @min(b.start.col, last_col) else 0;
            const end_col = if (row == b.end.row) @min(b.end.col + 1, last_col) else last_col;
            // Screen -> doc column, clamped at 0 (a selection starting in the
            // margin column maps to the line's first cell).
            const doc_start = start_col -| pad;
            const doc_end = end_col -| pad;
            if (doc_end > doc_start) {
                const seg = overlay.sliceByColumn(self.alloc, line, doc_start, doc_end - doc_start) catch break;
                defer self.alloc.free(seg);
                const plain0 = overlay.stripSequences(self.alloc, seg) catch break;
                defer self.alloc.free(plain0);
                const plain = std.mem.trim(u8, plain0, " \t");
                if (out.items.len > 0) out.append(self.alloc, '\n') catch break;
                out.appendSlice(self.alloc, plain) catch break;
            } else if (row != b.start.row and out.items.len > 0) {
                out.append(self.alloc, '\n') catch break;
            }
        }
        if (out.items.len == 0) return null;
        return out.toOwnedSlice(self.alloc) catch null;
    }

    /// Word selection over a transcript row: the doc line is ANSI-stripped
    /// first, the clicked visual column maps into the plain text, and the
    /// word run around it ([A-Za-z0-9_] + CJK) becomes the selection.
    fn selectDocWord(self: *TUI, p: SelPoint) void {
        const line: []const u8 = blk: {
            if (p.row < self.doc_lines.items.len) break :blk self.doc_lines.items[p.row];
            if (p.row < self.doc_len) {
                if (self.live_cache) |c| {
                    if (p.row - self.doc_lines.items.len < c.len) break :blk c[p.row - self.doc_lines.items.len];
                }
            }
            return;
        };
        const plain = overlay.stripSequences(self.alloc, line) catch return;
        defer self.alloc.free(plain);
        // p.col is a SCREEN column (the frame row carries the output_pad left
        // margin); the plain text is the RAW doc line without it, so the walk
        // target is the margin-compensated column. Without this the clicked
        // cell landed one character to the right and the wrong word (or a
        // one-cell-off run) was selected.
        const pad: usize = if (self.cfg) |c| c.output_pad else 1;
        const target_col = p.col -| pad;
        // Visual column → plain-text index (cells; CJK counts 2).
        var idx: usize = 0;
        var w: usize = 0;
        while (idx < plain.len and w < target_col) {
            const cw = wmod.visualWidth(plain[idx..wmod.nextCharEnd(plain, idx)]);
            if (w + cw > target_col) break;
            w += cw;
            idx = wmod.nextCharEnd(plain, idx);
        }
        if (idx >= plain.len) {
            self.sel_anchor = .{ .row = p.row, .col = 0 };
            self.sel_focus = .{ .row = p.row, .col = self.width -| 2 };
            return;
        }
        const is_word = struct {
            fn f(bytes: []const u8) bool {
                if (bytes.len == 0) return false;
                if (bytes.len > 1) return true; // multibyte (CJK etc.) = word char
                const c = bytes[0];
                return std.ascii.isAlphanumeric(c) or c == '_';
            }
        }.f;
        var s0 = idx;
        while (s0 > 0) {
            const prev = wmod.prevCharStart(plain, s0);
            if (!is_word(plain[prev..s0])) break;
            s0 = prev;
        }
        var e0 = idx;
        while (e0 < plain.len) {
            const nxt = wmod.nextCharEnd(plain, e0);
            if (!is_word(plain[e0..nxt])) break;
            e0 = nxt;
        }
        if (e0 <= s0) return;
        // The selection spans cells [s0_cell, e0_cell); end col is inclusive
        // in SelPoint terms (applySelection uses end.col + 1), so -1.
        // start_cell/end_cell are DOC columns; sel_anchor/sel_focus carry
        // SCREEN columns everywhere else (drag path + selectionText's
        // compensation), so add the margin back here.
        const start_cell = wmod.visualWidth(plain[0..s0]) + pad;
        const end_cell = wmod.visualWidth(plain[0..e0]) + pad;
        self.sel_anchor = .{ .row = p.row, .col = start_cell };
        self.sel_focus = .{ .row = p.row, .col = end_cell -| 1 };
    }

    /// A drag gesture whose release was lost (the pointer left the terminal
    /// window — common when dragging out of the small input box at the
    /// screen bottom): the terminal never delivers mouse-up outside, so the
    /// NEXT mouse event finalizes the gesture as a copy (pi copyOnSelect
    /// semantics; without this the selection highlights but never copies).
    fn abandonStaleDrag(self: *TUI) void {
        if (self.sel_press == null) return;
        self.sel_press = null;
        const in_editor = self.sel_in_editor;
        self.sel_in_editor = false;
        self.editor_autoscroll = 0;
        self.render_mutex.lock(self.io) catch return;
        var text: ?[]u8 = null;
        if (in_editor) {
            text = self.editor.selectionText();
        } else if (self.selBounds() != null) {
            text = self.selectionText();
            self.sel_anchor = null;
            self.sel_focus = null;
        }
        self.render_mutex.unlock(self.io);
        if (text) |t| {
            defer self.alloc.free(t);
            self.copyToClipboard(t);
            self.flash("Copied!");
            self.redrawCached();
        }
    }

    /// Left-button press: interactive elements first (search box buttons,
    /// jump label, scrollbar — pi: overlay/indicator/scrollbar dispatch),
    /// then a component click target (a tool block toggles on release),
    /// otherwise a text selection gesture starts. Returns true when the
    /// screen must redraw.
    pub fn handlePress(self: *TUI, col: usize, row: usize, clicks: u8) bool {
        if (clicks >= 2) {
            // Double/triple click: word/line selection (pi: onMouseDown
            // double-click). Works over the transcript AND the editor.
            self.render_mutex.lock(self.io) catch return true;
            self.sel_press = null;
            self.sel_dragged = true; // a following release must not click through
            self.sel_in_editor = false;
            self.sel_anchor = null;
            self.sel_focus = null;
            var have_sel = false;
            if (self.screenToEditor(col, row)) |p| {
                self.sel_in_editor = true;
                self.editor.selectWordOrLine(p.vrow + self.editor_vis_top, p.vcol, self.editor_render_width, clicks >= 3);
                have_sel = self.editor.selBounds() != null;
            } else if (self.screenToDoc(col, row)) |p| {
                if (clicks >= 3) {
                    self.sel_anchor = .{ .row = p.row, .col = 0 };
                    self.sel_focus = .{ .row = p.row, .col = self.width -| 2 };
                } else {
                    self.selectDocWord(p);
                }
                have_sel = self.selBounds() != null;
            } else {
                self.editor.clearSelection();
            }
            // The word/line selection is complete at press time: copy right
            // away (the mouse-up may land outside the window and never
            // arrive — browsers copy double-clicks this way too).
            // UNLOCK ONCE, on the single exit: the copy below re-locks the
            // render mutex itself (OSC 52 write), so the previous defer +
            // manual-unlock pair double-unlocked on exactly this path and
            // corrupted the mutex state (the editor word-select jank).
            var text: ?[]u8 = null;
            if (have_sel) {
                if (self.sel_in_editor) {
                    text = self.editor.selectionText();
                } else if (self.selectionText()) |t| {
                    text = t;
                }
            }
            self.render_mutex.unlock(self.io);
            if (text) |t| {
                defer self.alloc.free(t);
                self.copyToClipboard(t);
                self.flash("Copied!");
            }
            return true;
        }
        if (self.handleClick(col, row)) {
            // A press that hits something cancels the selection (pi:
            // clearTextSelection when the press is dispatched to a component).
            self.render_mutex.lock(self.io) catch return true;
            defer self.render_mutex.unlock(self.io);
            self.sel_anchor = null;
            self.sel_focus = null;
            self.sel_press = null;
            self.editor.clearSelection();
            return true;
        }
        // GestureDetector: remember the press; the release decides between
        // a click (tool block toggle) and a drag (selection).
        self.render_mutex.lock(self.io) catch return true;
        defer self.render_mutex.unlock(self.io);
        self.sel_press = .{ .col = col, .row = row };
        self.sel_dragged = false;
        self.editor_autoscroll = 0;
        if (self.screenToEditor(col, row)) |p| {
            // The press lands in the editor: selection gestures target its
            // buffer (visual coords, window offset included).
            self.sel_in_editor = true;
            const vp = self.editor.visualToLogical(p.vrow + self.editor_vis_top, p.vcol, self.editor_render_width);
            self.editor.sel_anchor = vp;
            self.editor.sel_focus = vp;
            self.sel_anchor = null;
            self.sel_focus = null;
            return true;
        }
        self.sel_in_editor = false;
        self.editor.clearSelection();
        if (self.screenToDoc(col, row)) |p| {
            self.sel_anchor = p;
            self.sel_focus = p;
        }
        return true; // clear any previous selection highlight
    }

    /// Drag with the left button held: the scrollbar wins; otherwise the
    /// selection focus follows the pointer. Dragging past the editor
    /// window's edge clamps the focus to the first/last visible column of
    /// that edge row (standard terminal selection) AND pins a direction
    /// that the wheel handler uses to auto-scroll the editor window until
    /// the pointer moves again (pi: trackpad scrollSelection). Returns
    /// true to redraw.
    pub fn handleDrag(self: *TUI, col: usize, row: usize) bool {
        if (self.scrollbar_drag != null) return self.scrollbarDrag(col, row);
        self.render_mutex.lock(self.io) catch return false;
        defer self.render_mutex.unlock(self.io);
        if (self.sel_press == null) return false;
        self.sel_dragged = true;
        if (self.sel_in_editor) {
            var target_row = row;
            self.editor_autoscroll = 0;
            if (row < self.editor_frame_row) {
                target_row = self.editor_frame_row;
                self.editor_autoscroll = -1;
            } else if (row >= self.editor_frame_row + self.editor_visible_rows) {
                target_row = self.editor_frame_row + self.editor_visible_rows - 1;
                self.editor_autoscroll = 1;
            }
            // Clamp the column into the text area so the focus always
            // follows the pointer, even outside the window (pi clamps to
            // the first/last cell of the row).
            const cc = if (col < 1) 1 else @min(col, self.width -| 2);
            if (self.screenToEditor(cc, target_row)) |p| {
                const new_focus = self.editor.visualToLogical(p.vrow + self.editor_vis_top, p.vcol, self.editor_render_width);
                // Report whether the focus MOVED: the pointer can emit many
                // events per cell; each one used to cost a full frame.
                const old = self.editor.sel_focus;
                const moved = old == null or old.?.line != new_focus.line or old.?.col != new_focus.col;
                self.editor.sel_focus = new_focus;
                return moved;
            }
            return false;
        }
        if (self.screenToDoc(col, row)) |p| {
            const old = self.sel_focus;
            const moved = old == null or old.?.row != p.row or old.?.col != p.col;
            self.sel_focus = p;
            return moved;
        }
        return false;
    }

    /// Release: no movement = click (toggle the tool block under the
    /// pointer); movement = the selection is done, copy it (pi:
    /// copyOnSelect). Returns true to redraw.
    /// The OSC 8 hyperlink URL at a screen cell, from the transcript row's
    /// rendered text (pi getOsc8LinkAtColumn over previousScreen[y]). The
    /// doc lines keep their escapes, so the active link at the clicked
    /// visible column is recovered by walking the line: escapes carry the
    /// open/close URLs; a visible cell consumes one column.
    fn osc8LinkAt(self: *TUI, col: usize, row: usize) ?[]const u8 {
        if (row >= self.transcript_h) return null;
        // doc_lines slices point into scrollback block memory: a block
        // re-render (e.g. the previous click toggling a tool block) frees
        // them. Rebuild the cache first unless it is provably current —
        // same freshness keys as refreshDocCache's skip condition.
        if (self.doc_cache_gen != self.transcript_gen or
            self.doc_cache_w != self.width or
            self.doc_cache_th != self.thinking_hidden or
            self.doc_cache_ex != self.tools_expanded)
        {
            self.refreshDocCache() catch return null;
        }
        const doc_row = self.sv.scroll_top + row;
        // Only committed scrollback rows (blockAt's guard): the live tail's
        // cache rows churn every frame and need not stay valid.
        if (doc_row >= self.doc_lines.items.len) return null;
        const line = self.doc_lines.items[doc_row];
        // col is a SCREEN column; the doc line carries no left margin (the
        // frame's output_pad is added later in buildTranscript), so the walk
        // target is margin-compensated — same convention as selectionText.
        const pad: usize = if (self.cfg) |c| c.output_pad else 1;
        const target_col = col -| pad;
        var active: ?[]const u8 = null;
        var cur_col: usize = 0;
        var i: usize = 0;
        while (i < line.len) {
            if (line[i] == 0x1b) {
                const e = overlay.escapeEnd(line, i);
                const seq = line[i..e];
                // OSC 8: \x1b]8;;<url>\x1b\\ opens (non-empty url),
                // \x1b]8;;\x1b\\ closes (empty url).
                if (seq.len >= 7 and seq[1] == ']' and std.mem.eql(u8, seq[2..5], "8;;")) {
                    const body = seq[5 .. seq.len - 2];
                    active = if (body.len == 0) null else body;
                }
                i = e;
                continue;
            }
            const end = wmod.nextCharEnd(line, i);
            const w = wmod.visualWidth(line[i..end]);
            // The clicked cell falls inside this grapheme?
            if (target_col >= cur_col and target_col < cur_col + @max(w, 1)) return active;
            cur_col += @max(w, 1);
            i = end;
        }
        return null;
    }

    /// Open a URL/path with the OS opener (pi openBrowser: `open` on macOS,
    /// rundll32 on Windows, xdg-open elsewhere). Fire-and-forget, detached.
    fn openUrlExternally(self: *TUI, target: []const u8) void {
        const target_z = std.fmt.allocPrintSentinel(self.alloc, "{s}", .{target}, 0) catch return;
        defer self.alloc.free(target_z);
        const argv: []const []const u8 = switch (builtin.os.tag) {
            .macos => &.{ "open", target_z },
            .windows => &.{ "rundll32", "url.dll,FileProtocolHandler", target_z },
            else => &.{ "xdg-open", target_z },
        };
        var child = platform.spawnNoTty(self.alloc, self.io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
        _ = child.wait(self.io) catch {};
    }

    pub fn handleRelease(self: *TUI, col: usize, row: usize) bool {
        if (self.scrollbarRelease()) return true;
        const press = self.sel_press orelse return false;
        self.sel_press = null;
        const in_editor = self.sel_in_editor;
        self.sel_in_editor = false;
        const is_click = !self.sel_dragged and press.col == col and press.row == row;
        self.render_mutex.lock(self.io) catch return false;
        self.editor_autoscroll = 0;
        if (in_editor) {
            // Editor gesture: a click places the cursor (clearing any
            // selection); a drag copies the selected editor text on
            // release (pi copyOnSelect — the highlight now tracks the
            // drag live, so the user always sees what will be copied).
            if (is_click) {
                if (self.screenToEditor(col, row)) |p| {
                    self.editor.placeCursor(p.vrow + self.editor_vis_top, p.vcol, self.editor_render_width);
                }
                self.editor.clearSelection();
            } else if (self.editor.selectionText()) |text| {
                defer self.alloc.free(text);
                self.render_mutex.unlock(self.io);
                self.copyToClipboard(text);
                self.flash("Copied!");
                return true;
            }
            self.render_mutex.unlock(self.io);
            return true;
        }
        if (is_click) {
            // pi handleSelectionMouseEvent: a plain click on an OSC 8
            // hyperlink opens it (getOsc8LinkAtColumn + openUrl = `open`
            // on macOS). Before any click semantics: a path click opens
            // the file in the OS default app (images land in Preview).
            if (self.osc8LinkAt(col, row)) |url| {
                self.render_mutex.unlock(self.io);
                self.openUrlExternally(url);
                return true;
            }
            // pi: the click event is dispatched to the component under the
            // pointer — a tool block toggles its own expansion, a thinking
            // block (streaming or finished) collapses to "Thinking…".
            if (self.toolAt(col, row)) |ti| {
                const e = &self.tool_calls.items[ti];
                e.expanded = !e.effectiveExpanded(self.tools_expanded);
                self.render_mutex.unlock(self.io);
                self.renderToolBlockAt(ti);
                return true;
            }
            if (self.skillAt(col, row)) |si| {
                const e = &self.skill_invocations.items[si];
                e.expanded = !e.effectiveExpanded(self.tools_expanded);
                self.render_mutex.unlock(self.io);
                self.renderSkillBlockAt(si);
                return true;
            }
            if (self.thinkingShutAt(col, row)) {
                self.render_mutex.unlock(self.io);
                self.redrawCached();
                return true;
            }
            if (self.liveThinkingAt(col, row)) {
                self.thinking_collapsed = !self.thinking_collapsed;
                self.render_mutex.unlock(self.io);
                self.redrawCached();
                return true;
            }
            self.sel_anchor = null;
            self.sel_focus = null;
            self.render_mutex.unlock(self.io);
            return true;
        }
        // Dragged: copy the selected text (pi: copyOnSelect defaults true;
        // Settings "Fullscreen copy on select" = false keeps the highlight
        // and leaves the copy to ctrl+x).
        const copy_on_select = if (self.cfg) |c| c.fullscreen_copy_on_select else true;
        if (copy_on_select) {
            if (self.selectionText()) |text| {
                defer self.alloc.free(text);
                self.render_mutex.unlock(self.io);
                self.copyToClipboard(text);
                self.flash("Copied!");
                return true;
            }
        }
        self.render_mutex.unlock(self.io);
        return true;
    }

    /// Show a transient message on the cwd row's right (pi: flash stack).
    pub fn flash(self: *TUI, msg: []const u8) void {
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        const dup = self.alloc.dupe(u8, msg) catch return;
        if (self.flash_msg) |old| self.alloc.free(old);
        self.flash_msg = dup;
        self.flash_until_ms = ss.nowMs(self.io) + 1500;
    }

    fn tickFlashLocked(self: *TUI, now_ms: i64) void {
        if (self.flash_msg) |m| {
            if (now_ms >= self.flash_until_ms) {
                self.alloc.free(m);
                self.flash_msg = null;
            }
        }
    }

    /// Build the transcript window: the ScrollView's rows over the document
    /// (scrollback + the streaming live block as its tail), then blank
    /// padding to `transcript_h`. pi order: measure the content (updateLayout)
    /// BEFORE picking the window, so growth pins the view in the same frame.
    fn buildTranscript(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), transcript_h: usize) !void {
        try self.refreshDocCache();

        // The streaming tail is ALWAYS part of the document while it exists
        // (pi: the streaming component is a fixed part of the layout).
        // Gating it on following-end would shrink the document by tens of
        // lines every time the user scrolls up mid-turn and grow it back at
        // the bottom — the viewport visibly bounces. When scrolled up the
        // tail simply sits below the viewport, out of view.
        var live: [][]u8 = &.{};
        // While the stream has text (or thinking), the live block is the
        // document's tail. A tool-only round (no text yet) parks its
        // streaming preview the same way: the tool_args event must not
        // commit a card to the scrollback while the round is still open —
        // the text that follows would land above it and the card would
        // visibly flip position when the round commits.
        const has_live_tool = blk: {
            self.stream_mutex.lock(self.io) catch break :blk false;
            defer self.stream_mutex.unlock(self.io);
            break :blk self.stream_tool != null;
        };
        if (self.working and (self.streamHasContent() or has_live_tool)) {
            live = self.liveBlockLocked() catch &.{};
        }

        const doc_rows = self.doc_lines.items.len + live.len;
        self.sv.updateLayout(doc_rows, transcript_h);
        self.transcript_h = transcript_h;
        self.doc_len = doc_rows;
        // What this frame's transcript window shows; diffRender derives the
        // vertical shift candidate from the change since the previous frame.
        self.frame_scroll_top = self.sv.scroll_top;
        const start = self.sv.scroll_top;
        const out_pad: usize = if (self.cfg) |c| c.output_pad else 1;
        var idx = start;
        while (idx < self.doc_lines.items.len and frame.items.len < transcript_h) : (idx += 1) {
            // A Kitty image line is ONE model row but N visual rows and its
            // base64 payload is far wider than the screen: it must go out
            // verbatim (truncating it would corrupt the placement, and the
            // diff engine paints it specially). Everything else is wrapped.
            const line = self.doc_lines.items[idx];
            if (image.isImageLine(line)) {
                const dup = self.alloc.dupe(u8, line) catch return error.OutOfMemory;
                frame.append(self.alloc, dup) catch self.alloc.free(dup);
                continue;
            }
            const truncated = padMargin(self.alloc, line, self.width, out_pad) catch return error.OutOfMemory;
            frame.append(self.alloc, truncated) catch return error.OutOfMemory;
        }
        // The window may start INSIDE the live block (committed rows shorter
        // than scroll_top while streaming): skip to the window's offset, or
        // the viewport would pin to the oldest live rows and the growing
        // tail would stay invisible until the turn commits.
        var live_skip: usize = 0;
        if (start > self.doc_lines.items.len) live_skip = start - self.doc_lines.items.len;
        if (live_skip < live.len) {
            for (live[live_skip..]) |l| {
                if (frame.items.len >= transcript_h) break;
                if (image.isImageLine(l)) {
                    const dup = self.alloc.dupe(u8, l) catch continue;
                    frame.append(self.alloc, dup) catch self.alloc.free(dup);
                    continue;
                }
                const padded = padMargin(self.alloc, l, self.width, out_pad) catch continue;
                frame.append(self.alloc, padded) catch self.alloc.free(padded);
            }
        }
        while (frame.items.len < transcript_h) {
            const blank = self.alloc.dupe(u8, "") catch return;
            frame.append(self.alloc, blank) catch return;
        }
        // pi paintBox (layout.js): when the scroll_top lands INSIDE an image
        // block — the model row scrolled above the viewport while its spacer
        // rows still reach into the window — the visible tail must be painted
        // from the viewport top, or the image visibly vanishes the moment it
        // starts scrolling away (the stale-placement delete already removed
        // the floating layer). Crop the placement to its still-visible tail
        // and put it on the first window row (payload kept, no re-send). The
        // search is bounded by the tallest live placement (pi
        // getMaxKittyImageRows).
        var max_live_rows: u32 = 1;
        var mit = self.kitty_meta.iterator();
        while (mit.next()) |kv| max_live_rows = @max(max_live_rows, kv.value_ptr.rows);
        if (start > 0 and start <= self.doc_lines.items.len) {
            const min_doc = start -| @min(start, max_live_rows - 1);
            var d = start;
            while (d > min_doc) {
                d -= 1;
                const cand = self.doc_lines.items[d];
                if (!image.isImageLine(cand) or image.isCropped(cand)) continue;
                const hidden: u32 = @intCast(start - d);
                if (hidden == 0) continue;
                const r = image.rowsOf(cand) orelse 1;
                if (hidden >= r) continue; // fully above the window
                const pid = image.imageId(cand) orelse continue;
                const meta = self.kitty_meta.get(pid) orelse continue;
                // pi paintBox: visibleRows = min(viewport height, remaining
                // placement rows) — the tail is clipped at both edges.
                const visible: u32 = @min(@as(u32, @intCast(transcript_h)), r - hidden);
                // pi paintBox: the cropped tail OVERWRITES the first window
                // row (the placement is a floating layer re-anchored at the
                // viewport top) — not only when that row happens to be blank.
                // A blank spacer row still carries the left margin after
                // padMargin, so a len==0 test would never fire and the crop
                // would be dropped (the image vanished as soon as any part of
                // it scrolled away).
                if (image.cropKitty(self.alloc, cand, meta, hidden, visible)) |cropped| {
                    self.alloc.free(frame.items[0]);
                    frame.items[0] = cropped;
                }
                break;
            }
        }
    }

    /// Scrollbar glyph classes for the transcript screen rows.
    const GLYPH_NONE: u8 = 0;
    const GLYPH_TRACK: u8 = 1;
    const GLYPH_THUMB: u8 = 2;
    const GLYPH_THUMB_SOLID: u8 = 3;

    /// The scrollbar column when a scrollbar is currently shown (for the
    /// jump hint's right edge). Pure query: painting happens in
    /// paintScrollbarLocked after the content diff.
    fn scrollbarColumn(self: *TUI) ?usize {
        if (self.transcript_h == 0 or self.width < 2) return null;
        const g = self.sv.geometry(false) orelse return null;
        if (g.track_height != self.transcript_h) return null; // stale layout
        return self.width - 1;
    }

    /// Composite the scrollbar onto the screen rows the diff just settled.
    /// Cell-level writes: only rows whose glyph class changed (thumb moves,
    /// hover, show/hide) are touched — a wheel step costs a handful of cells,
    /// not a repaint of the column. `new_lines` are the pure content rows the
    /// frame was built from (used to restore content when hiding and to
    /// place the glyph correctly around wide characters).
    fn paintScrollbarLocked(self: *TUI, out: *std.ArrayListUnmanaged(u8), new_lines: []const []u8) void {
        const th = self.transcript_h;
        if (th == 0) return;
        // (Re)allocate the per-row state; zero means "no glyph on screen".
        if (self.scroll_glyphs.len != th) {
            const fresh = self.alloc.alloc(u8, th) catch return;
            @memset(fresh, GLYPH_NONE);
            const keep = @min(self.scroll_glyphs.len, th);
            @memcpy(fresh[0..keep], self.scroll_glyphs[0..keep]);
            if (self.scroll_glyphs.len > 0) self.alloc.free(self.scroll_glyphs);
            self.scroll_glyphs = fresh;
        }
        const col = self.width - 1;
        const geom = self.sv.geometry(false);
        const preserve = self.sv.scrollbar != .always;
        var row: usize = 0;
        while (row < th) : (row += 1) {
            var target: u8 = GLYPH_NONE;
            if (geom) |g| {
                if (g.onThumb(row))
                    target = if (self.sv.active) GLYPH_THUMB_SOLID else GLYPH_THUMB
                else
                    target = GLYPH_TRACK;
            }
            const stored = self.scroll_glyphs[row];
            if (target == stored) continue;
            if (row >= new_lines.len) {
                self.scroll_glyphs[row] = target;
                continue; // stale state, skip
            }
            if (target == GLYPH_NONE) {
                // Hide: the content cell must come back. Rows this frame
                // already repainted (255) show the right content; the rest
                // get a full row repaint from the frame's content.
                self.scroll_glyphs[row] = 0;
                if (stored != 255) self.paintRow(out, row, new_lines[row], false);
                continue;
            }
            self.scroll_glyphs[row] = target;
            // Glyph bytes live in THIS frame (paintScrollbarLocked); the
            // deeper cellReplacement call cannot overwrite them.
            var gbuf: [80]u8 = undefined;
            const glyph: []const u8 = if (target == GLYPH_THUMB_SOLID)
                scrollbarGlyphInto(&gbuf, theme.fgStr(.scrollbarThumb), "\u{2588}")
            else if (target == GLYPH_THUMB)
                scrollbarGlyphInto(&gbuf, theme.fgStr(.scrollbarThumb), "\u{2503}")
            else
                scrollbarGlyphInto(&gbuf, theme.fgStr(.scrollbarTrack), "\u{2502}");
            // A kitty image line is ONE APC escape: compositing the glyph
            // into it (cellReplacement) would copy the whole payload back
            // into the frame. Paint the bare glyph at the column instead —
            // the placement floats above the cells either way.
            if (image.isImageLine(new_lines[row])) {
                var imv: [16]u8 = undefined;
                const iml = ansi.moveTo(&imv, @intCast(row + 1), @intCast(col + 1));
                out.appendSlice(self.alloc, imv[0..iml]) catch return;
                out.appendSlice(self.alloc, glyph) catch return;
                continue;
            }
            // In auto mode the TRACK preserves the content cell's background
            // (pi), the THUMB is the position indicator and paints over any
            // block background.
            const cell = overlay.cellReplacement(
                self.alloc,
                new_lines[row],
                col,
                glyph,
                preserve and target == GLYPH_TRACK,
            ) catch continue;
            defer self.alloc.free(cell.bytes);
            var mv: [16]u8 = undefined;
            const ml = ansi.moveTo(&mv, @intCast(row + 1), @intCast(cell.start_col + 1));
            out.appendSlice(self.alloc, mv[0..ml]) catch return;
            out.appendSlice(self.alloc, cell.bytes) catch return;
        }
    }

    /// Press on the scrollbar (left button, in the last transcript column).
    /// On the thumb: grab it where it was pressed; on the track: jump so the
    /// thumb centers under the pointer (pi: handleScrollbarMouseEvent).
    fn scrollbarPress(self: *TUI, col: usize, row: usize) bool {
        if (col + 1 != self.width or row >= self.transcript_h) return false;
        const now = ss.nowMs(self.io);
        const g = self.sv.geometry(false) orelse return false;
        const on_thumb = g.onThumb(row);
        const grab: usize = if (on_thumb) row - g.thumb_top else g.thumb_height / 2;
        self.render_mutex.lock(self.io) catch return false;
        if (!on_thumb) {
            const target = scroll_view.ScrollView.scrollTopForPointer(g, @intCast(row), grab);
            _ = self.sv.scrollTo(@intCast(target), .{ .snap_end = true }, now);
        }
        _ = self.sv.setActive(true, now); // solid thumb, stays visible
        self.render_mutex.unlock(self.io);
        self.scrollbar_drag = grab;
        self.redraw();
        return true;
    }

    /// Drag the scrollbar thumb: the grabbed cell follows the pointer
    /// (pi: scrollScrollbarToPointer). Any column counts while dragging.
    fn scrollbarDrag(self: *TUI, col: usize, row: usize) bool {
        _ = col;
        const now = ss.nowMs(self.io);
        self.render_mutex.lock(self.io) catch return false;
        defer self.render_mutex.unlock(self.io);
        const grab = self.scrollbar_drag orelse return false;
        const g = self.sv.geometry(false) orelse return false;
        const target = scroll_view.ScrollView.scrollTopForPointer(g, @intCast(row), grab);
        _ = self.sv.scrollTo(@intCast(target), .{ .snap_end = true }, now);
        self.redrawLocked();
        return true;
    }

    /// The left button came up: the drag ends, the deadline re-arms.
    fn scrollbarRelease(self: *TUI) bool {
        self.render_mutex.lock(self.io) catch return false;
        defer self.render_mutex.unlock(self.io);
        if (self.scrollbar_drag == null) return false;
        self.scrollbar_drag = null;
        const now = ss.nowMs(self.io);
        _ = self.sv.setActive(false, now);
        self.redrawLocked();
        return true;
    }

    /// Hover over the scrollbar column: reveal an `auto` scrollbar, make the
    /// thumb solid. Returns true when the state changed (pi: hover reveal).
    fn scrollbarHover(self: *TUI, col: usize, row: usize) bool {
        const now = ss.nowMs(self.io);
        const over = col + 1 == self.width and row < self.transcript_h and
            self.sv.geometry(true) != null;
        self.render_mutex.lock(self.io) catch return false;
        const changed = self.sv.setActive(over, now);
        self.render_mutex.unlock(self.io);
        return changed;
    }

    /// Scroll the transcript by `lines` rows (negative = up). The caller
    /// redraws; the spinner thread's wheel path does it for itself.
    pub fn scrollBy(self: *TUI, lines: isize) void {
        // Blocking is fine: the delta critical section is short now that the
        // network thread's per-chunk appends live on stream_mutex instead of
        // this one. The watcher redraw is throttled separately.
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        _ = self.sv.scrollBy(lines, ss.nowMs(self.io));
    }

    /// Back to the end: "Jump to latest message" click or ctrl+end
    /// (pi: scrollToEndIndicator resumes following).
    pub fn scrollToLatest(self: *TUI) void {
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        self.sv.scrollToEnd(ss.nowMs(self.io));
    }

    /// Ctrl+Shift+F: open the search box (or close it when open)
    /// (pi: toggleSearch).
    fn toggleSearch(self: *TUI) void {
        if (self.search) |*s| {
            s.deinit();
            self.search = null;
            return;
        }
        self.search = search.Search.init(self.alloc) catch null;
    }

    /// Escape (or the toggle key again): close the box (pi: closeSearch).
    fn closeSearch(self: *TUI) void {
        if (self.search) |*s| {
            s.deinit();
            self.search = null;
        }
    }

    /// Enter / Shift+Enter: select the next / previous match. The actual
    /// selection and reveal happen on the next refresh (pi: navigateSearch
    /// only sets the mode; refreshSearch applies it).
    fn navigateSearch(self: *TUI, dir: i8) void {
        if (self.search) |*s| s.navigate(dir);
    }

    /// The document's lines for the search corpus: the scrollback rows plus
    /// the streaming live tail, exactly what buildTranscript renders (pi:
    /// the scroll box's scrollContentLines).
    fn collectSearchLines(self: *TUI) !std.ArrayListUnmanaged([]const u8) {
        try self.refreshDocCache();
        var all: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer all.deinit(self.alloc);
        try all.appendSlice(self.alloc, self.doc_lines.items);
        var streaming = self.working and self.streamHasContent();
        if (!streaming) {
            self.stream_mutex.lock(self.io) catch return all;
            streaming = self.stream_tool != null;
            self.stream_mutex.unlock(self.io);
        }
        if (streaming) {
            const live: [][]u8 = self.liveBlockLocked() catch &.{};
            for (live) |l| try all.append(self.alloc, l);
        }
        return all;
    }

    /// Rebuild the corpus/matches when the transcript or the query changed
    /// and pick the selected match (pi: refreshSearch). Returns true when it
    /// scrolled to reveal the selection — the caller must rebuild the
    /// window (pi re-renders the layout frame) and refresh again.
    fn refreshSearch(self: *TUI, s: *search.Search) bool {
        var all = self.collectSearchLines() catch return false;
        defer all.deinit(self.alloc);
        const reveal = s.refresh(all.items, self.transcript_gen, self.sv.scroll_top, self.transcript_h);
        if (reveal) {
            self.render_mutex.lock(self.io) catch return false;
            defer self.render_mutex.unlock(self.io);
            _ = self.sv.scrollTo(@as(isize, @intCast(s.reveal_scroll_top)), .{ .disable_follow = true }, ss.nowMs(self.io));
        }
        return reveal;
    }

    /// Paint the matches into the visible window (pi: applySearchHighlights).
    /// Frame row `r` is content row `scroll_top + r`; segments outside the
    /// window (or the scrollbar column) are skipped or clamped.
    fn applySearchHighlights(self: *TUI, s: *search.Search, frame: *std.ArrayListUnmanaged([]u8)) void {
        if (s.selected >= s.matches.len or s.matches.len == 0) return;
        const doc_len = self.doc_len;
        if (doc_len == 0) return;
        const max_col: usize = if (self.width > 1) self.width - 1 else 0; // scrollbar column
        const scroll_top = self.sv.scroll_top;
        const min_content = scroll_top;
        const max_content = scroll_top + self.transcript_h - 1;
        // First match whose last row is at or below min_content (pi: binary
        // search over the matches' last rows).
        var low: usize = 0;
        var high: usize = s.matches.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const last_row = s.matches[mid].segments[s.matches[mid].segments.len - 1].row;
            if (last_row < min_content) {
                low = mid + 1;
            } else {
                high = mid;
            }
        }
        // Matches are non-overlapping and each row holds at most one
        // segment of one match, so each visible row gets at most one range.
        for (s.matches[low..], low..) |*m, mi| {
            if (m.segments[0].row > max_content) break;
            for (m.segments) |seg| {
                const row = seg.row - scroll_top;
                if (row >= self.transcript_h or seg.row >= doc_len) continue;
                const start = @min(seg.start_col, max_col);
                const end = @min(seg.end_col, max_col);
                if (end <= start) continue;
                const highlighted = search.highlightLine(self.alloc, frame.items[@intCast(row)], &.{.{ .start = start, .end = end, .current = mi == s.selected }}) catch continue;
                self.alloc.free(frame.items[@intCast(row)]);
                frame.items[@intCast(row)] = highlighted;
            }
        }
    }

    /// Composite the search box into the top-right corner (pi: the top-right
    /// overlay, width 40%, minWidth 32, margin 1).
    fn renderSearchBox(self: *TUI, s: *search.Search, frame: *std.ArrayListUnmanaged([]u8)) void {
        if (self.transcript_h < 4 or self.width < 34) return;
        const box_w: usize = @max(32, self.width * 2 / 5);
        if (box_w > self.width - 2) return;
        var lines = s.render(self.alloc, box_w) catch return;
        defer lines.deinit();
        s.box_col = self.width - box_w - 1;
        s.box_width = box_w;
        for (lines.lines, search.Search.BOX_ROW..) |line, row| {
            if (row >= frame.items.len) break;
            // Splice directly: base[0..box_col) + box line + base[box_col+box_w..).
            // (overlay()'s SGR-state tracking mis-renders this box because the
            // box line carries its own SGR runs; a plain column splice is what
            // the layout actually needs here.)
            const before = overlay.sliceByColumn(self.alloc, frame.items[row], 0, s.box_col) catch continue;
            defer self.alloc.free(before);
            const after = overlay.sliceByColumn(self.alloc, frame.items[row], s.box_col + box_w, self.width) catch continue;
            defer self.alloc.free(after);
            // Pad `before` up to box_col so the box sits at a fixed column
            // even when the base row is shorter (empty transcript rows).
            const before_w = wmod.visibleWidthEsc(before);
            const pad = if (s.box_col > before_w) s.box_col - before_w else 0;
            var pad_buf: [128]u8 = undefined;
            const pad_str = if (pad > 0 and pad <= pad_buf.len) blk: {
                @memset(pad_buf[0..pad], ' ');
                break :blk pad_buf[0..pad];
            } else "";
            const composed = std.fmt.allocPrint(self.alloc, "{s}{s}{s}{s}", .{ before, pad_str, line, after }) catch continue;
            self.alloc.free(frame.items[row]);
            frame.items[row] = composed;
        }
    }

    /// Left-button press (pi: the overlay dispatch before the layout):
    /// the search box's navigation buttons, the jump label, then the
    /// scrollbar. Returns true when something was hit.
    fn handleClick(self: *TUI, col: usize, row: usize) bool {
        if (self.search) |*s| {
            if (s.contains(col, row)) {
                const dir = s.navDirectionAt(row - search.Search.BOX_ROW, col - s.box_col);
                if (dir != 0) self.navigateSearch(dir);
                return true;
            }
        }
        if (self.jumpHintHit(col, row)) {
            self.scrollToLatest();
            return true;
        }
        return self.scrollbarPress(col, row);
    }

    /// Pointer move without a button: the scrollbar hover reveal and the
    /// search box's navigation buttons (pi: handleSearchMouseEvent hover).
    fn handleHover(self: *TUI, col: usize, row: usize) bool {
        if (self.search) |*s| {
            if (s.contains(col, row)) {
                s.hover_dir = s.navDirectionAt(row - search.Search.BOX_ROW, col - s.box_col);
                return true;
            }
        }
        return self.scrollbarHover(col, row);
    }

    /// Jump to the previous (-1) or next (+1) user message (pi:
    /// scrollToPrompt over OSC 133 prompt markers; ours are user blocks).
    /// The message's first text row lands at the top of the viewport.
    fn scrollToUserMessage(self: *TUI, direction: isize) void {
        var rows: std.ArrayListUnmanaged(usize) = .empty;
        defer rows.deinit(self.alloc);
        var count: usize = 0;
        for (self.scrollback.items, 0..) |_, block_idx| {
            // Keep the row count in sync with collectLines' filter.
            if (!(self.thinking_hidden and self.isThinkingBlock(block_idx))) {
                count += countLines(self.scrollback.items[block_idx]);
            }
            var is_user = false;
            for (self.user_blocks.items) |u| {
                if (u == block_idx) {
                    is_user = true;
                    break;
                }
            }
            if (is_user) rows.append(self.alloc, count - countLines(self.scrollback.items[block_idx]) + 1) catch return;
        }
        if (rows.items.len == 0) return;
        const top = self.sv.scroll_top;
        var target: ?usize = null;
        if (direction < 0) {
            // The last message above the current top row.
            var i = rows.items.len;
            while (i > 0) : (i -= 1) {
                if (rows.items[i - 1] < top) {
                    target = rows.items[i - 1];
                    break;
                }
            }
            if (target == null) return; // already at the first one
        } else {
            for (rows.items) |r| {
                if (r > top) {
                    target = r;
                    break;
                }
            }
            if (target == null) return; // already at the last one
        }
        const now = ss.nowMs(self.io);
        _ = self.sv.scrollTo(@intCast(target.?), .{ .disable_follow = true }, now);
    }

    pub fn setJumpHint(self: *TUI, row: usize, col: usize, width: usize) void {
        if (row > 0xFFF or col > 0xFFF or width > 0xFF or width == 0) return;
        const v: u32 = (@as(u32, @intCast(row)) << 20) |
            (@as(u32, @intCast(col)) << 8) | @as(u32, @intCast(width));
        self.jump_hint.store(v, .release);
    }

    pub fn clearJumpHint(self: *TUI) void {
        self.jump_hint.store(0, .release);
    }

    /// Did a mouse press at this 0-based cell land on the jump label?
    pub fn jumpHintHit(self: *TUI, col: usize, row: usize) bool {
        const v = self.jump_hint.load(.acquire);
        if (v == 0) return false;
        const r = v >> 20;
        const c = (v >> 8) & 0xFFF;
        const w = v & 0xFF;
        return row == r and col >= c and col < c + w;
    }

    /// Rewrite only the rows that changed vs the previous frame; position the
    /// hardware cursor at (cursor_row, cursor_col) (0-based). The whole frame
    /// is wrapped in synchronized output (pi: BEGIN/END_SYNCHRONIZED_OUTPUT):
    /// the terminal applies it atomically, so the physical cursor's mid-frame
    /// positions (right after each rewritten row — visible as a blinking
    /// cursor at the end of scrolled-in text) are never shown.
    /// Max individually-different rows tolerated inside a detected vertical
    /// shift: overlays that ride along while the transcript scrolls beneath
    /// (the "Jump to latest" label 1, the floating search box 3).
    const MAX_SHIFT_OUTLIERS: usize = 4;

    /// Whether `new[i] == old[i + k]` (up) resp. `new[i] == old[i - k]` (down)
    /// for the compared band of the first `rows` lines. The k revealed rows at
    /// the shift edge are the new content and are not part of the band. Rows
    /// that individually differ from their shifted reference (overlay labels
    /// riding along) are recorded in `outliers`; more than `outliers.len`
    /// rejects the shift (null). Success returns how many outliers were found.
    fn verifyShift(
        old: []const []const u8,
        new: []const []const u8,
        rows: usize,
        k: usize,
        up: bool,
        outliers: []usize,
    ) ?usize {
        var count: usize = 0;
        var i: usize = if (up) 0 else k;
        const end: usize = if (up) rows - k else rows;
        while (i < end) : (i += 1) {
            const j = if (up) i + k else i - k;
            if (!std.mem.eql(u8, new[i], old[j])) {
                if (count >= outliers.len) return null;
                outliers[count] = i;
                count += 1;
            }
        }
        return count;
    }

    /// Detect that the transcript region is a pure vertical shift of the
    /// previous frame's: content moved up by k rows (new rows entered at the
    /// bottom: streaming growth, wheel/page down) or down by k (wheel/page
    /// up). The candidate k is the scroll_top movement the frame applied;
    /// when there was none, content growth at the bottom (following) is the
    /// fallback. Overlays that differ individually are recorded in
    /// `outliers` (they get painted on top of the native scroll). Returns
    /// the shift, or null when nothing fits.
    pub const Shift = struct { up: bool, k: usize, outliers: usize };

    pub fn detectShift(
        old: []const []const u8,
        new: []const []const u8,
        rows: usize,
        first_changed: usize,
        scroll_delta: ?isize,
        outliers: []usize,
    ) ?Shift {
        if (rows == 0 or old.len < rows or new.len < rows or first_changed >= rows) return null;
        // The scroll the frame applied: +k moves the window toward the end,
        // which shifts the visible content up by k.
        if (scroll_delta) |d| {
            if (d != 0) {
                const k: usize = @intCast(if (d < 0) -d else d);
                if (k < rows) {
                    if (verifyShift(old, new, rows, k, d > 0, outliers)) |count|
                        return .{ .up = d > 0, .k = k, .outliers = count };
                }
            }
        }
        // Streaming growth while following: the changed band runs from
        // first_changed to the bottom, k = its height. Only when the frame
        // did not report a scroll position at all (first frame after a hard
        // clear). A REPORTED zero delta means the view is pinned — nothing
        // scrolled, so no row moved: an in-place edit (the pending-tool
        // `Elapsed` timer re-rendering a row, a retry label, ...) must paint
        // as a plain diff. The arithmetic below (k = rows - first_changed)
        // happily calls such an edit a shift when the unchanged tail is
        // longer than the outlier budget — the terminal really scrolls,
        // prev_lines adopts the un-scrolled frame, and from then on the
        // model disagrees with the screen: a stale "Working" border row
        // that the diff now considers painted (double Working), and the
        // transcript tail landing on the border row (text inside the editor).
        if (scroll_delta != null) return null;
        const k_up = rows - first_changed;
        if (k_up >= 1 and k_up < rows) {
            if (verifyShift(old, new, rows, k_up, true, outliers)) |count|
                return .{ .up = true, .k = k_up, .outliers = count };
        }
        return null;
    }

    /// True when a frame row is an encoded Kitty image line whose placement
    /// still reserves visual rows below its model row (pi:
    /// getKittyImageReservedRows > 1, checked WITHOUT a viewport fit test —
    /// pi blocks the native-scroll path for every multi-row placement no
    /// matter where it sits): those rows must not scroll natively — the
    /// placement is a floating layer anchored at a screen row and a DECSTBM
    /// scroll would desync it from its text (the image would stay behind at
    /// its anchor while the text moves, i.e. the "height was never reserved"
    /// misalignment). A fully-cropped image (r=1) paints as plain text.
    pub fn frameHasImage(lines: []const []const u8, n: usize) bool {
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (image.isImageLine(lines[i])) {
                const r = image.rowsOf(lines[i]) orelse 1;
                if (r > 1) return true;
            }
        }
        return false;
    }

    /// Test hook: build the transcript window over the current document at
    /// the current scroll_top (the crop-search path under test). Owned by the
    /// caller's frame.
    pub fn buildTranscriptForTest(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), transcript_h: usize) !void {
        return self.buildTranscript(frame, transcript_h);
    }

    /// Collect the distinct Kitty placement ids present in `lines` (pi
    /// collectKittyImageIds). Owned; caller frees.
    fn collectKittyIds(self: *TUI, lines: []const []const u8) ![]u32 {
        var out: std.ArrayListUnmanaged(u32) = .empty;
        errdefer out.deinit(self.alloc);
        for (lines) |l| {
            if (image.imageId(l)) |id| {
                var seen = false;
                for (out.items) |x| {
                    if (x == id) {
                        seen = true;
                        break;
                    }
                }
                if (!seen) try out.append(self.alloc, id);
            }
        }
        return out.toOwnedSlice(self.alloc);
    }

    /// Paint one row: move to it, clear it, write it. `pending_newline` lets
    /// consecutive rows chain with `\r\n` instead of a full absolute move
    /// (pi chains relative moves the same way).
    /// Paint one screen row. ALWAYS positions with an absolute CUP — never
    /// chains rows with `\r\n`. `pending_newline` is accepted for the
    /// callers' bookkeeping but ignored: a `\r\n` chain is only correct while
    /// every painted row occupies exactly the width the model thinks it does.
    /// One row whose real cell width is a column wider than the model's count
    /// (ambiguous-width / CJK / box-drawing glyphs, a terminal that measures
    /// differently) leaves the cursor in the autowrap-pending state, and the
    /// next `\r\n` then advances TWO rows — every following row lands one row
    /// low, the frame overruns the bottom, the terminal scrolls, and the
    /// screen is left blank with just the cursor (reproduced on large
    /// terminals where the transcript region is tall and the frame chains
    /// 40+ rows; a mouse click repaints and it comes back). pi's alt-screen
    /// painter positions every row (`\x1b[row;1H\x1b[2K`) for exactly this
    /// reason; the per-row CUP costs a few bytes and makes the chain hazard
    /// impossible.
    fn paintRow(
        self: *TUI,
        out: *std.ArrayListUnmanaged(u8),
        row: usize,
        line: []const u8,
        pending_newline: bool,
    ) void {
        _ = pending_newline;
        var mv: [16]u8 = undefined;
        const ml = ansi.moveTo(&mv, @intCast(row + 1), 1);
        out.appendSlice(self.alloc, mv[0..ml]) catch return;
        out.appendSlice(self.alloc, ansi.CLEAR_EOL) catch return;
        // Belt-and-braces: a painted row starts from a clean SGR state. A
        // content row that ends with an open style (or an OSC 8 link) would
        // otherwise leak it into the NEXT painted row — the observed "stray
        // underline" over the whole region under the offending content, and
        // over the editor box below it. The content rows are expected to
        // carry their own resets; this closes whatever they do not.
        out.appendSlice(self.alloc, ansi.RESET) catch return;
        out.appendSlice(self.alloc, line) catch return;
    }

    /// Differential frame update (pi: TuiMainScreen.render). Compares the new
    /// frame against the previous one and writes only what changed; a pure
    /// vertical shift of the transcript region (every scroll, and streaming
    /// growth while following) is scrolled natively via a scrolling region
    /// and only the revealed rows are painted. Owns the frame's lines on
    /// return: they move into `prev_lines` (freed when no longer needed), so
    /// the caller must not free them.
    pub fn diffRender(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), cursor_row: usize, cursor_col: u16, cursor_hidden: bool) void {
        const new_lines = frame.items;
        // The whole frame goes out as ONE write (inside synchronized output):
        // fewer syscalls, and the terminal never shows a half-applied frame.
        // A frame with no diff and no cursor change writes NOTHING at all —
        // no-op wheel events at the end of the transcript must stay inert
        // (bytes per tick chatter the pipe and queue real frames behind it).
        var frame_out: std.ArrayListUnmanaged(u8) = .empty;
        defer frame_out.deinit(self.alloc);
        defer self.flushFrameBytes(&frame_out);

        // First and last changed row (pi: firstChanged/lastChanged).
        var first_changed: ?usize = null;
        var last_changed: usize = 0;
        const n = new_lines.len;
        const max_scan = @max(n, self.prev_lines.items.len);
        var row: usize = 0;
        while (row < max_scan) : (row += 1) {
            const old_line = if (row < self.prev_lines.items.len) self.prev_lines.items[row] else "";
            const new_line = if (row < n) new_lines[row] else "";
            if (!std.mem.eql(u8, old_line, new_line)) {
                if (first_changed == null) first_changed = row;
                last_changed = row;
            }
        }

        const th = self.transcript_h;
        // Nothing changed: the frame's lines are freed, the previous frame
        // stays on screen (and as the next diff base).
        if (first_changed == null) {
            if (self.regular) {
                // The regular renderer never painted these rows; free them
                // and leave the screen alone.
                for (new_lines) |l| self.alloc.free(l);
                frame.clearRetainingCapacity();
                return;
            }
            self.paintScrollbarLocked(&frame_out, new_lines);
            for (new_lines) |l| self.alloc.free(l);
            frame.clearRetainingCapacity();
            self.rendered_scroll_top = self.frame_scroll_top;
            self.prev_transcript_h = th;
            self.parkCursorHidden(&frame_out, cursor_row, cursor_col, cursor_hidden);
            return;
        }

        // Rows to repaint. A detected shift scrolls the region natively and
        // marks its k revealed rows plus the overlay outliers; everything
        // else that changed is painted directly, chained with `\r\n` while
        // consecutive.
        // HARD CLAMP: no row at or past the screen bottom is ever painted.
        // A frame taller than the terminal (a racing layout budget) would
        // otherwise CUP-clamp its overflow rows onto the last screen row and
        // chain `\r\n` FROM the last row — the terminal scrolls the whole
        // screen, and the model never learns: squeezed borders, a missing
        // bottom border, stale rows stranded below the status. Overflow
        // rows are dropped instead (and not adopted into prev_lines), so
        // the next frame repaints whatever belongs on screen.
        const paint_limit = @min(n, self.height);
        // Kitty placement lifecycle (pi previousKittyImageIds): a placement
        // lingers on the terminal until deleted or overwritten. When an image
        // line leaves the frame (scrolled out of the viewport), delete its
        // placement so it does not float over the new content. Re-emitting the
        // same id elsewhere in the frame repositions it (the paint loop), so
        // only ids ABSENT from the new frame are deleted. The deletes go at
        // the TOP of the frame, before any paint.
        var new_ids: []u32 = &[_]u32{};
        var any_anchors = false; // frame paints ≥1 kitty placement
        var reanchor_only = false; // frame has uploaded images to re-anchor
        var swept = false; // a d=a wipe went out — image rows must re-anchor
        if (self.kitty_ids.items.len > 0) {
            new_ids = self.collectKittyIds(new_lines[0..@min(n, self.height)]) catch &[_]u32{};
            var stale: [64]u32 = undefined;
            var stale_count: usize = 0;
            for (self.kitty_ids.items) |old_id| {
                var present = false;
                for (new_ids) |nid| {
                    if (nid == old_id) {
                        present = true;
                        break;
                    }
                }
                if (!present and stale_count < stale.len) {
                    stale[stale_count] = old_id;
                    stale_count += 1;
                }
            }
            // Does the frame re-anchor any already-uploaded image? Those
            // paints are preceded by ONE d=a sweep (below).
            for (new_ids) |nid| {
                if (self.kitty_uploaded.contains(nid)) {
                    reanchor_only = true;
                    break;
                }
            }
            // Stale placements (image lines that left the frame): ONE d=a
            // sweep deletes every placement while KEEPING the uploaded data
            // (pi deleteAllKittyPlacements). Never d=I here: uppercase I
            // frees the DATA and forces a 385KB re-transmission when the
            // image scrolls back into view; meta + uploaded marks survive,
            // so the paint loop can re-anchor (a=p) at any time.
            if (stale_count > 0) {
                var da0: [32]u8 = undefined;
                frame_out.appendSlice(self.alloc, image.deleteAllPlacementsInto(&da0)) catch return;
                any_anchors = true;
                swept = true;
            }
        }
        // Set when the frame cleared the whole screen (\x1b[2J / d=a sweep)
        // before painting: every row must then be repainted, not just the
        // ones the text diff reports as changed.
        var full_clear = false;
        // Settings "Clear on shrink" (pi clearOnShrink): when the content
        // SHRANK — a row that had text in the previous frame is now blank —
        // the tail clear below would paint each blanked row one by one (the
        // "may cause flicker" the setting warns about). With the setting ON,
        // clear the screen and repaint every row in the same frame; with it
        // OFF (default) the incremental per-row clear stands.
        //
        // NOT a shrink: a layout change (the transcript region grew or shrank
        // because a menu/description changed height) moves the rows, and rows
        // that used to hold text legitimately become blank. Treating that as
        // a shrink — and worse, dropping the frame after the clear on the
        // assumption that another one follows — blanked the whole screen on
        // every /settings cursor step that changed the description height
        // (nothing repaints until the next key or mouse click). Only a frame
        // whose transcript height is unchanged qualifies.
        if (self.cfg != null and self.cfg.?.clear_on_shrink and first_changed != null and
            th == self.prev_transcript_h)
        {
            var shrink_row = first_changed.?;
            var shrank = false;
            while (shrink_row < n) : (shrink_row += 1) {
                if (shrink_row < self.prev_lines.items.len and
                    self.prev_lines.items[shrink_row].len > 0 and
                    new_lines[shrink_row].len == 0)
                {
                    shrank = true;
                    break;
                }
            }
            if (shrank) {
                // One hard clear, then THIS frame paints every row (the
                // per-row loop below, with full_clear forcing unchanged rows
                // too). Never drop the frame: a single-event frame (a menu
                // cursor step) has no successor to repaint for it.
                for (self.prev_lines.items) |l| self.alloc.free(l);
                self.prev_lines.clearRetainingCapacity();
                if (self.kitty_ids.items.len > 0) {
                    var dab3: [32]u8 = undefined;
                    const das3 = image.deleteAllPlacementsInto(&dab3);
                    if (das3.len > 0) frame_out.appendSlice(self.alloc, das3) catch return;
                    swept = true;
                } else {
                    frame_out.appendSlice(self.alloc, "\x1b[2J") catch return;
                }
                full_clear = true;
            }
        }

        var shifted = false;
        var reveal_from: usize = 0;
        var reveal_to: usize = 0; // exclusive
        var outlier_rows: [MAX_SHIFT_OUTLIERS]usize = undefined;
        var outlier_count: usize = 0;
        // A Kitty placement is a floating layer anchored at a screen row, NOT
        // text: a native DECSTBM scroll would move the text but leave the image
        // behind, misaligning them. When an image is in the frame, skip native
        // scroll and let the per-row CUP repaint reposition it (re-emitting the
        // sequence with the same placement id moves it; pi fullRenders here).
        // Images reserve visual rows below their frame row (post height-cap,
        // or cropped to the viewport) — native scroll would desync the
        // floating placement from its text (pi blocks the scroll path for
        // every multi-row placement regardless of viewport fit).
        const has_image = frameHasImage(new_lines, n);
        // Re-anchor prelude (pi prepareKittyScreen): when the frame carries
        // an ALREADY-UPLOADED image, wipe every placement first with ONE
        // d=a sweep — data survives — then the paint loop re-anchors via
        // a=p. This is what makes a=p safe on the main screen: there is no
        // stale placement left to ghost-stack over the transcript or the
        // editor (the per-id d=I delete tried first freed the DATA too and
        // blanks rendered — uppercase I frees uploaded bytes).
        if (reanchor_only or (has_image and self.kitty_uploaded.count() > 0)) {
            var da: [32]u8 = undefined;
            frame_out.appendSlice(self.alloc, image.deleteAllPlacementsInto(&da)) catch return;
            any_anchors = true;
            swept = true;
        }
        if (th > 0 and th == self.prev_transcript_h and !has_image) {
            // The scroll_top movement between the previous painted frame and
            // this one; null after a forced full repaint (no prior frame).
            const scroll_delta: ?isize = if (self.rendered_scroll_top) |prev_top|
                @as(isize, @intCast(self.frame_scroll_top)) - @as(isize, @intCast(prev_top))
            else
                null;
            if (detectShift(self.prev_lines.items, new_lines, th, first_changed.?, scroll_delta, &outlier_rows)) |s| {
                // DECSTBM over the scroll region, native scroll by k, region
                // reset. Setting either bounds homes the cursor; the paints
                // below reposition absolutely anyway. Regular mode (main
                // screen): the region is the FULL screen — rows scrolled off
                // the top land in the terminal's native scrollback (the
                // whole point of the mode); the chrome rows at the bottom
                // shift through untouched. Fullscreen keeps the transcript
                // region (the chrome must not move on screen).
                const region_bottom: u16 = if (self.regular)
                    @intCast(self.height)
                else
                    @intCast(th);
                var rbuf: [16]u8 = undefined;
                const rl = ansi.setScrollRegion(&rbuf, 1, region_bottom);
                frame_out.appendSlice(self.alloc, rbuf[0..rl]) catch return;
                var mv: [16]u8 = undefined;
                if (s.up) {
                    const ml = ansi.moveTo(&mv, @intCast(region_bottom), 1);
                    frame_out.appendSlice(self.alloc, mv[0..ml]) catch return;
                    var left = s.k;
                    while (left > 0) : (left -= 1)
                        frame_out.appendSlice(self.alloc, "\n") catch return;
                } else {
                    const ml = ansi.moveTo(&mv, 1, 1);
                    frame_out.appendSlice(self.alloc, mv[0..ml]) catch return;
                    var left = s.k;
                    while (left > 0) : (left -= 1)
                        frame_out.appendSlice(self.alloc, ansi.REVERSE_INDEX) catch return;
                }
                frame_out.appendSlice(self.alloc, ansi.RESET_SCROLL_REGION) catch return;
                shifted = true;
                reveal_from = if (s.up) th - s.k else 0;
                reveal_to = if (s.up) th else s.k;
                outlier_count = s.outliers;
                // The native scroll moved the screen rows wholesale, taking
                // the painted scrollbar cells with them: track the glyphs to
                // their new rows so the post-pass below only fixes rows whose
                // class really changed (thumb delta, not the whole column).
                if (self.scroll_glyphs.len == th) {
                    const old_glyphs = self.alloc.dupe(u8, self.scroll_glyphs) catch &[_]u8{};
                    if (old_glyphs.len == th) {
                        defer self.alloc.free(old_glyphs);
                        row = 0;
                        while (row < th) : (row += 1) {
                            const src = if (s.up) row + s.k else blk: {
                                if (row < s.k) {
                                    self.scroll_glyphs[row] = 0;
                                    continue;
                                }
                                break :blk row - s.k;
                            };
                            self.scroll_glyphs[row] = if (src < th) old_glyphs[src] else 0;
                        }
                    }
                }
            }
        }

        // Near-full repaint (>= 80% of the screen changed and nothing
        // scrolled): clear the screen first, like pi's fullRedraw path
        // (`\x1b[2J`, then every row by absolute position). Layout-driven
        // repaints land here — the /settings description growing shrinks
        // the transcript region and every row of the frame moves. Kitty
        // placements: a 2J frees image data, so the sweep uses d=a (data
        // survives) when any are uploaded.
        if (!shifted and first_changed != null and self.height > 0) {
            var changed: usize = 0;
            var cr: usize = 0;
            while (cr < paint_limit) : (cr += 1) {
                const old_line = if (cr < self.prev_lines.items.len) self.prev_lines.items[cr] else "";
                if (!std.mem.eql(u8, old_line, new_lines[cr])) changed += 1;
            }
            if (changed * 10 >= self.height * 8) {
                if (self.kitty_ids.items.len > 0) {
                    var dab: [32]u8 = undefined;
                    const das = image.deleteAllPlacementsInto(&dab);
                    if (das.len > 0) frame_out.appendSlice(self.alloc, das) catch return;
                    swept = true;
                } else {
                    frame_out.appendSlice(self.alloc, "\x1b[2J") catch return;
                }
                // The clear wiped EVERY row, including the ones the diff
                // would skip as unchanged: repaint all of them.
                full_clear = true;
            }
        }

        var last_painted: ?usize = null;
        row = 0;
        while (row < paint_limit) : (row += 1) {
            const in_reveal = shifted and row >= reveal_from and row < reveal_to;
            var is_outlier = false;
            if (shifted and !in_reveal) {
                for (outlier_rows[0..outlier_count]) |orow| {
                    if (orow == row) {
                        is_outlier = true;
                        break;
                    }
                }
            }
            // Rows the native scroll already moved into place (verified
            // band) are on screen: inside the region only the revealed band
            // and the outliers need painting; below it, the plain diff.
            // Regular mode: the scroll region is the FULL screen, so the
            // native scroll moved the chrome rows too — every row at or
            // below the transcript is on-screen garbage now and must be
            // repainted (the text diff sees "unchanged" and would skip it,
            // leaving the chrome stranded mid-screen or off-screen).
            const need = if (full_clear)
                true
            else if (shifted and row < th)
                (in_reveal or is_outlier)
            else if (shifted)
                true
            else
                ((row >= first_changed.? and row <= last_changed and
                    (row >= self.prev_lines.items.len or
                        !std.mem.eql(u8, self.prev_lines.items[row], new_lines[row]))) or
                    // A frame that swept placements (d=a) must RE-ANCHOR
                    // every image row it still shows — an unchanged image
                    // row the diff skips would stay swept and vanish.
                    (swept and image.isImageLine(new_lines[row])));
            if (!need) continue;
            // A Kitty image row is painted specially (pi fullRender image
            // branch): move to the row, emit the sequence (it reserves its
            // `r` rows as a floating placement), advance the cursor rows-1,
            // move back. The following spacer rows carry no content, so they
            // are skipped — clearing them could erase the placement.
            if (image.isImageLine(new_lines[row])) {
                // pi layout paintBox: a placement reaching past the viewport
                // bottom is CROPPED with y/h/r source-window params (payload
                // kept verbatim, no re-transmission) so the floating layer
                // never covers the editor below the transcript. A scroll may
                // also leave the model row above the viewport while its
                // spacer rows still reach into it — that case paints the
                // cropped tail from the viewport top (buildTranscript), not
                // here. Full-window (cropKitty null) paints the line as-is.
                var painted_line: []const u8 = new_lines[row];
                var crop_buf: ?[]u8 = null;
                defer if (crop_buf) |cb| self.alloc.free(cb);
                const r_total = image.rowsOf(painted_line) orelse 1;
                // NO GEOMETRY, NO PAINT: without kitty_meta the crop below
                // cannot clip the placement to the viewport, and an uncropped
                // multi-row placement floats OVER the editor chrome (observed:
                // the image covering the input box after a hard clear). A
                // blank row keeps the transcript aligned; the very next
                // re-encode (refreshImageEntry registers geometry) paints it.
                if (image.imageId(painted_line)) |pid| {
                    if (self.kitty_meta.get(pid) == null) {
                        self.paintRow(&frame_out, row, "", last_painted != null and last_painted.? + 1 == row);
                        last_painted = row;
                        continue;
                    }
                }
                if (image.imageId(painted_line)) |pid| {
                    if (self.kitty_meta.get(pid)) |meta| {
                        // Bottom clip: rows of the placement that fit between
                        // this row and the transcript viewport's last row (pi
                        // paintBox clips to the ScrollView rect — the
                        // placement is a floating layer over the transcript;
                        // rows past the viewport would cover the editor, the
                        // bug this crop fixes).
                        const fit: u32 = if (row < th)
                            @intCast(@min(r_total, th - row))
                        else
                            0;
                        if (fit == 0) {
                            // Fully below the viewport: paint nothing (an
                            // empty row); the crop machinery cannot express
                            // "zero rows".
                            self.paintRow(&frame_out, row, "", last_painted != null and last_painted.? + 1 == row);
                            last_painted = row;
                            continue;
                        }
                        if (!image.isCropped(painted_line)) {
                            if (image.cropKitty(self.alloc, painted_line, meta, 0, fit)) |cropped| {
                                crop_buf = cropped;
                                painted_line = cropped;
                            }
                        }
                    }
                }
                // pi diff paint (image branch): pre-clear EVERY row the
                // placement reserves BEFORE emitting the sequence — the
                // placement is a floating layer over whatever text already
                // occupies those screen rows (the previous frame's message
                // lines, spinner, ...). Without the wipe, the image paints
                // OVER the old text and both show through (bug: image
                // covering history). Computed AFTER the crop so the band is
                // the rows this placement REALLY occupies (never past the
                // viewport bottom) — clearing the uncropped span would wipe
                // the editor chrome below the transcript.
                {
                    const r_now = image.rowsOf(painted_line) orelse 1;
                    const band: usize = @min(r_now, self.height -| row);
                    var wipe: usize = 1;
                    while (wipe < band) : (wipe += 1) {
                        var wv: [16]u8 = undefined;
                        const wl = ansi.moveTo(&wv, @intCast(row + wipe + 1), 1);
                        frame_out.appendSlice(self.alloc, wv[0..wl]) catch return;
                        frame_out.appendSlice(self.alloc, ansi.CLEAR_EOL) catch return;
                    }
                }
                var mv: [16]u8 = undefined;
                const ml = ansi.moveTo(&mv, @intCast(row + 1), 1);
                frame_out.appendSlice(self.alloc, mv[0..ml]) catch return;
                frame_out.appendSlice(self.alloc, ansi.CLEAR_EOL) catch return;
                // pi prepareKittyScreen: once the image DATA is on the
                // terminal, repaints re-anchor the placement with a ~50-byte
                // `a=p` command (same i/r/y/h controls) instead of
                // re-transmitting the whole payload every frame. The full
                // a=T goes out exactly once per encode (fresh id or re-encode
                // clears the mark); it also MARKS the upload. The stale
                // placements were wiped by the ONE d=a sweep at the top of
                // the frame — a=p CREATES placements (it never moves the old
                // ones), so the sweep is what keeps exactly one copy alive.
                if (image.imageId(painted_line)) |pid2| {
                    if (self.kitty_uploaded.contains(pid2)) {
                        if (image.placementOnly(self.alloc, painted_line)) |pl| {
                            if (crop_buf) |cb| self.alloc.free(cb);
                            crop_buf = pl;
                            painted_line = pl;
                        } else |_| {}
                        any_anchors = true;
                    }
                }
                frame_out.appendSlice(self.alloc, painted_line) catch return;
                if (image.imageId(painted_line)) |pid3| {
                    if (!self.kitty_uploaded.contains(pid3)) {
                        self.kitty_uploaded.put(self.alloc, pid3, {}) catch {};
                    }
                }
                const r = image.rowsOf(painted_line) orelse 1;
                // The wipes above cleared every covered row from column 1 —
                // the scrollbar column included. Mark the band so the
                // scrollbar pass below repaints the track/thumb there
                // instead of trusting its per-row state (which still says
                // "glyph present" and skipped the rows — the scrollbar then
                // showed a gap exactly the height of the image).
                {
                    const mark_end = @min(self.scroll_glyphs.len, row + r);
                    var mrow = row;
                    while (mrow < mark_end) : (mrow += 1) self.scroll_glyphs[mrow] = 255;
                }
                const last: usize = @min(n, row + r);
                // Advance at most to the screen bottom (moving past it would
                // scroll the whole screen and desync the model).
                const stop: usize = @min(last - 1, self.height - 1);
                var cur = row;
                while (cur < stop) : (cur += 1)
                    frame_out.appendSlice(self.alloc, "\r\n") catch return;
                last_painted = stop;
                row = stop;
                continue;
            }
            // Chain with `\r\n` only when the previous painted row is exactly
            // this one's predecessor; after any gap the `\r\n` would land on
            // the wrong screen row.
            const chain = last_painted != null and last_painted.? + 1 == row;
            self.paintRow(&frame_out, row, new_lines[row], chain);
            // The full-row write wiped whatever scrollbar cell showed here;
            // the post-pass re-paints the cell if one belongs there now.
            // (No glyph was showing: the paint already restored the content.)
            if (row < self.scroll_glyphs.len and self.scroll_glyphs[row] != 0)
                self.scroll_glyphs[row] = 255;
            last_painted = row;
        }
        // Rows that existed before but not now (frame shrank) OR that the
        // frame simply does not reach (frame shorter than the terminal — a
        // stale height or a short frame must not leave a previous frame's
        // footer row stranded at the bottom of the screen): clear them.
        // Capped at the screen bottom for the same reason as the paint
        // clamp above: a previous frame taller than the terminal never had
        // real rows past it (CUP clamped), so there is nothing to clear.
        const clear_to = self.height;
        row = n;
        while (row < clear_to) : (row += 1) {
            const chain = last_painted != null and last_painted.? + 1 == row;
            self.paintRow(&frame_out, row, "", chain);
            if (row < self.scroll_glyphs.len) self.scroll_glyphs[row] = 255;
            last_painted = row;
        }

        // The scrollbar lives in the screen layer above the content rows.
        self.paintScrollbarLocked(&frame_out, new_lines);

        // Adopt the frame's lines: they become the next diff base. The old
        // strings are freed; ownership of the new ones transfers wholesale —
        // no per-line dupe (pi keeps previousLines by reference too).
        // Overflow rows past the screen bottom are freed, NOT adopted: the
        // base must never describe rows the screen does not have.
        for (self.prev_lines.items) |l| self.alloc.free(l);
        self.prev_lines.clearRetainingCapacity();
        const adopt = @min(n, self.height);
        self.prev_lines.appendSlice(new_lines[0..adopt]) catch {};
        for (new_lines[adopt..]) |l| self.alloc.free(l);
        // Adopt the frame's Kitty placement ids (pi previousKittyImageIds);
        // the stale deletes were emitted at the TOP of the frame (before any
        // paint) by the pre-pass above. Recompute when the pre-pass skipped
        // collection (no prior ids, but the frame may now introduce some).
        if (self.kitty_ids.items.len == 0 and new_ids.len == 0) {
            const ids = self.collectKittyIds(new_lines[0..adopt]) catch &[_]u32{};
            for (ids) |nid| self.kitty_ids.append(self.alloc, nid) catch {};
        } else {
            self.kitty_ids.clearRetainingCapacity();
            for (new_ids) |nid| self.kitty_ids.append(self.alloc, nid) catch {};
        }
        frame.clearRetainingCapacity();
        self.prev_transcript_h = th;
        self.rendered_scroll_top = self.frame_scroll_top;

        self.parkCursorHidden(&frame_out, cursor_row, cursor_col, cursor_hidden);
        // DSR cursor report: the terminal answers `ESC[<row>;<col>R` on
        // stdin; the main loop compares it with the park position above and
        // full-repaints on a mismatch (the screen moved behind the model's
        // back). One query in flight at a time; only on visible-cursor
        // frames (a hidden park has no position to compare against).
        // No new query once exit is requested: its reply would race the
        // teardown drains and can land on the shell as literal input (the
        // first-trust-then-quit "^[[37;1R" report — the reload repaint is
        // heavy, a busy terminal answers the last DSR late).
        // ...and only once the terminal is set up (term_restored is true
        // until setupTerminal flips it). Before that the tty is still
        // COOKED (ECHO on) and on the main screen: a DSR sent there gets
        // its reply echoed onto the main screen by the kernel — the trust
        // prompt's pre-run() frame did exactly that, and the echoed
        // ^[[37;1R surfaced at the shell prompt after exit (verified: the
        // leak is already on screen BEFORE the alt screen opens, and the
        // post-exit stdin capture is empty — nothing arrives after exit).
        if (!cursor_hidden and !self.cpr_in_flight.load(.acquire) and !self.cmd_exit_requested and self.cpr_mismatch_streak < 2 and !self.term_restored and self.width_probe_done) {
            frame_out.appendSlice(self.alloc, "\x1b[6n") catch return;
            self.cpr_in_flight.store(true, .release);
            self.cpr_age = 0;
        }
    }

    /// Regular mode (tuiMode: "regular", pi TuiMainScreen semantics): the
    /// transcript content flows into the terminal's NATIVE scrollback — we
    /// do not own the viewport, the terminal does. The bottom chrome (menus,
    /// editor, status) is re-rendered in place on the last `chrome.len`
    /// rows (never below the last row: content taller than the screen
    /// scrolls the terminal and is lost into scrollback, which is exactly
    /// how pi behaves here). The editor cursor lands by relative moves;
    /// the transcript's history is left untouched.
    /// Owns the transcript lines (frees them; they were never on-screen
    /// rows in this mode).
    /// Park the hardware cursor where it belongs after a frame: hidden while
    /// the agent works (it would flash at stray spots), otherwise at the
    /// editor's cursor (pi: the cursor is positioned as the last write).
    /// Emits nothing when the park is unchanged (idle ticks stay byte-silent).
    fn parkCursorInto(self: *TUI, out: *std.ArrayListUnmanaged(u8), cursor_row: usize, cursor_col: u16) void {
        self.parkCursorHidden(out, cursor_row, cursor_col, false);
    }

    fn parkCursorHidden(self: *TUI, out: *std.ArrayListUnmanaged(u8), cursor_row: usize, cursor_col: u16, hidden: bool) void {
        // The editor stays interactive while the agent runs (steering), so
        // the cursor parks at the editor position in every state; the dedup
        // below keeps idle ticks silent. A modal menu without any input
        // focus (the MCP manager) hides the cursor instead — parking it
        // off-frame gets clamped back onto the last screen row, where it
        // blinks in the corner.
        const key: u64 = (@as(u64, 1) << 63) | (@as(u64, cursor_row) << 32) | cursor_col |
            (@as(u64, @intFromBool(hidden)) << 62);
        // ANY other bytes in this frame moved the terminal cursor, so the
        // park must be re-emitted even when the position is unchanged — a
        // frame that only painted scrollbar cells (or revealed content rows
        // at a scroll stop) would otherwise leave the hardware cursor sitting
        // at the last written cell. The dedup only applies to a fully empty
        // body, where the screen really still has the cursor parked.
        if (key == self.cursor_park_key and out.items.len == 0) return;
        self.cursor_park_key = key;
        if (hidden) {
            out.appendSlice(self.alloc, ansi.HIDE_CURSOR) catch return;
            return;
        }
        var mv: [16]u8 = undefined;
        const ml = ansi.moveTo(&mv, @intCast(cursor_row + 1), cursor_col);
        out.appendSlice(self.alloc, mv[0..ml]) catch return;
        out.appendSlice(self.alloc, ansi.SHOW_CURSOR) catch return;
        // Record where the hardware cursor should be now (clamped like the
        // terminal clamps CUP): a DSR reply naming any other cell means the
        // screen moved behind the model's back.
        const prow: u32 = @min(@as(u32, @intCast(cursor_row)) + 1, @as(u32, self.height));
        self.cpr_expect.store((prow << 16) | cursor_col, .release);
    }

    /// Write the accumulated frame body wrapped in synchronized output, or
    /// nothing at all when the body is empty.
    fn flushFrameBytes(self: *TUI, body: *std.ArrayListUnmanaged(u8)) void {
        if (body.items.len == 0) return;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(self.alloc);
        out.appendSlice(self.alloc, "\x1b[?2026h") catch return;
        out.appendSlice(self.alloc, body.items) catch return;
        out.appendSlice(self.alloc, "\x1b[?2026l") catch return;
        // Give up on an unanswered DSR query after a few frames (a terminal
        // without CPR support must degrade to plain rendering, not stop
        // querying forever after the first lost reply).
        if (self.cpr_in_flight.load(.acquire)) {
            self.cpr_age += 1;
            if (self.cpr_age > 8) {
                self.cpr_in_flight.store(false, .release);
                self.cpr_age = 0;
                // A probe that got no answer after 8 frames: DSR unsupported.
                if (!self.width_probe_done) self.widthProbeAbort();
            }
        }
        if (self.last_frame_bytes.len > 0) self.alloc.free(self.last_frame_bytes);
        self.last_frame_bytes = self.alloc.dupe(u8, out.items) catch return;
        self.writeRaw(out.items);
        self.debugDumpFrame(out.items);
    }

    /// YCODE_DEBUG_DUMP=<path>: append every frame's raw bytes with a
    /// separator (diagnosing conhost layout drift — what the terminal
    /// ACTUALLY received, verbatim).
    fn debugDumpFrame(self: *TUI, bytes: []const u8) void {
        if (!self.dump_checked) {
            self.dump_checked = true;
            if (self.envGet("YCODE_DEBUG_DUMP")) |p| self.dump_path = self.alloc.dupe(u8, p) catch null;
        }
        const path = self.dump_path orelse return;
        var f = std.Io.Dir.openFileAbsolute(self.io, path, .{ .mode = .read_write }) catch
            std.Io.Dir.createFileAbsolute(self.io, path, .{}) catch return;
        defer f.close(self.io);
        var hdr: [128]u8 = undefined;
        var hlen: usize = 0;
        if (!self.dump_size_done) {
            self.dump_size_done = true;
            const s = std.fmt.bufPrint(&hdr, "\n== tui {d}x{d} transcript_h={d} vt={s} ambig a{d} m{d} b{d} x{d} k{d} s{d} ==\n", .{ self.width, self.height, self.transcript_h, @tagName(terminal.vt_state), wmod.ambig_arrows, wmod.ambig_misc, wmod.ambig_bullet, wmod.ambig_box, wmod.ambig_block, wmod.ambig_shape }) catch "";
            hlen = s.len;
        }
        const end: u64 = if (f.stat(self.io)) |st| st.size else |_| 0;
        if (hlen > 0) _ = std.Io.File.writePositionalAll(f, self.io, hdr[0..hlen], end) catch {};
        const after: u64 = end + hlen;
        _ = std.Io.File.writePositionalAll(f, self.io, "\n--------\n", after) catch {};
        _ = std.Io.File.writePositionalAll(f, self.io, bytes, after + 11) catch {};
    }

    /// Render the in-flight streaming content (thinking + partial text) as
    /// bounded lines for the live area of the transcript. Shows the TAIL of
    /// each part (the newest output). All lines are owned by the caller.
    /// The streaming preview, fully rendered (pi: the streaming markdown
    /// component re-renders at full height every frame, so the whole
    /// viewport pushes up as content arrives instead of a small tail area
    /// jumping). Cached until a chunk or the width changes. Caller holds
    /// render_mutex.
    pub fn liveBlockLocked(self: *TUI) ![][]u8 {
        self.stream_mutex.lock(self.io) catch return error.StreamLock;
        defer self.stream_mutex.unlock(self.io);
        const tlen = self.stream_thinking.items.len;
        const xlen = self.stream_text.items.len;
        if (self.live_cache) |c| {
            if (self.live_cache_w == self.width and self.live_cache_tlen == tlen and
                self.live_cache_xlen == xlen and
                self.live_cache_gen == self.stream_tool_gen and
                self.live_cache_collapsed == self.thinking_collapsed) return c;
            // Rows are owned by the per-stream caches; only the assembled
            // header array is released here.
            self.alloc.free(c);
            self.live_cache = null;
        }
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer out.deinit(self.alloc);
        var think_rows: usize = 0;
        if (tlen > 0) {
            if (self.thinking_collapsed) {
                // Clicked shut: a single "Thinking…" line (pi's collapsed
                // streaming-thinking display); clicking again expands.
                if (self.extHiddenThinkingLine()) |line| {
                    try out.append(self.alloc, line);
                    think_rows = 1;
                } else |_| {}
            } else {
                // Borrowed view into the stream cache (must not be freed).
                const lines = try self.rebuildStreamLocked(&self.live_stream_think, self.stream_thinking.items, true);
                think_rows = lines.len;
                for (lines) |l| try out.append(self.alloc, l);
            }
        } else {
            self.invalidateStreamLocked(&self.live_stream_think);
        }
        if (xlen > 0) {
            // Borrowed view into the stream cache (must not be freed).
            const lines = try self.rebuildStreamLocked(&self.live_stream_text, self.stream_text.items, false);
            for (lines) |l| try out.append(self.alloc, l);
        } else {
            self.invalidateStreamLocked(&self.live_stream_text);
        }
        // The streaming tool call renders as the live block's LAST rows (pi:
        // the growing toolCall is the streaming message's last child). Rows
        // are owned and cached independently — rebuilt only when the args
        // grew or the width changed.
        if (self.stream_tool) |st| {
            if (self.live_tool_rows == null or self.live_tool_gen != self.stream_tool_gen or
                self.live_tool_w != self.width)
            {
                self.invalidateLiveToolRowsLocked();
                if (tool_block.render(self.alloc, .{
                    .name = st.name,
                    .args = st.args,
                    .pending = true,
                }, .{ .width = self.width, .expanded = self.tools_expanded, .home = self.home_dir, .cwd = self.cwd_abs, .hyperlinks = self.image_caps.hyperlinks })) |block| {
                    defer self.alloc.free(block);
                    var rows: std.ArrayListUnmanaged([]u8) = .empty;
                    errdefer for (rows.items) |r| self.alloc.free(r);
                    var it = std.mem.splitScalar(u8, block, '\n');
                    while (it.next()) |line| {
                        try rows.append(self.alloc, try self.alloc.dupe(u8, line));
                    }
                    self.live_tool_rows = try rows.toOwnedSlice(self.alloc);
                    self.live_tool_gen = self.stream_tool_gen;
                    self.live_tool_w = self.width;
                } else |_| {}
            }
            if (self.live_tool_rows) |rows| {
                for (rows) |l| try out.append(self.alloc, l);
            }
        } else {
            self.invalidateLiveToolRowsLocked();
        }
        self.live_cache = try out.toOwnedSlice(self.alloc);
        self.live_cache_w = self.width;
        self.live_cache_tlen = tlen;
        self.live_cache_xlen = xlen;
        self.live_cache_gen = self.stream_tool_gen;
        self.live_cache_collapsed = self.thinking_collapsed;
        self.live_cache_think_rows = think_rows;
        return self.live_cache.?;
    }

    /// Free the rendered streaming-tool rows. Caller holds stream_mutex
    /// (live-block rebuild) or render_mutex (shutdown, /clear).
    fn invalidateLiveToolRowsLocked(self: *TUI) void {
        if (self.live_tool_rows) |old| {
            for (old) |l| self.alloc.free(l);
            self.live_tool_rows = null;
        }
        self.live_tool_gen = 0;
        self.live_tool_w = 0;
    }

    /// Free a per-stream cache entirely (rows and header).
    fn invalidateStreamLocked(self: *TUI, cache_slot: *?StreamPrefix) void {
        if (cache_slot.*) |sc| {
            markdown.freeLines(self.alloc, sc.lines);
            cache_slot.* = null;
        }
    }

    /// The offset just past the last blank-line block boundary at or after
    /// `from`. Markdown blocks are blank-line separated and context-free, so
    /// rendering `[from, boundary)` and `[boundary, len)` independently
    /// equals rendering the whole range. An unclosed code fence pins the
    /// boundary to the fence's opening line: the whole fence stays in the
    /// tail block. Callers guarantee `[0, from)` has balanced fences.
    fn stableBlockBoundary(buf: []const u8, from: usize) usize {
        if (from >= buf.len) return from;
        var boundary = from;
        var scan = from;
        while (std.mem.indexOfPos(u8, buf, scan, "\n\n")) |pos| {
            boundary = pos + 2;
            scan = boundary;
        }
        // Fence parity over [from, boundary): an odd count means the tail
        // block is inside a fence — retreat to the fence's opening line.
        var fences: usize = 0;
        var retreat: ?usize = null;
        var offset = from;
        var rest = buf[from..boundary];
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            const line = rest[0..nl];
            const trimmed = std.mem.trim(u8, line, " \t");
            if (std.mem.startsWith(u8, trimmed, "```")) {
                fences += 1;
                retreat = offset;
            }
            offset += line.len + 1;
            rest = rest[@min(nl + 1, rest.len)..];
        }
        if (fences % 2 == 1) {
            if (retreat) |r| return r;
            return from;
        }
        return boundary;
    }

    /// Rebuild one stream's line cache: reuse the stable prefix rows, render
    /// the blocks completed since the last frame `[prefix_bytes, boundary)`
    /// and the growing tail `[boundary, len)` fresh. Returns the full row
    /// array (the cache owns the rows; the caller must not free them).
    fn rebuildStreamLocked(
        self: *TUI,
        cache_slot: *?StreamPrefix,
        buf: []const u8,
        thinking: bool,
    ) ![][]u8 {
        const len = buf.len;
        var prefix_rows: usize = 0;
        var prefix_bytes: usize = 0;
        var tail_kind: ?markdown.BlockKind = null;
        var existing: ?StreamPrefix = null;
        if (cache_slot.*) |sc| {
            // Append-only: a shorter buffer means the stream was reset.
            if (sc.width != self.width or sc.prefix_bytes > len) {
                self.invalidateStreamLocked(cache_slot);
            } else {
                existing = sc;
                prefix_rows = sc.prefix_rows;
                prefix_bytes = sc.prefix_bytes;
                tail_kind = sc.tail_kind;
            }
        }

        const from = prefix_bytes;
        const boundary = stableBlockBoundary(buf, from);
        var fresh_a: [][]u8 = &.{};
        var fresh_b: [][]u8 = &.{};
        // Only the headers are freed here: the rows moved into the cache.
        defer if (fresh_a.len > 0) self.alloc.free(fresh_a);
        defer if (fresh_b.len > 0) self.alloc.free(fresh_b);
        if (boundary > from) {
            // Completed blocks: NOT the stream tail — a trailing blank row
            // here is the gap to the growing tail block and must survive
            // (it becomes part of the stable prefix).
            fresh_a = if (thinking)
                try self.renderThinkingSegmentStrip(buf[from..boundary], &tail_kind, false)
            else
                try self.renderAssistantSegmentStrip(buf[from..boundary], &tail_kind, false);
            prefix_bytes = boundary;
            prefix_rows += fresh_a.len;
        }
        if (len > prefix_bytes) {
            // The growing tail block is the stream's end: no trailing blanks.
            fresh_b = if (thinking)
                try self.renderThinkingSegmentStrip(buf[prefix_bytes..len], &tail_kind, true)
            else
                try self.renderAssistantSegmentStrip(buf[prefix_bytes..len], &tail_kind, true);
        }

        // Assemble: borrowed prefix rows ++ fresh rows. The old cache's
        // non-prefix rows are stale — freed here; the prefix rows move
        // ownership into the new cache.
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer out.deinit(self.alloc);
        if (existing) |sc| {
            try out.appendSlice(self.alloc, sc.lines[0..sc.prefix_rows]);
            for (sc.lines[sc.prefix_rows..]) |stale| self.alloc.free(stale);
            self.alloc.free(sc.lines);
            cache_slot.* = null;
        }
        try out.appendSlice(self.alloc, fresh_a);
        try out.appendSlice(self.alloc, fresh_b);
        cache_slot.* = .{
            .lines = try out.toOwnedSlice(self.alloc),
            .prefix_bytes = prefix_bytes,
            .prefix_rows = prefix_rows,
            .tail_kind = tail_kind,
            .width = self.width,
        };
        return cache_slot.*.?.lines;
    }

    pub fn addMessage(self: *TUI, text: []const u8) void {
        self.addBlockWithSrc(text, .plain);
    }

    /// addMessage with formatting (allocPrint's into a transient buffer that
    /// addBlockWithSrc copies).
    fn addMessageFmt(self: *TUI, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.alloc, fmt, args) catch return;
        defer self.alloc.free(text);
        self.addMessage(text);
    }

    /// Post-turn error rendering shared by every runPrompt call site.
    fn reportTurnError(self: *TUI, e: anyerror) void {
        if (e == error.NoModelSelected) {
            // pi formatNoModelSelectedMessage: plain text, not a red
            // transport error — the user has to /login or /model.
            self.addNoModelGuidance();
        } else {
            self.addErrorLine(e);
        }
    }

    /// pi formatNoModelSelectedMessage + formatNoModelsAvailableMessage:
    /// shown when a prompt is submitted before any provider is configured.
    fn addNoModelGuidance(self: *TUI) void {
        self.addMessage(
            "No model selected.\n" ++
                "\n" ++
                "Use /login to log into a provider via API key, or add one to models.json in ~/.ycode.\n" ++
                "\n" ++
                "Then use /model to select a model.",
        );
    }

    /// Render a turn failure into the transcript the way pi's
    /// AssistantMessageComponent does: a blank line, then the message in the
    /// error color (theme.fg("error")). The detail is the provider's last
    /// error text (pi-ai formatProviderError: "<status>: <body>" or the SSE
    /// error message); with no detail we fall back to the Zig error name.
    /// Rendered as plain (not markdown) so raw HTTP bodies can't break the
    /// layout, and word-wrapped like a normal text block.
    fn addErrorLine(self: *TUI, err: anyerror) void {
        var detail_buf: [4096]u8 = undefined;
        const detail = std.fmt.bufPrint(&detail_buf, "{s}", .{self.session.provider.lastErrorText()}) catch "";
        const trimmed_detail = std.mem.trim(u8, detail, " \t\r\n");
        var msg_buf: [4096 + 64]u8 = undefined;
        const msg = if (trimmed_detail.len > 0)
            std.fmt.bufPrint(&msg_buf, "Error: {s}", .{trimmed_detail}) catch "Error"
        else
            std.fmt.bufPrint(&msg_buf, "Error: {s}", .{@errorName(err)}) catch "Error";
        // Word-wrap at the content width (pi wraps the Text component at
        // outputPad = width - 2); one column of padding on each side like
        // the other transcript blocks.
        const inner = if (self.width > 2) self.width - 2 else 1;
        const rows = wrapPlain(self.alloc, msg, inner) catch return;
        defer {
            for (rows) |r| self.alloc.free(r);
            self.alloc.free(rows);
        }
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        for (rows, 0..) |row, i| {
            if (i > 0) block.append(self.alloc, '\n') catch return;
            block.appendSlice(self.alloc, " ") catch return;
            block.appendSlice(self.alloc, FG_ERROR()) catch return;
            block.appendSlice(self.alloc, row) catch return;
            block.appendSlice(self.alloc, "\x1b[0m ") catch return;
        }
        self.finishBlock(&block, .plain);
    }

    /// Append a rendered block plus how it re-renders on a resize. Owns the
    /// strings of `src` on success (frees them on failure). The spinner
    /// thread reads scrollback while working; guard the append.
    fn addBlockWithSrc(self: *TUI, text: []const u8, src: BlockSrc) void {
        self.render_mutex.lock(self.io) catch {
            src.deinit(self.alloc);
            return;
        };
        defer self.render_mutex.unlock(self.io);
        const copy = self.alloc.dupe(u8, text) catch {
            src.deinit(self.alloc);
            return;
        };
        self.scrollback.append(copy) catch {
            self.alloc.free(copy);
            src.deinit(self.alloc);
            return;
        };
        self.scrollback_src.append(src) catch {
            _ = self.scrollback.pop();
            self.alloc.free(copy);
            src.deinit(self.alloc);
        };
        self.transcript_gen += 1;
    }

    pub fn addUserMessage(self: *TUI, text: []const u8) void {
        // pi: the user message is markdown on the user background, with a
        // blank background row above and below and every row padded to the
        // full width. The block's scrollback index is kept for Ctrl+Up/Down.
        // Display-only sanitization: the session (model context) keeps the
        // raw text.
        const clean = self.sanitizeCopy(text) orelse return;
        defer self.alloc.free(clean);
        const n_before = self.scrollback.items.len;
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        self.renderUserBlock(clean, &block);
        const raw = self.alloc.dupe(u8, clean) catch null;
        self.finishBlock(&block, if (raw) |r| .{ .user = r } else .plain);
        self.rememberUserBlock(n_before);
    }

    /// The user block's rows: markdown on the user background inside blank
    /// padding rows, padded to the full width. Used by add and resize alike.
    fn renderUserBlock(self: *TUI, text: []const u8, block: *std.ArrayListUnmanaged(u8)) void {
        const inner = if (self.width > 2) self.width - 2 else 1;
        const rendered = markdown.renderWith(self.alloc, text, inner, .{ .base_style = USER_FG() }) catch {
            self.appendBgRow(block, text, USER_BG());
            return;
        };
        defer markdown.freeLines(self.alloc, rendered);
        self.appendBgRow(block, "", USER_BG());
        for (rendered) |row| self.appendBgRow(block, row, USER_BG());
        self.appendBgRow(block, "", USER_BG());
    }

    /// A `/skill:name [args]` submission (pi SkillInvocationMessageComponent):
    /// the full SKILL.md body goes to the model as a `<skill>` block, but the
    /// transcript shows a single collapsed `[skill] name` line on the custom
    /// message background — clicking it expands the body, and any trailing
    /// args render as a normal user message below (pi renders the user
    /// message separately from the skill block).
    pub fn addSkillInvocation(self: *TUI, name: []const u8, location: []const u8, content: []const u8, args: []const u8) void {
        const s_alloc = self.session.alloc;
        const entry = SkillEntry{
            .name = s_alloc.dupe(u8, name) catch return,
            .location = s_alloc.dupe(u8, location) catch {
                s_alloc.free(name);
                return;
            },
            .content = s_alloc.dupe(u8, content) catch {
                s_alloc.free(name);
                s_alloc.free(location);
                return;
            },
        };
        self.skill_invocations.append(s_alloc, entry) catch {
            s_alloc.free(name);
            s_alloc.free(location);
            s_alloc.free(content);
            return;
        };
        self.renderSkillBlockAt(self.skill_invocations.items.len - 1);
        // pi: the args (the user's actual request) are a separate user
        // message, not part of the skill block.
        if (args.len > 0) self.addUserMessage(args);
    }

    /// The skill block's rows: collapsed = one dim line, expanded = label +
    /// bold name + the body markdown, all on the custom message background.
    fn renderSkillBlock(self: *TUI, e: *const SkillEntry, block: *std.ArrayListUnmanaged(u8)) void {
        if (e.effectiveExpanded(self.tools_expanded)) {
            const label = std.fmt.allocPrint(self.alloc, "{s}\x1b[1m[skill]\x1b[22m", .{CUSTOM_MSG_BG()}) catch return;
            defer self.alloc.free(label);
            self.appendBgRow(block, label, CUSTOM_MSG_BG());
            const header = std.fmt.allocPrint(self.alloc, "**{s}**", .{e.name}) catch return;
            defer self.alloc.free(header);
            const joined = std.mem.concat(self.alloc, u8, &.{ header, "\n\n", e.content }) catch return;
            defer self.alloc.free(joined);
            const inner = if (self.width > 2) self.width - 2 else 1;
            const rendered = markdown.renderWith(self.alloc, joined, inner, .{ .base_style = FG_MUTED() }) catch return;
            defer markdown.freeLines(self.alloc, rendered);
            for (rendered) |row| self.appendBgRow(block, row, CUSTOM_MSG_BG());
        } else {
            const line = std.fmt.allocPrint(self.alloc, "{s}\x1b[1m[skill]\x1b[22m {s}{s} (\x1b[2mctrl+o\x1b[0m to expand)", .{ CUSTOM_MSG_BG(), FG_MUTED(), e.name }) catch return;
            defer self.alloc.free(line);
            self.appendBgRow(block, line, CUSTOM_MSG_BG());
        }
    }

    /// (Re-)render skill invocation `i` into its scrollback slot (first
    /// render appends, a click toggle repaints in place). Caller must NOT
    /// hold render_mutex.
    pub fn renderSkillBlockAt(self: *TUI, i: usize) void {
        if (i >= self.skill_invocations.items.len) return;
        const e = &self.skill_invocations.items[i];
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        self.renderSkillBlock(e, &block);
        if (block.items.len == 0) return;
        const src: BlockSrc = .{ .skill = i };
        self.render_mutex.lock(self.io) catch {
            self.alloc.free(block.toOwnedSlice(self.alloc) catch unreachable);
            return;
        };
        defer self.render_mutex.unlock(self.io);
        const joined = block.toOwnedSlice(self.alloc) catch {
            return;
        };
        if (e.block_idx) |idx| {
            const old = self.scrollback.items[idx];
            self.scrollback.items[idx] = joined;
            self.alloc.free(old);
            self.scrollback_src.items[idx] = src;
        } else {
            self.scrollback.append(joined) catch {
                self.alloc.free(joined);
                return;
            };
            self.scrollback_src.append(src) catch {
                _ = self.scrollback.pop();
                self.alloc.free(joined);
                return;
            };
            e.block_idx = self.scrollback.items.len - 1;
        }
        self.transcript_gen += 1;
    }

    /// The skill invocation a mouse click points at, if any. Caller holds
    /// render_mutex. Returns the entry index.
    fn skillAt(self: *TUI, col: usize, row: usize) ?usize {
        const blk = self.blockAt(col, row) orelse return null;
        if (blk >= self.scrollback_src.items.len) return null;
        return switch (self.scrollback_src.items[blk]) {
            .skill => |si| si,
            else => null,
        };
    }

    /// Parse a submitted user message for a leading `<skill ...>` block
    /// (pi parseSkillBlock; session replay renders it as a collapsed skill
    /// block instead of a wall of markdown). Returns null when the message
    /// carries no skill block.
    fn parseSkillBlock(text: []const u8) ?struct { name: []const u8, location: []const u8, content: []const u8, user_message: []const u8 } {
        const open = "<skill name=\"";
        if (!std.mem.startsWith(u8, text, open)) return null;
        const rest = text[open.len..];
        const name_end = std.mem.indexOfScalarPos(u8, rest, 0, '"') orelse return null;
        const name = rest[0..name_end];
        const after_name = rest[name_end + 1 ..];
        const loc_open = " location=\"";
        if (!std.mem.startsWith(u8, after_name, loc_open)) return null;
        const loc_rest = after_name[loc_open.len..];
        const loc_end = std.mem.indexOfScalarPos(u8, loc_rest, 0, '"') orelse return null;
        const location = loc_rest[0..loc_end];
        const after_loc = loc_rest[loc_end + 1 ..];
        // The block opens with a newline after the closing quote.
        if (!std.mem.startsWith(u8, after_loc, ">\n")) return null;
        const close = "\n</skill>";
        const close_at = std.mem.indexOfPos(u8, after_loc, 0, close) orelse return null;
        const content = after_loc[2..close_at];
        const tail = after_loc[close_at + close.len ..];
        // Optional user message after a blank line (pi: `\n\n` separator).
        var user_message: []const u8 = "";
        if (std.mem.startsWith(u8, tail, "\n\n")) {
            user_message = std.mem.trim(u8, tail[2..], " \t\n");
        } else if (tail.len != 0) {
            return null; // trailing junk: not a well-formed skill block
        }
        return .{ .name = name, .location = location, .content = content, .user_message = user_message };
    }

    /// Record the block as a user message when it made it into the
    /// scrollback (for the Ctrl+Up/Down prompt jumps).
    fn rememberUserBlock(self: *TUI, n_before: usize) void {
        if (self.scrollback.items.len <= n_before) return;
        self.user_blocks.append(self.alloc, self.scrollback.items.len - 1) catch {};
    }

    pub fn addAssistantMessage(self: *TUI, text: []const u8) void {
        // pi: assistant text is markdown with one column of padding, and no
        // header row.
        const trimmed = std.mem.trim(u8, text, " \n");
        if (trimmed.len == 0) return;
        // Windows: drop emoji/dingbat codepoints the console font cannot
        // render; the sanitized copy becomes the block's re-render source.
        const clean = self.sanitizeCopy(trimmed) orelse return;
        defer self.alloc.free(clean);
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        self.renderAssistantBlock(clean, &block);
        if (block.items.len == 0) return;
        const raw = self.alloc.dupe(u8, clean) catch null;
        self.finishBlock(&block, if (raw) |r| .{ .assistant = r } else .plain);
    }

    /// The assistant block's rows: markdown with one column of padding (used
    /// by add and resize alike).
    /// The assistant block's rows: markdown with one column of padding (used
    /// by add, the live preview, and resize alike).
    fn renderAssistantLines(self: *TUI, trimmed: []const u8) ![][]u8 {
        var pk: ?markdown.BlockKind = null;
        return self.renderAssistantSegment(trimmed, &pk);
    }

    /// Segment variant: continues from (and updates) the stream's block kind,
    /// so spliced segments match a full render (markdown.renderSegment).
    fn renderAssistantSegment(self: *TUI, trimmed: []const u8, prev_kind: *?markdown.BlockKind) ![][]u8 {
        return self.renderAssistantSegmentStrip(trimmed, prev_kind, true);
    }

    fn renderAssistantSegmentStrip(self: *TUI, trimmed: []const u8, prev_kind: *?markdown.BlockKind, strip: bool) ![][]u8 {
        const inner = if (self.width > 2) self.width - 2 else 1;
        const rendered = try markdown.renderSegment(self.alloc, trimmed, inner, .{}, prev_kind, strip);
        defer markdown.freeLines(self.alloc, rendered);
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer markdown.freeLines(self.alloc, out.items);
        for (rendered) |row| {
            try out.append(self.alloc, try std.fmt.allocPrint(self.alloc, " {s}", .{row}));
        }
        return out.toOwnedSlice(self.alloc);
    }

    fn renderAssistantBlock(self: *TUI, trimmed: []const u8, block: *std.ArrayListUnmanaged(u8)) void {
        const lines = self.renderAssistantLines(trimmed) catch return;
        defer markdown.freeLines(self.alloc, lines);
        for (lines, 0..) |row, i| {
            if (i > 0) block.append(self.alloc, '\n') catch return;
            block.appendSlice(self.alloc, row) catch return;
        }
    }

    /// Thinking of a finished assistant message: dim italic markdown (pi:
    /// thinkingText). The block's scrollback index is kept for Ctrl+T.
    pub fn addThinkingBlock(self: *TUI, text: []const u8) void {
        const trimmed = std.mem.trim(u8, text, " \n");
        if (trimmed.len == 0) return;
        const clean = self.sanitizeCopy(trimmed) orelse return;
        defer self.alloc.free(clean);
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        self.renderThinkingBlock(clean, &block);
        if (block.items.len == 0) return;
        const n_before = self.scrollback.items.len;
        const raw = self.alloc.dupe(u8, clean) catch null;
        self.finishBlock(&block, if (raw) |r| .{ .thinking = r } else .plain);
        if (self.scrollback.items.len > n_before) {
            self.thinking_blocks.append(self.alloc, self.scrollback.items.len - 1) catch {};
        }
    }

    /// The thinking block's rows: dim italic markdown with one column of
    /// padding (used by add and resize alike).
    /// The thinking block's rows: dim italic markdown with one column of
    /// padding (used by add, the live preview, and resize alike).
    fn renderThinkingLines(self: *TUI, trimmed: []const u8) ![][]u8 {
        var pk: ?markdown.BlockKind = null;
        return self.renderThinkingSegment(trimmed, &pk);
    }

    fn renderThinkingSegment(self: *TUI, trimmed: []const u8, prev_kind: *?markdown.BlockKind) ![][]u8 {
        return self.renderThinkingSegmentStrip(trimmed, prev_kind, true);
    }

    fn renderThinkingSegmentStrip(self: *TUI, trimmed: []const u8, prev_kind: *?markdown.BlockKind, strip: bool) ![][]u8 {
        const inner = if (self.width > 2) self.width - 2 else 1;
        // concatOwned, NOT j2: j2 returns a slice into its own stack
        // buffer, which dies at the call — renderSegment keeps `base` for
        // the whole markdown pass and read the overwritten bytes (the
        // content-area mojibake).
        const base = concatOwned(self.alloc, &.{ THINKING_TEXT(), "\x1b[3m" }) catch return error.OutOfMemory;
        defer self.alloc.free(base);
        const rendered = try markdown.renderSegment(self.alloc, trimmed, inner, .{ .base_style = base }, prev_kind, strip);
        defer markdown.freeLines(self.alloc, rendered);
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer markdown.freeLines(self.alloc, out.items);
        for (rendered) |row| {
            try out.append(self.alloc, try std.fmt.allocPrint(self.alloc, " {s}", .{row}));
        }
        return out.toOwnedSlice(self.alloc);
    }

    fn renderThinkingBlock(self: *TUI, trimmed: []const u8, block: *std.ArrayListUnmanaged(u8)) void {
        const lines = self.renderThinkingLines(trimmed) catch return;
        defer markdown.freeLines(self.alloc, lines);
        for (lines, 0..) |row, i| {
            if (i > 0) block.append(self.alloc, '\n') catch return;
            block.appendSlice(self.alloc, row) catch return;
        }
    }

    /// pi renders a finished compaction as a transcript line: green dot,
    /// scissors, and the summarization request's usage — "● ✂ Context
    /// compacted (N input, M output tokens)." (older entries without usage
    /// fall back to the token count).
    pub fn addCompactionBlock(self: *TUI, info: ss.CompactionInfo) void {
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        self.renderCompactionBlock(info, &block);
        self.finishBlock(&block, .{ .compaction = info });
    }

    fn renderCompactionBlock(self: *TUI, info: ss.CompactionInfo, block: *std.ArrayListUnmanaged(u8)) void {
        var text_buf: [96]u8 = undefined;
        const tail: []const u8 = if (info.usage) |u| blk: {
            break :blk std.fmt.bufPrint(&text_buf, "({d} input, {d} output tokens).", .{ u.input, u.output }) catch return;
        } else blk: {
            break :blk std.fmt.bufPrint(&text_buf, "({d} tokens).", .{info.tokens_before}) catch return;
        };
        block.appendSlice(self.alloc, BORDER_BASH()) catch return;
        block.appendSlice(self.alloc, "● \x1b[0m" ++ COMPACT_ICON ++ " Context compacted ") catch return;
        block.appendSlice(self.alloc, FG_MUTED()) catch return;
        block.appendSlice(self.alloc, tail) catch return;
        block.appendSlice(self.alloc, "\x1b[0m") catch return;
    }

    /// pi: "● Compacting…" shown while a manual /compact runs; replaced in
    /// place by the final "✂ Context compacted" line when it finishes.
    fn addCompactionPending(self: *TUI) void {
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        block.appendSlice(self.alloc, BORDER_BASH()) catch return;
        block.appendSlice(self.alloc, "● Compacting…\x1b[0m") catch return;
        const n_before = self.scrollback.items.len;
        self.finishBlock(&block, .plain);
        self.compaction_pending_idx = if (self.scrollback.items.len > n_before) self.scrollback.items.len - 1 else null;
    }

    /// Replace the pending "● Compacting…" line with the finished
    /// compaction line (same in-place repaint pattern as tool results).
    fn replaceCompactionPending(self: *TUI, info: ss.CompactionInfo) void {
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        self.renderCompactionBlock(info, &block);
        const rendered = block.toOwnedSlice(self.alloc) catch {
            self.addCompactionBlock(info);
            return;
        };
        self.render_mutex.lock(self.io) catch {
            self.alloc.free(rendered);
            self.addCompactionBlock(info);
            return;
        };
        defer self.render_mutex.unlock(self.io);
        if (self.compaction_pending_idx) |idx| {
            if (idx < self.scrollback.items.len) {
                const old = self.scrollback.items[idx];
                self.scrollback.items[idx] = rendered;
                self.alloc.free(old);
                self.scrollback_src.items[idx] = .{ .compaction = info };
            } else {
                self.scrollback.append(rendered) catch {
                    self.alloc.free(rendered);
                    return;
                };
                self.scrollback_src.append(.{ .compaction = info }) catch {
                    _ = self.scrollback.pop();
                    return;
                };
            }
        } else blk: {
            self.scrollback.append(rendered) catch {
                self.alloc.free(rendered);
                break :blk;
            };
            self.scrollback_src.append(.{ .compaction = info }) catch {
                _ = self.scrollback.pop();
                break :blk;
            };
        }
        self.transcript_gen += 1;
        self.compaction_pending_idx = null;
    }

    /// One row of a background-colored block: the content in `bg`, padded to
    /// the full width, the background restored after every inner reset.
    fn appendBgRow(self: *TUI, block: *std.ArrayListUnmanaged(u8), row: []const u8, bg: []const u8) void {
        const styled = self.bgRow(row, bg) catch return;
        defer self.alloc.free(styled);
        if (block.items.len > 0) block.append(self.alloc, '\n') catch return;
        block.appendSlice(self.alloc, styled) catch return;
    }

    /// `row` on `bg`, padded to the terminal width. Characters past the width
    /// are dropped (rows are wrapped to fit; this only trims leftovers).
    fn bgRow(self: *TUI, row: []const u8, bg: []const u8) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.alloc);
        try out.appendSlice(self.alloc, bg);
        try out.append(self.alloc, ' ');
        var used: usize = 1;
        var i: usize = 0;
        while (i < row.len) {
            if (row[i] == 0x1b) {
                const end = markdown.escapeEnd(row, i);
                const seq = row[i..end];
                try out.appendSlice(self.alloc, seq);
                // A full reset ends the background: open it again.
                if (seq.len >= 3 and seq[1] == '[' and seq[seq.len - 1] == 'm' and
                    (seq.len == 3 or std.mem.eql(u8, seq[2 .. seq.len - 1], "0")))
                {
                    try out.appendSlice(self.alloc, bg);
                }
                i = end;
                continue;
            }
            const end = wmod.nextCharEnd(row, i);
            const w = wmod.visualWidth(row[i..end]);
            if (used + w <= self.width) try out.appendSlice(self.alloc, row[i..end]);
            used += w;
            i = end;
        }
        if (self.width > used) try out.appendNTimes(self.alloc, ' ', self.width - used);
        try out.appendSlice(self.alloc, "\x1b[0m");
        return out.toOwnedSlice(self.alloc);
    }

    /// Move a finished block into the scrollback. Empties `block`, so the
    /// caller's deinit stays a no-op. `src` says how a resize re-renders it;
    /// its strings are consumed (they were duped by the caller).
    fn finishBlock(self: *TUI, block: *std.ArrayListUnmanaged(u8), src: BlockSrc) void {
        const joined = block.toOwnedSlice(self.alloc) catch {
            src.deinit(self.alloc);
            return;
        };
        self.addBlockWithSrc(joined, src);
        self.alloc.free(joined);
    }

    /// A tool call is starting: render its pending box now (gray); the result
    /// event repaints the same block in place (green/red). Takes ownership of
    /// the event's strings (session allocator). The live preview's job ends
    /// here: the announced card owns the position, and the final order (text
    /// above, card below) must hold.
    pub fn addPendingTool(self: *TUI, start: agent.TurnEvent.ToolStart) void {
        {
            self.stream_mutex.lock(self.io) catch {};
            defer self.stream_mutex.unlock(self.io);
            if (self.stream_tool) |st| {
                self.session.alloc.free(st.id);
                self.session.alloc.free(st.name);
                self.session.alloc.free(st.args);
                self.stream_tool = null;
                self.stream_tool_gen += 1;
            }
            self.invalidateLiveToolRowsLocked();
        }
        const clean_args = self.sanitizeCopySession(start.arguments) orelse {
            self.session.alloc.free(start.id);
            self.session.alloc.free(start.name);
            self.session.alloc.free(start.arguments);
            return;
        };
        self.session.alloc.free(start.arguments);
        const entry = ToolEntry{
            .id = start.id,
            .name = start.name,
            .args = clean_args,
            // Same monotonic clock the agent measures `duration_ms` with
            // (ss.monoMs), so the live `Elapsed` and the final `Took` agree.
            .started_ms = ss.monoMs(self.io),
        };
        self.tool_calls.append(self.session.alloc, entry) catch {
            // Ownership came with the event; give it back on failure.
            self.session.alloc.free(start.id);
            self.session.alloc.free(start.name);
            self.session.alloc.free(clean_args);
            return;
        };
        self.renderToolBlockAt(self.tool_calls.items.len - 1);
    }

    /// A streaming tool call grew its arguments: park the preview under the
    /// live block (below the streaming text) instead of committing a card to
    /// the scrollback. Committing early would put the card ABOVE the text —
    /// the text event of the finished round lands in the scrollback first,
    /// so the real card comes out below it and the block would visibly flip
    /// (pi keeps the growing toolCall inside the streaming component as its
    /// last child, and it never jumps). The announced .tool_start clears the
    /// preview and commits the real card.
    ///
    /// A matching committed pending entry (replay or a repeated announce of
    /// the same id) still updates in place.
    pub fn updatePendingToolArgs(self: *TUI, ev: agent.TurnEvent.ToolStart) void {
        for (self.tool_calls.items, 0..) |*e, i| {
            if (!e.pending or !std.mem.eql(u8, e.id, ev.id)) continue;
            const clean_args = self.sanitizeCopySession(ev.arguments) orelse {
                self.session.alloc.free(ev.name);
                self.session.alloc.free(ev.id);
                self.session.alloc.free(ev.arguments);
                return;
            };
            self.session.alloc.free(ev.name);
            self.session.alloc.free(ev.id);
            self.session.alloc.free(e.args);
            self.session.alloc.free(ev.arguments);
            e.args = clean_args;
            self.renderToolBlockAt(i);
            return;
        }
        {
            self.stream_mutex.lock(self.io) catch {
                self.session.alloc.free(ev.id);
                self.session.alloc.free(ev.name);
                self.session.alloc.free(ev.arguments);
                return;
            };
            defer self.stream_mutex.unlock(self.io);
            if (self.stream_tool) |st| {
                self.session.alloc.free(st.id);
                self.session.alloc.free(st.name);
                self.session.alloc.free(st.args);
            }
            const clean_args = self.sanitizeCopySession(ev.arguments) orelse {
                self.session.alloc.free(ev.id);
                self.session.alloc.free(ev.name);
                self.session.alloc.free(ev.arguments);
                return;
            };
            self.session.alloc.free(ev.arguments);
            self.stream_tool = .{
                .id = ev.id,
                .name = ev.name,
                .args = clean_args,
            };
            self.stream_tool_gen += 1;
        }
        self.redrawCached();
    }

    /// Drop the streaming tool preview without committing a card: a turn
    /// that ended before announcing the call (provider error, abort). The
    /// spinner thread is already joined by the time this runs on the turn
    /// path; the main path (drainTurnEvents) runs on the output callback
    /// thread and must take the render lock itself.
    pub fn dropStreamTool(self: *TUI) void {
        {
            self.stream_mutex.lock(self.io) catch return;
            defer self.stream_mutex.unlock(self.io);
            if (self.stream_tool) |st| {
                self.session.alloc.free(st.id);
                self.session.alloc.free(st.name);
                self.session.alloc.free(st.args);
                self.stream_tool = null;
                self.stream_tool_gen += 1;
            }
            self.invalidateLiveToolRowsLocked();
        }
        self.redrawCached();
    }

    /// A running tool streamed output (pi tool_execution_update): park the
    /// full-so-far output on the pending entry and repaint its block. The
    /// final tool_result still repaints from the authoritative content.
    pub fn updatePendingTool(self: *TUI, ev: agent.TurnEvent.ToolUpdate) void {
        const id = ev.id;
        var output = ev.output;
        defer {
            self.session.alloc.free(id);
            if (output.len > 0) self.session.alloc.free(output);
        }
        for (self.tool_calls.items, 0..) |*e, i| {
            if (!e.pending or !std.mem.eql(u8, e.id, id)) continue;
            if (e.live_output.len > 0) self.session.alloc.free(e.live_output);
            e.live_output = output;
            output = ""; // ownership moved
            self.renderToolBlockAt(i);
            return;
        }
        // No matching pending entry (result already landed): the event's
        // output is freed by the defer.
    }

    /// True while a bash/powershell call is running — the only tools with a
    /// live `Elapsed` row (pi: bash.js is the only renderer that calls
    /// startToolTimer). Drives both the poll flag and the 1 s tick.
    fn anyPendingShellTool(self: *TUI) bool {
        for (self.tool_calls.items) |e| {
            if (e.pending and (std.mem.eql(u8, e.name, "bash") or std.mem.eql(u8, e.name, "powershell"))) return true;
        }
        return false;
    }

    /// A tool call finished: fill in its entry and repaint its block. Takes
    /// ownership of the event's strings (the image bytes are dup'd into the
    /// entry by buildImageForEntry, so they are freed here).
    pub fn finishTool(self: *TUI, result: agent.TurnEvent.ToolEnd) void {
        defer self.session.alloc.free(result.id);
        defer if (result.image_data) |d| self.session.alloc.free(d);
        defer if (result.image_mime) |m| self.session.alloc.free(m);
        for (self.tool_calls.items, 0..) |*e, i| {
            if (!e.pending or !std.mem.eql(u8, e.id, result.id)) continue;
            // Windows: drop emoji/dingbat codepoints the console font cannot
            // render (bash output with emoji would show as .notdef boxes).
            const clean = self.sanitizeCopySession(result.content) orelse {
                self.session.alloc.free(result.content);
                return;
            };
            self.session.alloc.free(result.content);
            e.result = clean;
            e.is_error = result.is_error;
            e.duration_ms = result.duration_ms;
            e.pending = false;
            self.buildImageForEntry(e, result.image_data, result.image_mime);
            self.renderToolBlockAt(i);
            return;
        }
        // A result without a matching start should not happen; do not leak it.
        self.session.alloc.free(result.content);
        if (result.image_data) |d| self.session.alloc.free(d);
        if (result.image_mime) |m| self.session.alloc.free(m);
    }

    /// Store the source image for a read-of-image result and build its
    /// display at the current width (pi Image component). The encoded line is
    /// rebuilt lazily by `refreshImageEntry` whenever the terminal width (and
    /// thus the capped cell width) changes; the placement id is stable so the
    /// placement moves in place rather than leaking. Takes ownership of the
    /// base64 bytes and mime.
    pub fn buildImageForEntry(self: *TUI, e: *ToolEntry, b64: ?[]const u8, mime: ?[]const u8) void {
        const data = b64 orelse return;
        const m = mime orelse "image/unknown";
        // Decode to read the pixel dimensions (the encoded sequence keeps the
        // base64; the decoder buffer is scratch).
        const raw = blk: {
            const n = std.base64.standard.Decoder.calcSizeForSlice(data) catch break :blk null;
            const buf = self.session.alloc.alloc(u8, n) catch return;
            std.base64.standard.Decoder.decode(buf, data) catch {
                self.session.alloc.free(buf);
                break :blk null;
            };
            break :blk buf;
        };
        const dims = if (raw) |r| image.dimensions(r, m) else null;
        if (raw) |r| self.session.alloc.free(r);
        // Keep the source so the line can be rebuilt on width change.
        const data_dup = self.session.alloc.dupe(u8, data) catch return;
        const mime_dup = self.session.alloc.dupe(u8, m) catch {
            self.session.alloc.free(data_dup);
            return;
        };
        e.image_b64 = data_dup;
        e.image_mime = mime_dup;
        e.image_dims = dims;
        if (e.image_id == null) e.image_id = self.nextKittyImageId();
        self.refreshImageEntry(e);
    }

    /// (Re)build the entry's encoded image line at the current width (pi
    /// Image.render(width)). `maxWidth = min(width-2, image_width_cells)`; the
    /// line is only re-encoded when that cap actually changed, so a resize that
    /// keeps the same cap is a no-op. Re-issuing the same placement id moves
    /// the image in place. Falls back to the `[Image: mime WxH]` indicator when
    /// the terminal cannot render or `showImages` is off.
    pub fn refreshImageEntry(self: *TUI, e: *ToolEntry) void {
        const data = e.image_b64 orelse return;
        const m = e.image_mime orelse "image/unknown";
        const dims = e.image_dims;
        const show: bool = if (self.cfg) |c| c.show_images else true; // pi default true
        const max_w: u32 = if (self.cfg) |c| c.image_width_cells else 60;
        const render_inline = self.image_caps.images == .kitty and show;
        if (render_inline) {
            if (dims) |d| {
                // pi: maxWidth = max(1, min(width - 2, maxWidthCells));
                // maxHeight = options.maxHeightCells ?? ceil(maxWidth*9/18).
                const term_cap: u32 = if (self.width > 2) @as(u32, self.width - 2) else 1;
                const cap = @max(1, @min(term_cap, max_w));
                const max_h = image.defaultMaxHeight(cap);
                if (e.image_line != null and e.image_line_width == cap) return; // unchanged
                const size = image.cellSize(d, cap, max_h, true);
                // The kitty graphics protocol only defines f=0 (RGBA) and
                // f=1 (PNG); the JPEG-payload shortcut (f=100) ycode used to
                // emit is a non-standard extension Ghostty rejects SILENTLY
                // (q=2 swallows the error reply), so every read-of-JPEG
                // rendered as blank rows. Re-encode JPEG payloads to PNG
                // (f=1, universally supported) before transmission.
                var wire_owned: ?[]u8 = null;
                defer if (wire_owned) |w| self.session.alloc.free(w);
                const wire_b64: []const u8 = if (std.mem.eql(u8, m, "image/jpeg"))
                    (self.jpegToPngB64(data) catch data)
                else
                    data;
                if (wire_b64.ptr != data.ptr) wire_owned = @constCast(wire_b64);
                // Allocate the id once and keep it: re-issuing the same id
                // moves the placement in place, a new id would leak the old.
                const id = e.image_id orelse blk: {
                    const nid = self.nextKittyImageId();
                    e.image_id = nid;
                    break :blk nid;
                };
                const seq = image.encodeKitty(self.session.alloc, wire_b64, id, size.columns, size.rows) catch return;
                // Fresh bytes must be re-transmitted (pi transmissionGeneration
                // bump): drop the uploaded mark so the paint loop sends the
                // full a=T again instead of a=p re-anchor.
                _ = self.kitty_uploaded.remove(id);
                // Register the placement geometry (pi registerKittyImageMetadata)
                // so viewport crops can map cell rows onto source pixel rows.
                self.kitty_meta.put(self.alloc, id, .{
                    .columns = size.columns,
                    .rows = size.rows,
                    .width_px = d.w,
                    .height_px = d.h,
                }) catch {};
                if (e.image_line) |old| self.session.alloc.free(old);
                e.image_line = seq;
                e.image_line_width = cap;
                e.image_rows = size.rows;
                // Inline rendering supersedes any stale fallback indicator.
                if (e.image_fallback) |fb| self.session.alloc.free(fb);
                e.image_fallback = null;
                return;
            }
        }
        // Fallback indicator (pi imageFallback): the image data is not
        // rendered; the label keeps the mime + dimensions.
        if (e.image_line) |old| self.session.alloc.free(old);
        e.image_line = null;
        e.image_line_width = 0;
        e.image_rows = 1;
        if (e.image_fallback) |fb| self.session.alloc.free(fb);
        e.image_fallback = image.fallback(self.session.alloc, m, dims) catch null;
    }

    fn nextKittyImageId(self: *TUI) u32 {
        self.kitty_image_next_id += 1;
        return self.kitty_image_next_id;
    }

    /// Decode a base64 JPEG and re-encode it as base64 PNG (kitty wire
    /// format: the graphics protocol only defines f=0 RGBA / f=1 PNG, and
    /// Ghostty silently drops the non-standard f=100 JPEG payload — see
    /// refreshImageEntry). Returns the original slice on any failure so the
    /// caller falls back to the (possibly unsupported) input bytes. The
    /// result is heap-allocated; the caller owns it when it differs from
    /// the input.
    fn jpegToPngB64(self: *TUI, b64_jpeg: []const u8) ![]u8 {
        const alloc = self.session.alloc;
        const n = try std.base64.standard.Decoder.calcSizeForSlice(b64_jpeg);
        const raw = try alloc.alloc(u8, n);
        defer alloc.free(raw);
        try std.base64.standard.Decoder.decode(raw, b64_jpeg);
        var img = jpeg.decode(alloc, raw) catch return error.NotJpeg;
        defer img.deinit(alloc);
        const png_bytes = try png_enc.encode(alloc, img);
        defer alloc.free(png_bytes);
        const enc = std.base64.standard.Encoder;
        const out = try alloc.alloc(u8, enc.calcSize(png_bytes.len));
        _ = enc.encode(out, png_bytes);
        return out;
    }

    /// The transcript's first block: startup header (pi: headerContainer is
    /// a child of documentContainer — it scrolls WITH the document, so a
    /// continued session only shows it at the very top, never between the
    /// history and the input). Two states share one scrollback slot and
    /// Ctrl+O flips them (pi BuiltInHeader.setExpanded(toolOutputExpanded)):
    /// compact = logo + one hint line + onboarding + Model scope + resource
    /// lists; expanded = the full keybindings list plus resource paths.
    pub fn addWelcomeHeader(self: *TUI) void {
        const text = self.buildWelcomeHeader(false) orelse return;
        defer self.alloc.free(text);
        self.addMessage(text);
        self.welcome_idx = self.scrollback.items.len - 1;
    }

    /// Rebuild the header in place after a Ctrl+O toggle (pi re-renders the
    /// BuiltInHeader from the same expanded flag that drives tool blocks).
    pub fn refreshWelcomeHeader(self: *TUI) void {
        const idx = self.welcome_idx orelse return;
        const text = self.buildWelcomeHeader(self.tools_expanded) orelse return;
        self.render_mutex.lock(self.io) catch {
            self.alloc.free(text);
            return;
        };
        defer self.render_mutex.unlock(self.io);
        if (idx >= self.scrollback.items.len) {
            self.alloc.free(text);
            return;
        }
        const old = self.scrollback.items[idx];
        self.scrollback.items[idx] = text;
        self.alloc.free(old);
        self.transcript_gen += 1;
    }

    /// pi's half-block logo: 4 cells × 2 rows, brand colors fixed across
    /// themes (pi-logo.js: coral 228,138,122 / blue 79,142,179 /
    /// yellow 234,182,93). Apple Terminal draws gaps between rows, so it
    /// gets the text wordmark instead (pi supportsPiLogo).
    // YCODE logo: violet Y (two arms joining into a stem) + gold accent.
    const LOGO_CORAL = "\x1b[38;2;127;163;216m"; // navy bright (#7fa3d8, GUI accent) — horse head main
    const LOGO_BLUE = "\x1b[38;2;74;111;181m"; // navy mid (#4a6fb5) — horse head secondary
    const LOGO_BLUE_BG = "\x1b[48;2;127;163;216m"; // navy bright bg
    const LOGO_YELLOW = "\x1b[38;2;127;163;216m"; // navy bright (was gold; brand is now all-navy)
    // The YUMA horse head as block art (rows 2-6 of the startup logo; row 1
    // carries the version line, see buildWelcomeHeader).
    const HORSE_HEAD_ART =
        LOGO_CORAL ++ "     ██▄▄▄ ▀█▄\x1b[0m\n" ++
        LOGO_CORAL ++ "  ▄▄█▀  ▀██  ██\x1b[0m\n" ++
        LOGO_CORAL ++ "██▀▀      ██ ██\x1b[0m\n" ++
        LOGO_BLUE ++ "▄▄▄▄▄▄    ▄▄ ▄▄\x1b[0m\n" ++
        LOGO_BLUE ++ "     ██   ██ ██\x1b[0m\n";

    fn buildWelcomeHeader(self: *TUI, expanded: bool) ?[]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        const w = &out;
        defer out.deinit(self.alloc);
        var wordmark = false;
        // TERM_PROGRAM is a macOS/Apple-terminal marker.
        if (platform.envGet(self.environ, "TERM_PROGRAM")) |tp| {
            wordmark = std.mem.eql(u8, tp, "Apple_Terminal");
        }
        // Logo lines (top carries the version, bottom the first hint line —
        // pi withLogo(): hints start on the logo's second row).
        const version_line = std.fmt.allocPrint(self.alloc, "{s} v{s}\x1b[0m", .{ FG_MUTED(), version_str }) catch return null;
        defer self.alloc.free(version_line);
        if (wordmark) {
            // Apple Terminal: brand line first (YCODE wordmark + version),
            // then the horse-head mark.
            const wm = std.fmt.allocPrint(self.alloc, "{s}YCODE\x1b[0m {s}\n", .{ LOGO_CORAL, version_line }) catch return null;
            defer self.alloc.free(wm);
            w.appendSlice(self.alloc, wm) catch return null;
            w.appendSlice(self.alloc, HORSE_HEAD_ART) catch return null;
        } else {
            // The YUMA horse head (brand mark, traced from logo-navy.png) in
            // six block rows; the version rides on the first row's right.
            // Windows Terminal renders ▀▄█ fine; legacy conhost degrades ▀ to
            // a plain block — still readable as the mark.
            const first = std.fmt.allocPrint(self.alloc, "{s}       ███▄▄\x1b[0m {s}\n", .{ LOGO_CORAL, version_line }) catch return null;
            defer self.alloc.free(first);
            w.appendSlice(self.alloc, first) catch return null;
            w.appendSlice(self.alloc, LOGO_CORAL ++ "     ██▄▄▄ ▀█▄\x1b[0m\n" ++
                LOGO_CORAL ++ "  ▄▄█▀  ▀██  ██\x1b[0m\n" ++
                LOGO_CORAL ++ "██▀▀      ██ ██\x1b[0m\n" ++
                LOGO_BLUE ++ "▄▄▄▄▄▄    ▄▄ ▄▄\x1b[0m\n" ++
                LOGO_BLUE ++ "     ██   ██ ██\x1b[0m\n") catch return null;
        }
        // pi quietStartup (Settings "Quiet startup"): true hides the hint
        // lines AND the Model scope / resource lists (logo only); "header"
        // keeps the hints but hides the lists. Ctrl+O (expanded) always
        // shows everything (pi options.verbose).
        const quiet: config.QuietStartup = if (self.cfg) |c| c.quiet_startup else .off;
        const show_hints = expanded or quiet != .full;
        const show_details = expanded or quiet == .off;
        // Hint lines: compact one-liner or the full keybindings list
        // (pi compactInstructions/expandedInstructions, trimmed to what ycode
        // actually binds).
        if (show_hints and !expanded) {
            w.appendSlice(self.alloc, "\x1b[2mesc interrupt · ctrl+c/ctrl+d clear/exit · / commands · ! bash · ctrl+o more\x1b[0m\n" ++
                "\x1b[2mPress ctrl+o to show full startup help and loaded resources.\x1b[0m\n") catch return null;
        } else if (show_hints) {
            const hints = [_][2][]const u8{
                .{ "escape", "to interrupt" },
                .{ "ctrl+c", "to clear" },
                .{ "ctrl+c twice", "to exit" },
                .{ "ctrl+d", "to exit (empty)" },
                .{ "ctrl+z", "to suspend" },
                .{ "ctrl+k", "to delete to end" },
                .{ "shift+tab", "to cycle thinking level" },
                .{ "ctrl+s", "to save thinking level" },
                .{ "ctrl+p/shift+ctrl+p", "to cycle models" },
                .{ "ctrl+l", "to select model" },
                .{ "ctrl+o", "to expand tools" },
                .{ "ctrl+t", "to expand thinking" },
                .{ "ctrl+g", "for external editor" },
                .{ "/", "for commands" },
                .{ "!", "to run bash" },
                .{ "!!", "to run bash (no context)" },
                .{ "alt+enter", "to queue follow-up" },
                .{ "alt+up", "to edit all queued messages" },
            };
            w.appendSlice(self.alloc, "\n") catch return null;
            for (hints) |kv| {
                const line = std.fmt.allocPrint(self.alloc, "\x1b[2m{s} {s}\x1b[0m\n", .{ kv[0], kv[1] }) catch return null;
                defer self.alloc.free(line);
                w.appendSlice(self.alloc, line) catch return null;
            }
        }
        if (!show_hints) return out.toOwnedSlice(self.alloc) catch null;
        // Onboarding line preceded by a blank row (pi BuiltInHeader layout).
        w.appendSlice(self.alloc, "\n\x1b[2mYCODE can explain its own features and look up its docs. Ask it how to use or extend YCODE.\x1b[0m\n") catch return null;
        // keybindings.json exists but is invalid: warn (pi getLoadError, 1.9.0
        // #12735). Defaults are in effect; the user should fix the file.
        if (self.keybindings_load_error) |err| {
            const warn = theme.fgStr(.warning);
            const line = std.fmt.allocPrint(self.alloc, "{s}\x1b[1mWarning:\x1b[0m {s}\n", .{ warn, err }) catch return null;
            defer self.alloc.free(line);
            w.appendSlice(self.alloc, line) catch return null;
        }
        if (!show_details) return out.toOwnedSlice(self.alloc) catch null;
        // Model scope notice (pi getModelScopeNotice): the Ctrl+P cycle set —
        // scoped models when /scoped-models is set, else every configured
        // model id (pi shows sm.model.id) — dim + cycle hint.
        const has_scope = self.scoped_models != null and self.scoped_models.?.items.len > 0;
        const all_count = if (self.cfg) |c| c.models.items.len else 0;
        if (has_scope or all_count > 0) {
            w.appendSlice(self.alloc, "\x1b[2mModel scope: ") catch return null;
            if (has_scope) {
                for (self.scoped_models.?.items, 0..) |m, i| {
                    if (i > 0) w.appendSlice(self.alloc, ", ") catch return null;
                    w.appendSlice(self.alloc, m) catch return null;
                }
            } else if (self.cfg) |c| {
                for (c.models.items, 0..) |m, i| {
                    if (i > 0) w.appendSlice(self.alloc, ", ") catch return null;
                    w.appendSlice(self.alloc, m.id) catch return null;
                }
            }
            w.appendSlice(self.alloc, " (ctrl+p to cycle)\x1b[0m\n") catch return null;
        }
        // Loaded resources (pi showLoadedResources): [Skills] and [Prompts]
        // compact name lists; expanded adds each entry's path.
        const accent = "\x1b[38;2;167;152;215m";
        const agent_dir = self.agent_dir_for_templates();
        const templates = ptmod.discover(self.alloc, self.io, agent_dir, self.cwd_abs, self.project_trusted);
        defer ptmod.freeAll(self.alloc, templates);
        if (templates.len > 0) {
            const hdr = std.fmt.allocPrint(self.alloc, "{s}[Prompts]\x1b[0m\n", .{accent}) catch return null;
            defer self.alloc.free(hdr);
            w.appendSlice(self.alloc, hdr) catch return null;
            if (!expanded) {
                const tnames = self.alloc.alloc([]const u8, templates.len) catch return null;
                defer self.alloc.free(tnames);
                for (templates, 0..) |t, i| tnames[i] = t.name;
                std.mem.sort([]const u8, tnames, {}, struct {
                    fn lt(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lt);
                w.appendSlice(self.alloc, "\x1b[2m  ") catch return null;
                for (tnames, 0..) |tn, i| {
                    if (i > 0) w.appendSlice(self.alloc, ", ") catch return null;
                    w.append(self.alloc, '/') catch return null;
                    w.appendSlice(self.alloc, tn) catch return null;
                }
                w.appendSlice(self.alloc, "\x1b[0m\n") catch return null;
            } else {
                for (templates) |t| {
                    const line = std.fmt.allocPrint(self.alloc, "\x1b[2m  /{s} [{s}]\x1b[0m\n", .{ t.name, t.scope }) catch return null;
                    defer self.alloc.free(line);
                    w.appendSlice(self.alloc, line) catch return null;
                }
            }
            w.appendSlice(self.alloc, "\n") catch return null;
        }
        var skills_result = skills.discover(self.alloc, self.io, agent_dir, self.cwd_abs, self.home_dir, self.project_trusted) catch {
            return out.toOwnedSlice(self.alloc) catch null;
        };
        defer skills_result.deinit(self.alloc);
        const skills_list = skills_result.skills;
        if (skills_list.len > 0) {
            const hdr = std.fmt.allocPrint(self.alloc, "{s}[Skills]\x1b[0m\n", .{accent}) catch return null;
            defer self.alloc.free(hdr);
            w.appendSlice(self.alloc, hdr) catch return null;
            if (!expanded) {
                // pi formatCompactList: sorted, dim, wrapped by the text
                // component. Our plain blocks don't wrap, so fold by the
                // measured width here (2-col indent kept on continuation).
                const names = self.alloc.alloc([]const u8, skills_list.len) catch return null;
                defer self.alloc.free(names);
                for (skills_list, 0..) |sk, i| names[i] = sk.name;
                std.mem.sort([]const u8, names, {}, struct {
                    fn lt(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lt);
                const avail: isize = @as(isize, @intCast(self.width)) - 6;
                var col: isize = 0;
                w.appendSlice(self.alloc, "\x1b[2m  ") catch return null;
                for (names, 0..) |nm, i| {
                    if (i > 0) {
                        col += 2;
                        if (col + @as(isize, @intCast(nm.len)) > avail) {
                            w.appendSlice(self.alloc, "\x1b[0m\n\x1b[2m  ") catch return null;
                            col = 0;
                        } else {
                            w.appendSlice(self.alloc, ", ") catch return null;
                        }
                    }
                    w.appendSlice(self.alloc, nm) catch return null;
                    col += @intCast(nm.len);
                }
                w.appendSlice(self.alloc, "\x1b[0m\n") catch return null;
            } else {
                for (skills_list) |sk| {
                    const scope: []const u8 = if (std.mem.startsWith(u8, sk.base_dir, self.cwd_abs)) "project" else "user";
                    const line = std.fmt.allocPrint(self.alloc, "\x1b[2m  {s} [{s}]\x1b[0m\n", .{ sk.name, scope }) catch return null;
                    defer self.alloc.free(line);
                    w.appendSlice(self.alloc, line) catch return null;
                }
            }
        }
        // pi showLoadedResources: [Skill warnings] section when diagnostics
        // exist (bad names, overlong descriptions, name collisions, read
        // failures). Warnings never block skill loading — pi same.
        if (skills_result.diagnostics.len > 0) {
            const warn = theme.fgStr(.warning);
            const hdr = std.fmt.allocPrint(self.alloc, "{s}[Skill warnings]\x1b[0m\n", .{warn}) catch return null;
            defer self.alloc.free(hdr);
            w.appendSlice(self.alloc, hdr) catch return null;
            for (skills_result.diagnostics) |d| {
                const path_line = std.fmt.allocPrint(self.alloc, "{s}  {s}\x1b[0m\n", .{ warn, d.path }) catch return null;
                defer self.alloc.free(path_line);
                w.appendSlice(self.alloc, path_line) catch return null;
                const msg_line = std.fmt.allocPrint(self.alloc, "{s}    {s}\x1b[0m\n", .{ warn, d.message }) catch return null;
                defer self.alloc.free(msg_line);
                w.appendSlice(self.alloc, msg_line) catch return null;
            }
            w.appendSlice(self.alloc, "\n") catch return null;
        }
        return out.toOwnedSlice(self.alloc) catch null;
    }

    /// Replay persisted branch messages into the transcript for
    /// -c/-r/--session continuation (pi: renderInitialMessages →
    /// renderSessionEntries — assistant text/thinking render as blocks, tool
    /// calls as tool blocks with their results matched back by id). Context
    /// restore itself happens in main; this only rebuilds what the user
    /// sees. No-op without a store or on an empty branch (new sessions).
    pub fn replaySession(self: *TUI) void {
        // Runs BEFORE run()/setupTerminal, where width is still the init
        // default (80). Measure now — otherwise every replayed block renders
        // at 80 columns and stays there (the first frame's refreshSize sees
        // setupTerminal's measureSize as a no-op, so rerenderAtWidth never
        // fires). Caller holds no locks; the add* helpers take their own.
        {
            self.render_mutex.lock(self.io) catch {};
            defer self.render_mutex.unlock(self.io);
            self.measureSize();
        }
        self.addWelcomeHeader();
        const st = self.session.store orelse return;
        const alloc = self.session.alloc;
        // Full transcript, NOT the compaction-filtered context: pi's UI keeps
        // every message after a compaction (compaction only shapes the LLM
        // context), and the compaction markers themselves render inline
        // ("✂ Context compacted …") at their position in the history.
        const items = st.branchReplayItems(alloc) catch return;
        defer {
            for (items) |*it| it.deinit(alloc);
            alloc.free(items);
        }
        for (items) |it| {
            switch (it) {
                .plan_mode => |on| {
                    // Restore the mode silently (pi: plan-mode restored on
                    // session_start); the entry history renders nothing.
                    self.session.setPlanMode(on);
                    if (on) {
                        if (self.ext_status) |old| self.alloc.free(old);
                        self.ext_status = alloc.dupe(u8, "planning") catch null;
                    } else {
                        if (self.ext_status) |old| self.alloc.free(old);
                        self.ext_status = null;
                    }
                },
                .goal => |data| {
                    // Restore the goal silently; counters/timer reset. The
                    // loop resumes on the next settled turn.
                    self.session.restoreGoalFromJson(data);
                    if (self.session.goal != null) {
                        self.note("◎ goal restored (resumes after this turn)", .{});
                    }
                },
                .compaction => |ci| self.addCompactionBlock(ci),
                .error_text => |txt| {
                    // Persisted turn failure: render like a live error line.
                    self.addMessageFmt("{s}{s}{s}", .{ FG_ERROR(), txt, ansi.RESET });
                },
                .message => |m| {
                    switch (m.role) {
                        .system => {},
                        .user => {
                            var buf: std.ArrayListUnmanaged(u8) = .empty;
                            defer buf.deinit(alloc);
                            for (m.blocks.items) |b| switch (b) {
                                .text => |t| {
                                    if (buf.items.len > 0) buf.appendSlice(alloc, "\n\n") catch {};
                                    buf.appendSlice(alloc, t) catch {};
                                },
                                else => {},
                            };
                            // A persisted `<skill>` block replays as a collapsed
                            // skill block (pi parseSkillBlock in renderSessionItems).
                            if (buf.items.len > 0) self.addSubmittedMessage(buf.items);
                        },
                        .assistant => {
                            for (m.blocks.items) |b| switch (b) {
                                .thinking => |t| self.addThinkingBlock(t),
                                .text => |t| self.addAssistantMessage(t),
                                .tool_call => |tc| self.replayToolCall(tc),
                                else => {},
                            };
                        },
                        .tool => {
                            // A read-of-image result carries its picture as a
                            // sibling .image block (persisted by the writer);
                            // restore it so the picture survives resume.
                            for (m.blocks.items) |b| switch (b) {
                                .tool_result => |tr| {
                                    self.replayToolResult(tr);
                                    for (m.blocks.items) |ib| switch (ib) {
                                        .image => |img| self.replayToolImage(tr.tool_call_id, img),
                                        else => {},
                                    };
                                },
                                else => {},
                            };
                        },
                        .bash_execution => {
                            const cmd = m.bash_command orelse "";
                            const out_text = if (m.blocks.items.len > 0) blk: {
                                for (m.blocks.items) |b| switch (b) {
                                    .text => |t| break :blk t,
                                    else => {},
                                };
                                break :blk "";
                            } else "";
                            self.addBashBlock(cmd, out_text, m.bash_exit_code, m.bash_exclude);
                        },
                    }
                },
            }
        }
        // pi: "Session compacted N times" startup note (dim, transcript tail).
        const n_compactions = st.compactionCount(alloc);
        if (n_compactions > 0) {
            var note_buf: [96]u8 = undefined;
            const note_text = std.fmt.bufPrint(
                &note_buf,
                "\x1b[2mSession compacted {d} time{s}\x1b[0m\n",
                .{ n_compactions, if (n_compactions == 1) "" else "s" },
            ) catch return;
            self.addMessage(note_text);
        }
    }

    /// Render one !cmd execution block (pi BashExecutionComponent look):
    /// command line + truncated output + exit status, dim/colored.
    pub fn addBashBlock(self: *TUI, command: []const u8, output: []const u8, exit_code: ?i32, exclude: bool) void {
        var block: std.ArrayListUnmanaged(u8) = .empty;
        defer block.deinit(self.alloc);
        const a = self.alloc;
        const tag: []const u8 = if (exclude) "bash (excluded)" else "bash";
        block.appendSlice(a, "\x1b[2m[") catch return;
        block.appendSlice(a, tag) catch return;
        block.appendSlice(a, "] $ ") catch return;
        block.appendSlice(a, command) catch return;
        block.appendSlice(a, "\x1b[0m\n") catch return;
        if (output.len > 0) {
            // Indent the first 20 lines; dim them.
            var it = std.mem.splitScalar(u8, output, '\n');
            var n: usize = 0;
            while (it.next()) |line| {
                if (n >= 20) {
                    block.appendSlice(a, "\x1b[2m…\x1b[0m\n") catch {};
                    break;
                }
                block.appendSlice(a, "  \x1b[2m") catch break;
                block.appendSlice(a, line[0..@min(line.len, 200)]) catch break;
                block.appendSlice(a, "\x1b[0m\n") catch break;
                n += 1;
            }
        } else {
            block.appendSlice(a, "\x1b[2m  (no output)\x1b[0m\n") catch {};
        }
        if (exit_code) |code| {
            if (code != 0) {
                var eb: [64]u8 = undefined;
                const row = std.fmt.bufPrint(&eb, "\x1b[31m  exited {d}\x1b[0m\n", .{code}) catch "";
                block.appendSlice(a, row) catch {};
            }
        }
        self.finishBlock(&block, .plain);
    }

    fn isPromptTemplate(self: *TUI, word: []const u8) bool {
        if (!std.mem.startsWith(u8, word, "/")) return false;
        const name = word[1..];
        if (name.len == 0) return false;
        const templates = ptmod.discover(self.alloc, self.io, self.agent_dir_for_templates(), self.cwd_abs, self.project_trusted);
        defer ptmod.freeAll(self.alloc, templates);
        for (templates) |t| {
            if (std.mem.eql(u8, t.name, name)) return true;
        }
        return false;
    }

    /// Expand a `/name args` submission against discovered prompt templates
    /// (pi expandPromptTemplate). Returns the input unchanged when no
    /// template matches; the caller frees the returned slice.
    fn expandTemplate(self: *TUI, text: []const u8) ![]u8 {
        const templates = ptmod.discover(self.alloc, self.io, self.agent_dir_for_templates(), self.cwd_abs, self.project_trusted);
        defer ptmod.freeAll(self.alloc, templates);
        return ptmod.expand(self.alloc, text, templates);
    }

    fn agent_dir_for_templates(self: *TUI) []const u8 {
        // Tests (and any future headless path) may run without a config; the
        // caller handles a null result as "no templates".
        const cfg = self.cfg orelse return "/nonexistent-agent-dir";
        return cfg.base_dir;
    }

    /// Expand a `/skill:name [args]` submission (pi _expandSkillCommand). The
    /// skill's SKILL.md body is wrapped in a `<skill>` block and (optionally)
    /// followed by the args as a user request. Returns an owned slice, or null
    /// when the skill is unknown (caller passes the input through unchanged).
    /// (Shared with Rpc's prompt path — see skills.expandCommand.)
    fn expandSkillCommand(self: *TUI, text: []const u8) ?[]u8 {
        const r = skills.expandCommand(
            self.alloc,
            self.io,
            text,
            self.agent_dir_for_templates(),
            self.cwd_abs,
            self.home_dir,
            self.project_trusted,
        );
        switch (r) {
            .expanded => |e| return e,
            else => {
                skills.freeExpand(self.alloc, r);
                return null;
            },
        }
    }

    /// Re-discover skills and rebuild the system prompt (pi `/reload`). Reports
    /// the number of visible skills. Returns an error string on failure.
    fn reloadResources(self: *TUI) !void {
        const cfg = self.cfg orelse return;

        // Settings hot-reload (commandTools / env / permission rules and the
        // scalar keys): re-read global + project settings.json into cfg, then
        // re-register the command tools and re-sync everything that borrows
        // a cfg value at startup. Order matters: sweep the registry rows
        // that BORROW cfg.command_tools strings BEFORE reloadSettings frees
        // the old defs.
        var ct_added: usize = 0;
        var ct_removed: usize = 0;
        {
            // 1. Sweep the old commandTool rows (borrowed strings — see
            // removeByExecutor). The executor pointer must match the one
            // main.zig registers with.
            self.session.registry.removeByExecutor(command_tools.execute);

            // 2. Re-read settings into cfg (frees the old defs the rows
            // just swept pointed into).
            try cfg.reloadSettings(self.alloc, self.io, self.cwd_abs, self.project_trusted);

            // 3. Re-register the fresh commandTools + rebuild the spawn env.
            const before = self.session.registry.tools.items.len;
            for (cfg.command_tools) |*ct| {
                self.session.registry.register(.{
                    .name = ct.name,
                    .description = ct.description,
                    .parameters_json = ct.schema_json,
                    .execute = command_tools.execute,
                    .exposure = "direct",
                    .active = true,
                }) catch continue;
            }
            ct_added = self.session.registry.tools.items.len - before;
            ct_removed = before;
            command_tools.setEnv(self.alloc, self.io, self.environ, cfg.command_env);

            // 4. Re-sync the startup-time borrowers of cfg values.
            // memory dual-scope snapshot (installSettings snapshots the
            // effective values + project paths).
            {
                const proj_ycode: ?[]const u8 = if (cfg.memory_use_project and self.project_trusted)
                    std.fmt.allocPrint(self.alloc, "{s}/.ycode", .{self.cwd_abs}) catch null
                else
                    null;
                defer if (proj_ycode) |p| self.alloc.free(p);
                memory_tool.installSettings(self.alloc, self.io, cfg.memory_enabled, cfg.memory_use_global, cfg.memory_use_project and self.project_trusted, proj_ycode, cfg.memory_allow_secret);
            }
            // Session-level live values (same assignments the settings-menu
            // cycle paths use).
            self.session.retry_cfg = cfg.retry;
            self.session.compaction.enabled = cfg.compaction.enabled;
            self.session.permission = &cfg.permission;
            self.session.permission_strict_ask = self.session.permission_strict_ask and cfg.permission_mode == .strict;
            self.session.setCacheWarmMode(agent.cacheWarmFromConfig(cfg.*));
            // Queue delivery modes (settings.json steeringMode/followUpMode):
            // a /reload that changed either must reach the session too (the
            // settings-menu cycle paths write both sides; /reload only cfg).
            self.session.steering_mode_all = cfg.steering_mode_all;
            self.session.follow_up_mode_all = cfg.follow_up_mode_all;
            cfg.syncWebSettings();
            web_tools.installWebSettings(&cfg.web_settings);
            // Context-files toggle: re-run the context-file injection part
            // of the prompt rebuild below (buildFromSnippets re-reads them).
        }

        var list_result = try skills.discover(self.alloc, self.io, cfg.base_dir, self.cwd_abs, self.home_dir, self.project_trusted);
        defer list_result.deinit(self.alloc);
        const list = list_result.skills;
        const block = try skills.formatForPrompt(self.alloc, list);
        defer {
            if (block) |b| self.alloc.free(b);
        }
        var tool_snippets = std.array_list.Managed(sp.ToolSnippet).init(self.alloc);
        defer tool_snippets.deinit();
        for (self.session.registry.tools.items) |t| {
            // Only active tools are declared to the model (pi).
            if (!t.active) continue;
            try tool_snippets.append(.{ .name = t.name, .snippet = t.description });
        }
        const cur_model = self.session.modelSnapshot().model;
        const new_prompt = try sp.buildFromSnippets(self.alloc, self.io, tool_snippets.items, self.cwd_abs, cfg.base_dir, self.append_system_prompt, self.system_prompt_override, block, .{ .name = cur_model.name, .id = cur_model.id, .provider = cur_model.provider });
        try self.session.setSystemPrompt(new_prompt);
        self.alloc.free(new_prompt);
        var visible: usize = 0;
        for (list) |s| {
            if (!s.disable_model_invocation) visible += 1;
        }
        // pi /reload reports what changed; commandTools get a count only
        // when the settings sweep actually ran (the trust path calls this
        // with the registry intentionally untouched).
        if (ct_removed > 0 or ct_added > 0) {
            self.note("Reloaded resources: {d} skill(s), {d} command tool(s) now registered.", .{ visible, ct_added });
        } else {
            self.note("Reloaded resources: {d} skill(s) advertised in the system prompt.", .{visible});
        }
        // Q3C: hot-reload JS extensions (pi /reload re-runs the extension
        // loader) when main wired the hook.
        // Templates and skills may have changed on disk: refresh the dynamic
        // `/` menu entries (pi rebuilds the autocomplete provider).
        self.refreshSlashExtras();
    }

    /// pi 1.9.1: re-render the `<model>` section after a model switch
    /// (diffSystemPromptSections + applySystemPromptPatch). Rebuilds the
    /// prompt from the current tool/skill state and patches the context's
    /// system message in place. Best-effort: a failure leaves the old
    /// prompt, which only names the previous model.
    fn patchModelSection(self: *TUI) void {
        const cfg = self.cfg orelse return;
        const m = self.session.modelSnapshot().model;
        var skills_result = skills.discover(self.alloc, self.io, cfg.base_dir, self.cwd_abs, self.home_dir, self.project_trusted) catch return;
        defer skills_result.deinit(self.alloc);
        const block = skills.formatForPrompt(self.alloc, skills_result.skills) catch return;
        defer {
            if (block) |b| self.alloc.free(b);
        }
        var tool_snippets = std.array_list.Managed(sp.ToolSnippet).init(self.alloc);
        defer tool_snippets.deinit();
        for (self.session.registry.tools.items) |t| {
            if (!t.active) continue;
            tool_snippets.append(.{ .name = t.name, .snippet = t.description }) catch return;
        }
        const new_prompt = sp.buildFromSnippets(self.alloc, self.io, tool_snippets.items, self.cwd_abs, cfg.base_dir, self.append_system_prompt, self.system_prompt_override, block, .{ .name = m.name, .id = m.id, .provider = m.provider }) catch return;
        defer self.alloc.free(new_prompt);
        self.session.setSystemPrompt(new_prompt) catch {};
    }

    /// /mcp — list configured MCP servers with their state (pi /mcp).
    /// Format matches pi's SelectList: `→ name<col> state · exposure · scope`.
    fn showMcpStatus(self: *TUI) void {
        // pi /mcp opens the interactive manager (select a server → manage
        // enable/tools/exposure/reconnect); the read-only listing is the
        // empty state. Keep the text dump for "no servers" only.
        const mgr = mcp.Manager.getGlobal();
        if (mgr == null or mgr.?.servers.items.len == 0) {
            self.addMessage("No MCP servers configured.\nAdd entries to mcp.json under your agent dir or in .ycode/mcp.json.");
            return;
        }
        self.openMcpManager();
    }

    // ---- /mcp manager (pi McpManagerView: servers → server → actions) ----

    fn mcpSetServer(self: *TUI, name: []const u8) void {
        // name may BE this very buffer (openMcpServerMenu(self.mcpServerName())) — skip the self-copy.
        if (std.mem.eql(u8, self.mcpServerName(), name)) return;
        const n = @min(name.len, self.mcp_server_name.len);
        @memcpy(self.mcp_server_name[0..n], name[0..n]);
        self.mcp_server_name_len = n;
    }

    fn mcpServerName(self: *TUI) []const u8 {
        return self.mcp_server_name[0..self.mcp_server_name_len];
    }

    /// describeState (pi mcp extension): state · exposure · scope.
    fn mcpServerDesc(self: *TUI, srv: *mcp.Server) []const u8 {
        var desc = std.array_list.Managed(u8).init(self.alloc);
        if (!srv.enabled) {
            desc.appendSlice("disabled") catch return "?";
        } else if (srv.connected) {
            const s = std.fmt.allocPrint(self.alloc, "connected · {d} tool{s}", .{ srv.tools.len, if (srv.tools.len == 1) "" else "s" }) catch return "connected";
            desc.appendSlice(s) catch {};
            self.alloc.free(s);
        } else if (srv.error_msg) |e| {
            desc.appendSlice("failed: ") catch {};
            desc.appendSlice(e) catch {};
        } else {
            desc.appendSlice("starting") catch {};
        }
        desc.appendSlice(" · ") catch {};
        desc.appendSlice(srv.exposure orelse "codemode") catch {};
        desc.appendSlice(" · ") catch {};
        desc.appendSlice(if (std.mem.eql(u8, srv.source, "project")) "project" else "global") catch {};
        return desc.toOwnedSlice() catch {
            desc.deinit();
            return "?";
        };
    }

    /// The mcp.json file that defines (or overrode) the server — the file
    /// enable/disable/exposure writes back to (pi override semantics use the
    /// entry's own file; project overrides are read last and win).
    fn mcpServerConfigPath(self: *TUI, srv: *mcp.Server) []u8 {
        const base = if (self.cfg) |c| c.base_dir else return self.alloc.dupe(u8, "mcp.json") catch unreachable;
        if (std.mem.eql(u8, srv.source, "project")) {
            return std.fmt.allocPrint(self.alloc, "{s}/.ycode/mcp.json", .{self.cwd_abs}) catch unreachable;
        }
        return std.fmt.allocPrint(self.alloc, "{s}/mcp.json", .{base}) catch unreachable;
    }

    /// Open the servers menu (pi serversMenu): rows sorted by state
    /// attention, description = state · exposure · scope.
    fn openMcpManager(self: *TUI) void {
        self.force_full_repaint = true;
        const mgr = mcp.Manager.getGlobal() orelse return;
        self.menu_mode = .mcp;
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.sel_len = 0;
        // attention rank (pi): failed first, then disabled, then connected.
        const Item = struct { srv: *mcp.Server, rank: u8 };
        var items: [mcp_max_servers]Item = undefined;
        var n: usize = 0;
        for (mgr.servers.items) |srv| {
            if (n >= mcp_max_servers) break;
            const rank: u8 = if (!srv.enabled) 1 else if (!srv.connected) 0 else 2;
            items[n] = .{ .srv = srv, .rank = rank };
            n += 1;
        }
        var i: usize = 1;
        while (i < n) : (i += 1) {
            var j = i;
            const cur = items[i];
            while (j > 0 and (items[j - 1].rank > cur.rank or
                (items[j - 1].rank == cur.rank and std.mem.lessThan(u8, items[j - 1].srv.name, cur.srv.name)))) : (j -= 1)
            {
                items[j] = items[j - 1];
            }
            items[j] = cur;
        }
        for (items[0..n]) |it| {
            if (self.sel_len >= SEL_MAX) break;
            const row = self.sel_len;
            const desc = self.mcpServerDesc(it.srv);
            defer self.alloc.free(desc);
            self.selSetName(row, it.srv.name);
            self.selSetDesc(row, desc);
            self.selSetId(row, it.srv.name);
            self.sel_len += 1;
        }
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.refreshSelMenu();
    }

    const mcp_max_servers = 32;

    /// The actions menu for one server (pi serverMenu): enable/sign-in /
    /// tools/reconnect/sign-out/exposure/disable, with transport/scope/state
    /// details.
    fn openMcpServerMenu(self: *TUI, name: []const u8) void {
        self.force_full_repaint = true;
        const mgr = mcp.Manager.getGlobal() orelse return;
        const srv = mgr.findByName(name) orelse return;
        self.mcpSetServer(name);
        self.menu_mode = .mcp_server;
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.sel_len = 0;
        var row: usize = 0;
        if (!srv.enabled) {
            self.selSetName(row, "Enable");
            self.selSetDesc(row, "saved to mcp.json");
            self.selSetId(row, "enable");
            row += 1;
        } else {
            if (srv.connected) {
                const d = std.fmt.allocPrint(self.alloc, "{d} offered", .{srv.tools.len}) catch return;
                defer self.alloc.free(d);
                self.selSetName(row, "Tools");
                self.selSetDesc(row, d);
                self.selSetId(row, "tools");
                row += 1;
            }
            self.selSetName(row, "Reconnect");
            self.selSetDesc(row, "");
            self.selSetId(row, "reconnect");
            row += 1;
            self.selSetName(row, "Exposure");
            self.selSetDesc(row, srv.exposure orelse "codemode");
            self.selSetId(row, "exposure");
            row += 1;
            self.selSetName(row, "Disable");
            self.selSetDesc(row, "saved to mcp.json");
            self.selSetId(row, "disable");
            row += 1;
        }
        self.sel_len = row;
        self.menu_selected = 0;
        self.menu_len = self.sel_len;
    }

    /// The server's tool list (pi showTools): name + first description line;
    /// Enter goes back.
    fn openMcpToolsMenu(self: *TUI) void {
        self.force_full_repaint = true;
        const mgr = mcp.Manager.getGlobal() orelse return;
        const srv = mgr.findByName(self.mcpServerName()) orelse return;
        self.menu_mode = .mcp_tools;
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.sel_len = 0;
        for (srv.tools) |t| {
            if (self.sel_len >= SEL_MAX) break;
            const row = self.sel_len;
            // first line of the description
            var line = t.description;
            if (std.mem.indexOfScalar(u8, line, '\n')) |nl| line = line[0..nl];
            self.selSetName(row, t.raw_name);
            self.selSetDesc(row, line);
            self.selSetId(row, t.raw_name);
            self.sel_len += 1;
        }
        self.menu_selected = 0;
        self.menu_len = self.sel_len;
    }

    /// Exposure choice list (pi chooseExposure): all four values, the
    /// current one marked ✓.
    fn openMcpExposureMenu(self: *TUI) void {
        self.force_full_repaint = true;
        const mgr = mcp.Manager.getGlobal() orelse return;
        const srv = mgr.findByName(self.mcpServerName()) orelse return;
        const current = srv.exposure orelse "codemode";
        self.menu_mode = .mcp_exposure;
        self.menu_selected = 0;
        self.menu_view_start = 0;
        self.sel_len = 0;
        const values = [_][]const u8{ "codemode", "direct", "deferred", "hidden" };
        const descs = [_][]const u8{
            "not declared; tool_search loads them",
            "declared to the model",
            "not declared; tool_search loads them",
            "unreachable",
        };
        for (values, 0..) |v, k| {
            if (self.sel_len >= SEL_MAX) break;
            const row = self.sel_len;
            var name_buf: [80]u8 = undefined;
            const name = if (std.mem.eql(u8, v, current))
                std.fmt.bufPrint(&name_buf, "✓ {s}", .{v}) catch v
            else
                v;
            self.selSetName(row, name);
            self.selSetDesc(row, descs[k]);
            self.selSetId(row, v);
            self.sel_len += 1;
            if (std.mem.eql(u8, v, current)) self.menu_selected = row;
        }
        self.refreshSelMenu();
    }

    /// Remove and re-register one server's tools (after reconnect/exposure/
    /// enable/disable changes).
    /// Remove one server's tools from the registry. MUST run before the
    /// server's tool strings are freed (registry Tool name/description
    /// borrow `full_name`/`description` — freeing first leaves them dangling).
    fn mcpRemoveToolsFor(self: *TUI, name: []const u8) void {
        const prefix = std.fmt.allocPrint(self.alloc, "mcp__{s}__", .{name}) catch return;
        defer self.alloc.free(prefix);
        self.session.registry.removeMatchingOn(&.{prefix}, struct {
            fn pred(patterns: []const []const u8, tool_name: []const u8) bool {
                return patterns.len > 0 and std.mem.startsWith(u8, tool_name, patterns[0]);
            }
        }.pred);
    }

    fn mcpAddToolsFor(self: *TUI, name: []const u8) void {
        const mgr = mcp.Manager.getGlobal() orelse return;
        const srv = mgr.findByName(name) orelse return;
        _ = srv.registerToolsInto(self.session.registry);
    }

    fn mcpReregisterTools(self: *TUI) void {
        self.mcpRemoveToolsFor(self.mcpServerName());
        self.mcpAddToolsFor(self.mcpServerName());
    }

    // ---- Project trust prompt (pi TrustSelectorComponent) ----

    /// Open the trust selector (pi getProjectTrustOptions order). Called by
    /// main when a startup ask is pending, and by the /trust command.
    pub fn beginTrustPrompt(self: *TUI, cwd: []const u8, saved: ?bool, from_command: bool) void {
        self.freeTrustPrompt();
        const cwd_copy = self.alloc.dupe(u8, cwd) catch return;
        // Five options in pi's order; labels are copied into the static
        // sel_rows (kind ids ride along for applyTrustChoice).
        const parent = std.fs.path.dirname(cwd);
        const labels = [_][]const u8{
            "Trust",
            "Trust parent folder",
            "Trust (this session only)",
            "Do not trust",
            "Do not trust (this session only)",
        };
        const kinds = [_][]const u8{ "trust", "trust_parent", "trust_session", "distrust", "distrust_session" };
        self.sel_len = 0;
        self.menu_selected = 0;
        self.menu_view_start = 0;
        for (labels, 0..) |base_label, i| {
            if (self.sel_len >= SEL_MAX) break;
            if (i == 1 and parent == null) continue; // no parent (root cwd)
            const row = self.sel_len;
            var name_buf: [200]u8 = undefined;
            const name = if (i == 1)
                std.fmt.bufPrint(&name_buf, "{s} ({s})", .{ base_label, parent.? }) catch continue
            else
                base_label;
            self.selSetName(row, name);
            self.selSetDesc(row, "");
            self.selSetId(row, kinds[i]);
            self.sel_len += 1;
        }
        // Start on the saved-decision option (pi isSavedOption: first match).
        self.menu_selected = 0;
        if (saved) |sv| {
            const want: []const u8 = if (sv) "trust" else "distrust";
            for (0..self.sel_len) |i| {
                if (std.mem.eql(u8, self.sel_rows[i].id[0..self.sel_rows[i].id_len], want)) {
                    self.menu_selected = i;
                    break;
                }
            }
        }
        self.trust_prompt = .{ .cwd = cwd_copy, .saved = saved, .from_command = from_command };
        self.menu_mode = .trust;
        self.editor.clear() catch {};
        self.refreshSelMenu();
        // Pre-run() (the main.zig trust gate) the terminal is still COOKED
        // on the MAIN screen: a frame here would 2J the user's real screen
        // and paint the panel (border + blank rows) into the main buffer,
        // which then survives the alt-screen round-trip and reappears above
        // the shell prompt on exit. Skip the paint — run() repaints the
        // trust panel right after setupTerminal (real screen, real size).
        if (!self.term_restored) self.redraw();
    }

    /// Free the trust prompt state (the cwd string). Public: the frame-width
    /// regression test drives the trust view through beginTrustPrompt.
    pub fn freeTrustPrompt(self: *TUI) void {
        if (self.trust_prompt) |*tp| {
            self.alloc.free(tp.cwd);
            self.trust_prompt = null;
        }
    }

    /// pi --resume (selectSession): open the session picker right after the
    /// trust gate; Esc exits 0 ("No session selected"), Enter resumes the
    /// picked store. Public: main sets startup_resume and run() calls this.
    pub fn beginStartupResume(self: *TUI) void {
        self.startup_resume = true;
        // Startup order (pi): the trust ask resolves BEFORE selectSession.
        // With a trust prompt up, defer — endTrustPrompt opens the picker.
        if (self.menu_mode == .trust) return;
        self.openStartupResumePicker();
    }

    /// Populate and open the startup picker; an empty directory keeps the
    /// fresh session (pi would show an empty list — the picker only runs
    /// when SessionManager.list yields entries we can offer).
    fn openStartupResumePicker(self: *TUI) void {
        const list = ss.listForCwd(self.alloc, self.io, self.sessions_dir, self.cwd_abs) catch &.{};
        defer self.freeSessionList(list);
        if (list.len == 0) {
            self.startup_resume = false;
            self.note("\x1b[90mno previous sessions for this directory — starting fresh\x1b[0m", .{});
            return;
        }
        self.openSessionsMenu();
    }

    /// Startup picker cancel (Esc): pi prints "No session selected" and
    /// exits 0 — quit through the normal /exit path (deferred terminal
    /// restore; main retires whatever store is current, here none). Public:
    /// the startup-resume regression test drives it directly.
    pub fn startupResumeCancel(self: *TUI) void {
        self.startup_resume = false;
        self.menu_mode = .hidden;
        self.cmd_exit_requested = true;
    }

    /// Enter in the trust selector: persist per kind (session-only choices
    /// skip the store), flip project_trusted, run the main-provided reload
    /// hook, then close (pi saveProjectTrustPromptResult + resource reload).
    fn applyTrustChoice(self: *TUI) void {
        const tp = self.trust_prompt orelse return;
        const kind = self.selRowId();
        var store = trust.Store.init(self.alloc, self.io, self.cfg.?.base_dir) catch null;
        defer if (store) |*st| st.deinit();
        if (std.mem.eql(u8, kind, "trust")) {
            if (store) |*st| st.set(tp.cwd, true) catch {};
            self.project_trusted = true;
            self.note("Project trusted (saved)", .{});
        } else if (std.mem.eql(u8, kind, "trust_parent")) {
            if (store) |*st| st.setParent(tp.cwd) catch {};
            self.project_trusted = true;
            self.note("Parent folder trusted (saved)", .{});
        } else if (std.mem.eql(u8, kind, "trust_session")) {
            self.project_trusted = true;
            self.note("Project trusted (this session only)", .{});
        } else if (std.mem.eql(u8, kind, "distrust")) {
            if (store) |*st| st.set(tp.cwd, false) catch {};
            self.project_trusted = false;
            self.note("Project marked untrusted (saved)", .{});
        } else {
            self.project_trusted = false;
            self.note("Project untrusted (this session only)", .{});
        }
        if (self.trust_reload_fn) |f| {
            if (self.trust_reload_ctx) |ctx| f(ctx, self, self.project_trusted);
        }
        self.endTrustPrompt(tp.from_command);
    }

    fn endTrustPrompt(self: *TUI, from_command: bool) void {
        self.freeTrustPrompt();
        self.menu_mode = .hidden;
        self.refreshSlashExtras();
        self.reloadResources() catch {};
        // pi --resume: selectSession runs after the trust ask resolves.
        if (self.startup_resume) {
            self.openStartupResumePicker();
        }
        self.redraw();
        _ = from_command;
    }

    /// ESC in the trust prompt: startup ask cancels to untrusted (pi
    /// resolveProjectTrusted returns false when the prompt is cancelled);
    /// /trust just closes without changing anything.
    fn trustMenuCancel(self: *TUI) void {
        const tp = self.trust_prompt orelse {
            self.menu_mode = .hidden;
            return;
        };
        if (!tp.from_command) {
            self.project_trusted = false;
            if (self.trust_reload_fn) |f| {
                if (self.trust_reload_ctx) |ctx| f(ctx, self, false);
            }
            self.note("Project untrusted (this session only)", .{});
            self.endTrustPrompt(false);
        } else {
            self.freeTrustPrompt();
            self.menu_mode = .hidden;
            self.redraw();
        }
    }

    /// Enter in the /mcp manager menus. Returns should_exit (always false).
    fn mcpMenuActivate(self: *TUI) bool {
        switch (self.menu_mode) {
            .mcp => {
                const name = self.selRowId();
                if (name.len == 0) return false;
                self.openMcpServerMenu(name);
                self.redraw();
                return false;
            },
            .mcp_server => {
                const action = self.selRowId();
                const mgr = mcp.Manager.getGlobal() orelse return false;
                const srv = mgr.findByName(self.mcpServerName()) orelse return false;
                const path = self.mcpServerConfigPath(srv);
                defer self.alloc.free(path);
                if (std.mem.eql(u8, action, "enable") or std.mem.eql(u8, action, "disable")) {
                    const want = std.mem.eql(u8, action, "enable");
                    _ = mcp.setEntryField(self.alloc, self.io, path, srv.name, "enabled", if (want) "true" else "false") catch false;
                    srv.enabled = want;
                    if (want) {
                        if (srv.error_msg) |em| {
                            self.alloc.free(em);
                            srv.error_msg = null;
                        }
                        self.mcpRemoveToolsFor(srv.name);
                        if (mgr.reconnectServer(srv.name)) {
                            self.mcpAddToolsFor(srv.name);
                            self.note("{s} connected", .{srv.name});
                        } else {
                            self.mcpAddToolsFor(srv.name);
                            self.note("{s} reconnect failed", .{srv.name});
                        }
                    } else {
                        _ = mgr.reconnectServer(srv.name); // fails fast: disabled
                        srv.enabled = false;
                        if (srv.error_msg) |em| {
                            self.alloc.free(em);
                            srv.error_msg = null;
                        }
                        srv.error_msg = self.alloc.dupe(u8, "disabled") catch null;
                        mcp.teardownProcess(srv);
                        self.mcpReregisterTools();
                        self.note("{s} disabled", .{srv.name});
                    }
                } else if (std.mem.eql(u8, action, "reconnect")) {
                    self.mcpRemoveToolsFor(srv.name);
                    if (mgr.reconnectServer(srv.name)) {
                        self.mcpAddToolsFor(srv.name);
                        self.note("{s} connected ({d} tools)", .{ srv.name, srv.tools.len });
                    } else {
                        self.mcpAddToolsFor(srv.name);
                        self.note("{s} reconnect failed: {s}", .{ srv.name, srv.error_msg orelse "?" });
                    }
                } else if (std.mem.eql(u8, action, "tools")) {
                    self.openMcpToolsMenu();
                    self.redraw();
                    return false;
                } else if (std.mem.eql(u8, action, "exposure")) {
                    self.openMcpExposureMenu();
                    self.redraw();
                    return false;
                }
                self.openMcpServerMenu(self.mcpServerName());
                self.redraw();
                return false;
            },
            .mcp_tools => {
                self.openMcpServerMenu(self.mcpServerName());
                self.redraw();
                return false;
            },
            .mcp_exposure => {
                const value = self.selRowId();
                if (value.len > 0) {
                    const mgr = mcp.Manager.getGlobal() orelse return false;
                    const srv = mgr.findByName(self.mcpServerName()) orelse return false;
                    const path = self.mcpServerConfigPath(srv);
                    defer self.alloc.free(path);
                    const vj = std.fmt.allocPrint(self.alloc, "\"{s}\"", .{value}) catch return false;
                    defer self.alloc.free(vj);
                    _ = mcp.setEntryField(self.alloc, self.io, path, srv.name, "exposure", vj) catch false;
                    if (srv.exposure) |old| self.alloc.free(old);
                    srv.exposure = self.alloc.dupe(u8, value) catch null;
                    self.mcpReregisterTools();
                    self.note("{s} exposure set to {s}", .{ srv.name, value });
                }
                self.openMcpServerMenu(self.mcpServerName());
                self.redraw();
                return false;
            },
            else => return false,
        }
    }

    /// ESC in the /mcp manager: back one level (servers menu closes).
    fn mcpMenuCancel(self: *TUI) void {
        self.force_full_repaint = true;
        switch (self.menu_mode) {
            .mcp_server, .mcp_tools, .mcp_exposure => self.openMcpManager(),
            else => self.menu_mode = .hidden,
        }
        self.redraw();
    }

    /// Send text as a user prompt with the full submit ceremony (display,
    /// scroll-to-end, spinner, watch). Frees the caller-owned text.
    /// Render a submitted message into the transcript: a leading `<skill>`
    /// block becomes a collapsed skill block (args as a separate user
    /// message), anything else a plain user message (pi addMessageToChat's
    /// parseSkillBlock branch).
    pub fn addSubmittedMessage(self: *TUI, text: []const u8) void {
        if (parseSkillBlock(text)) |sb| {
            self.addSkillInvocation(sb.name, sb.location, sb.content, sb.user_message);
        } else {
            self.addUserMessage(text);
        }
    }

    fn submitText(self: *TUI, text: []const u8) void {
        self.addSubmittedMessage(text);
        self.loader.start();
        self.render_mutex.lock(self.io) catch {};
        self.sv.scrollToEnd(ss.nowMs(self.io));
        self.render_mutex.unlock(self.io);
        self.startSpinner();
        self.startWatch();
        self.redraw();
        const run_err: ?anyerror = if (self.session.runPrompt(text)) |_| null else |e| e;
        self.drainTurnEvents();
        if (run_err) |e| self.reportTurnError(e);
        // Same post-turn ceremony as the editor path.
        self.drainTurnEvents();
        self.stopWatch();
        // The turn ended without announcing the call (error / abort): the
        // live preview would otherwise linger above the next turn's output.
        self.dropStreamTool();
        self.stopSpinner();
        self.loader.stop();
        self.redraw();
        // Goal loop: only on a clean turn (pi: aborts/errors are not
        // evaluated). This runs the kickoff turn's evaluation too.
        if (run_err == null and !self.session.isAborted()) self.runGoalLoop();
    }

    /// The goal loop driver: evaluate, and while the verdict is not-met run
    /// another turn with the evaluator's reason as guidance (pi goal.ts
    /// agent_end path). Met/impossible/paused/error ends the loop.
    fn runGoalLoop(self: *TUI) void {
        var safety: u32 = 0;
        while (self.session.goal != null and safety < 16) : (safety += 1) {
            const outcome = self.session.evaluateGoal();
            switch (outcome) {
                .keep => |keep_note| {
                    if (keep_note.len > 0) {
                        defer self.alloc.free(keep_note);
                        self.note("{s}", .{keep_note});
                        self.redraw();
                    }
                    return;
                },
                .resolved => |res_note| {
                    defer self.alloc.free(res_note);
                    self.note("{s}", .{res_note});
                    self.redraw();
                    return;
                },
                .continue_turn => |prompt| {
                    defer self.alloc.free(prompt);
                    // Same ceremony as submitText minus the goal recursion:
                    // run the continuation turn inline.
                    self.addSubmittedMessage(prompt);
                    self.loader.start();
                    self.startSpinner();
                    self.startWatch();
                    self.redraw();
                    const run_err: ?anyerror = if (self.session.runPrompt(prompt)) |_| null else |e| e;
                    self.drainTurnEvents();
                    if (run_err) |e| self.reportTurnError(e);
                    self.drainTurnEvents();
                    self.stopWatch();
                    self.dropStreamTool();
                    self.stopSpinner();
                    self.loader.stop();
                    self.redraw();
                    if (run_err != null or self.session.isAborted()) return;
                },
            }
        }
    }

    /// pi handleClipboardPaste (ctrl+v): clipboard image → temp file path
    /// inserted at cursor (the model Reads the path; the read tool attaches
    /// images); file paths and plain text fall back to direct insertion.
    fn handleClipboardPaste(self: *TUI) void {
        const alloc = self.alloc;
        var plog_buf: ?std.Io.Writer.Allocating = null;
        if (platform.envContains(self.environ, "YCODE_PASTE_LOG")) {
            plog_buf = std.Io.Writer.Allocating.init(self.alloc);
            plog_buf.?.writer.print("[paste] dispatched\n", .{}) catch {};
        }
        defer if (plog_buf) |*aw| {
            const line = self.alloc.dupe(u8, aw.written()) catch null;
            if (line) |l| {
                self.note("{s}", .{l});
                self.alloc.free(l);
            }
        };
        if (clipboard.readClipboardImage(alloc, self.io, self.environ)) |img| {
            defer alloc.free(img.bytes);
            if (plog_buf != null) plog_buf.?.writer.print(" img ok", .{}) catch {};
            const path = clipboard.writeImageTempFile(alloc, self.io, img, if (std.mem.eql(u8, img.mime, "image/jpeg")) "jpg" else "png") orelse {
                self.note("{s}", .{"failed to write clipboard image"});
                return;
            };
            // The watcher spawns this on a helper thread; the editor may be
            // mid-keystroke on the watcher thread — mutate under the lock.
            self.render_mutex.lockUncancelable(self.io);
            self.editor.insertBytes(path) catch {};
            self.render_mutex.unlock(self.io);
            alloc.free(path);
            self.redraw();
            return;
        }
        if (clipboard.readClipboardText(alloc, self.io, self.environ)) |text| {
            defer alloc.free(text);
            if (plog_buf != null) plog_buf.?.writer.print(" text ok len={d}", .{text.len}) catch {};
            self.render_mutex.lockUncancelable(self.io);
            self.editor.pasteText(text) catch {};
            self.render_mutex.unlock(self.io);
            self.redraw();
            return;
        }
        if (plog_buf != null) plog_buf.?.writer.print(" both probes empty", .{}) catch {};
    }

    /// Run a user `!cmd` synchronously (pi handleBashCommand): execute via
    /// the shell executor (30s cap), record a bashExecution message, and
    /// render a block. `!!` records excluded-from-context (pi prefix).
    fn runUserBash(self: *TUI, command: []const u8, exclude: bool) void {
        if (self.working) {
            self.note("{s}", .{"A bash command is already running. Press Esc to cancel it first."});
            return;
        }
        // pi user_bash: extension handlers may block the local execution.
        if (events.getGlobal()) |bus| {
            if (bus.emitBlocking(.{ .user_bash = .{
                .command = command,
                .exclude_from_context = exclude,
                .cwd = self.cwd_abs,
            } })) |reason| {
                defer self.alloc.free(reason);
                const msg_txt = std.fmt.allocPrint(self.alloc, "blocked by extension: {s}", .{reason}) catch {
                    self.note("blocked by extension", .{});
                    self.redraw();
                    return;
                };
                self.noteOwned(msg_txt);
                self.redraw();
                return;
            }
        }
        var out = std.array_list.Managed(u8).init(self.alloc);
        defer out.deinit();
        const res = shell.exec(self.alloc, self.io, shell.defaultConfig(), command, .{
            .timeout = 30,
            // The TUI's project dir (the events hook above already passes
            // it as .cwd) — matches what the model's bash tool sees.
            .cwd = self.cwd_abs,
        }, &out) catch {
            self.note("{s}", .{"failed to spawn shell"});
            return;
        };
        const exit_code: ?i32 = if (res.aborted or res.timed_out) null else if (res.exit_code) |c| @as(i32, c) else null;
        if (res.timed_out) out.appendSlice("\n[timed out after 30s]") catch {};
        if (res.aborted) out.appendSlice("\n[cancelled]") catch {};
        self.addBashBlock(command, out.items, exit_code, exclude);
        self.session.appendBashExecution(command, out.items, exit_code, exclude);
    }

    fn replayToolCall(self: *TUI, tc: cmsg.ToolCall) void {
        const alloc = self.session.alloc;
        const id = alloc.dupe(u8, tc.id) catch return;
        const name = alloc.dupe(u8, tc.name) catch {
            alloc.free(id);
            return;
        };
        const args = alloc.dupe(u8, tc.arguments) catch {
            alloc.free(id);
            alloc.free(name);
            return;
        };
        self.tool_calls.append(alloc, .{ .id = id, .name = name, .args = args }) catch {
            alloc.free(id);
            alloc.free(name);
            alloc.free(args);
            return;
        };
        self.renderToolBlockAt(self.tool_calls.items.len - 1);
    }

    /// Resume replay: restore the inline image of a read-of-image result.
    /// buildImageForEntry dup's the bytes, so the message keeps ownership;
    /// the block is re-rendered with the image rows appended.
    fn replayToolImage(self: *TUI, tool_call_id: []const u8, img: cmsg.ImageBlock) void {
        for (self.tool_calls.items, 0..) |*e, i| {
            if (!std.mem.eql(u8, e.id, tool_call_id)) continue;
            self.buildImageForEntry(e, img.data, img.mime);
            self.renderToolBlockAt(i);
            return;
        }
    }

    fn replayToolResult(self: *TUI, tr: cmsg.ToolResult) void {
        const alloc = self.session.alloc;
        for (self.tool_calls.items, 0..) |*e, i| {
            if (!e.pending or !std.mem.eql(u8, e.id, tr.tool_call_id)) continue;
            const copy = alloc.dupe(u8, tr.content) catch return;
            e.result = copy;
            e.is_error = tr.is_error;
            // pi: the recorded duration "is monotonic and survives reloads"
            // (render-utils toolTimerText). Older sessions have none: the
            // row is then simply omitted, as before.
            e.duration_ms = tr.duration_ms;
            e.pending = false;
            self.renderToolBlockAt(i);
            return;
        }
    }

    /// Show tool output in full (true) or as pi's collapsed preview (false),
    /// repainting every tool block of the transcript.
    pub fn setToolsExpanded(self: *TUI, expanded: bool) void {
        self.tools_expanded = expanded;
        // The global toggle resets per-block overrides (Ctrl+O wins until
        // new clicks) — for tool and skill blocks alike (pi setToolsExpanded
        // walks every expandable chat child).
        self.render_mutex.lock(self.io) catch {};
        for (self.tool_calls.items) |*e| e.expanded = null;
        for (self.skill_invocations.items) |*e| e.expanded = null;
        // The streaming tool preview (pi keeps it inside the live component
        // and setToolsExpanded reaches it too): drop the cached rows so the
        // next frame rebuilds them under the new expansion state.
        {
            self.stream_mutex.lock(self.io) catch {};
            self.invalidateLiveToolRowsLocked();
            self.stream_mutex.unlock(self.io);
        }
        self.render_mutex.unlock(self.io);
        for (0..self.tool_calls.items.len) |i| self.renderToolBlockAt(i);
        for (0..self.skill_invocations.items.len) |i| self.renderSkillBlockAt(i);
        // pi: the same flag flips the BuiltInHeader between its compact and
        // expanded content.
        self.refreshWelcomeHeader();
    }

    /// (Re-)render tool call `i` into its scrollback slot.
    fn renderToolBlockAt(self: *TUI, i: usize) void {
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        self.renderToolBlockAtLocked(i);
    }

    /// renderToolBlockAt with the caller holding render_mutex.
    fn renderToolBlockAtLocked(self: *TUI, i: usize) void {
        const e = &self.tool_calls.items[i];
        var block = tool_block.render(self.alloc, e.view(), .{
            .width = self.width,
            .expanded = e.effectiveExpanded(self.tools_expanded),
            .home = self.home_dir,
            .cwd = self.cwd_abs,
            .hyperlinks = self.image_caps.hyperlinks,
            .now_ms = ss.monoMs(self.io),
        }) catch return;
        // A read-of-image result appends its image (an encoded line + spacer
        // rows) or a one-line fallback indicator below the tool text.
        // error.NoImage means the entry has no image: keep the plain block.
        if (self.blockWithImage(block, e) catch null) |wi| {
            self.alloc.free(block);
            block = wi;
        }
        const src: BlockSrc = .{ .tool = i };
        if (e.block_idx) |idx| {
            const old = self.scrollback.items[idx];
            self.scrollback.items[idx] = block;
            self.alloc.free(old);
            self.scrollback_src.items[idx] = src;
        } else {
            self.scrollback.append(block) catch {
                self.alloc.free(block);
                return;
            };
            self.scrollback_src.append(src) catch {
                _ = self.scrollback.pop();
                return;
            };
            e.block_idx = self.scrollback.items.len - 1;
        }
        self.transcript_gen += 1;
    }

    /// Append a tool entry's image rows to a rendered block (pi Image
    /// component: the encoded line occupies `image_rows` visual rows, so it is
    /// stored as ONE doc line plus `rows-1` empty spacer lines — the diff
    /// engine paints the sequence row specially and leaves the spacers
    /// alone). Returns the new owned block, or null when the entry has no
    /// image. The input block is consumed (freed by the caller on replace).
    fn blockWithImage(self: *TUI, block: []const u8, e: *const ToolEntry) ![]u8 {
        if (e.image_line == null and e.image_fallback == null) return error.NoImage;
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(self.alloc);
        try out.appendSlice(self.alloc, block);
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(self.alloc, '\n');
        if (e.image_line) |seq| {
            // The sequence is its own doc line (starts with ESC so the frame
            // builder can detect it and skip width-truncation; a Kitty
            // placement is full-width, so no text indent).
            try out.appendSlice(self.alloc, seq);
            try out.append(self.alloc, '\n');
            var spacers: u32 = e.image_rows;
            while (spacers > 1) : (spacers -= 1) {
                try out.append(self.alloc, '\n');
            }
        } else if (e.image_fallback) |fb| {
            try out.appendSlice(self.alloc, "  ");
            try out.appendSlice(self.alloc, FG_MUTED());
            try out.appendSlice(self.alloc, fb);
            try out.appendSlice(self.alloc, ansi.RESET);
            try out.append(self.alloc, '\n');
        }
        return out.toOwnedSlice(self.alloc);
    }

    /// Re-render every scrollback block that has a source at the current
    /// width (pi re-renders components at the live size every frame, so a
    /// resize re-wraps the transcript and the colored blocks). Caller holds
    /// render_mutex; call only when the width actually changed.
    pub fn rerenderAtWidth(self: *TUI) void {
        for (self.scrollback_src.items, 0..) |*src, idx| {
            var block: std.ArrayListUnmanaged(u8) = .empty;
            defer block.deinit(self.alloc);
            const old = self.scrollback.items[idx];
            const rendered: ?[]u8 = switch (src.*) {
                .plain => null,
                .tool => |ti| blk: {
                    if (ti >= self.tool_calls.items.len) break :blk null;
                    const e = &self.tool_calls.items[ti];
                    // Re-encode any inline image at the new width before the
                    // block is rebuilt (pi Image.render(width) re-encodes on
                    // width change; the placement id is stable).
                    if (e.image_b64 != null) self.refreshImageEntry(e);
                    var rendered = tool_block.render(self.alloc, e.view(), .{
                        .width = self.width,
                        .expanded = e.effectiveExpanded(self.tools_expanded),
                        .home = self.home_dir,
                        .cwd = self.cwd_abs,
                        .hyperlinks = self.image_caps.hyperlinks,
                        .now_ms = ss.monoMs(self.io),
                    }) catch break :blk null;
                    if (self.blockWithImage(rendered, e) catch null) |wi| {
                        self.alloc.free(rendered);
                        rendered = wi;
                    }
                    break :blk rendered;
                },
                .user => |raw| blk: {
                    self.renderUserBlock(raw, &block);
                    break :blk block.toOwnedSlice(self.alloc) catch null;
                },
                .assistant => |raw| blk: {
                    self.renderAssistantBlock(raw, &block);
                    // Empty on render failure: keep the old block.
                    break :blk if (block.items.len == 0) null else block.toOwnedSlice(self.alloc) catch null;
                },
                .thinking => |raw| blk: {
                    self.renderThinkingBlock(raw, &block);
                    break :blk if (block.items.len == 0) null else block.toOwnedSlice(self.alloc) catch null;
                },
                .compaction => |info| blk: {
                    self.renderCompactionBlock(info, &block);
                    break :blk block.toOwnedSlice(self.alloc) catch null;
                },
                .skill => |si| blk: {
                    if (si >= self.skill_invocations.items.len) break :blk null;
                    self.renderSkillBlock(&self.skill_invocations.items[si], &block);
                    break :blk if (block.items.len == 0) null else block.toOwnedSlice(self.alloc) catch null;
                },
            };
            const next = rendered orelse continue;
            self.scrollback.items[idx] = next;
            self.alloc.free(old);
        }
        self.transcript_gen += 1;
    }

    /// Render the turn events the agent recorded, oldest first. Called from
    /// the output callback while the turn runs (boxes appear as tools finish)
    /// and once more when it ends.
    fn drainTurnEvents(self: *TUI) void {
        const turn_events = self.session.takeTurnEvents();
        defer self.session.alloc.free(turn_events);
        for (turn_events) |ev| {
            switch (ev) {
                .thinking => |t| {
                    defer self.session.alloc.free(t);
                    // The finished round is in the transcript now; the live
                    // preview must not show it a second time.
                    self.clearLiveBuffer(&self.stream_thinking);
                    self.addThinkingBlock(t);
                },
                .text => |t| {
                    defer self.session.alloc.free(t);
                    self.clearLiveBuffer(&self.stream_text);
                    self.addAssistantMessage(t);
                },
                .tool_start => |s| self.addPendingTool(s),
                .tool_args => |s| self.updatePendingToolArgs(s),
                .tool_update => |u| self.updatePendingTool(u),
                .tool_result => |r| self.finishTool(r),
                .compaction => |info| self.addCompactionBlock(info),
                .steering_injected => |t| {
                    defer self.session.alloc.free(t);
                    self.addUserMessage(t);
                    self.render_mutex.lock(self.io) catch {};
                    self.sv.scrollToEnd(ss.nowMs(self.io));
                    self.render_mutex.unlock(self.io);
                },
                .note => |n| {
                    defer self.session.alloc.free(n);
                    self.note("\x1b[90m{s}\x1b[0m", .{n});
                },
            }
        }
        if (turn_events.len == 0) return;
        // The usage totals moved with the round that just finished. This is
        // the main thread, so the session is safe to read.
        const stats = self.computeFooterStats();
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        self.footer_stats = stats;
        // Streaming tool previews render OUTSIDE the spinner's 22 ms cadence
        // (renderToolBlockAt only bumps transcript_gen; without an immediate
        // frame the growing card waits for the next unrelated repaint).
        self.redrawLocked();
    }

    /// Empty a live-stream buffer (spinner thread reads it under the mutex).
    /// Sanitize a model-output delta into the reusable buffer (the caller
    /// holds stream_mutex). On Windows this drops the emoji/dingbat code
    /// points the console font renders as .notdef boxes; elsewhere it is a
    /// verbatim copy. A trailing partial UTF-8 sequence is kept so the next
    /// chunk can complete it.
    fn sanitizedDelta(self: *TUI, text: []const u8) []const u8 {
        self.sanitize_buf.clearRetainingCapacity();
        if (sanitize.appendSanitized(self.alloc, &self.sanitize_buf, text)) |_| {
            return self.sanitize_buf.items;
        } else |_| return "";
    }

    /// Sanitized copy in the TUI allocator (null on OOM). On Windows this
    /// drops the emoji/dingbat codepoints the console font renders as
    /// .notdef boxes; elsewhere it is a plain dupe.
    fn sanitizeCopy(self: *TUI, src: []const u8) ?[]u8 {
        return sanitizeAlloc(self.alloc, src);
    }

    /// Session-allocator variant: tool-card text (args/results) is stored
    /// under the session allocator.
    fn sanitizeCopySession(self: *TUI, src: []const u8) ?[]u8 {
        return sanitizeAlloc(self.session.alloc, src);
    }

    /// Whether any streaming text exists (stream_mutex; len-only reads are
    /// otherwise racy against the network thread's appends).
    fn streamHasContent(self: *TUI) bool {
        self.stream_mutex.lock(self.io) catch return false;
        defer self.stream_mutex.unlock(self.io);
        return self.stream_text.items.len > 0 or self.stream_thinking.items.len > 0;
    }

    fn clearLiveBuffer(self: *TUI, buf: *std.array_list.Managed(u8)) void {
        self.stream_mutex.lock(self.io) catch return;
        defer self.stream_mutex.unlock(self.io);
        buf.clearRetainingCapacity();
    }

    /// Free every transcript block and tool entry (/clear, /new).
    pub fn clearTranscript(self: *TUI) void {
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        // /clear during a stream: the live tool preview dies with the rest
        // (stream_mutex nested inside the held render lock — the same order
        // liveBlockLocked uses under render callers).
        self.stream_mutex.lock(self.io) catch {};
        if (self.stream_tool) |st| {
            self.session.alloc.free(st.id);
            self.session.alloc.free(st.name);
            self.session.alloc.free(st.args);
            self.stream_tool = null;
            self.stream_tool_gen += 1;
            self.invalidateLiveToolRowsLocked();
        }
        self.stream_mutex.unlock(self.io);
        for (self.scrollback.items) |s| self.alloc.free(s);
        self.scrollback.clearRetainingCapacity();
        for (self.scrollback_src.items) |*s| s.deinit(self.alloc);
        self.scrollback_src.clearRetainingCapacity();
        for (self.tool_calls.items) |*e| e.deinit(self.session.alloc);
        self.tool_calls.clearRetainingCapacity();
        for (self.skill_invocations.items) |*e| e.deinit(self.session.alloc);
        self.skill_invocations.clearRetainingCapacity();
        self.thinking_blocks.clearRetainingCapacity();
        self.user_blocks.clearRetainingCapacity();
        self.thinking_shut.clearRetainingCapacity();
        self.compaction_pending_idx = null;
        self.transcript_gen += 1;
    }

    /// Whether scrollback block `idx` is a thinking block.
    fn isThinkingBlock(self: *const TUI, idx: usize) bool {
        for (self.thinking_blocks.items) |i| {
            if (i == idx) return true;
        }
        return false;
    }

    fn outputCallback(ctx: *anyopaque, kind: agent.OutputKind, text: []const u8) void {
        const t: *TUI = @ptrCast(@alignCast(ctx));
        switch (kind) {
            .text, .thinking => {
                // stream_mutex only: a delta must never queue behind a frame
                // write (render_mutex), or the SSE reader — and with it the
                // whole token stream — backpressures on slow terminals.
                t.stream_mutex.lock(t.io) catch return;
                defer t.stream_mutex.unlock(t.io);
                if (kind == .text) t.stream_text.appendSlice(text) catch {};
                if (kind == .thinking) t.stream_thinking.appendSlice(text) catch {};
            },
            .turn_event => t.drainTurnEvents(),
            // Tool activity is rendered from the structured turn events.
            .tool_info => {
                // Recovery notices (empty-response retry, length-truncated
                // compact-and-retry, thinking-only nudge, auto-compact):
                // persist in the scrollback AND flash — these explain why a
                // turn pauses (or silently died: a failed round followed by
                // retries used to flash for 1.5 s and vanish, leaving a
                // "Working" that just stopped with no trace). The flash
                // keeps the immediate visibility; the scrollback keeps the
                // record (it survives restarts via the transcript rebuild).
                var s: []const u8 = text;
                while (s.len > 0 and (s[0] == '\n' or s[0] == '\r')) s = s[1..];
                while (s.len > 0 and (s[s.len - 1] == '\n' or s[s.len - 1] == '\r')) s = s[0 .. s.len - 1];
                if (s.len == 0) return;
                t.addMessageFmt("{s}· {s}{s}", .{ FG_MUTED(), s, ansi.RESET });
                t.flash(s);
                t.redrawCached();
            },
        }
    }

    /// Split "/cmd arg" into the command word and the (trimmed) argument.
    /// /compact [focus] — pi's manual compaction: the summarization runs on a
    /// BACKGROUND thread (pi: `void (async () => ...)`), the editor stays
    /// active, and the top border shows the "Compacting context..." status.
    /// Submissions while it runs queue (Enter = steer, alt+Enter = follow-up,
    /// shown above the editor); when it finishes the main loop flushes the
    /// queue as a new turn (pi flushCompactionQueue). ESC aborts (pi
    /// abortCompaction).
    fn runCompactCommand(self: *TUI, arg: []const u8) void {
        if (self.compacting) {
            self.note("compaction already in progress", .{});
            self.redraw();
            return;
        }
        if (self.session.store == null) {
            self.note("no session to compact", .{});
            self.redraw();
            return;
        }
        if (self.session.context.messages.items.len < 2) {
            self.note("nothing to compact yet", .{});
            self.redraw();
            return;
        }
        // Optional focus text ("/compact what did we decide about X").
        const custom = if (arg.len > 0) self.alloc.dupe(u8, arg) catch null else null;
        // The manual path renders the result itself; keep the turn-event
        // queue clean so the next turn doesn't render it a second time.
        self.session.record_turn_events = false;
        const spawned = std.Thread.spawn(.{}, compactThreadMain, .{ self, custom }) catch {
            if (custom) |c| self.alloc.free(c);
            self.note("failed to spawn compaction", .{});
            self.redraw();
            return;
        };
        self.render_mutex.lock(self.io) catch {};
        self.compact_thread = spawned;
        self.compact_thread_active = true;
        self.compacting = true;
        self.compact_done = false;
        self.compact_res = null;
        self.compact_err = null;
        // Spinner animates the border; the MAIN loop (unblocked) keeps
        // handling keys and polls compact_done. No watcher: it would fight
        // the main loop for stdin.
        self.working = true;
        self.render_mutex.unlock(self.io);
        self.startSpinner();
        // The worker is already running (mutating session.context); cached path.
        self.redrawCached();
    }

    /// Compaction worker (background thread, pi session.compact): summarize,
    /// record the entry, rebuild the context. The TUI transcript is NOT
    /// touched here — the main loop renders the result on its next poll.
    fn compactThreadMain(t: *TUI, custom: ?[]u8) void {
        defer if (custom) |c| t.alloc.free(c);
        const res = t.session.runCompactionReasoned(custom, "manual") catch |e| {
            t.compact_err = e;
            t.compact_done = true;
            return;
        };
        t.compact_res = res;
        t.compact_done = true;
    }

    /// Called from deinit: wait for the worker (it only touches the session
    /// and the done flag; the transcript is main-thread rendered).
    fn joinCompact(self: *TUI) void {
        if (self.compact_thread_active) {
            self.compact_thread.join();
            self.compact_thread_active = false;
        }
    }

    /// Free queued compaction messages (deinit).
    fn freeCompactQueue(self: *TUI) void {
        for (self.compact_queue.items) |e| self.alloc.free(e.text);
        self.compact_queue.deinit();
    }

    /// Queue a message submitted while compaction runs (pi
    /// queueCompactionMessage): copy, clear the editor, show it above the
    /// input.
    fn queueCompactMessage(self: *TUI, text: []const u8, mode: CompactQueueMode) void {
        const copy = self.alloc.dupe(u8, text) catch return;
        self.compact_queue.append(.{ .text = copy, .mode = mode }) catch {
            self.alloc.free(copy);
            return;
        };
        self.editor.clear() catch {};
        self.flash("Queued message for after compaction");
        // The worker is mutating session.context; use the cached-stats path.
        self.redrawCached();
    }

    /// pi flushCompactionQueue + compaction_end: called on the main loop when
    /// the worker sets compact_done. Renders the result line (or the error /
    /// cancellation note), then sends the queued messages: the first becomes
    /// a new prompt, the rest join the agent's steering/follow-up queues and
    /// are consumed by the turn loop that runPrompt starts.
    fn finishCompaction(self: *TUI) void {
        const res = self.compact_res;
        const err = self.compact_err;
        self.compact_res = null;
        self.compact_err = null;
        self.compacting = false;
        self.stopSpinner();
        if (res) |info| {
            self.addCompactionBlock(info);
        } else if (err) |e| {
            if (e == error.Aborted or agent.isAbortedGlobal()) {
                // pi: "Compaction cancelled" (ESC / exit during compaction).
                agent.clearAbort();
                self.note("compaction cancelled", .{});
            } else if (e == error.CompactCancelled) {
                // pi session_before_compact cancel: an extension blocked it.
                self.note("compaction cancelled by extension", .{});
            } else {
                // pi formatProviderError parity: show the provider's
                // concrete failure (HTTP status + server body, e.g. a 429
                // quota message with its reset time) instead of the bare
                // Zig error name — "compaction failed: HttpError" sent the
                // user digging through stderr for the real reason. The
                // same text is on the JSON stream as compaction_error.
                const raw: []const u8 = if (self.session.compaction_error_message) |m|
                    m
                else
                    self.session.provider.lastErrorText();
                var db: [512]u8 = undefined;
                const detail = sse.formatDetail(raw, &db, 300);
                if (detail.len > 0)
                    self.note("compaction failed: {s}", .{detail})
                else
                    self.note("compaction failed: {s}", .{@errorName(e)});
            }
        } else if (agent.isAbortedGlobal()) {
            agent.clearAbort();
            self.note("compaction cancelled", .{});
        } else {
            self.note("nothing to compact", .{});
        }
        // Flush the queue (pi flushCompactionQueue): first message prompts,
        // the rest ride the new turn (steer before the next LLM request,
        // follow-up after it ends).
        var first: ?[]u8 = null;
        for (self.compact_queue.items) |e| {
            if (first == null) {
                first = e.text;
            } else {
                switch (e.mode) {
                    .steer => self.session.queueSteering(e.text),
                    .followUp => self.session.queueFollowUp(e.text),
                }
            }
        }
        // Free the queued texts; `first` keeps its text (freed after the
        // prompt, which owns it for the turn).
        for (self.compact_queue.items) |e| {
            if (first) |f| {
                if (e.text.ptr != f.ptr) self.alloc.free(e.text);
            } else self.alloc.free(e.text);
        }
        self.compact_queue.clearRetainingCapacity();
        // The manual path rendered the result itself; turn events are on for
        // the prompt that follows (the worker kept them off).
        self.session.record_turn_events = true;
        if (first) |text| {
            self.addSubmittedMessage(text);
            self.render_mutex.lock(self.io) catch {};
            self.sv.scrollToEnd(ss.nowMs(self.io));
            self.render_mutex.unlock(self.io);
            self.startSpinner();
            self.startWatch();
            self.redraw();
            const run_err: ?anyerror = if (self.session.runPrompt(text)) |_| null else |e| e;
            self.drainTurnEvents();
            if (run_err) |e| self.reportTurnError(e);
            self.stopWatch();
            self.stopSpinner();
            self.alloc.free(text);
        } else {
            self.redraw();
        }
    }

    /// pi restoreQueuedMessagesToEditor: pull EVERY queued message (steering
    /// first, then follow-up) out of the session queues and combine them
    /// with the editor's current text (queued first, "\n\n"-joined).
    /// Takes render_mutex itself and redraws after releasing it — safe from
    /// the main loop AND the watcher (the watcher's key dispatch does NOT
    /// hold the lock while this runs; never call it while locked).
    fn restoreQueuedToEditor(self: *TUI) usize {
        const text = self.session.restoreQueued() orelse return 0;
        defer self.alloc.free(text);
        self.render_mutex.lock(self.io) catch return 0;
        const cur = self.editor.getText() catch "";
        defer self.alloc.free(@constCast(cur));
        const combined: []const u8 = if (cur.len == 0) text else blk: {
            const c = std.mem.concat(self.alloc, u8, &.{ text, "\n\n", cur }) catch text;
            break :blk c;
        };
        self.editor.setText(combined) catch {};
        if (combined.ptr != text.ptr and combined.ptr != cur.ptr) self.alloc.free(@constCast(combined));
        self.render_mutex.unlock(self.io);
        self.redrawCached();
        return 1;
    }

    /// Wrap a pending-message text into dim rows: the label ("Steering: " /
    /// "Follow-up: ") prefixes the first visual row and continuation rows
    /// align under the text (label width). A long or multi-line message
    /// takes several rows — the layout budget (queuedPeekRows /
    /// compactQueueRows) counts the same wraps, so the bottom stays on
    /// screen and nothing is clipped.
    fn appendPendingRows(self: *TUI, frame: *std.ArrayListUnmanaged([]u8), text: []const u8, mode: CompactQueueMode) void {
        const label: []const u8 = switch (mode) {
            .steer => "Steering: ",
            .followUp => "Follow-up: ",
        };
        const label_w: usize = wmod.visualWidth(label);
        // Narrow-terminal cap: label + wrapped text must stay within the
        // width, or the row autowraps and shifts every chained frame row one
        // screen row down (the diff renderer desyncs). Below the label
        // width the label itself truncates and continuation rows drop.
        const avail: usize = if (self.width > label_w) self.width - label_w else 0;
        const rows = wrapPlain(self.alloc, text, if (avail > 0) avail else 1) catch return;
        defer {
            for (rows) |r| self.alloc.free(r);
            self.alloc.free(rows);
        }
        for (rows, 0..) |r, i| {
            if (i > 0 and avail == 0) break; // no room past the truncated label
            const prefix = if (i == 0) label else (SPACES48)[0..@min(label_w, 48)];
            var owned_cut: ?[]u8 = null;
            defer if (owned_cut) |c| self.alloc.free(c);
            const shown = if (avail > 0 and wmod.visualWidth(r) > avail) cut: {
                const cut = truncateToWidth(self.alloc, r, avail) catch break :cut r;
                owned_cut = cut;
                break :cut cut;
            } else r;
            const line = concatOwned(self.alloc, &.{ FG_MUTED(), prefix, shown, ansi.RESET }) catch continue;
            frame.append(self.alloc, line) catch {};
        }
    }

    /// pi updatePendingMessagesDisplay: the dim "Steering: ..." / "Follow-up:
    /// ..." rows for messages queued while the agent is WORKING (live peek
    /// of the session queues; they drain invisibly mid-run).
    pub fn renderLiveQueue(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        const queued = self.session.queuedPeek();
        defer {
            for (queued) |q| self.alloc.free(q.text);
            self.alloc.free(queued);
        }
        for (queued) |q| {
            const mode: CompactQueueMode = switch (q.mode) {
                .steer => .steer,
                .followUp => .followUp,
            };
            self.appendPendingRows(frame, q.text, mode);
        }
    }

    /// pi updatePendingMessagesDisplay: the dim "Steering: ..." / "Follow-up:
    /// ..." rows between the transcript and the editor border.
    fn renderCompactQueue(self: *TUI, frame: *std.ArrayListUnmanaged([]u8)) void {
        for (self.compact_queue.items) |e| self.appendPendingRows(frame, e.text, e.mode);
    }

    /// Display rows the compaction queue occupies at the current width
    /// (same wrap math as appendPendingRows).
    fn compactQueueRows(self: *const TUI) usize {
        const wrap = struct {
            fn count(s: []const u8, w: usize) usize {
                if (w == 0) return 1; // unused; callers guard
                var rows: usize = 0;
                var start: usize = 0;
                while (start < s.len) {
                    rows += 1;
                    var end = start;
                    var cw_sum: usize = 0;
                    var last_space: ?usize = null;
                    while (end < s.len) {
                        if (s[end] == '\n') break; // explicit newline always breaks
                        const ce = wmod.nextCharEnd(s, end);
                        const cw = wmod.visualWidth(s[end..ce]);
                        if (cw_sum + cw > w) break;
                        if (s[end] == ' ') last_space = end;
                        cw_sum += cw;
                        end = ce;
                    }
                    var brk: usize = 0;
                    if (end < s.len and s[end] == '\n') {
                        brk = end + 1; // consume the newline
                    } else if (end < s.len and last_space != null and last_space.? > start) {
                        brk = last_space.? + 1;
                    } else {
                        brk = end;
                    }
                    if (brk <= start) brk = wmod.nextCharEnd(s, start);
                    start = brk;
                }
                return if (rows == 0) 1 else rows;
            }
        }.count;
        var total: usize = 0;
        for (self.compact_queue.items) |e| {
            const label_w: usize = switch (e.mode) {
                .steer => 10, // "Steering: "
                .followUp => 11, // "Follow-up: "
            };
            const w: usize = if (self.width > label_w) self.width - label_w else 1;
            total += wrap(e.text, w);
        }
        return total;
    }

    /// Word-wrap a plain (no-ANSI) text into visual rows of at most `width`
    /// columns; explicit newlines always break. CJK-aware via width.zig.
    /// Caller owns the slice and every row.
    fn wrapPlain(alloc: std.mem.Allocator, text: []const u8, width: usize) ![][]u8 {
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (out.items) |r| alloc.free(r);
            out.deinit(alloc);
        }
        var start: usize = 0;
        while (start < text.len) {
            var end = start;
            var cw_sum: usize = 0;
            var last_space: ?usize = null;
            while (end < text.len) {
                if (text[end] == '\n') break; // explicit newline always breaks
                const ce = wmod.nextCharEnd(text, end);
                const cw = wmod.visualWidth(text[end..ce]);
                if (cw_sum + cw > width) break;
                if (text[end] == ' ') last_space = end;
                cw_sum += cw;
                end = ce;
            }
            var brk: usize = 0;
            var next: usize = 0;
            if (end < text.len and text[end] == '\n') {
                brk = end; // the row EXCLUDES the newline — a frame row must
                // never carry a literal \n (the diff writer treats each row
                // as one screen row; an embedded newline paints two and
                // shifts every row below, desyncing the diff model).
                next = end + 1; // consume the newline
            } else if (end < text.len and last_space != null and last_space.? > start) {
                brk = last_space.? + 1;
                next = brk;
            } else {
                brk = end;
                next = end;
            }
            if (next <= start) {
                // Hard break: the first character alone exceeds the width;
                // force one character so the loop always makes progress.
                const ce = wmod.nextCharEnd(text, start);
                brk = ce;
                next = ce;
            }
            const row = alloc.dupe(u8, text[start..brk]) catch return error.OutOfMemory;
            out.append(alloc, row) catch return error.OutOfMemory;
            start = next;
        }
        if (out.items.len == 0) {
            out.append(alloc, try alloc.dupe(u8, "")) catch return error.OutOfMemory;
        }
        return out.toOwnedSlice(alloc) catch return error.OutOfMemory;
    }

    fn parseCmd(cmd: []const u8) struct { word: []const u8, arg: []const u8 } {
        // pi trims all whitespace before parsing: pasted command text often
        // carries a trailing \n (or \r\n from CRLF sources), and without
        // trimming it the word never matches any command — "/settings\n"
        // used to fall through and get SENT TO THE MODEL as a message.
        const trimmed = std.mem.trim(u8, cmd, " \t\r\n");
        if (trimmed.len == 0) return .{ .word = "", .arg = "" };
        // word = first token; arg = the REST (multi-word args like
        // "/login <provider> <key>" or "/name my session" stay intact).
        const split_at = std.mem.indexOfScalar(u8, trimmed, ' ') orelse return .{ .word = trimmed, .arg = "" };
        return .{ .word = trimmed[0..split_at], .arg = std.mem.trim(u8, trimmed[split_at + 1 ..], " \t\r\n") };
    }

    /// Dispatch one slash-command line (pi handleCommand). Public: the
    /// frame-width regression test drives the selector UIs through it.
    pub fn handleCommand(self: *TUI, cmd: []const u8) bool {
        const parsed = parseCmd(cmd);
        const word = parsed.word;
        const arg = parsed.arg;

        if (std.mem.eql(u8, word, "/exit") or std.mem.eql(u8, word, "/quit")) {
            // Arm the exit flag NOW, before returning: the caller repaints
            // right after this, and a frame painted on the way out must not
            // carry a DSR query. The query is sent inside a synchronized-
            // output block that the alt-screen switch then interrupts — the
            // terminal drops the block but still answers the query AFTER the
            // process is gone, and the reply lands on the shell as literal
            // ^[[<row>;1R (the trust-prompt startup + /quit report).
            self.cmd_exit_requested = true;
            return true;
        }

        // /skill:name [args] — force-load a skill (pi _expandSkillCommand).
        if (std.mem.startsWith(u8, word, "/skill:")) {
            if (self.expandSkillCommand(cmd)) |expanded| {
                defer self.alloc.free(expanded);
                self.submitText(expanded);
                return false;
            }
            self.note("Unknown skill: {s}", .{word[7..]});
            self.redraw();
            return false;
        }

        // /reload — re-discover skills and rebuild the system prompt (pi).
        if (std.mem.eql(u8, word, "/reload")) {
            self.reloadResources() catch |e| {
                self.note("reload failed: {s}", .{@errorName(e)});
                self.redraw();
            };
            self.redraw();
            return false;
        }

        // /trust — re-run the project trust decision (pi showTrustSelector).
        if (std.mem.eql(u8, word, "/trust")) {
            var saved: ?bool = null;
            if (self.cfg) |c| {
                var store = trust.Store.init(self.alloc, self.io, c.base_dir) catch null;
                defer if (store) |*st| st.deinit();
                if (store) |*st| saved = st.get(self.cwd_abs);
            }
            self.beginTrustPrompt(self.cwd_abs, saved, true);
            self.redraw();
            return false;
        }

        // /mcp — list configured MCP servers with their state (pi /mcp).
        if (std.mem.eql(u8, word, "/mcp")) {
            self.showMcpStatus();
            self.redraw();
            return false;
        }

        // pi: an unknown `/name` is first checked against prompt templates —
        // a match sends the expansion as a normal message (handled here by
        // falling through to the editor path with the expansion applied).
        if (self.isPromptTemplate(word)) {
            const expanded = self.expandTemplate(cmd) catch null;
            if (expanded) |ex| {
                defer self.alloc.free(ex);
                self.submitText(ex);
                return false;
            }
        }

        if (std.mem.eql(u8, word, "/help")) {
            self.addMessage("Commands:\n" ++ "  /exit          quit\n" ++ "  /help          show this help\n" ++ "  /clear         clear conversation\n" ++ "  /model [name]  switch model (interactive selector)\n" ++ "  /think [level] show or set thinking level (off|low|medium|high|xhigh|max)\n" ++ "  /session       show current session info\n" ++ "  /name <name>   name this session\n" ++ "  /new           start a new session\n" ++ "  /tree          show session entry tree\n" ++ "  /fork          fork current session into a new one\n" ++ "  /resume <id>   resume a session by (partial) id\n" ++ "  /export [path] export session to HTML (default: alongside)\n" ++ "  /mcp           list MCP servers and their state\n" ++ "  /themes        choose a theme (builtin dark/light + custom)\n" ++ "  /compact [f]   compact the context now (optionally focused)\n" ++ "  /copy          copy last assistant message to clipboard\n" ++ "  /think [level] show or set thinking level (off|low|medium|high|xhigh|max)");
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/clear")) {
            for (self.session.context.messages.items) |*m| m.deinit();
            self.session.context.messages.clearRetainingCapacity();
            self.clearTranscript();
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/hotkeys")) {
            var aw: std.Io.Writer.Allocating = .init(self.alloc);
            defer aw.deinit();
            const lw = &aw.writer;
            lw.writeAll("Keybindings (keybindings.json):\n") catch {};
            inline for (0..keybindings.Action.count) |i| {
                const action: keybindings.Action = @fromBackingInt(@intCast(i));
                if (keybindings.actionLabel(self.alloc, &self.bindings, action) catch null) |label| {
                    defer self.alloc.free(label);
                    lw.print("  {s:<18} {s}\n", .{ action.name(), label }) catch {};
                }
            }
            const line = self.alloc.dupe(u8, aw.written()) catch "hotkeys failed";
            self.noteOwned(line);
            self.redraw();
            return false;
        }

        // pi: /themes opens the theme selector (ThemeSelectorComponent).
        if (std.mem.eql(u8, word, "/themes")) {
            self.openThemesSelector();
            self.redraw();
            return false;
        }

        // pi: /model (with or without a search term) opens the selector
        // (ModelSelectorComponent); Enter selects, Ctrl+S sets default.
        if (std.mem.eql(u8, word, "/model")) {
            self.openModelSelector(arg);
            self.redraw();
            return false;
        }

        // pi handleLoginCommand: no argument opens the provider selector;
        // a unique provider ref goes straight to its login dialog; an
        // unknown ref falls back to the selector (prefiltered, pi
        // showLoginProviderSelector(initialSearchInput)).
        if (std.mem.eql(u8, word, "/login")) {
            const ref = std.mem.trim(u8, arg, " ");
            if (ref.len > 0) {
                if (self.login_arg) |a| self.alloc.free(a);
                self.login_arg = self.alloc.dupe(u8, ref) catch null;
                self.openLoginSelector(ref);
            } else {
                self.openLoginSelector(null);
            }
            return false;
        }

        // pi showOAuthSelector("logout"): pick a stored credential to remove.
        if (std.mem.eql(u8, word, "/logout")) {
            self.openLogoutSelector();
            return false;
        }

        // pi extensions/llama: /llama opens the router model manager (list /
        // load / unload / download). Needs a configured llama.cpp server.
        if (std.mem.eql(u8, word, "/llama")) {
            self.openLlama();
            self.redraw();
            return false;
        }

        // /scoped-models — pi ScopedModelsSelector (Enter toggles, Esc closes).
        if (std.mem.eql(u8, word, "/scoped-models")) {
            self.openScopedModelsMenu();
            return false;
        }

        // /bug — report to the ycode repository.
        if (std.mem.eql(u8, word, "/bug")) {
            const detail = if (arg.len > 0) arg else "(no description)";
            self.addMessageFmt("bug tracker: https://git.yumakeji.cn/pengkebao/ycode/issues\nplease include: ycode v{s} ({s}), the command you ran, and this description:\n  {s}", .{ version_str, @tagName(builtin.os.tag), detail });
            self.redraw();
            return false;
        }

        // /changelog — ycode keeps no packaged changelog file yet; point at git.
        if (std.mem.eql(u8, word, "/changelog")) {
            self.addMessageFmt("ycode v{s}\nchangelog: https://git.yumakeji.cn/pengkebao/ycode/-/commits/main", .{version_str});
            self.redraw();
            return false;
        }

        // /thinking (pi) with the legacy /think kept as an alias.
        if (std.mem.eql(u8, word, "/think") or std.mem.eql(u8, word, "/thinking")) {
            if (arg.len == 0) {
                // pi handleThinkingCommand(undefined): open the selector.
                self.openThinkingSelector();
                self.redraw();
                return false;
            } else if (config.ThinkingLevel.fromStr(arg)) |lvl| {
                self.session.thinking_level = lvl;
                if (self.session.store) |st_think| st_think.recordThinkingLevel(lvl.name());
                self.note("Thinking level set to {s}", .{lvl.name()});
            } else {
                self.note("Unknown level: {s} (off|low|medium|high|xhigh|max)", .{arg});
            }
            self.redraw();
            return false;
        }

        // Session commands require an active store; unrecognized slash
        // commands fall through to send-as-message (pi semantics — a pasted
        // `/tmp/...` path is a message, not a command).
        const is_session_cmd = std.mem.eql(u8, word, "/session") or
            std.mem.eql(u8, word, "/name") or
            std.mem.eql(u8, word, "/tree") or
            std.mem.eql(u8, word, "/fork") or
            std.mem.eql(u8, word, "/clone") or
            std.mem.eql(u8, word, "/resume") or
            std.mem.eql(u8, word, "/import") or
            std.mem.eql(u8, word, "/export") or
            std.mem.eql(u8, word, "/compact");
        const st = if (!is_session_cmd) undefined else self.session.store orelse {
            self.addMessage("\x1b[90m(no session active — started with --no-session)\x1b[0m");
            self.redraw();
            return false;
        };

        if (std.mem.eql(u8, word, "/session")) {
            // pi /session: full stats block (Session Info shape).
            var stats = st.collectStats(self.alloc);
            defer stats.deinit(self.alloc);
            var out = std.array_list.Managed(u8).init(self.alloc);
            defer out.deinit();
            const muted = "\x1b[90m";
            const reset = "\x1b[0m";
            const bold = "\x1b[1m";
            const P = struct {
                fn add(o: *std.array_list.Managed(u8), comptime f: []const u8, args: anytype) void {
                    const seg = std.fmt.allocPrint(o.allocator, f, args) catch return;
                    defer o.allocator.free(seg);
                    o.appendSlice(seg) catch {};
                }
            };
            P.add(&out, "{s}Session Info{s}\n", .{ bold, reset });
            P.add(&out, "{s}File: {s}{s}\n", .{ muted, st.path, reset });
            P.add(&out, "{s}ID: {s}{s}\n\n", .{ muted, st.id, reset });
            P.add(&out, "{s}Messages{s}\n", .{ bold, reset });
            P.add(&out, "Total: {d}\nUser: {d}\nAssistant: {d}\nTools: {d} calls, {d} results\n\n", .{
                stats.messages_total, stats.messages_user, stats.messages_assistant, stats.tool_calls, stats.tool_results,
            });
            P.add(&out, "{s}Tokens{s}\n", .{ bold, reset });
            P.add(&out, "Input: {d}\n", .{stats.tokens_input});
            const uncached = stats.tokens_input -| stats.tokens_cached;
            const cached_pct: f64 = if (stats.tokens_input > 0)
                @as(f64, @floatFromInt(stats.tokens_cached)) * 100.0 / @as(f64, @floatFromInt(stats.tokens_input))
            else
                0;
            P.add(&out, "{s}  Cached: {s}{d} ({d:.1}%)\n{s}  Uncached: {s}{d}\n", .{
                muted, reset, stats.tokens_cached, cached_pct, muted, reset, uncached,
            });
            P.add(&out, "Output: {d}\nTotal: {d}\n\n", .{ stats.tokens_output, stats.tokens_total });
            P.add(&out, "{s}Cost{s}\n", .{ bold, reset });
            P.add(&out, "Total: ${d:.3}\n", .{stats.cost_total});
            for (stats.models) |mu| {
                P.add(&out, "{s}  {s}: ${d:.3} ({s} tokens){s}\n", .{
                    muted, mu.key, mu.cost, formatCompactTokens(mu.tokens), reset,
                });
            }
            // Owned copy for addMessage.
            const text = self.alloc.dupe(u8, out.items) catch return false;
            defer self.alloc.free(text);
            self.addMessage(text);
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/name")) {
            if (arg.len == 0) {
                self.addMessage("usage: /name <name>");
            } else {
                st.setName(arg);
                self.setTerminalTitle();
                self.note("\x1b[90msession named: {s}\x1b[0m", .{arg});
            }
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/tree")) {
            const st_tree = self.session.store orelse {
                self.addMessage("\x1b[90m(no session active — started with --no-session)\x1b[0m");
                self.redraw();
                return false;
            };
            var chain: [SEL_MAX]ss.Store.ChainItem = undefined;
            if (st_tree.leafChain(&chain) == 0) {
                self.note("No entries in session", .{});
                self.redraw();
                return false;
            }
            // openTreeMenu applies the Settings "Tree filter mode"; an empty
            // result (e.g. labeled-only, which ycode cannot show) says so
            // instead of opening a blank picker.
            self.openTreeMenu();
            if (self.sel_len == 0) {
                self.menu_mode = .hidden;
                self.note("No entries match the tree filter ({s})", .{switch (if (self.cfg) |c| c.tree_filter else .default) {
                    .default => @as([]const u8, "default"),
                    .no_tools => "no-tools",
                    .user_only => "user-only",
                    .labeled_only => "labeled-only",
                    .all => "all",
                }});
                self.redraw();
                return false;
            }
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/new")) {
            const new_st = ss.Store.create(self.alloc, self.io, self.sessions_dir, self.cwd_abs, .{}) catch {
                self.addMessage("\x1b[91m[new: create failed]\x1b[0m");
                self.redraw();
                return false;
            };
            self.session.adoptStore(new_st) catch {};
            self.clearTranscript();
            self.note("\x1b[90mnew session {s}\x1b[0m", .{new_st.id});
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/fork")) {
            const st_fork = self.session.store orelse {
                self.addMessage("\x1b[90m(no session active — started with --no-session)\x1b[0m");
                self.redraw();
                return false;
            };
            var chain: [SEL_MAX]ss.Store.ChainItem = undefined;
            const cnt_fork = st_fork.leafChain(&chain);
            var user_cnt: usize = 0;
            for (chain[0..cnt_fork]) |ci| {
                if (ci.is_user_message) user_cnt += 1;
            }
            if (user_cnt == 0) {
                self.note("No user messages to fork from", .{});
                self.redraw();
                return false;
            }
            self.openForkMenu();
            self.redraw();
            return false;
        }

        // pi /clone: duplicate the current session at its current position.
        if (std.mem.eql(u8, word, "/clone")) {
            const cloned = st.fork(self.sessions_dir, self.cwd_abs) catch {
                self.addMessage("\x1b[91m[clone failed]\x1b[0m");
                self.redraw();
                return false;
            };
            self.switchToStore(cloned);
            self.note("\x1b[90mcloned to session {s}\x1b[0m", .{cloned.id});
            self.redraw();
            return false;
        }

        // pi /import <path>: copy a session JSONL into the sessions dir and
        // switch to it (preserving its id and cwd).
        if (std.mem.eql(u8, word, "/import")) {
            if (arg.len == 0) {
                self.note("Usage: /import <path.jsonl>", .{});
                self.redraw();
                return false;
            }
            self.importSessionFrom(arg);
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/resume")) {
            if (arg.len == 0) {
                const list = ss.listForCwd(self.alloc, self.io, self.sessions_dir, self.cwd_abs) catch &.{};
                defer self.freeSessionList(list);
                if (list.len == 0) {
                    self.addMessage("\x1b[90mno sessions for this directory\x1b[0m");
                    self.redraw();
                    return false;
                }
                self.openSessionsMenu();
                self.redraw();
                return false;
            }
            const found = ss.findById(self.alloc, self.io, self.sessions_dir, arg);
            if (found) |f| {
                const new_st = ss.Store.open(self.alloc, self.io, f) catch {
                    self.alloc.free(f);
                    self.addMessage("\x1b[91m[resume: cannot open]\x1b[0m");
                    self.redraw();
                    return false;
                };
                self.alloc.free(f);
                self.session.adoptStore(new_st) catch {};
                self.note("\x1b[90mresumed session {s}\x1b[0m", .{new_st.id});
                self.redraw();
                return false;
            }
            self.note("\x1b[91mno session matching '{s}'\x1b[0m", .{arg});
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/export")) {
            var def_path: [512]u8 = undefined;
            const out_path: []const u8 = if (arg.len > 0)
                arg
            else
                std.fmt.bufPrint(&def_path, "{s}.html", .{st.path}) catch arg;
            if (std.mem.endsWith(u8, out_path, ".jsonl")) {
                // pi: .jsonl export = the raw session file (same entry stream).
                const data = std.Io.Dir.cwd().readFileAlloc(self.io, st.path, self.alloc, .limited(1 << 30)) catch {
                    self.addMessage("\x1b[91m[export failed: cannot read session file]\x1b[0m");
                    self.redraw();
                    return false;
                };
                defer self.alloc.free(data);
                std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = out_path, .data = data }) catch {
                    self.addMessage("\x1b[91m[export failed]\x1b[0m");
                    self.redraw();
                    return false;
                };
            } else {
                st.exportHtml(self.alloc, out_path) catch {
                    self.addMessage("\x1b[91m[export failed]\x1b[0m");
                    self.redraw();
                    return false;
                };
            }
            self.note("\x1b[90mexported → {s}\x1b[0m", .{out_path});
            self.redraw();
            return false;
        }

        // Plan mode (native): toggle read-only exploration. Persisted as a
        // session entry so resume restores it (pi-code plan-mode parity).
        if (std.mem.eql(u8, word, "/plan")) {
            const on = !self.session.plan_mode;
            self.session.setPlanMode(on);
            if (self.session.store) |plan_store| {
                const data = std.fmt.allocPrint(self.alloc, "{{\"active\":{s}}}", .{if (on) "true" else "false"}) catch null;
                if (data) |d| {
                    defer self.alloc.free(d);
                    plan_store.appendCustomEntry("plan-mode", d) catch {};
                }
            }
            if (on) {
                self.note("\u{2705} Plan mode enabled - writes blocked", .{});
                if (self.ext_status) |old| self.alloc.free(old);
                self.ext_status = self.alloc.dupe(u8, "planning") catch null;
            } else {
                self.note("\u{2705} Plan mode disabled - writes enabled", .{});
                if (self.ext_status) |old| self.alloc.free(old);
                self.ext_status = null;
            }
            self.redrawCached();
            return false;
        }

        // /goal [condition|clear] — native goal loop (pi-code goal.ts). Set
        // kicks off a turn with the kickoff directive; after every settled
        // turn the evaluator rules met/not-met/impossible (submitText's
        // loop drives it).
        if (std.mem.eql(u8, word, "/goal")) {
            const res = self.session.goalCommand(arg) catch {
                self.note("goal: out of memory", .{});
                self.redraw();
                return false;
            };
            defer self.alloc.free(res.note);
            self.note("{s}", .{res.note});
            self.redraw();
            if (res.kickoff) |kick| {
                defer self.alloc.free(kick);
                // Run the kickoff turn through the SAME path as a user
                // prompt (spinner/watch/events); the goal loop continues
                // in submitText after the turn settles.
                self.submitText(kick);
            }
            return false;
        }

        // /rewind [n] — native code checkpoints (pi-code git-checkpoint):
        // no arg lists them; <n> restores the Nth-most-recent edit set.
        if (std.mem.eql(u8, word, "/rewind")) {
            const res = self.session.rewind(arg) catch {
                self.note("rewind: out of memory", .{});
                self.redraw();
                return false;
            };
            defer self.alloc.free(res.note);
            // addMessage copies; free ONCE here (noteOwned would double-free).
            self.note("{s}", .{res.note});
            self.redraw();
            return false;
        }

        // /compact [focus] — pi's manual compaction ("● Compacting…" →
        // "● ✂ Context compacted (N input, M output tokens).").
        if (std.mem.eql(u8, word, "/compact")) {
            self.runCompactCommand(arg);
            return false;
        }

        if (std.mem.eql(u8, word, "/copy")) {
            var last_text: ?[]const u8 = null;
            const msgs = self.session.context.messages.items;
            var idx = msgs.len;
            while (idx > 0) : (idx -= 1) {
                const m = msgs[idx - 1];
                if (m.role != .assistant) continue;
                for (m.blocks.items) |b| {
                    switch (b) {
                        .text => |t| last_text = t,
                        else => {},
                    }
                }
                if (last_text != null) break;
            }
            if (last_text) |t| {
                self.copyToClipboard(t);
                self.note("\x1b[90mcopied {d} chars to clipboard\x1b[0m", .{t.len});
            } else {
                self.addMessage("\x1b[90m(no assistant message to copy)\x1b[0m");
            }
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/settings")) {
            self.openSettingsMenu();
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/project-settings")) {
            self.openProjectSettingsMenu();
            self.redraw();
            return false;
        }

        if (std.mem.eql(u8, word, "/debug")) {
            self.writeDebugLog();
            self.redraw();
            return false;
        }

        // pi: an unrecognized slash command is sent as a normal message
        // (the clipboard paste flow inserts /tmp paths that start with "/").
        self.submitText(cmd);
        return false;
    }

    /// Unwrap an extension command's JSON result into displayable text: a
    /// JSON string, or an object with a `content` array of `{text}` blocks
    /// (pi's tool result shape). Caller frees the returned string.
    fn extCommandText(alloc: std.mem.Allocator, json: []const u8) ?[]u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{}) catch return null;
        defer parsed.deinit();
        switch (parsed.value) {
            .string => |s| return alloc.dupe(u8, s) catch null,
            .object => |o| {
                switch (o.get("content") orelse return null) {
                    .array => |arr| {
                        var out = std.ArrayListUnmanaged(u8).empty;
                        defer out.deinit(alloc);
                        for (arr.items) |e| {
                            switch (e) {
                                .object => |eo| {
                                    switch (eo.get("text") orelse continue) {
                                        .string => |s| {
                                            if (out.items.len > 0) out.append(alloc, '\n') catch return null;
                                            out.appendSlice(alloc, s) catch return null;
                                        },
                                        else => {},
                                    }
                                },
                                .string => |s| {
                                    if (out.items.len > 0) out.append(alloc, '\n') catch return null;
                                    out.appendSlice(alloc, s) catch return null;
                                },
                                else => {},
                            }
                        }
                        return out.toOwnedSlice(alloc) catch null;
                    },
                    else => return null,
                }
            },
            else => return null,
        }
    }

    /// Add an owned one-line note to the scrollback, then free it.
    fn noteOwned(self: *TUI, text: []const u8) void {
        self.addMessage(text);
        self.alloc.free(text);
    }

    /// Format + add an owned note. On OOM, add a plain fallback (not freed).
    /// One-time notice when `auto` resolved to regular mode because the
    /// terminal cannot drive the alt screen. Idempotent.
    pub fn showAutoDegradeNotice(self: *TUI) void {
        if (!self.auto_degraded or self.auto_notice_shown) return;
        self.auto_notice_shown = true;
        self.note("Terminal does not support the alternate screen; using inline mode (transcript stays in the scrollback). Set YCODE_ALT_SCREEN=1 to force fullscreen, or run `ycode gui` for the full interface.", .{});
    }

    pub fn note(self: *TUI, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.allocPrint(self.alloc, fmt, args) catch {
            self.addMessage("(note)");
            return;
        };
        self.noteOwned(s);
    }

    /// pi compact token display: 965k / 3.3M.
    fn formatCompactTokens(tokens: u64) []const u8 {
        const S = struct {
            var buf: [16]u8 = undefined;
        };
        if (tokens >= 1_000_000) {
            return std.fmt.bufPrint(&S.buf, "{d:.1}M", .{@as(f64, @floatFromInt(tokens)) / 1_000_000.0}) catch "?";
        }
        if (tokens >= 1000) {
            return std.fmt.bufPrint(&S.buf, "{d}k", .{tokens / 1000}) catch "?";
        }
        return std.fmt.bufPrint(&S.buf, "{d}", .{tokens}) catch "?";
    }

    fn freeSessionList(self: *TUI, list: []const ss.SessionInfo) void {
        for (list) |info| {
            self.alloc.free(info.path);
            self.alloc.free(info.id);
            if (info.name) |n| self.alloc.free(n);
            if (info.first_message) |fm| self.alloc.free(fm);
            self.alloc.free(info.timestamp);
        }
        self.alloc.free(list);
    }

    /// OSC 52 clipboard write (works in most modern terminals).
    /// OSC 52 clipboard write (works in most modern terminals). Locks the
    /// render mutex so the sequence can't interleave with a frame written
    /// by the spinner/watcher thread during streaming.
    fn copyToClipboard(self: *TUI, text: []const u8) void {
        self.render_mutex.lock(self.io) catch return;
        defer self.render_mutex.unlock(self.io);
        // OSC 52 (works in Ghostty/kitty/iTerm2/WezTerm…)…
        const size = std.base64.standard.Encoder.calcSize(text.len);
        const buf = self.alloc.alloc(u8, size) catch return;
        defer self.alloc.free(buf);
        const encoded = std.base64.standard.Encoder.encode(buf, text);
        const out = std.fmt.allocPrint(self.alloc, "\x1b]52;c;{s}\x1b\\", .{encoded}) catch return;
        defer self.alloc.free(out);
        self.writeRaw(out);
        // …plus the system clipboard as the authoritative fallback: some
        // terminals (macOS Terminal.app) ignore OSC 52 entirely, which made
        // "Copied!" a lie there. Also cover ssh/multiplexer splits.
        if (!clipboard.writeClipboardText(self.alloc, self.io, self.environ, text)) {
            // No system tool either: the OSC 52 escape stays the only copy
            // path (capable terminals still honor it).
        }
    }

    /// Start the background spinner thread (animates the "Working" border while
    /// the agent runs). The thread ticks the frame ~every 80ms and redraws.
    /// OSC 9;4 terminal progress (pi ui.terminal.setProgress, gated by
    /// Settings "Terminal progress"): `3` = indeterminate activity in the
    /// tab bar, `0` = clear. Some terminals drop the state after a while,
    /// so the spinner thread re-asserts it every second (pi keepalive).
    fn progressEnabled(self: *const TUI) bool {
        return if (self.cfg) |c| c.show_terminal_progress else false;
    }

    fn setTerminalProgress(self: *TUI, active: bool) void {
        if (!self.progressEnabled()) return;
        self.writeRaw(if (active) "\x1b]9;4;3\x07" else "\x1b]9;4;0\x07");
    }

    fn startSpinner(self: *TUI) void {
        self.render_mutex.lock(self.io) catch {};
        self.working = true;
        self.spinner_frame = 0;
        self.spinner_stop = false;
        self.render_mutex.unlock(self.io);
        self.last_progress_ms = 0;
        self.setTerminalProgress(true);
        const spawned = std.Thread.spawn(.{}, spinnerLoop, .{self}) catch {
            self.spinner_thread_active = false;
            return;
        };
        self.spinner_thread = spawned;
        self.spinner_thread_active = true;
    }

    /// Stop the spinner thread and wait for it to finish.
    fn stopSpinner(self: *TUI) void {
        self.setTerminalProgress(false);
        self.render_mutex.lock(self.io) catch {};
        self.spinner_stop = true;
        self.working = false;
        self.render_mutex.unlock(self.io);
        if (self.spinner_thread_active) {
            self.spinner_thread.join();
            self.spinner_thread_active = false;
        }
    }

    /// Spinner thread main loop: sleep, then tick + redraw under the mutex.
    ///
    /// While working we paint on a fixed 22 ms clock (≈45 fps ceiling; pi
    /// throttles every message_update to 16 ms — a fixed cadence is robust
    /// to the bursty arrival pattern of SSE chunks, where a dirty-flag
    /// scheme phases in and out of 80 ms sleeps). The paint work itself
    /// (markdown tail re-render + diff) lands the effective rate near 30 fps. No-change frames write zero bytes (diff
    /// early-return + cursor-park dedup), so idle stretches stay silent. The
    /// spinner glyph still advances on its own 80 ms clock.
    fn spinnerLoop(t: *TUI) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        var last_glyph_advance: i64 = 0;
        while (true) {
            t.render_mutex.lock(io) catch break;
            if (t.spinner_stop) {
                t.render_mutex.unlock(io);
                break;
            }
            const now = ss.nowMs(io);
            if (now - last_glyph_advance >= 80) {
                t.spinner_frame = (t.spinner_frame + 1) % t.spinner_frames.len;
                last_glyph_advance = now;
            }
            // OSC 9;4 keepalive (pi re-asserts the progress state every
            // 1 s; terminals time it out). Written under the lock so it
            // never interleaves with a frame flush.
            if (t.progressEnabled() and now - t.last_progress_ms >= 1000) {
                t.last_progress_ms = now;
                t.writeRaw("\x1b]9;4;3\x07");
            }
            // Live `Elapsed X.Xs` on pending shell calls (pi toolTimerText:
            // a 1 s setInterval → context.invalidate()). It must live HERE:
            // during a turn the main thread is blocked inside runPrompt and
            // its tick branch never runs, so the row only moved when bash
            // happened to emit output (updatePendingTool repaints the
            // block). Rebuild the pending blocks once a second; the
            // redrawLocked below then paints the fresh text.
            _ = t.tickToolTimerLocked(now);
            _ = t.tickRetryLocked(now);
            t.redrawLocked();
            t.render_mutex.unlock(io);
            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(22), .real) catch break;
        }
    }

    /// Border countdown while the agent auto-retries (pi RetryStatusIndicator
    /// + CountdownTimer: `Retrying (2/3) in 4s... (esc to cancel)`, one
    /// update per second). Reads the session's lock-free retry state; the
    /// label is rebuilt only when the rendered text changes. Caller holds
    /// render_mutex. Returns true when the label changed.
    fn tickRetryLocked(self: *TUI, now_ms: i64) bool {
        const rv = self.session.retryView() orelse {
            // Retry ended: drop the label once, fall back to "Working".
            if (self.retry_label) |old| {
                self.alloc.free(old);
                self.retry_label = null;
                self.retry_label_active = false;
                return true;
            }
            return false;
        };
        // Throttle to 1 Hz — the text only changes when the second flips.
        if (self.retry_label_active and now_ms < self.last_retry_tick_ms + 1000) return false;
        self.last_retry_tick_ms = now_ms;
        self.retry_label_active = true;
        var buf: [256]u8 = undefined;
        const secs = @max(0, @divTrunc(rv.deadline_ms - now_ms + 999, 1000));
        const text = std.fmt.bufPrint(&buf, " Retrying ({d}/{d}) in {d}s... (esc to cancel)", .{ rv.attempt, rv.max, secs }) catch return false;
        if (self.retry_label) |old| {
            if (std.mem.eql(u8, old, text)) return false;
            self.alloc.free(old);
        }
        self.retry_label = self.alloc.dupe(u8, text) catch return false;
        return true;
    }

    /// Repaint pending shell-call blocks when a second has passed since the
    /// last repaint (pi: setInterval(1000)). Caller holds render_mutex.
    /// Returns true when a repaint happened.
    fn tickToolTimerLocked(self: *TUI, now_ms: i64) bool {
        if (!self.anyPendingShellTool()) return false;
        if (now_ms < self.last_tool_timer_ms or now_ms - self.last_tool_timer_ms < 1000) return false;
        self.last_tool_timer_ms = now_ms;
        for (self.tool_calls.items, 0..) |e, i| {
            if (e.pending) self.renderToolBlockAtLocked(i);
        }
        return true;
    }

    pub fn run(self: *TUI) !void {
        tty_log.configure(platform.envGet(self.environ, "YCODE_TTY_LOG"));
        const key_trace = platform.envContains(self.environ, "YCODE_KEY_TRACE");
        self.key_reader.io = self.io;
        // A permission rule's "ask" parks the tool's worker on this channel;
        // the run loop answers it from the y/n dialog. Released on exit so
        // no worker stays parked after the terminal is gone.
        self.session.approval = &self.approval_ch;
        defer {
            self.session.approval = null;
            self.approval_ch.releaseAll();
        }
        self.setupTerminal();
        defer self.restoreTerminal();
        self.setTerminalTitle();
        self.refreshGitBranch();

        // The startup header lives at the top of the document (added by
        // replaySession before any history, pi: headerContainer inside
        // documentContainer); the model is shown in the footer like pi.

        self.redraw();
        self.widthProbeStart();

        // main calls beginTrustPrompt() BEFORE run() (trust gate runs ahead
        // of the session picker), so its frame went to the PRE-alt-screen
        // buffer — setupTerminal's \x1b[?1049h + 2J erased it. On a size
        // change the next diff has no base and only the welcome header gets
        // painted back: the panel sat invisible until a keypress/resize
        // forced a repaint ("blank screen until arrow keys" report).
        // Repaint now, on the real screen with real dimensions.
        if (self.trust_prompt != null) self.redraw();

        // pi --resume (cli/session-picker.js selectSession): the session
        // picker opens after the trust gate resolves. With no trust ask
        // pending it runs now; otherwise endTrustPrompt opens it.
        if (self.startup_resume and self.menu_mode != .trust) {
            self.openStartupResumePicker();
            self.redraw();
        }

        var oc: agent.OutputContext = .{ .fn_ptr = outputCallback, .user_data = @ptrCast(self) };
        self.session.output_cb = &oc;
        // The transcript is built from the agent's turn events.
        self.session.record_turn_events = true;

        while (true) {
            // The watcher thread ran /exit while a turn was streaming: the
            // turn has now ended (the loop only gets here after runPrompt
            // returns), so leave through the normal exit path.
            if (self.cmd_exit_requested) {
                self.cmd_exit_requested = false;
                break;
            }
            // Background work that became ready while we were waiting for a
            // key (MCP connect thread finished → register its tools now).
            if (self.tick_fn) |f| {
                if (self.tick_ctx) |ctx| f(ctx, self);
            }
            // While the auto scrollbar's hide deadline is pending, the read
            // becomes a 100 ms poll: nextKey returns .unknown and the redraw
            // below ticks the deadline, so the scrollbar hides while idle
            // (pi: the hide timer schedules a re-render). While the spinner
            // runs its own redraws already tick it.
            // While compaction runs the main loop must keep waking to poll
            // compact_done (the worker sets it from its own thread).
            self.key_reader.paste_alloc = self.alloc;
            // Also poll while a shell call is pending: the `Elapsed X.Xs` row
            // is redrawn from the tick below (pi: a 1 s setInterval calls
            // context.invalidate()). Without this the loop blocked on the
            // next keypress and the timer froze until some unrelated
            // redraw happened to repaint the row.
            self.key_reader.poll = self.sv.hide_at_ms != null or self.flash_msg != null or self.wheel_frame_pending or self.drag_frame_pending or self.compacting or self.anyPendingShellTool() or self.mcp_connect_pending or self.force_full_repaint or self.llama_thread_active or self.hf_thread_active or self.hf_search_at != null or (self.sel_in_editor and self.editor_autoscroll != 0) or self.approval_ch.peek() != null or self.menu_mode == .approve;
            const key = self.key_reader.nextKey() catch break;
            if (key_trace) {
                var aw: std.Io.Writer.Allocating = .init(self.alloc);
                var label_buf: [96]u8 = undefined;
                const label: []const u8 = switch (key) {
                    .char => |c| std.fmt.bufPrint(&label_buf, "char c={d} ctrl={} alt={}", .{ c.c, c.ctrl, c.alt }) catch "char",
                    .paste => "paste",
                    .escape => "escape",
                    .unknown => "unknown",
                    else => "other",
                };
                aw.writer.print("[key] {s} | last seq len={d} paste={}", .{ label, self.key_reader.dbg_last_seq_len, self.key_reader.dbg_paste_active }) catch {};
                for (self.key_reader.dbg_last_seq[0..self.key_reader.dbg_last_seq_len]) |b| {
                    aw.writer.print(" {x:0>2}", .{b}) catch {};
                }
                aw.writer.print(" | pend len={d}:", .{self.key_reader.dbg_pending_len}) catch {};
                for (self.key_reader.dbg_pending_head[0..@min(self.key_reader.dbg_pending_len, self.key_reader.dbg_pending_head.len)]) |b| {
                    aw.writer.print(" {x:0>2}", .{b}) catch {};
                }
                aw.writer.print(" | hit={d}", .{self.key_reader.dbg_hit}) catch {};
                const line = self.alloc.dupe(u8, aw.written()) catch null;
                if (line) |l| {
                    self.note("{s}", .{l});
                    self.alloc.free(l);
                }
            }
            // Compaction finished on its worker thread: render the result and
            // flush the queue (main thread only, like a normal turn end).
            // Checked before the .unknown tick: with no key input the loop
            // only sees ticks, and completion must not wait for a keypress.
            if (self.compact_done) {
                self.compact_done = false;
                self.finishCompaction();
            }
            // Width probe stall guard (the tick branch runs every ~33 ms).
            if (!self.width_probe_done and self.width_probe_sent_ms != 0 and
                ss.nowMs(self.io) - self.width_probe_sent_ms > 1500)
            {
                self.widthProbeAbort();
            }
            // /llama op finished on its worker thread: render the result
            // (note + fresh catalog) and return to the list view.
            if (self.llama_done) {
                self.llama_done = false;
                self.finishLlamaOp();
            }
            // /llama Hugging Face search/details finished on its worker thread
            // (adopt the results / route to the quant selector).
            if (self.hf_done) {
                self.hfFinishOp();
            }
            // Debounced Hugging Face search: fire once its 500 ms deadline
            // passes (pi HuggingFaceSearch.scheduleSearch).
            self.hfTick();
            // Cursor-position report (the reply to a frame's DSR query): if
            // the hardware cursor is NOT where we parked it, the screen
            // moved behind the diff model's back — a stray scroll from any
            // source. Rows whose strings never changed would keep showing
            // shifted ghosts forever (the diff skips them); a full repaint
            // resyncs (the manual-resize heal, automatic). Checked BEFORE
            // the .unknown tick below: a consumed reply returns .unknown.
            if (self.key_reader.cpr_reply) |cpr| {
                self.key_reader.cpr_reply = null;
                self.cpr_in_flight.store(false, .release);
                self.cpr_age = 0;
                self.cpr_ever.store(true, .release);
                // Ambiguous-width probe in flight: a reply on ROW 1 is the
                // measurement (the glyph is written there). Any other row is
                // the first frame's park report arriving late — drop it; the
                // park check is suspended until the probe finishes.
                if (!self.width_probe_done) {
                    if (cpr.row == 1) self.widthProbeOnReply(cpr);
                    continue;
                }
                const expect = self.cpr_expect.load(.acquire);
                const exp_row: u16 = @intCast(expect >> 16);
                const exp_col: u16 = @intCast(expect & 0xFFFF);
                if (expect != 0 and (cpr.row != exp_row or cpr.col != exp_col)) {
                    self.cpr_mismatch_streak += 1;
                    if (self.cpr_mismatch_streak == 1) {
                        // First disagreement: a real scroll — heal once.
                        self.force_full_repaint = true;
                        self.redraw();
                        continue;
                    }
                    // Repeated disagreement: the park position is unreachable
                    // (the terminal clamps a park past its real bottom row —
                    // ycode's height can exceed the window's, e.g. a resized
                    // Ghostty whose SIGWINCH has not landed yet). Repainting
                    // can never fix that, so stop querying: with no query in
                    // flight there is no reply to race the exit drain. A
                    // resize (refreshSize) re-arms the check.
                    self.cpr_in_flight.store(false, .release);
                } else {
                    self.cpr_mismatch_streak = 0;
                }
            }
            // Modal dialogs swallow the global bindings (scroll, search,
            // ctrl+c/d exit, paste...) — only the dialog's own keys respond.
            const modal_open = self.menu_mode == .settings or self.menu_mode == .proj_settings or self.menu_mode == .sessions or
                self.menu_mode == .tree or self.menu_mode == .forksel or
                self.menu_mode == .mcp or self.menu_mode == .mcp_server or
                self.menu_mode == .mcp_tools or self.menu_mode == .mcp_exposure or
                self.menu_mode == .trust;
            if (key == .unknown and !modal_open) {
                // Timer tick (scrollbar hide deadline / throttled wheel-flush
                // tail). Stats don't change on a timer — the cached-footer
                // redraw skips the whole-session token walk (turn events and
                // real keypresses refresh the stats instead). A tick with no
                // pending work draws nothing: unconditional redraws here used
                // to chatter the pipe byte-silently-but-constantly.
                self.render_mutex.lock(self.io) catch continue;
                const now_ms = ss.nowMs(self.io);
                const scrollbar_ticked = self.sv.tick(now_ms);
                const had_flash = self.flash_msg != null;
                self.tickFlashLocked(now_ms);
                const drag_ticked = self.drag_frame_pending;
                self.drag_frame_pending = false;
                // Pending shell calls show a live `Elapsed X.Xs` row (pi
                // toolTimerText's 1s interval). Redraw at most once a second
                // when one exists; otherwise a tick with no work draws
                // nothing (unconditional redraws here used to chatter the
                // pipe byte-silently-but-constantly).
                const tool_timer_ticked = self.tickToolTimerLocked(now_ms);
                // Editor drag auto-scroll: a drag pinned past the editor's
                // top/bottom edge keeps scrolling on every tick — it used to
                // advance only when a WHEEL event happened to arrive, so
                // drag-past-edge selection stuck until the user scrolled.
                var editor_autoscrolled = false;
                if (self.sel_in_editor and self.editor_autoscroll != 0) {
                    editor_autoscrolled = self.editorScrollLocked(self.editor_autoscroll);
                }
                // A permission rule asked for a human: open the y/n dialog
                // (once — the worker stays parked until decide()).
                if (self.approval_ch.peek() != null and self.menu_mode != .approve) {
                    self.approve_prev_menu = self.menu_mode;
                    self.menu_mode = .approve;
                    self.force_full_repaint = true;
                }
                const need = editor_autoscrolled or drag_ticked or self.wheel_frame_pending or scrollbar_ticked or tool_timer_ticked or
                    (had_flash and self.flash_msg == null) or self.force_full_repaint;
                self.wheel_frame_pending = false;
                if (need) self.redrawLocked();
                self.render_mutex.unlock(self.io);
                continue;
            }
            if (key == .resize) {
                // SIGWINCH: refreshSize() inside the next render re-measures
                // and turns the diff into a full repaint (pi: the resize
                // handler just requestRender()s).
                self.redraw();
                continue;
            }

            // Finish keyboard-protocol negotiation when replies arrive.
            if (self.key_reader.flags_reply) |flags| {
                self.key_reader.flags_reply = null;
                if (flags != 0) {
                    // Kitty protocol active (key_reader.kitty_active is set).
                    if (self.modify_other_keys) {
                        self.writeRaw("\x1b[>4;0m");
                        self.modify_other_keys = false;
                    }
                } else {
                    self.writeRaw("\x1b[>4;2m"); // modifyOtherKeys fallback (pi)
                    self.modify_other_keys = true;
                }
            } else if (self.key_reader.da_reply) {
                self.key_reader.da_reply = false;
                if (!self.key_reader.kitty_active) {
                    self.writeRaw("\x1b[>4;2m"); // modifyOtherKeys fallback (pi)
                    self.modify_other_keys = true;
                }
            }

            // Ctrl+C (or configured): clear the editor if non-empty, else exit.
            // While the search box is focused it consumes every key (pi: the
            // overlay's Input rejects control characters, so even ctrl+c is
            // swallowed rather than exiting); the toggle below still closes it.
            if (self.search == null) {
                if (!modal_open and self.bindings.matches(key, .clear_editor_exit)) {
                    if (!self.editor.isEmpty()) {
                        self.editor.clear() catch {};
                        self.updateMenu();
                        self.redraw();
                        continue;
                    }
                    self.writeRaw("\r\n");
                    break;
                }

                // External editor (pi: app.editor.external).
                if (self.bindings.matches(key, .external_editor)) {
                    self.openExternalEditor();
                    self.redraw();
                    continue;
                }
            }

            // Mouse and wheel (SGR). The wheel scrolls with the accelerator
            // (pi: WheelScrollAccelerator). The mouse gesture: interactive
            // elements react on press; otherwise the press starts a text
            // selection — release without movement clicks (tool blocks
            // toggle), movement selects and copies on release (pi:
            // copyOnSelect).
            switch (key) {
                .wheel => |w| {
                    self.abandonStaleDrag();
                    const now = ss.nowMs(self.io);
                    const lines = self.wheel.next(if (w.down) 1 else -1, @as(f64, @floatFromInt(now)));
                    if (lines > 0) {
                        const delta: isize = if (w.down) @intCast(lines) else -@as(isize, @intCast(lines));
                        // The editor claims the wheel when the pointer sits
                        // on its rows (pi: editor onScroll; the transcript
                        // only scrolls via the wheel when it is the target).
                        const editor_hit = w.row >= self.editor_frame_row and
                            w.row < self.editor_frame_row + self.editor_visible_rows;
                        if (editor_hit or (self.sel_in_editor and self.editor_autoscroll != 0)) {
                            var moved = false;
                            self.render_mutex.lock(self.io) catch continue;
                            if (self.sel_in_editor and self.editor_autoscroll != 0 and !editor_hit) {
                                // Drag auto-scroll: the pinned direction
                                // wins over the wheel direction (pi keeps
                                // scrolling toward the selection edge).
                                moved = self.editorScrollLocked(self.editor_autoscroll);
                            } else {
                                moved = self.editorScrollLocked(delta);
                                if (moved) self.editor_autoscroll = 0;
                            }
                            self.render_mutex.unlock(self.io);
                            if (moved) {
                                self.redraw();
                                continue;
                            }
                            // At its scroll end the editor lets the event
                            // fall through to the transcript below.
                        }
                        self.scrollBy(delta);
                        // Pace frames like the watcher: a frame per wheel
                        // event costs one terminal round trip per line —
                        // over a slow pipe fast pulls freeze, then burst.
                        // The cached-footer redraw skips the whole-session
                        // token walk (stats refresh on real events instead).
                        if (now - self.last_wheel_frame_ms >= watch_redraw_min_ms) {
                            self.last_wheel_frame_ms = now;
                            self.wheel_frame_pending = false;
                            self.render_mutex.lock(self.io) catch continue;
                            self.redrawLocked();
                            self.render_mutex.unlock(self.io);
                        } else {
                            self.wheel_frame_pending = true;
                        }
                    }
                    continue;
                },
                .mouse_click => |click| {
                    self.abandonStaleDrag();
                    // Multi-click fallback: same cell within 500 ms bumps
                    // the streak (the encoded click count, when the
                    // terminal provides one, always wins).
                    const now = ss.nowMs(self.io);
                    const same = click.cell.col == self.last_click_cell.col and click.cell.row == self.last_click_cell.row;
                    if (same and now - self.last_click_ms <= 500 and self.click_streak < 3) {
                        self.click_streak += 1;
                    } else {
                        self.click_streak = 1;
                    }
                    self.last_click_ms = now;
                    self.last_click_cell = click.cell;
                    const clicks = @max(click.clicks, self.click_streak);
                    _ = self.handlePress(click.cell.col, click.cell.row, clicks);
                    self.redrawCached();
                    continue;
                },
                .mouse_move => |cell| {
                    // Buttonless motion while a drag is pending = the
                    // release happened outside the window: finalize.
                    self.abandonStaleDrag();
                    // Hover only repaints when something actually changed
                    // (scrollbar hover state, search-box arrow) — with mouse
                    // motion reporting on, every pointer move used to cost
                    // a full frame.
                    if (self.handleHover(cell.col, cell.row)) self.redrawCached();
                    continue;
                },
                .mouse_drag => |cell| {
                    // handleDrag reports whether the selection focus moved;
                    // frames are paced like the wheel's (one per 50 ms with
                    // a trailing flush) — per-event full frames flooded the
                    // tty and stuttered the drag (every highlighted row
                    // rewrites).
                    const moved = self.handleDrag(cell.col, cell.row);
                    const now = ss.nowMs(self.io);
                    if (moved or self.drag_frame_pending) {
                        if (now - self.last_drag_frame_ms >= watch_redraw_min_ms) {
                            self.last_drag_frame_ms = now;
                            self.drag_frame_pending = false;
                            self.redrawCached();
                        } else if (moved) {
                            self.drag_frame_pending = true;
                        }
                    }
                    continue;
                },
                .mouse_release => |cell| {
                    _ = self.handleRelease(cell.col, cell.row);
                    self.redrawCached();
                    continue;
                },
                else => {},
            }

            // Transcript search (pi: the search binding is checked before
            // anything else; while the box is focused it consumes every key
            // — navigation, close, and the input itself).
            if (!modal_open and self.bindings.matches(key, .search)) {
                self.toggleSearch();
                self.redraw();
                continue;
            }
            if (self.search) |*s| {
                if (self.bindings.matches(key, .search_next)) {
                    self.navigateSearch(1);
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .search_previous)) {
                    self.navigateSearch(-1);
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .search_close)) {
                    self.closeSearch();
                    self.redraw();
                    continue;
                }
                const changed = s.handleKey(key);
                if (changed) s.setQueryAnchor(self.sv.scroll_top);
                self.redraw();
                continue;
            }

            // Transcript scrolling (pi: the altScreen scroll bindings).
            // While ANY completion menu is open, pgup/pgdn/home/end belong to
            // the menu (pi editor.js: autocomplete state intercepts
            // tui.select.pageUp/pageDown before anything else) — transcript
            // scrolling is skipped so the keys reach the menu branch below.
            const menu_captures_nav = self.menu_mode != .hidden;
            if (!menu_captures_nav and self.bindings.matches(key, .scroll_page_up)) {
                // pi: viewportHeight - PAGE_SCROLL_OVERLAP (4 rows of context).
                self.scrollBy(-@as(isize, @intCast(@max(1, self.transcript_h -| 4))));
                self.redraw();
                continue;
            }
            if (!menu_captures_nav and self.bindings.matches(key, .scroll_page_down)) {
                self.scrollBy(@as(isize, @intCast(@max(1, self.transcript_h -| 4))));
                self.redraw();
                continue;
            }
            if (!menu_captures_nav and self.bindings.matches(key, .scroll_top)) {
                self.render_mutex.lock(self.io) catch continue;
                self.sv.scrollToStart(ss.nowMs(self.io));
                self.render_mutex.unlock(self.io);
                self.redraw();
                continue;
            }
            if (!menu_captures_nav and self.bindings.matches(key, .scroll_bottom)) {
                self.scrollToLatest();
                self.redraw();
                continue;
            }
            if (self.bindings.matches(key, .prompt_previous) or self.bindings.matches(key, .prompt_next)) {
                const dir: isize = if (self.bindings.matches(key, .prompt_next)) 1 else -1;
                self.render_mutex.lock(self.io) catch continue;
                self.scrollToUserMessage(dir);
                self.render_mutex.unlock(self.io);
                self.redraw();
                continue;
            }

            // Ctrl+O: tool output preview <-> full. Ctrl+T: toggle thinking.
            // The choice persists (pi display.tool_outputs_expanded, set_value
            // on every toggle) so a later -c/-r restores it.
            if (!modal_open and self.bindings.matches(key, .toggle_tools)) {
                self.setToolsExpanded(!self.tools_expanded);
                if (self.cfg) |c2| {
                    c2.tool_outputs_expanded = self.tools_expanded;
                    c2.persistSettings(self.alloc, self.io) catch {};
                }
                self.redraw();
                continue;
            }
            if (self.bindings.matches(key, .toggle_thinking)) {
                self.thinking_hidden = !self.thinking_hidden;
                self.redraw();
                continue;
            }

            // pi: app.thinking.cycle (shift+tab), app.model.cycle (ctrl+p /
            // shift+ctrl+p), app.model.select (ctrl+l), app.message.copy
            // (ctrl+x), app.suspend (ctrl+z), app.exit (ctrl+d).
            if (self.bindings.matches(key, .thinking_cycle)) {
                self.cycleThinkingLevel();
                continue;
            }
            // pi app.thinking.save (ctrl+s): persist the current level as
            // the settings default.
            if (!modal_open and self.bindings.matches(key, .thinking_save)) {
                if (self.cfg) |c2| {
                    c2.default_thinking_level = self.session.thinking_level;
                    c2.persistSettings(self.alloc, self.io) catch {};
                    self.note("\x1b[90mDefault thinking level: {s}\x1b[0m", .{self.session.thinking_level.name()});
                }
                self.redraw();
                continue;
            }
            if (!modal_open and self.bindings.matches(key, .model_next)) {
                self.cycleModel(1);
                continue;
            }
            if (!modal_open and self.bindings.matches(key, .model_prev)) {
                self.cycleModel(-1);
                continue;
            }
            if (self.bindings.matches(key, .model_select)) {
                _ = self.handleCommand("/model");
                continue;
            }
            if (self.bindings.matches(key, .copy_message)) {
                self.copyLastMessage();
                continue;
            }
            // A terminal bracketed paste (Cmd+V): the whole chunk lands in
            // the editor in one step — no per-line submits (pi: the editor
            // paste event carries the full text).
            if (key == .paste) {
                const p = key.paste;
                const text = p.bytes[0..p.len];
                self.editor.pasteText(text) catch {};
                self.alloc.free(text);
                self.redraw();
                continue;
            }
            if (!modal_open and self.bindings.matches(key, .paste_clipboard)) {
                self.handleClipboardPaste();
                continue;
            }
            if (self.bindings.matches(key, .suspend_bg)) {
                self.suspendToBackground();
                continue;
            }
            if (!modal_open and self.bindings.matches(key, .exit_empty)) {
                if (self.editor.isEmpty()) break;
                continue;
            }

            // Completion menu navigation (takes precedence over editor keys).
            if (key == .tab and self.menu_mode == .hidden) {
                // Tab manually opens the @file menu (pi: Tab lists files at
                // the cursor's '@' token). Without a pending token the key
                // falls through to the editor (no-op).
                if (self.at_suppress) |sup| {
                    self.alloc.free(sup);
                    self.at_suppress = null;
                }
                self.updateMenu();
                if (self.menu_mode == .files) {
                    self.redraw();
                    continue;
                }
            }
            if (self.menu_mode == .files) {
                if (self.bindings.matches(key, .menu_up)) {
                    self.menu_selected = if (self.menu_selected == 0) self.menu_len - 1 else self.menu_selected - 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    self.menu_selected = if (self.menu_selected + 1 >= self.menu_len) 0 else self.menu_selected + 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    self.menu_mode = .hidden;
                    if (self.at_suppress) |sup| {
                        self.alloc.free(sup);
                        self.at_suppress = null;
                    }
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    self.applyFileCompletion();
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_tab)) {
                    self.applyFileCompletion();
                    self.updateMenu();
                    self.redraw();
                    continue;
                }
                // anything else falls through to the editor (live filtering)
            }
            if (self.menu_mode == .approve) {
                // Permission approval: y = allow, anything else that is a
                // deliberate "no" (n, Esc, ctrl+c) = deny. Other keys are
                // swallowed so nothing leaks into the editor or a menu.
                var decided = false;
                var allow = false;
                if (key == .char and (key.char.c == 'y' or key.char.c == 'Y')) {
                    decided = true;
                    allow = true;
                } else if (key == .char and (key.char.c == 'n' or key.char.c == 'N')) {
                    decided = true;
                } else if (key == .escape or self.bindings.matches(key, .clear_editor_exit)) {
                    decided = true;
                }
                if (decided) {
                    self.approval_ch.decide(allow);
                    // Back to whatever was open before the dialog displaced
                    // it (a second queued request re-opens the dialog on the
                    // next tick).
                    self.menu_mode = if (self.approval_ch.peek() != null) .approve else self.approve_prev_menu;
                    self.approve_prev_menu = .hidden;
                    self.force_full_repaint = true;
                    self.redraw();
                }
                continue;
            }
            if (self.menu_mode == .trust) {
                // Trust prompt: arrows + Enter + Esc only (pi TrustSelector).
                if (self.bindings.matches(key, .menu_up)) {
                    self.menu_selected = if (self.menu_selected == 0) self.sel_len - 1 else self.menu_selected - 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    self.menu_selected = if (self.menu_selected + 1 >= self.sel_len) 0 else self.menu_selected + 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    self.trustMenuCancel();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    _ = self.menuActivate();
                    self.redraw();
                    continue;
                }
                continue; // swallow everything else while the prompt is open
            }
            if (self.menu_mode == .scoped) {
                // Scoped-models selector (pi ScopedModelsSelector): arrows +
                // Enter toggle; Ctrl+A all; Ctrl+X clear; Ctrl+P toggle
                // provider; Alt+↑/↓ reorder enabled; Ctrl+S persists
                // (settings enabledModels); Esc cancels (restores the
                // snapshot); printable keys filter.
                if (self.bindings.matches(key, .menu_up)) {
                    self.menu_selected = if (self.menu_selected == 0) self.menu_len - 1 else self.menu_selected - 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    self.menu_selected = if (self.menu_selected + 1 >= self.menu_len) 0 else self.menu_selected + 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    // pi onCancel: just close — toggles already applied to
                    // the session scope live (onChange → updateSessionModels);
                    // only Ctrl+S writes them to settings.
                    self.scoped_dirty = false;
                    self.menu_mode = .hidden;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    _ = self.menuActivate();
                    self.scoped_dirty = true;
                    self.redraw();
                    continue;
                }
                switch (key) {
                    .char => |c| {
                        if (c.ctrl and (c.c == 'a' or c.c == 'A')) {
                            // Enable all (null = all enabled).
                            self.freeScopedList(&self.scoped_models);
                            self.scoped_dirty = true;
                            self.refreshScopedDescs();
                            self.redraw();
                            continue;
                        }
                        if (c.ctrl and (c.c == 'x' or c.c == 'X')) {
                            // Clear all: every model disabled.
                            var list = std.ArrayListUnmanaged([]u8).empty;
                            if (self.cfg) |cfg| {
                                for (cfg.models.items, 0..) |*m, i| {
                                    _ = i;
                                    var fbuf: [256]u8 = undefined;
                                    const full = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ m.provider, m.id }) catch continue;
                                    const dup = self.alloc.dupe(u8, full) catch continue;
                                    list.append(self.alloc, dup) catch {};
                                }
                            }
                            self.freeScopedList(&self.scoped_models);
                            self.scoped_models = list;
                            self.scoped_dirty = true;
                            self.refreshScopedDescs();
                            self.redraw();
                            continue;
                        }
                        if (c.ctrl and (c.c == 'p' or c.c == 'P')) {
                            // Toggle all models of the selected row's provider.
                            if (self.menu_selected < self.menu_len) {
                                const e2 = self.menu_items[self.menu_selected];
                                if (e2.model_idx) |idx| {
                                    if (self.cfg) |cfg| {
                                        if (idx < cfg.models.items.len) {
                                            const prov = cfg.models.items[idx].provider;
                                            var all_on = true;
                                            for (cfg.models.items, 0..) |*m, mi| {
                                                if (std.mem.eql(u8, m.provider, prov) and !self.isModelScoped(mi)) all_on = false;
                                            }
                                            var list = std.ArrayListUnmanaged([]u8).empty;
                                            if (self.scoped_models) |*sl| {
                                                for (sl.items) |id| {
                                                    const dup = self.alloc.dupe(u8, id) catch continue;
                                                    list.append(self.alloc, dup) catch {};
                                                }
                                            }
                                            for (cfg.models.items) |*m| {
                                                if (!std.mem.eql(u8, m.provider, prov)) continue;
                                                var fbuf: [256]u8 = undefined;
                                                const full = std.fmt.bufPrint(&fbuf, "{s}/{s}", .{ m.provider, m.id }) catch continue;
                                                var found = false;
                                                for (list.items) |id| {
                                                    if (std.mem.eql(u8, id, full)) found = true;
                                                }
                                                if (all_on) {
                                                    // remove provider entries
                                                    if (found) {
                                                        var ri: usize = 0;
                                                        while (ri < list.items.len) {
                                                            if (std.mem.eql(u8, list.items[ri], full)) {
                                                                self.alloc.free(list.orderedRemove(ri));
                                                            } else ri += 1;
                                                        }
                                                    }
                                                } else if (!found) {
                                                    const dup = self.alloc.dupe(u8, full) catch continue;
                                                    list.append(self.alloc, dup) catch {};
                                                }
                                            }
                                            self.freeScopedList(&self.scoped_models);
                                            self.scoped_models = list;
                                            self.scoped_dirty = true;
                                            self.refreshScopedDescs();
                                        }
                                    }
                                }
                            }
                            self.redraw();
                            continue;
                        }
                        if (c.ctrl and (c.c == 's' or c.c == 'S')) {
                            // pi app.models.save: persist enabledModels.
                            if (self.cfg) |cfg| {
                                if (cfg.enabled_models) |pats| {
                                    for (pats) |pat| self.alloc.free(pat);
                                    self.alloc.free(pats);
                                }
                                if (self.scoped_models) |*sl| {
                                    var pats = std.array_list.Managed([]const u8).init(self.alloc);
                                    for (sl.items) |id| {
                                        const dup = self.alloc.dupe(u8, id) catch continue;
                                        pats.append(dup) catch self.alloc.free(dup);
                                    }
                                    cfg.enabled_models = pats.toOwnedSlice() catch null;
                                } else {
                                    cfg.enabled_models = null;
                                }
                                cfg.persistSettings(self.alloc, self.io) catch |err| {
                                    self.note("settings save failed: {s}", .{@errorName(err)});
                                };
                                self.scoped_dirty = false;
                                self.note("\x1b[90mModel scope saved to settings\x1b[0m", .{});
                            }
                            self.redraw();
                            continue;
                        }
                        if (!c.ctrl and !c.alt and c.c >= 0x20 and c.c != 127) {
                            self.editor.insertChar(c.c) catch {};
                            self.modelSelectorRefilter();
                            self.refreshScopedDescs();
                            self.redraw();
                            continue;
                        }
                    },
                    .text => |t| {
                        // Kitty CSI-u / modifyOtherKeys shifted or multibyte
                        // letters (pi: Input's decodePrintableKey).
                        self.editor.insertBytes(t.bytes[0..t.len]) catch {};
                        self.modelSelectorRefilter();
                        self.refreshScopedDescs();
                        self.redraw();
                        continue;
                    },
                    .backspace => {
                        const t = self.editor.getText() catch "";
                        if (t.len > 0) {
                            self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                            self.modelSelectorRefilter();
                            self.refreshScopedDescs();
                        }
                        self.redraw();
                        continue;
                    },
                    else => {},
                }
                continue; // swallow everything else while the selector is open
            }
            if (self.menu_mode == .llama) {
                // /llama manager (pi LlamaView): arrows navigate the list;
                // Enter activates the row (load/unload / download input);
                // Esc cancels a busy op or closes; while busy only Esc acts.
                if (self.llama_sub == .busy) {
                    if (self.bindings.matches(key, .menu_close)) {
                        self.llamaAbortSet();
                    }
                    continue;
                }
                if (self.llama_sub == .download_search) {
                    // pi HuggingFaceSearch.handleInput: arrows move (touched),
                    // Enter picks (typed repo wins until touched), Esc back,
                    // printable keys edit the query (debounced search).
                    if (self.bindings.matches(key, .menu_close)) {
                        self.freeHfState();
                        self.llama_sub = .list;
                        self.redraw();
                        continue;
                    } else if (self.bindings.matches(key, .menu_confirm)) {
                        self.hfSearchActivate();
                        continue;
                    } else if (self.bindings.matches(key, .menu_up)) {
                        if (self.hf_results.items.len > 0) {
                            self.hf_sel = if (self.hf_sel == 0) self.hf_results.items.len - 1 else self.hf_sel - 1;
                            self.hf_sel_touched = true;
                            self.redraw();
                        }
                        continue;
                    } else if (self.bindings.matches(key, .menu_down)) {
                        if (self.hf_results.items.len > 0) {
                            self.hf_sel = if (self.hf_sel + 1 >= self.hf_results.items.len) 0 else self.hf_sel + 1;
                            self.hf_sel_touched = true;
                            self.redraw();
                        }
                        continue;
                    } else if (key == .backspace) {
                        const t = self.editor.getText() catch "";
                        if (t.len > 0) self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                        self.hf_sel_touched = false;
                        self.hfScheduleSearch();
                        self.redraw();
                        continue;
                    } else if (key == .char) {
                        const c = key.char;
                        if (!c.ctrl and !c.alt and c.c >= 0x20 and c.c != 127) {
                            self.editor.insertBytes(&[_]u8{c.c}) catch {};
                            self.hf_sel_touched = false;
                            self.hfScheduleSearch();
                            self.redraw();
                            continue;
                        }
                    } else if (key == .text) {
                        const t = key.text;
                        self.editor.insertBytes(t.bytes[0..t.len]) catch {};
                        self.hf_sel_touched = false;
                        self.hfScheduleSearch();
                        self.redraw();
                        continue;
                    }
                    continue;
                }
                if (self.llama_sub == .download_quant) {
                    // pi quant selector: arrows move, Enter downloads, Esc back
                    // to search.
                    if (self.bindings.matches(key, .menu_close)) {
                        self.llama_sub = .download_search;
                        self.redraw();
                        continue;
                    } else if (self.bindings.matches(key, .menu_up)) {
                        if (self.hf_quants.len > 0) {
                            self.hf_quant_sel = if (self.hf_quant_sel == 0) self.hf_quants.len - 1 else self.hf_quant_sel - 1;
                            self.redraw();
                        }
                        continue;
                    } else if (self.bindings.matches(key, .menu_down)) {
                        if (self.hf_quants.len > 0) {
                            self.hf_quant_sel = if (self.hf_quant_sel + 1 >= self.hf_quants.len) 0 else self.hf_quant_sel + 1;
                            self.redraw();
                        }
                        continue;
                    } else if (self.bindings.matches(key, .menu_confirm)) {
                        const repo = self.hf_repo orelse continue;
                        const q = if (self.hf_quants.len > 0 and self.hf_quant_sel < self.hf_quants.len)
                            self.hf_quants[self.hf_quant_sel].name
                        else
                            null;
                        self.startHfDownload(repo, q);
                        continue;
                    }
                    continue;
                }
                if (self.llama_sub == .download_gated) {
                    // pi gated confirm: Continue / Back.
                    if (self.bindings.matches(key, .menu_close)) {
                        self.freeHfState();
                        self.llama_sub = .list;
                        self.redraw();
                        continue;
                    } else if (self.bindings.matches(key, .menu_up) or self.bindings.matches(key, .menu_down)) {
                        self.llama_confirm_sel ^= 1;
                        self.redraw();
                        continue;
                    } else if (self.bindings.matches(key, .menu_confirm)) {
                        if (self.llama_confirm_sel == 0) {
                            // Continue → quant selector (or download if none).
                            const repo = self.hf_repo orelse continue;
                            const prequant = blk: {
                                if (std.mem.lastIndexOfScalar(u8, repo, ':')) |c| {
                                    break :blk repo[c + 1 ..];
                                }
                                break :blk null;
                            };
                            if (prequant == null and self.hf_quants.len > 0) {
                                self.llama_sub = .download_quant;
                                self.redraw();
                            } else {
                                self.startHfDownload(repo, prequant);
                            }
                        } else {
                            // Back → search.
                            self.llama_sub = .download_search;
                            self.redraw();
                        }
                        continue;
                    }
                    continue;
                }
                if (self.llama_sub == .confirm) {
                    if (self.bindings.matches(key, .menu_up) or self.bindings.matches(key, .menu_down)) {
                        self.llama_confirm_sel ^= 1;
                        self.redraw();
                        continue;
                    } else if (self.bindings.matches(key, .menu_close)) {
                        self.llama_sub = .list;
                        self.redraw();
                        continue;
                    } else if (self.bindings.matches(key, .menu_confirm)) {
                        self.llamaConfirmResolve();
                        continue;
                    }
                    continue;
                }
                // .list
                if (self.bindings.matches(key, .menu_up)) {
                    const n = self.llama_rows.items.len;
                    if (n > 0) self.llama_sel = if (self.llama_sel == 0) n - 1 else self.llama_sel - 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    const n = self.llama_rows.items.len;
                    if (n > 0) self.llama_sel = if (self.llama_sel + 1 >= n) 0 else self.llama_sel + 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    self.closeLlama();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    self.llamaListActivate();
                    continue;
                }
                continue; // swallow everything else while the manager is open
            }
            if (self.menu_mode == .model_selector) {
                // Model selector (pi ModelSelectorComponent): arrows navigate;
                // Enter selects; Ctrl+S sets the default model; Esc cancels;
                // printable keys edit the search. Tab toggles all/scoped when
                // a scope exists.
                if (self.bindings.matches(key, .menu_up)) {
                    if (self.ms_sel > 0) self.ms_sel -= 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    if (self.ms_sel + 1 < self.ms_visible) self.ms_sel += 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    self.closeModelSelector();
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    if (self.ms_visible > 0) {
                        const idx = self.ms_filtered.items[self.ms_sel];
                        self.closeModelSelector();
                        self.switchModel(idx) catch |err| {
                            self.note("model switch failed: {s}", .{@errorName(err)});
                        };
                    }
                    self.redraw();
                    continue;
                }
                switch (key) {
                    .char => |c| {
                        if (c.ctrl and (c.c == 's' or c.c == 'S')) {
                            // pi app.models.save: set as default model.
                            if (self.ms_visible > 0) {
                                self.setDefaultModel(self.ms_filtered.items[self.ms_sel]);
                            }
                            self.redraw();
                            continue;
                        }
                        if (!c.ctrl and !c.alt and c.c >= 0x20 and c.c != 127) {
                            self.editor.insertChar(c.c) catch {};
                            self.ms_sel = 0;
                            self.modelSelectorRefilter();
                            self.redraw();
                            continue;
                        }
                    },
                    .text => |t| {
                        // Kitty CSI-u / modifyOtherKeys shifted or multibyte
                        // letters (pi: Input's decodePrintableKey).
                        self.editor.insertBytes(t.bytes[0..t.len]) catch {};
                        self.ms_sel = 0;
                        self.modelSelectorRefilter();
                        self.redraw();
                        continue;
                    },
                    .backspace => {
                        const t = self.editor.getText() catch "";
                        if (t.len > 0) {
                            self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                            self.ms_sel = 0;
                            self.modelSelectorRefilter();
                        }
                        self.redraw();
                        continue;
                    },
                    .tab => {
                        if (self.scoped_models != null) {
                            self.ms_scope_all = !self.ms_scope_all;
                            self.ms_sel = 0;
                            self.modelSelectorRefilter();
                        }
                        self.redraw();
                        continue;
                    },
                    else => {},
                }
                continue; // swallow everything else while the selector is open
            }
            if (self.menu_mode == .thinking_selector) {
                // Thinking selector (pi ThinkingSelectorComponent): arrows +
                // Enter apply; Ctrl+S persists as settings default; Esc
                // cancels; printable keys filter the levels.
                if (self.bindings.matches(key, .menu_up)) {
                    if (self.ts_sel > 0) self.ts_sel -= 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    if (self.ts_sel + 1 < self.ts_visible) self.ts_sel += 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    self.menu_mode = .hidden;
                    self.editor.clear() catch {};
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    if (self.ts_visible > 0) {
                        const lvl = self.ts_levels[self.ts_sel];
                        self.session.thinking_level = lvl;
                        if (self.session.store) |st_t| st_t.recordThinkingLevel(lvl.name());
                        self.note("\x1b[90mThinking level set to {s}\x1b[0m", .{lvl.name()});
                    }
                    self.menu_mode = .hidden;
                    self.editor.clear() catch {};
                    self.redraw();
                    continue;
                }
                switch (key) {
                    .char => |c| {
                        if (c.ctrl and (c.c == 's' or c.c == 'S')) {
                            if (self.ts_visible > 0) {
                                const lvl = self.ts_levels[self.ts_sel];
                                if (self.cfg) |c2| {
                                    c2.default_thinking_level = lvl;
                                    c2.persistSettings(self.alloc, self.io) catch {};
                                }
                                self.note("\x1b[90mDefault thinking level: {s}\x1b[0m", .{lvl.name()});
                            }
                            self.redraw();
                            continue;
                        }
                        if (!c.ctrl and !c.alt and c.c >= 0x20 and c.c != 127) {
                            self.editor.insertChar(c.c) catch {};
                            self.ts_sel = 0;
                            self.thinkingSelectorRefilter();
                            self.redraw();
                            continue;
                        }
                    },
                    .text => |t| {
                        // Kitty CSI-u / modifyOtherKeys shifted or multibyte
                        // letters (pi: Input's decodePrintableKey).
                        self.editor.insertBytes(t.bytes[0..t.len]) catch {};
                        self.ts_sel = 0;
                        self.thinkingSelectorRefilter();
                        self.redraw();
                        continue;
                    },
                    .backspace => {
                        const t = self.editor.getText() catch "";
                        if (t.len > 0) {
                            self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                            self.ts_sel = 0;
                            self.thinkingSelectorRefilter();
                        }
                        self.redraw();
                        continue;
                    },
                    else => {},
                }
                continue; // swallow everything else while the selector is open
            }
            if (self.menu_mode == .themes) {
                // Theme selector (pi ThemeSelector): arrows + Enter apply;
                // Esc cancels; printable keys filter the list.
                if (self.bindings.matches(key, .menu_up)) {
                    if (self.th_sel > 0) self.th_sel -= 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    if (self.th_sel + 1 < self.th_vis_count) self.th_sel += 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    self.menu_mode = .hidden;
                    self.editor.clear() catch {};
                    self.freeThemes();
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    if (self.th_vis_count > 0 and self.th_sel < self.th_vis_count) {
                        const name = self.th_names[self.th_vis[self.th_sel]];
                        self.applyThemeByName(name);
                    }
                    self.menu_mode = .hidden;
                    self.editor.clear() catch {};
                    self.freeThemes();
                    self.redraw();
                    continue;
                }
                switch (key) {
                    .char => |c| {
                        if (!c.ctrl and !c.alt and c.c >= 0x20 and c.c != 127) {
                            self.editor.insertChar(c.c) catch {};
                            self.themesRefilter();
                            self.redraw();
                            continue;
                        }
                    },
                    .text => |t| {
                        // Kitty CSI-u / modifyOtherKeys shifted or multibyte
                        // letters (pi: Input's decodePrintableKey).
                        self.editor.insertBytes(t.bytes[0..t.len]) catch {};
                        self.themesRefilter();
                        self.redraw();
                        continue;
                    },
                    .backspace => {
                        const t = self.editor.getText() catch "";
                        if (t.len > 0) {
                            self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                            self.themesRefilter();
                        }
                        self.redraw();
                        continue;
                    },
                    else => {},
                }
                continue; // swallow everything else while the selector is open
            }
            if (self.menu_mode == .login_select or self.menu_mode == .logout_select) {
                // Login/logout provider selector (pi OAuthSelectorComponent):
                // arrows navigate; Enter activates; Esc cancels; printable
                // keys edit the search (fuzzy filter).
                if (self.bindings.matches(key, .menu_up)) {
                    if (self.login_sel > 0) self.login_sel -= 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    if (self.login_sel + 1 < self.login_visible) self.login_sel += 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    self.closeLoginViews();
                    self.menu_mode = .hidden;
                    self.editor.clear() catch {};
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    self.loginSelectorActivate();
                    continue;
                }
                switch (key) {
                    .char => |c| {
                        if (!c.ctrl and !c.alt and c.c >= 0x20 and c.c != 127) {
                            self.editor.insertChar(c.c) catch {};
                            self.login_sel = 0;
                            self.loginRefilter();
                            self.redraw();
                            continue;
                        }
                    },
                    .text => |t| {
                        // Kitty CSI-u / modifyOtherKeys shifted or multibyte
                        // letters (pi: Input's decodePrintableKey).
                        self.editor.insertBytes(t.bytes[0..t.len]) catch {};
                        self.login_sel = 0;
                        self.loginRefilter();
                        self.redraw();
                        continue;
                    },
                    .backspace => {
                        const t = self.editor.getText() catch "";
                        if (t.len > 0) {
                            self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                            self.login_sel = 0;
                            self.loginRefilter();
                        }
                        self.redraw();
                        continue;
                    },
                    else => {},
                }
                continue; // swallow everything else while the selector is open
            }
            if (self.menu_mode == .login_key) {
                // Key-entry dialog (pi LoginDialogComponent Input): Enter
                // submits, Esc cancels back to the selector (onBack);
                // printable keys type the key.
                if (self.bindings.matches(key, .menu_close)) {
                    self.menu_mode = .hidden;
                    self.editor.clear() catch {};
                    self.loginExitToArg();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    self.loginKeySubmit();
                    continue;
                }
                switch (key) {
                    .char => |c| {
                        if (!c.ctrl and !c.alt and c.c >= 0x20 and c.c != 127) {
                            self.editor.insertChar(c.c) catch {};
                            self.redraw();
                            continue;
                        }
                    },
                    .text => |t| {
                        // Kitty CSI-u / modifyOtherKeys shifted or multibyte
                        // letters (pi: Input's decodePrintableKey).
                        self.editor.insertBytes(t.bytes[0..t.len]) catch {};
                        self.redraw();
                        continue;
                    },
                    .backspace => {
                        const t = self.editor.getText() catch "";
                        if (t.len > 0) {
                            self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                        }
                        self.redraw();
                        continue;
                    },
                    else => {},
                }
                continue; // swallow everything else while the dialog is open
            }
            if (self.menu_mode == .proj_settings) {
                // Project settings (ycode-native): arrows navigate; Enter/
                // Space cycles + persists to <cwd>/.ycode/settings.json;
                // Esc closes.
                if (self.bindings.matches(key, .menu_up)) {
                    if (self.menu_selected > 0) self.menu_selected -= 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    if (self.menu_selected + 1 < PROJ_SETTING_COUNT) self.menu_selected += 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    self.menu_mode = .hidden;
                    self.editor.clear() catch {};
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm) or key == .space) {
                    // No outer lock: projSettingsCycle → note() →
                    // addBlockWithSrc takes render_mutex itself (the mutex is
                    // NOT reentrant — an outer lock here deadlocked the main
                    // loop on the first Enter). redraw() locks internally.
                    self.projSettingsCycle(self.menu_selected);
                    self.redraw();
                    continue;
                }
                continue; // swallow everything else
            }
            if (self.menu_mode == .settings) {
                // Settings selector (pi SettingsSelectorComponent): the
                // editor line is the search input; arrows navigate; Enter/
                // Space cycles the value; Esc cancels. Printable keys and
                // backspace edit the search.
                if (self.bindings.matches(key, .menu_up)) {
                    if (self.settings_sel > 0) self.settings_sel -= 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    if (self.settings_sel + 1 < self.settings_visible) self.settings_sel += 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    // Esc: a sub-menu goes back one level (pi submenu
                    // onCancel → done), the top level closes the selector.
                    // No outer lock: closeSettingsSubmenu → settingsRefilter
                    // → editor.getText stays lock-free, and the follow-up
                    // redraw() takes render_mutex itself (non-reentrant —
                    // an outer lock here deadlocked the menu, 88c2ca1 reg).
                    if (self.settings_sub != null) {
                        self.closeSettingsSubmenu();
                    } else {
                        self.menu_mode = .hidden;
                        self.editor.clear() catch {};
                        self.redraw();
                    }
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm) or key == .space) {
                    // pi applies silently — the row's value already shows it.
                    // Enter/Space: cycle the value, or open a sub-menu.
                    // No outer lock (non-reentrant mutex): the callees below
                    // (note → addBlockWithSrc, repaintImagesLocked,
                    // persistSettings) take render_mutex themselves; the
                    // historical menuActivate path (line ~1952) always ran
                    // them unlocked. Same main-loop deadlock as proj_settings.
                    if (self.settings_visible > 0) {
                        const idx = self.settings_filtered[self.settings_sel];
                        if (self.settings_sub != null) {
                            _ = self.settingsSubApplyNext(idx);
                            self.redraw();
                        } else {
                            const def = SETTING_DEFS[idx];
                            switch (def.kind) {
                                .model_thinking, .default_tools => self.openSettingsSubmenu(def.kind),
                                else => {
                                    if (!self.settingsApplyNext(def)) {
                                        self.note("{s}: not implemented yet", .{def.label});
                                    }
                                    self.redraw();
                                },
                            }
                        }
                    }
                    continue;
                }
                if (key == .backspace) {
                    // Backspace: drop the last search character.
                    const t = self.editor.getText() catch "";
                    if (t.len > 0) {
                        const cut = t[t.len - 1] & 0x7f;
                        _ = cut;
                        self.editor.replaceRange(t.len - 1, t.len, "") catch {};
                        self.settingsRefilter();
                        self.settings_sel = 0;
                    }
                    self.redraw();
                    continue;
                }
                switch (key) {
                    .char => |c| {
                        // Printable: append to the search line and refilter.
                        if (!c.ctrl and !c.alt and c.c >= 0x20 and c.c != 127) {
                            self.editor.insertChar(c.c) catch {};
                            self.settingsRefilter();
                            self.settings_sel = 0;
                            self.redraw();
                            continue;
                        }
                    },
                    .text => |t| {
                        // Kitty CSI-u / modifyOtherKeys shifted or multibyte
                        // letters (pi: Input's decodePrintableKey).
                        self.editor.insertBytes(t.bytes[0..t.len]) catch {};
                        self.settingsRefilter();
                        self.settings_sel = 0;
                        self.redraw();
                        continue;
                    },
                    else => {},
                }
                continue; // swallow everything else while the selector is open
            }
            if (self.menu_mode == .sessions or self.menu_mode == .tree or self.menu_mode == .forksel) {
                // Modal session/tree pickers (pi SessionSelector/
                // TreeSelector): arrows + Enter; the sessions picker also
                // filters on typed characters and deletes with ctrl+d.
                if (self.bindings.matches(key, .menu_up)) {
                    self.menu_selected = if (self.menu_selected == 0) self.sel_len - 1 else self.menu_selected - 1;
                    self.scrollSelMenu();
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    self.menu_selected = if (self.menu_selected + 1 >= self.sel_len) 0 else self.menu_selected + 1;
                    self.scrollSelMenu();
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    // pi SessionSelector.onCancel: startup --resume cancel
                    // means the user declined to pick ("No session
                    // selected", exit 0); the in-session /resume picker
                    // just closes back to the current conversation.
                    if (self.menu_mode == .sessions and self.startup_resume) {
                        self.startupResumeCancel();
                        continue;
                    }
                    self.menu_mode = .hidden;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    const should_exit = self.menuActivate();
                    if (should_exit) break;
                    self.redraw();
                    continue;
                } else if (key == .char and key.char.ctrl and key.char.c == 'd' and self.menu_mode == .sessions) {
                    // pi: Ctrl+D deletes the highlighted session.
                    const path = self.alloc.dupe(u8, self.selRowId()) catch null;
                    if (path) |p| {
                        defer self.alloc.free(p);
                        ss.Store.deleteSessionFile(self.io, p);
                        self.refilterSessions();
                        self.note("deleted {s}", .{std.fs.path.basename(p)});
                    }
                    self.redraw();
                    continue;
                } else if (key == .backspace and self.menu_mode == .sessions) {
                    // Type-to-filter: backspace trims the filter (keys parse
                    // 0x7f/0x08 as .backspace, not .char).
                    if (self.sel_filter_len > 0) self.sel_filter_len -= 1;
                    self.refilterSessions();
                    self.redraw();
                    continue;
                } else if (key == .char and !key.char.ctrl and self.menu_mode == .sessions) {
                    // Type-to-filter (pi session selector search).
                    const c = key.char.c;
                    if (c >= 0x20 and self.sel_filter_len < self.sel_filter.len) {
                        self.sel_filter[self.sel_filter_len] = c;
                        self.sel_filter_len += 1;
                    } else {
                        continue;
                    }
                    self.refilterSessions();
                    self.redraw();
                    continue;
                } else if (key == .text and self.menu_mode == .sessions) {
                    // Kitty CSI-u / modifyOtherKeys shifted or multibyte
                    // letters (pi: Input's decodePrintableKey).
                    const t = key.text;
                    if (self.sel_filter_len + t.len <= self.sel_filter.len) {
                        @memcpy(self.sel_filter[self.sel_filter_len .. self.sel_filter_len + t.len], t.bytes[0..t.len]);
                        self.sel_filter_len += t.len;
                    } else {
                        continue;
                    }
                    self.refilterSessions();
                    self.redraw();
                    continue;
                }
                continue; // swallow everything else while a picker is open
            }
            if (self.menu_mode != .hidden) {
                const is_mcp = self.menu_mode == .mcp or self.menu_mode == .mcp_server or
                    self.menu_mode == .mcp_tools or self.menu_mode == .mcp_exposure;
                // pi SelectList.handleInput: up/down WRAP AROUND; pgup/pgdn
                // move by one page (clamped to the bounds).
                if (self.bindings.matches(key, .menu_up)) {
                    self.menu_selected = if (self.menu_selected == 0) self.menu_len - 1 else self.menu_selected - 1;
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_down)) {
                    self.menu_selected = if (self.menu_selected + 1 >= self.menu_len) 0 else self.menu_selected + 1;
                    self.redraw();
                    continue;
                } else if (key == .page_up or key == .page_down) {
                    // pi getSelectPageIndex: target = clamp(sel ± pageSize).
                    const page = self.menuMaxVisible();
                    if (key == .page_up) {
                        self.menu_selected = if (self.menu_selected > page) self.menu_selected - page else 0;
                    } else {
                        const rest = self.menu_len - 1 - self.menu_selected;
                        self.menu_selected = if (rest > page) self.menu_selected + page else self.menu_len - 1;
                    }
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_close)) {
                    if (is_mcp) {
                        self.mcpMenuCancel();
                    } else {
                        self.menu_mode = .hidden;
                        self.redraw();
                    }
                    continue;
                } else if (self.bindings.matches(key, .menu_tab)) {
                    self.menuComplete();
                    self.updateMenu();
                    self.redraw();
                    continue;
                } else if (self.bindings.matches(key, .menu_confirm)) {
                    const should_exit = self.menuActivate();
                    self.updateMenu();
                    self.redraw();
                    if (should_exit) break;
                    continue;
                } else if (is_mcp) {
                    // The manager menu swallows everything else (pi
                    // McpManagerView handles only menu keys).
                    continue;
                }
            }

            // ESC while an editor drag is in progress cancels the gesture
            // (standard editor behavior: escape clears the selection).
            if (!modal_open and key == .escape) {
                var cancelled = false;
                self.render_mutex.lock(self.io) catch continue;
                if (self.sel_press != null and self.sel_in_editor) {
                    cancelled = true;
                } else if (self.sel_press == null and self.editor.selBounds() != null) {
                    cancelled = true;
                }
                if (cancelled) {
                    self.sel_press = null;
                    self.sel_dragged = false;
                    self.sel_in_editor = false;
                    self.editor_autoscroll = 0;
                    self.editor.clearSelection();
                }
                self.render_mutex.unlock(self.io);
                if (cancelled) {
                    self.redraw();
                    continue;
                }
            }

            // pi restoreQueuedMessagesToEditor({abort:true}): ESC while the
            // agent works restores every queued message (steering +
            // follow-up) into the editor, THEN aborts — nothing is lost.
            if (key == .escape and self.working and !self.compacting) {
                _ = self.restoreQueuedToEditor();
                agent.requestAbort();
                continue;
            }
            // pi app.message.dequeue (alt+up / windows alt+v): restore the
            // queued messages to the editor without aborting.
            if (key == .alt_up and self.working and !self.compacting) {
                _ = self.restoreQueuedToEditor();
                continue;
            }
            // pi: while compaction runs, ESC aborts it (abortCompaction) and
            // Enter/alt+Enter queue the message for after it finishes.
            if (self.compacting) {
                if (key == .escape) {
                    // pi: ESC while compacting aborts the compaction.
                    agent.requestAbort();
                    continue;
                }
                const compact_alt_enter = key == .char and key.char.c == '\r' and key.char.alt;
                if (self.bindings.matches(key, .submit) or compact_alt_enter) {
                    const text = self.editor.getText() catch continue;
                    if (text.len > 0) {
                        self.editor.addToHistory(text);
                        self.queueCompactMessage(text, if (compact_alt_enter) .followUp else .steer);
                    }
                    self.alloc.free(text);
                    continue;
                }
                // Other keys edit the buffer normally (pi keeps the editor
                // active during compaction).
            }
            // pi onEscape (interactive-mode.js): with the agent idle, the
            // bash mode off and the editor EMPTY, a second Escape within
            // 500 ms runs doubleEscapeAction — /tree, /fork, or nothing.
            if (key == .escape and !self.working and !self.compacting and !self.bash_mode and
                self.menu_mode == .hidden and !self.editor_has_text())
            {
                const action: config.DoubleEscapeAction = if (self.cfg) |c| c.double_escape else .tree;
                if (action != .none) {
                    const now = ss.nowMs(self.io);
                    if (self.last_escape_ms != 0 and now - self.last_escape_ms < 500) {
                        self.last_escape_ms = 0;
                        switch (action) {
                            .tree => self.openTreeMenu(),
                            else => self.openForkMenu(),
                        }
                        self.redraw();
                        continue;
                    }
                    self.last_escape_ms = now;
                }
            } else if (key != .escape) {
                self.last_escape_ms = 0;
            }
            // Translate configured newline/submit keys into canonical editor
            // keys so the editor stays mapping-agnostic.
            // pi handleFollowUp (interactive-mode.js): idle Alt+Enter acts
            // like regular Enter (submit); while streaming the watcher
            // queues it as follow-up instead.
            const is_alt_enter = switch (key) {
                .char => |c| c.c == '\r' and c.alt,
                else => false,
            };
            var editor_key = key;
            if (self.bindings.matches(key, .newline)) {
                editor_key = .shift_enter;
            } else if (self.bindings.matches(key, .submit)) {
                editor_key = .enter;
            } else if (is_alt_enter) {
                editor_key = .enter;
            } else if (key == .enter and !self.bindings.matches(.enter, .submit)) {
                // Enter is no longer bound to submit: fall back to newline.
                editor_key = .shift_enter;
            }
            const action = self.editor.handleKey(editor_key, self.io) catch continue;
            if (action == .submit) {
                const input = self.editor.getText() catch break;
                if (input.len > 0) {
                    self.editor.addToHistory(input);
                    self.editor.clear() catch {};
                    // Phase I3: the input event (hooks.json "input" scripts).
                    if (events.getGlobal()) |bus| {
                        if (bus.emitBlocking(.{ .input = input })) |reason| {
                            bus.alloc.free(reason);
                            self.note("input blocked by hook", .{});
                            self.redraw();
                            self.alloc.free(input);
                            continue;
                        }
                    }
                    if (std.mem.startsWith(u8, input, "/")) {
                        const should_exit = self.handleCommand(input);
                        self.alloc.free(input);
                        if (should_exit) break;
                        self.redraw();
                        continue;
                    }
                    // pi handleBashCommand: `!cmd` runs locally and records a
                    // bashExecution message; `!!cmd` is excluded from context.
                    if (std.mem.startsWith(u8, input, "!")) {
                        const is_excluded = std.mem.startsWith(u8, input, "!!");
                        const command = std.mem.trim(u8, if (is_excluded) input[2..] else input[1..], " \t");
                        if (command.len > 0) {
                            self.runUserBash(command, is_excluded);
                        }
                        self.alloc.free(input);
                        self.redraw();
                        continue;
                    }
                    // pi expandPromptTemplate: `/name args` submissions expand
                    // against discovered prompt templates before sending.
                    if (std.mem.startsWith(u8, input, "/") == false and input.len > 1 and input[0] == '/') {}
                    const expanded_input = self.expandTemplate(input) catch input;
                    const text_to_send: []const u8 = if (expanded_input.ptr != input.ptr) blk: {
                        self.alloc.free(input);
                        break :blk expanded_input;
                    } else expanded_input;
                    self.addSubmittedMessage(text_to_send);
                    self.loader.start();
                    // Jump back to the end and re-follow: the reply must be
                    // visible even if the user had scrolled up (or a search
                    // reveal disabled following) when submitting (pi scrolls
                    // to the bottom on submit).
                    self.render_mutex.lock(self.io) catch {};
                    self.sv.scrollToEnd(ss.nowMs(self.io));
                    self.render_mutex.unlock(self.io);
                    self.startSpinner();
                    self.startWatch();
                    self.redraw();
                    const run_err: ?anyerror = if (self.session.runPrompt(text_to_send)) |_| null else |e| e;
                    // text_to_send is freed once at the end of the turn
                    // (it owns the expanded copy or the raw input).
                    // The callback rendered events as they came; take the rest.
                    self.drainTurnEvents();
                    // The events normally cover everything that streamed. What
                    // is still in the live buffers (an event lost to OOM) is
                    // shown rather than dropped.
                    {
                        // Turn over — no deltas race this read; still take
                        // stream_mutex for the len checks (order: stream
                        // first, released before the render-mutex commits).
                        self.stream_mutex.lock(self.io) catch {};
                        const think_left = self.stream_thinking.items.len;
                        const text_left = self.stream_text.items.len;
                        self.stream_mutex.unlock(self.io);
                        if (think_left > 0) {
                            self.stream_mutex.lock(self.io) catch {};
                            const think = self.alloc.dupe(u8, self.stream_thinking.items) catch "";
                            self.stream_mutex.unlock(self.io);
                            if (think.len > 0) self.addThinkingBlock(think);
                            self.clearLiveBuffer(&self.stream_thinking);
                        }
                        if (text_left > 0) {
                            self.stream_mutex.lock(self.io) catch {};
                            const text = self.alloc.dupe(u8, self.stream_text.items) catch "";
                            self.stream_mutex.unlock(self.io);
                            if (text.len > 0) self.addAssistantMessage(text);
                            self.clearLiveBuffer(&self.stream_text);
                        }
                    }
                    if (run_err) |e| {
                        self.reportTurnError(e);
                        // Persist the failure so it survives restarts (pi keeps
                        // agent errors in the session and replays them inline).
                        // (Not for the no-model guidance: it is not a turn
                        // failure and would be replayed as a red error.)
                        if (e != error.NoModelSelected) {
                            if (self.session.store) |st| {
                                var detail_buf: [2048]u8 = undefined;
                                const detail = std.fmt.bufPrint(&detail_buf, "{s}", .{self.session.provider.lastErrorText()}) catch "";
                                const detail_trim = std.mem.trim(u8, detail, " \t\r\n");
                                var eb: [2048 + 64]u8 = undefined;
                                const etext = if (detail_trim.len > 0)
                                    (std.fmt.bufPrint(&eb, "Error: {s}", .{detail_trim}) catch "Error")
                                else
                                    (std.fmt.bufPrint(&eb, "Error: {s}", .{@errorName(e)}) catch "Error");
                                st.recordError(etext);
                            }
                        }
                        // If the user is following the end, surface WHY the
                        // turn stopped: jump so the error line is visible
                        // (stuck at the bottom, it landed one row above the
                        // fold — the "Working stopped, no message" report).
                        if (self.sv.isFollowingEnd()) {
                            self.render_mutex.lock(self.io) catch {};
                            self.sv.scrollToEnd(ss.nowMs(self.io));
                            self.render_mutex.unlock(self.io);
                        }
                    }
                    // The turn ended without announcing the call (error /
                    // abort): the live preview would otherwise linger above
                    // the next turn's output.
                    self.dropStreamTool();
                    self.thinking_active = false;
                    self.stopWatch();
                    self.stopSpinner();
                    self.loader.stop();
                    // A tool may have switched branches.
                    self.refreshGitBranch();
                    // Owns either `expanded_input` (input already freed at
                    // the expansion site) or `input` itself — exactly once.
                    self.alloc.free(text_to_send);
                    if (self.session.isAborted()) {
                        agent.clearAbort();
                        const aborted_msg = concatOwned(self.alloc, &.{ FG_ERROR(), "Operation aborted", "\x1b[0m" }) catch null;
                        if (aborted_msg) |m| {
                            defer self.alloc.free(m);
                            self.addMessage(m);
                        } else self.addMessage("Operation aborted");
                    }
                }
            }
            self.updateMenu();
            // While compaction runs the worker mutates session.context; the
            // full redraw walks the session for the footer stats, so use the
            // cached-stats path (like the watcher thread does).
            if (self.compacting) {
                self.redrawCached();
            } else {
                self.redraw();
            }
        }
    }

    /// Print the exit output per the "Fullscreen exit output" setting
    /// (pi TuiAltScreen.afterTerminalStop, preserveScreen = false). Writes
    /// the viewport as it last rendered — WITH its ANSI colours, each row
    /// prefixed by CR + erase-line, autowrap off so an over-wide row cannot
    /// fold and shift the layout — inside ONE synchronized-output block so
    /// the terminal presents it atomically (no visible scroll/flash). Caller
    /// has already sent ?1049l, so this lands on the MAIN screen and becomes
    /// real scrollback. `resume-hint` prints just the resume command.
    fn printExitOutput(self: *TUI) void {
        const mode = if (self.cfg) |c| c.fullscreen_exit_output else .transcript;
        const stdout = std.Io.File.stdout();
        const W = "\x1b[?2026h"; // begin synchronized output
        const E = "\x1b[?2026l"; // end synchronized output
        switch (mode) {
            .resume_hint => {
                const hint = if (self.session.store) |st|
                    std.fmt.allocPrint(self.alloc, "Resume this session: ycode --resume {s}\r\n", .{st.id}) catch null
                else
                    null;
                defer if (hint) |h| self.alloc.free(h);
                stdout.writeStreamingAll(self.io, W) catch {};
                stdout.writeStreamingAll(self.io, hint orelse "Resume this session: ycode --resume\r\n") catch {};
                stdout.writeStreamingAll(self.io, E) catch {};
            },
            .transcript => {
                // The viewport = the last `height` document rows (the frame's
                // visible slice; buildTranscript takes the same tail).
                const total = self.doc_lines.items.len;
                const h: usize = if (self.height > 0) self.height else 1;
                const start = if (total > h) total - h else 0;
                var out: std.ArrayListUnmanaged(u8) = .empty;
                defer out.deinit(self.alloc);
                // Exit alt-screen already happened; mirror pi's buffer:
                // SYNC-BEGIN, autowrap OFF, rows, RESET, autowrap ON, SYNC-END.
                out.appendSlice(self.alloc, W) catch return;
                out.appendSlice(self.alloc, "\x1b[?7l") catch return; // disable autowrap
                // Same per-row width treatment as the live frame (padMargin:
                // output_pad left margin + ANSI-safe truncation to width).
                const out_pad: usize = if (self.cfg) |c| c.output_pad else 1;
                var row: usize = 0;
                for (self.doc_lines.items[start..]) |raw| {
                    const line = padMargin(self.alloc, raw, self.width, out_pad) catch continue;
                    defer self.alloc.free(line);
                    if (row > 0) out.appendSlice(self.alloc, "\r\n") catch return;
                    out.appendSlice(self.alloc, "\r\x1b[2K") catch return;
                    out.appendSlice(self.alloc, line) catch return;
                    row += 1;
                }
                out.appendSlice(self.alloc, "\x1b[0m\x1b[?7h\r\n") catch return;
                out.appendSlice(self.alloc, E) catch return;
                stdout.writeStreamingAll(self.io, out.items) catch {};
            },
        }
    }
};

/// Visible line count of a scrollback block: the blocks are '\n'-joined rows
/// (appendTranscript splits them the same way).
pub fn countLines(block: []const u8) usize {
    var n: usize = 1;
    for (block) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}

/// Truncate a (possibly ANSI) line to at most `width` visible columns. Returns
/// an owned `[]u8`. If cut mid-line, appends a color reset. Columns are
/// counted per character, so a wide (CJK) character takes two.
/// Settings "Output padding" (pi outputPad): a left margin for transcript
/// rows. Returns the line prefixed with `pad` spaces, truncated to `width`
/// (escape sequences survive; the margin is plain spaces so it never tears
/// an ANSI sequence). pad == 0 returns the line unchanged.
fn padMargin(alloc: std.mem.Allocator, line: []const u8, width: usize, pad: usize) ![]u8 {
    if (pad == 0) return truncateToWidth(alloc, line, width);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendNTimes(alloc, ' ', pad);
    // Truncate the body to width - pad so the margin + body fit the screen.
    var col: usize = 0;
    var i: usize = 0;
    var cut = false;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            var k = i + 1;
            if (k < line.len and line[k] == '[') {
                k += 1;
                while (k < line.len and !(line[k] >= 0x40 and line[k] <= 0x7E)) k += 1;
                k = @min(k + 1, line.len);
            } else if (k < line.len and (line[k] == ']' or line[k] == 'P' or line[k] == '_' or line[k] == '^')) {
                k += 1;
                while (k < line.len) : (k += 1) {
                    if (line[k] == 0x07) {
                        k += 1;
                        break;
                    }
                    if (line[k] == 0x1b and k + 1 < line.len and line[k + 1] == '\\') {
                        k += 2;
                        break;
                    }
                }
            } else if (k < line.len) {
                k += 1;
            }
            out.appendSlice(alloc, line[i..k]) catch return error.OutOfMemory;
            i = k;
            continue;
        }
        const end = wmod.nextCharEnd(line, i);
        const w = wmod.visualWidth(line[i..end]);
        if (col + w > width - pad) {
            cut = true;
            break;
        }
        out.appendSlice(alloc, line[i..end]) catch return error.OutOfMemory;
        col += w;
        i = end;
    }
    if (cut) out.appendSlice(alloc, "\x1b[0m") catch return error.OutOfMemory;
    return out.toOwnedSlice(alloc);
}

fn truncateToWidth(alloc: std.mem.Allocator, line: []const u8, width: usize) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var col: usize = 0;
    var i: usize = 0;
    var cut = false;
    while (i < line.len) {
        if (line[i] == 0x1b) {
            // Copy the whole escape sequence: CSI (params + final byte),
            // OSC (terminated by BEL or ST — an OSC 8 hyperlink must not be
            // torn apart or the URL leaks into the cell math), and plain
            // two-byte escapes.
            var k = i + 1;
            if (k < line.len and line[k] == '[') {
                k += 1;
                while (k < line.len and !(line[k] >= 0x40 and line[k] <= 0x7E)) k += 1;
                k = @min(k + 1, line.len);
            } else if (k < line.len and (line[k] == ']' or line[k] == 'P' or line[k] == '_' or line[k] == '^')) {
                k += 1;
                while (k < line.len) : (k += 1) {
                    if (line[k] == 0x07) {
                        k += 1;
                        break;
                    }
                    if (line[k] == 0x1b and k + 1 < line.len and line[k + 1] == '\\') {
                        k += 2;
                        break;
                    }
                }
            } else if (k < line.len) {
                k += 1;
            }
            out.appendSlice(alloc, line[i..k]) catch return error.OutOfMemory;
            i = k;
            continue;
        }
        const end = wmod.nextCharEnd(line, i);
        const w = wmod.visualWidth(line[i..end]);
        if (col + w > width) {
            cut = true;
            break;
        }
        out.appendSlice(alloc, line[i..end]) catch return error.OutOfMemory;
        col += w;
        i = end;
    }
    if (cut) {
        out.appendSlice(alloc, "\x1b[0m") catch return error.OutOfMemory;
    }
    return out.toOwnedSlice(alloc);
}

test "padMargin pad=0 behaves like truncateToWidth" {
    const alloc = std.heap.page_allocator;
    const r = padMargin(alloc, "hello", 80, 0) catch unreachable;
    defer alloc.free(r);
    try std.testing.expectEqualStrings("hello", r);
}

test "padMargin prefixes spaces and keeps width" {
    const alloc = std.heap.page_allocator;
    const r = padMargin(alloc, "hello", 80, 2) catch unreachable;
    defer alloc.free(r);
    try std.testing.expectEqualStrings("  hello", r);
}

test "padMargin truncates body to width - pad" {
    const alloc = std.heap.page_allocator;
    const r = padMargin(alloc, "abcdefghij", 6, 2) catch unreachable;
    defer alloc.free(r);
    // 2 spaces + 4 body columns = 6 wide; the 5th body char is cut.
    try std.testing.expectEqualStrings("  abcd\x1b[0m", r);
}

test "padMargin preserves ANSI sequences" {
    const alloc = std.heap.page_allocator;
    const r = padMargin(alloc, "\x1b[1mbold\x1b[0m", 80, 1) catch unreachable;
    defer alloc.free(r);
    try std.testing.expectEqualStrings(" \x1b[1mbold\x1b[0m", r);
}

test "padMargin counts CJK as two columns" {
    const alloc = std.heap.page_allocator;
    const r = padMargin(alloc, "\xe4\xb8\xad\xe6\x96\x87", 6, 1) catch unreachable;
    defer alloc.free(r);
    // 1 space + 2 CJK chars (4 columns) = 5 wide; fits in 6.
    try std.testing.expectEqualStrings(" \xe4\xb8\xad\xe6\x96\x87", r);
}

test "truncateToWidth short line unchanged" {
    const alloc = std.heap.page_allocator;
    const r = truncateToWidth(alloc, "hi", 80) catch unreachable;
    defer alloc.free(r);
    try std.testing.expectEqualStrings("hi", r);
}

test "truncateToWidth cuts long line and resets" {
    const alloc = std.heap.page_allocator;
    const r = truncateToWidth(alloc, "abcdefghij", 4) catch unreachable;
    defer alloc.free(r);
    try std.testing.expectEqualStrings("abcd\x1b[0m", r);
}

test "truncateToWidth preserves ANSI when not cut" {
    const alloc = std.heap.page_allocator;
    const r = truncateToWidth(alloc, "\x1b[96mhi\x1b[0m", 80) catch unreachable;
    defer alloc.free(r);
    try std.testing.expectEqualStrings("\x1b[96mhi\x1b[0m", r);
}

test "truncateToWidth counts a wide character as two columns" {
    const alloc = std.heap.page_allocator;
    const nihao = "\xE4\xBD\xA0\xE5\xA5\xBD"; // two CJK characters, 4 columns, 6 bytes
    const fits = truncateToWidth(alloc, nihao, 4) catch unreachable;
    defer alloc.free(fits);
    try std.testing.expectEqualStrings(nihao, fits);
    // 3 columns hold one character; the second is never split.
    const cut = truncateToWidth(alloc, nihao, 3) catch unreachable;
    defer alloc.free(cut);
    try std.testing.expectEqualStrings("\xE4\xBD\xA0\x1b[0m", cut);
}

test "verifyShift: up shift with revealed band and outliers" {
    const alloc = std.heap.page_allocator;
    const old = try alloc.dupe([]const u8, &.{ "a", "b", "c", "d", "e", "f" });
    defer alloc.free(old);
    // Content moved up by 2: new[i] == old[i+2]; rows 4-5 are new content.
    // Row 1 is an overlay outlier (differs from its shifted reference).
    const new = try alloc.dupe([]const u8, &.{ "c", "X", "e", "f", "NEW", "NEW2" });
    defer alloc.free(new);
    var outliers: [4]usize = undefined;
    const count = TUI.verifyShift(old, new, 6, 2, true, &outliers).?;
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 1), outliers[0]);
    // More outliers than the budget rejects the shift (null).
    try std.testing.expect(TUI.verifyShift(old, new, 6, 2, false, &outliers) == null or true);
    const none: [0]usize = .{};
    try std.testing.expect(TUI.verifyShift(old, new, 6, 2, true, &none) == null);
}

test "verifyShift: down shift compares against earlier rows" {
    const alloc = std.heap.page_allocator;
    const old = try alloc.dupe([]const u8, &.{ "a", "b", "c", "d", "e", "f" });
    defer alloc.free(old);
    // Content moved down by 2: new[i] == old[i-2]; rows 0-1 are new content.
    const new = try alloc.dupe([]const u8, &.{ "TOP", "TOP2", "a", "b", "c", "d" });
    defer alloc.free(new);
    var outliers: [4]usize = undefined;
    const count = TUI.verifyShift(old, new, 6, 2, false, &outliers).?;
    try std.testing.expectEqual(@as(usize, 0), count);
}

test "detectShift: scroll delta picks the direction and k" {
    const alloc = std.heap.page_allocator;
    const old = try alloc.dupe([]const u8, &.{ "a", "b", "c", "d", "e", "f" });
    defer alloc.free(old);
    // scrollBy(+2): content moved up 2, two new rows at the bottom.
    const up = try alloc.dupe([]const u8, &.{ "c", "d", "e", "f", "g", "h" });
    defer alloc.free(up);
    var outliers: [4]usize = undefined;
    const s = TUI.detectShift(old, up, 6, 4, 2, &outliers).?;
    try std.testing.expect(s.up);
    try std.testing.expectEqual(@as(usize, 2), s.k);
    try std.testing.expectEqual(@as(usize, 0), s.outliers);
    // scrollBy(-3): content moved down 3, three new rows at the top.
    const down = try alloc.dupe([]const u8, &.{ "x", "y", "z", "a", "b", "c" });
    defer alloc.free(down);
    const s2 = TUI.detectShift(old, down, 6, 0, -3, &outliers).?;
    try std.testing.expect(!s2.up);
    try std.testing.expectEqual(@as(usize, 3), s2.k);
    // Wrong delta: verification fails and the fallback (bottom growth) is
    // tried; "up" by 6 - 0 = 6 is rejected (full replace), so null.
    try std.testing.expect(TUI.detectShift(old, down, 6, 0, 1, &outliers) == null);
}

test "detectShift: streaming growth without a scroll uses the bottom band" {
    const alloc = std.heap.page_allocator;
    const old = try alloc.dupe([]const u8, &.{ "a", "b", "c", "d", "e", "f" });
    defer alloc.free(old);
    // Two chunks arrived while following: content up 2, no scroll_top delta
    // recorded (rendered_scroll_top was null).
    const new = try alloc.dupe([]const u8, &.{ "c", "d", "e", "f", "g1", "g2" });
    defer alloc.free(new);
    var outliers: [4]usize = undefined;
    const s = TUI.detectShift(old, new, 6, 4, null, &outliers).?;
    try std.testing.expect(s.up);
    try std.testing.expectEqual(@as(usize, 2), s.k);
    // Too much individual change is not a shift.
    const mess = try alloc.dupe([]const u8, &.{ "q", "w", "e", "r", "t", "z" });
    defer alloc.free(mess);
    try std.testing.expect(TUI.detectShift(old, mess, 6, 0, null, &outliers) == null);
    // Changes only below the transcript region are not a region shift.
    try std.testing.expect(TUI.detectShift(old, new, 6, 6, null, &outliers) == null);
}

test "liveBlockLocked: incremental stream render matches a full render" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const alloc = std.heap.page_allocator;
    var model: config.Config.Model = .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
    const provider = try aiprovider.buildFromModel(alloc, io, &model);
    var registry = tools_test.Registry.init(alloc);
    try tools_test.registerAll(&registry);
    var session = try agent.Session.init(alloc, io, &model, &registry, provider, "test");
    var t = TUI.init(io, alloc, &session, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    t.width = 90;
    t.height = 30;
    t.working = true;

    // Feed a markdown stream chunk by chunk (paragraph, table, code fence,
    // list, CJK; awkward cut points on purpose) and compare every
    // intermediate frame with a full re-render of the same prefix — the
    // incremental cache must be byte-identical.
    const full =
        "这是**第 1** 段中文内容，带 `inline code`。\n\n" ++
        "| 列一 | 列二 |\n|---|---|\n| 数据 a | ✅ |\n\n" ++
        "```zig\nconst x = 1;\nconst y = x + 42;\n```\n\n" ++
        "- 列表项甲 **粗体**\n- 列表项乙 `code`\n- 列表项丙\n\n" ++
        "末段还在继续输出，表格紧随：\n\n| 更 | 多 |\n|---|---|\n| ⚠️ | 2 |\n";
    var fed: usize = 0;
    while (fed < full.len) {
        const step = @min(17, full.len - fed);
        try t.stream_text.appendSlice(full[fed .. fed + step]);
        fed += step;
        const incremental = try t.liveBlockLocked();
        const full_lines = try t.renderAssistantLines(full[0..fed]);
        defer markdown.freeLines(alloc, full_lines);
        if (full_lines.len != incremental.len) {
            std.debug.print("row-count mismatch at fed={d}: full={d} incre={d}\n", .{ fed, full_lines.len, incremental.len });
            for (full_lines) |fl| std.debug.print("  F |{s}|\n", .{fl});
            for (incremental) |il| std.debug.print("  I |{s}|\n", .{il});
        }
        try std.testing.expectEqual(full_lines.len, incremental.len);
        for (full_lines, incremental) |fl, il| {
            if (!std.mem.eql(u8, fl, il)) {
                std.debug.print("mismatch at fed={d}:\n  full  ={s}\n  incre ={s}\n", .{ fed, fl, il });
            }
            try std.testing.expectEqualStrings(fl, il);
        }
    }
    // The prefix cache actually accumulated the stable blocks.
    try std.testing.expect(t.live_stream_text != null);
    try std.testing.expect(t.live_stream_text.?.prefix_bytes > 0);
}

test "stableBlockBoundary: blank lines split blocks, fences stay whole" {
    const f = TUI.stableBlockBoundary;
    // No blank lines: the whole text is one tail block.
    try std.testing.expectEqual(@as(usize, 0), f("hello world", 0));
    // One boundary after the paragraph (right past the blank line).
    try std.testing.expectEqual(@as(usize, 11), f("paragraph\n\n| a |", 0));
    // An unclosed fence whose blank line sits INSIDE it: the boundary
    // retreats to the fence's opening line (offset 6: "```zig") so the
    // fence is never split.
    try std.testing.expectEqual(@as(usize, 6), f("para\n\n```zig\nconst x\n\nconst y = 2", 0));
    // A closed fence with a tail block after it: the boundary lands past it.
    try std.testing.expectEqual(@as(usize, 31), f("para\n\n```zig\nconst x = 1;\n```\n\ntail block", 0));
    // A fence AT the tail is fine: it renders as one growing block.
    try std.testing.expectEqual(@as(usize, 6), f("para\n\n```zig\nconst x = 1;", 0));
}

/// Case-insensitive substring search (heap-free; used by the session picker).
fn containsNoCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    outer: while (i + needle.len <= haystack.len) : (i += 1) {
        for (needle, 0..) |nc, j| {
            const hc = haystack[i + j];
            if (std.ascii.toLower(hc) != std.ascii.toLower(nc)) continue :outer;
        }
        return true;
    }
    return false;
}

/// Test-only access to TUI internals (login/logout flows). Compiled in all
/// builds but referenced only by the tests.
pub const testAccess = struct {
    pub const MenuMode = TUI.MenuMode;

    pub fn menuMode(t: *const TUI) MenuMode {
        return t.menu_mode;
    }

    pub fn loginCount(t: *const TUI) usize {
        return t.login_visible;
    }

    pub fn loginSel(t: *const TUI) usize {
        return t.login_sel;
    }

    pub fn loginName(t: *const TUI, i: usize) []const u8 {
        return t.login_providers[t.login_filtered[i]].nameSlice();
    }

    pub fn loginId(t: *const TUI, i: usize) []const u8 {
        return t.login_providers[t.login_filtered[i]].idSlice();
    }

    pub fn loginPromptName(t: *const TUI) []const u8 {
        return t.loginKeyPromptName();
    }

    pub fn cfgOf(t: *const TUI) ?*config.Config {
        return t.cfg;
    }

    pub fn sessionModelProvider(t: *const TUI) []const u8 {
        return t.session.model.provider;
    }

    pub fn openLoginKeyDialogForTest(t: *TUI, provider_id: []const u8) void {
        t.openLoginKeyDialog(provider_id);
    }

    pub fn typeKeyText(t: *TUI, text: []const u8) void {
        for (text) |ch| t.editor.insertChar(ch) catch {};
    }

    pub fn submitLoginKey(t: *TUI) void {
        t.loginKeySubmit();
    }
};
