//! Configuration: native pi (pi.dev) format.
//!
//! Agent dir: `YCODE_AGENT_DIR` env var, else `~/.ycode`.
//!   <agent-dir>/models.json   — custom providers/models:
//!     { "providers": { "<id>": { "baseUrl", "api", "apiKey", "authHeader",
//!                                "models": [{ "id", "name", "contextWindow",
//!                                             "maxTokens", "reasoning" }] } } }
//!   <agent-dir>/auth.json     — stored credentials:
//!     { "<id>": { "type": "api_key", "key": "..." } }
//!   <agent-dir>/settings.json — { "defaultProvider": "...", "defaultModel": "..." }
//!
//! apiKey values resolve like pi: literal, "$ENV_VAR", or "!command" output.
//! Key fallback order: models.json apiKey → auth.json → built-in env var.
//! Built-in providers (e.g. zai-coding-cn) are known by a small table and get
//! their credentials from auth.json / environment variables.

const std = @import("std");
const platform = @import("../platform.zig");
const compact = @import("compaction.zig");
const command_tools = @import("../tools/command_tools.zig");
pub const permissions = @import("permissions.zig");

/// pi SETTINGS_DEFAULTS.retry + RetrySettingsSchema.
pub const RetrySettings = struct {
    /// Agent-layer auto-retry of a round that failed with a transient
    /// provider error (settings.retry.enabled, default true).
    enabled: bool = true,
    /// Agent-layer attempts after the first (settings.retry.maxRetries, default 3).
    max_retries: u32 = 3,
    /// Exponential backoff base in ms: 2s, 4s, 8s (settings.retry.baseDelayMs).
    base_delay_ms: u32 = 2000,
    /// Cap on the agent-layer delay (settings.retry.maxAgentDelayMs).
    max_agent_delay_ms: u32 = 60_000,
    /// Provider-layer attempts after the first (settings.retry.provider.maxRetries,
    /// default 3 — pi leaves it to the SDK, whose default is 2 + the
    /// retryProviderRequest budget; 3 matches ycode's historical behaviour).
    provider_max_retries: u32 = 3,
    /// Maximum server-requested delay before failing
    /// (settings.retry.provider.maxRetryDelayMs, default 60 s).
    provider_max_retry_delay_ms: u32 = 60_000,

    /// Backoff for the Nth agent retry (1-based): base · 2^(n-1), capped.
    pub fn agentDelayMs(self: RetrySettings, attempt: usize) i64 {
        const n = @max(attempt, 1); // 1-based; 0 is treated as the first retry
        const exp = @min(n, 16); // 2^16 · 2 s is far above any cap
        const raw = @as(i64, self.base_delay_ms) * (@as(i64, 1) << @intCast(exp - 1));
        return @min(raw, @as(i64, self.max_agent_delay_ms));
    }
};

/// Settings-panel choices for retry.maxRetries ("0" = retry off).
pub const RETRY_ATTEMPT_CHOICES = [_]u32{ 0, 1, 2, 3, 5 };

pub fn retryAttemptsLabel(n: u32) []const u8 {
    return switch (n) {
        0 => "off",
        1 => "1",
        2 => "2",
        3 => "3",
        5 => "5",
        else => "custom",
    };
}

/// Model thinking/reasoning effort level. Drives the TUI border color (pi's
/// theme maps each level to a color: off=gray, low=blue, medium=indigo,
/// high=purple, xhigh=magenta, max=red) and the reasoning effort sent to the
/// provider.
pub const ThinkingLevel = enum {
    off,
    low,
    medium,
    high,
    xhigh,
    max,

    pub fn name(self: ThinkingLevel) []const u8 {
        return switch (self) {
            .off => "off",
            .low => "low",
            .medium => "medium",
            .high => "high",
            .xhigh => "xhigh",
            .max => "max",
        };
    }

    pub fn fromStr(s: []const u8) ?ThinkingLevel {
        return if (std.mem.eql(u8, s, "off")) ThinkingLevel.off else if (std.mem.eql(u8, s, "low")) .low else if (std.mem.eql(u8, s, "medium")) .medium else if (std.mem.eql(u8, s, "high")) .high else if (std.mem.eql(u8, s, "xhigh")) .xhigh else if (std.mem.eql(u8, s, "max")) .max else null;
    }

    /// Default level for a model: explicit `thinkingLevel` field, else high for
    /// reasoning models, else off.
    pub fn defaultFor(reasoning: bool, explicit: ?[]const u8) ThinkingLevel {
        if (explicit) |s| {
            if (ThinkingLevel.fromStr(s)) |tl| return tl;
        }
        return if (reasoning) .high else .off;
    }
};

/// Provider-specific thinking parameter format (pi-ai compat.thinkingFormat):
/// .default → `reasoning_effort`; .zai → `thinking:{type:enabled|disabled}`
/// (GLM series); .qwen → `enable_thinking` (DashScope/Qwen);
/// .qwen_chat_template → `chat_template_kwargs:{enable_thinking,
/// preserve_thinking}` (local vLLM/SGLang Qwen endpoints).
pub const ThinkingFormat = enum { default, zai, qwen, qwen_chat_template };

/// Split a trailing `:level` thinking suffix (pi splitThinkingSuffix):
/// `ovf/ovf-mini:high` → base "ovf/ovf-mini", level .high. Returns null
/// when there is no colon or the suffix is not a valid level (strict —
/// the text is then kept whole).
pub fn splitThinkingSuffix(text: []const u8) ?struct { base: []const u8, level: ThinkingLevel } {
    const ci = std.mem.lastIndexOfScalar(u8, text, ':') orelse return null;
    const level = ThinkingLevel.fromStr(text[ci + 1 ..]) orelse return null;
    return .{ .base = text[0..ci], .level = level };
}

/// Fullscreen scrollbar visibility (settings.json "fullscreenScrollbar").
pub const DefaultProjectTrust = enum { ask, always, never };

pub const ScrollbarMode = enum { auto, always, hidden };

/// Which renderer the TUI uses (settings.json "tuiMode", pi default
/// "fullscreen"). "fullscreen" = alt-screen; "regular" = the terminal's
/// native main screen + scrollback (pi TuiMainScreen semantics).
/// "auto" (default) resolves at startup via the terminal probe: classic
/// conhost without VT → regular (the transcript would otherwise vanish on
/// exit and cannot be scrolled back), everything else → fullscreen.
pub const TuiMode = enum { auto, regular, fullscreen };

/// pi-ai model `type`. Chat models drive the agent loop; classifier and image
/// models live in cfg.special_models (native `classify`/`generate_image`
/// tools, formerly codemode `models.*`).
pub const ModelType = enum { chat, classifier, image };

/// Parse a pi model-type string ("chat" | "classifier" | "image").
pub fn parseModelType(s: ?[]const u8) ?ModelType {
    const v = s orelse "";
    if (std.mem.eql(u8, v, "chat")) return .chat;
    if (std.mem.eql(u8, v, "classifier")) return .classifier;
    if (std.mem.eql(u8, v, "image")) return .image;
    return null;
}

/// pi quietStartup: false (full startup text) | "header" (logo + key hints
/// only, no Model scope / resource lists) | true (logo only).
pub const QuietStartup = enum { off, header, full };

/// pi doubleEscapeAction: what a second Escape within 500 ms does when the
/// editor is empty and the agent is idle.
pub const DoubleEscapeAction = enum { tree, fork, none };

/// pi treeFilterMode: initial filter of the /tree picker.
pub const TreeFilterMode = enum { default, no_tools, user_only, labeled_only, all };

/// pi httpIdleTimeoutMs choices (http-dispatcher HTTP_IDLE_TIMEOUT_CHOICES);
/// 0 disables the idle watchdog.
pub const HTTP_IDLE_CHOICES = [_]struct { label: []const u8, ms: u32 }{
    .{ .label = "30 sec", .ms = 30_000 },
    .{ .label = "1 min", .ms = 60_000 },
    .{ .label = "2 min", .ms = 120_000 },
    .{ .label = "5 min", .ms = 300_000 },
    .{ .label = "disabled", .ms = 0 },
};

pub fn httpIdleLabel(ms: u32) []const u8 {
    for (HTTP_IDLE_CHOICES) |c| {
        if (c.ms == ms) return c.label;
    }
    return "5 min";
}

/// settings.json "permissionMode".
pub const PermissionMode = enum {
    off,
    strict,
    custom,

    pub fn fromStr(s: []const u8) ?PermissionMode {
        if (std.ascii.eqlIgnoreCase(s, "off")) return .off;
        if (std.ascii.eqlIgnoreCase(s, "strict")) return .strict;
        if (std.ascii.eqlIgnoreCase(s, "custom")) return .custom;
        return null;
    }

    pub fn name(self: PermissionMode) []const u8 {
        return switch (self) {
            .off => "off",
            .strict => "strict",
            .custom => "custom",
        };
    }
};

/// settings.json "webSearch".provider: a fixed provider ("auto" = try
/// tavily → brave → bocha (key'd, in order) then the key-free engines
/// bing → 360) or one pinned.
pub const WebSearchProvider = enum {
    auto,
    tavily,
    brave,
    bocha,
    /// Key-free: cn.bing.com HTML scraping (Bing China; no key, no account).
    bing,
    /// Key-free: www.so.com (360 Search) HTML scraping. SO_USE_MOBILE=1
    /// switches to m.so.com (same result shape, different markup).
    so,

    pub fn fromStr(s: []const u8) ?WebSearchProvider {
        if (std.ascii.eqlIgnoreCase(s, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(s, "tavily")) return .tavily;
        if (std.ascii.eqlIgnoreCase(s, "brave")) return .brave;
        if (std.ascii.eqlIgnoreCase(s, "bocha")) return .bocha;
        if (std.ascii.eqlIgnoreCase(s, "bing")) return .bing;
        if (std.ascii.eqlIgnoreCase(s, "so")) return .so;
        return null;
    }

    pub fn name(self: WebSearchProvider) []const u8 {
        return switch (self) {
            .auto => "auto",
            .tavily => "tavily",
            .brave => "brave",
            .bocha => "bocha",
            .bing => "bing",
            .so => "so",
        };
    }
};

/// What the web tool reads per call (borrowed view over Config fields).
pub const WebSettingsSnapshot = struct {
    enabled: bool = true,
    pin: WebSearchProvider = .auto,
    tavily_key: ?[]const u8 = null,
    brave_key: ?[]const u8 = null,
    bocha_key: ?[]const u8 = null,
};

/// Free every owned string of one Model (deinit + runtime model reload).
fn freeModel(alloc: std.mem.Allocator, m: *const Config.Model) void {
    alloc.free(m.provider);
    alloc.free(m.id);
    alloc.free(m.name);
    alloc.free(m.base_url);
    alloc.free(m.api_key);
    alloc.free(m.api);
    for (m.thinking_level_map) |slot| if (slot) |s| alloc.free(s);
    if (m.image_input_compat) |s| alloc.free(s);
}

/// Read <base_dir>/auth.json into an owned AuthEntry list (pi credentials).
/// Returns an empty slice when the file is absent/invalid. Caller frees.
pub fn loadAuthList(alloc: std.mem.Allocator, io: std.Io, base_dir: []const u8) ![]AuthEntry {
    var list = std.array_list.Managed(AuthEntry).init(alloc);
    var buf: [1 << 20]u8 = undefined;
    if (readAgentFile(alloc, io, base_dir, "auth.json", &buf)) |data| {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return list.toOwnedSlice();
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return list.toOwnedSlice(),
        };
        var it = root.iterator();
        while (it.next()) |e| {
            const cred = switch (e.value_ptr.*) {
                .object => |o| o,
                else => continue,
            };
            const ctype = strIn(cred, "type") orelse continue;
            if (!std.mem.eql(u8, ctype, "api_key")) continue;
            const key = strIn(cred, "key") orelse continue;
            var env_json: ?[]u8 = null;
            if (cred.get("env")) |ev| {
                switch (ev) {
                    .object => env_json = std.json.Stringify.valueAlloc(alloc, ev, .{}) catch null,
                    else => {},
                }
            }
            const pid_copy = alloc.dupe(u8, e.key_ptr.*) catch continue;
            const key_copy = alloc.dupe(u8, key) catch {
                alloc.free(pid_copy);
                continue;
            };
            list.append(.{ .provider = pid_copy, .key = key_copy, .env = env_json }) catch {
                alloc.free(pid_copy);
                alloc.free(key_copy);
                if (env_json) |ej| alloc.free(ej);
            };
        }
    }
    return list.toOwnedSlice();
}

pub const Config = struct {
    base_dir: []u8,
    /// Environment snapshot captured at load(); the model loader (section 4-6)
    /// resolves `${ENV}` fallbacks and built-in provider env keys from it, so
    /// a runtime reloadModels (web settings page) re-reads the same env.
    environ: std.process.Environ = std.process.Environ.empty,
    models: std.array_list.Managed(Model),
    /// Non-chat models (classifier + image): native classify/generate_image tools.
    /// Kept separate from `models` so the /model chat selector never lists
    /// them (pi model-registry: chat models are the selectable set).
    special_models: std.array_list.Managed(Model),
    default_provider: ?[]u8 = null,
    default_model: ?[]u8 = null,
    /// defaultTools from settings.json (owned; each name dup'd). null = unset.
    default_tools: ?[]const []const u8 = null,
    compaction: compact.Settings = compact.DEFAULT_SETTINGS,
    /// settings.json "retry" (pi RetrySettingsSchema): agent-layer auto-retry
    /// policy. Provider-layer knobs ride under "retry.provider".
    retry: RetrySettings = .{},
    /// settings.json "fullscreenScrollbar" (pi default "auto": shows on
    /// scroll activity, hides after a second).
    fullscreen_scrollbar: ScrollbarMode = .auto,
    /// settings.json "fullscreenWheelScrollLines": a fixed line count per
    /// wheel event; null = "auto" (velocity-based, pi's default).
    fullscreen_wheel_lines: ?u32 = null,
    /// settings.json "tuiMode" (pi): "fullscreen" (default, alt-screen) or
    /// "regular" (native main screen + terminal scrollback).
    tui_mode: TuiMode = .auto,
    /// settings.json "defaultProjectTrust" (pi): "ask" (default) | "always" |
    /// "never" — what to do when a project has trust-gated resources and no
    /// saved decision.
    default_project_trust: DefaultProjectTrust = .ask,
    /// settings.json "defaultThinkingLevel": the · default marker in the
    /// thinking selector (pi defaultThinkingLevel).
    default_thinking_level: ?ThinkingLevel = null,
    /// settings.json "theme" (pi): the active theme name ("dark", "light", or a
    /// custom *.json stem). null = default dark. Owned; dup'd on load.
    theme_name: ?[]const u8 = null,
    /// settings.json "showImages" (pi default true): render tool-result images
    /// inline when the terminal speaks an image protocol.
    show_images: bool = true,
    /// settings.json "imageWidthCells" (pi default 60): preferred inline image
    /// width in terminal cells.
    image_width_cells: u32 = 60,
    /// settings.json "steeringMode" (pi default "one-at-a-time"): "all"
    /// delivers every queued steering message before the next LLM request,
    /// "one-at-a-time" delivers one per round.
    steering_mode_all: bool = false,
    /// settings.json "followUpMode" (pi default "one-at-a-time"): "all"
    /// drains follow-ups as one combined new turn, "one-at-a-time" starts
    /// one follow-up turn per settled round.
    follow_up_mode_all: bool = false,
    /// settings.json "enabledModels": patterns ("provider/id" or
    /// "provider/*") limiting the Ctrl+P model cycle. null = all enabled
    /// (pi enabledModels).
    enabled_models: ?[]const []const u8 = null,
    /// settings.json "commandTools" (Phase I1): shell commands exposed to
    /// the model as tools. Owned; merged across global + project settings.
    command_tools: []command_tools.CommandTool = &.{},
    /// settings "env": {KEY: raw} — raw values resolved once at spawn
    /// registration (literal / "$ENV" / "!command"). Merged global+project.
    command_env: []command_tools.EnvVar = &.{},

    /// settings.json "permission" (native permission engine): per-tool and
    /// per-bash-command allow/ask/deny rules. Project rules are APPENDED to
    /// the global ones — last-match-wins means the project file shadows it.
    permission: permissions.Config,
    /// settings.json "permissionMode": how the permission rules engage.
    /// off = rules ignored (everything allowed); strict = ask degrades to
    /// deny for frontends without an approval channel; custom = rules as
    /// written (ask passes when nothing listens).
    permission_mode: PermissionMode = .off,
    /// settings.json "webSearch": { enabled, provider, apiKey }. The tool
    /// itself is always registered; `enabled=false` makes web_search reject
    /// with a "disabled in settings" note. apiKey is the fallback when the
    /// env var is unset (env wins).
    web_search_enabled: bool = true,
    web_search_provider: WebSearchProvider = .auto,
    web_search_api_key: ?[]u8 = null,
    /// Snapshot the web tool reads (kept in sync by syncWebSettings).
    web_settings: WebSettingsSnapshot = .{},

    /// settings.json "contextFiles" (default true): false skips the
    /// AGENTS.override.md / AGENTS.md / CLAUDE.md injection — the settings
    /// twin of the --no-context-files CLI flag (which wins when set).
    context_files_enabled: bool = true,
    /// settings.json "memory": { enabled, scope }. The memory tool is always
    /// registered; `enabled=false` makes every action reject with a
    /// "disabled in settings" note AND suppresses the <memory> system block
    /// (no injection, no KV-cache cost). `scope`="project" reads/writes the
    /// project memory (<cwd>/.ycode/memory/) on top of the global one.
    memory_enabled: bool = true,
    /// settings "mcp": {"useGlobal": bool} — false drops the global
    /// ~/.ycode/mcp.json for this project (project settings only; the
    /// global file setting it is meaningless and allowed but inert).
    /// Default true. Project-trust still gates the project mcp.json itself.
    mcp_use_global: bool = true,
    /// settings "memory": {"useGlobal": bool} — read/write ~/.ycode/memory/.
    /// Default true. A project file may set false to drop the global store
    /// for that project (B: "project-only").
    memory_use_global: bool = true,
    /// settings "memory": {"useProject": bool} — read/write
    /// <cwd>/.ycode/memory/. Default false (the global default keeps the
    /// pre-project-memory behavior); a project file (or the global file)
    /// may set true. Legacy "scope": "project" maps to
    /// useGlobal=false+useProject=true, "scope":"global" to
    /// useGlobal=true+useProject=false.
    memory_use_project: bool = false,
    /// Kept for the installSettings call shape; true when use_project.
    memory_scope_all: bool = false,
    /// settings "memory": {"allowSecret": bool} — credential exemption.
    /// Default false: credential-shaped text (tokens/keys/passwords) is
    /// refused by memory writes unless prefixed with "[allow-secret] ".
    /// True: the user has opted in globally — credential-shaped text is
    /// stored verbatim without the prefix (the [allow-secret] prefix keeps
    /// working in both modes). Memory is injected into every future prompt,
    /// so this is a deliberate trade-off the user makes in settings.
    memory_allow_secret: bool = false,

    // ---- Settings-menu values (pi settings-manager, persisted so pi and
    // ycode agree on settings.json). Defaults are pi's SETTINGS_DEFAULTS. ----
    /// "hideThinkingBlock": hide thinking blocks (pi default false).
    hide_thinking: bool = false,
    /// "toolOutputsExpanded": tool panels start expanded (pi default false;
    /// Ctrl+O toggles and re-persists, pi display.tool_outputs_expanded).
    tool_outputs_expanded: bool = false,
    /// "enableSkillCommands": register skills as /skill:name (pi default true).
    skill_commands: bool = true,
    /// "editorPaddingX" (pi default 0): input editor left padding in cells.
    editor_padding_x: u8 = 0,
    /// "outputPad" (pi default 1): left padding of messages/tool output.
    output_pad: u8 = 1,
    /// "autocompleteMaxVisible" (pi default 5).
    autocomplete_max_visible: u8 = 5,
    /// "clearOnShrink" (pi default false).
    clear_on_shrink: bool = false,
    /// "showTerminalProgress" (pi default false): OSC 9;4 progress in the
    /// terminal tab bar while the agent works.
    show_terminal_progress: bool = false,
    /// "quietStartup": false | "header" | true.
    quiet_startup: QuietStartup = .off,
    /// "doubleEscapeAction" (pi default "tree").
    double_escape: DoubleEscapeAction = .tree,
    /// "treeFilterMode" (pi default "default": hide bookkeeping entries).
    tree_filter: TreeFilterMode = .default,
    /// "httpIdleTimeoutMs" (pi default 300_000; 0 disables).
    http_idle_timeout_ms: u32 = 300_000,
    /// "fullscreenCopyOnSelect" (pi default true).
    fullscreen_copy_on_select: bool = true,
    /// "fullscreenExitOutput": "transcript" (pi default) | "resume-hint".
    fullscreen_exit_output: enum { transcript, resume_hint } = .transcript,
    /// "transport": "sse" | "websocket" | "websocket-cached" | "auto"
    /// (pi default "auto"). ycode only speaks SSE; stored for pi.
    transport: enum { sse, websocket, websocket_cached, auto } = .auto,
    /// "cacheWarming": "off" | "streaming" | "idle" (pi default "idle").
    cache_warming: enum { off, streaming, idle } = .idle,
    /// "markdown.mermaid": "off" | "final" | "streaming" (pi default streaming).
    mermaid: enum { off, final, streaming } = .streaming,
    /// "collapseChangelog" (pi default false).
    collapse_changelog: bool = false,
    /// "images.autoResize" (pi default true) — ycode always downsizes large
    /// images to the 2000x2000 model cap; false is honoured by skipping it.
    auto_resize_images: bool = true,
    /// "images.blockImages" (pi default false): strip image blocks before
    /// they reach the provider (attachments + read results still render).
    block_images: bool = false,
    /// "showHardwareCursor" (pi default false): move the real terminal
    /// cursor instead of drawing an inverse-video cursor.
    show_hardware_cursor: bool = false,
    /// "warnings.anthropicExtraUsage" (pi default true).
    warn_anthropic_extra_usage: bool = true,
    /// "notices.*" (pi default all false).
    notice_cache_misses: bool = false,
    notice_cache_warming: bool = false,
    notice_compaction_costs: bool = false,
    notice_reasoning_drops: bool = false,

    pub fn deinitCommandTools(self: *Config, alloc: std.mem.Allocator) void {
        command_tools.freeAll(alloc, self.command_tools);
        self.command_tools = &.{};
    }

    pub const Model = struct {
        provider: []u8,
        id: []u8,
        name: []u8, // display name
        base_url: []u8,
        api_key: []u8, // resolved key ("" if none)
        /// Wire protocol: "openai-completions" (default) | "anthropic-messages"
        /// | "openai-responses" | "google-generative-ai" (pi-ai api field).
        api: []u8,
        auth_header: bool = false,
        context_window: usize = 128000,
        max_tokens: usize = 16384,
        reasoning: bool = false,
        /// Default thinking/reasoning effort for this model (drives border
        /// color + reasoning effort). Can be changed at runtime via /think.
        thinking_level: ThinkingLevel = .off,
        /// Provider-specific thinking parameter shape (models.json
        /// "thinkingFormat", pi-ai compat.thinkingFormat).
        thinking_format: ThinkingFormat = .default,
        /// "supportsReasoningEffort": zai/qwen models may also accept a
        /// (mapped) reasoning_effort alongside their switch field.
        /// null = auto-detect from the base URL (pi detected-compat).
        supports_reasoning_effort: ?bool = null,
        /// "thinkingLevelMap": maps a level name to a provider-specific
        /// effort string sent as reasoning_effort (index = @intFromEnum).
        thinking_level_map: [6]?[]u8 = .{ null, null, null, null, null, null },
        /// Whether the model accepts image input (gates image content blocks).
        supports_images: bool = true,
        /// settings.json "modelThinkingLevels"["provider/id"]: the per-model
        /// default thinking level chosen in Settings (pi onModelThinkingLevel
        /// Change). null = no override (global defaultThinkingLevel applies).
        thinking_level_override: ?ThinkingLevel = null,
        // USD per million tokens; null = unknown (cost stays 0)
        cost_input: ?f64 = null,
        cost_output: ?f64 = null,
        cost_cache_read: ?f64 = null,
        cost_cache_write: ?f64 = null,
        /// pi-ai `promptCache`: cache-entry TTLs in seconds for the "short"
        /// and "long" retention tiers. Drives cache warming — re-sending the
        /// prompt (1-token cap) before the entry it wrote expires. null = the
        /// model has no cache lifetime for that tier (most models; only ~25,
        /// mainly Anthropic, carry this).
        prompt_cache_short_s: ?u32 = null,
        prompt_cache_long_s: ?u32 = null,
        /// pi-ai `type`. Classifier/image models also carry the per-image
        /// output price (USD per image, pi cost.imageOutput) and the image
        /// input/output modalities the wire protocol needs.
        model_type: ModelType = .chat,
        cost_image_output: ?f64 = null,
        input_image: bool = false,
        output_image: bool = false,
        /// typesafe-system-one compat: "state-image-urls" | "assets" (image
        /// input transport) and whether the TypeSafe-Danger-Zone-Images opt-in
        /// header is required.
        image_input_compat: ?[]u8 = null,
        image_opt_in_header: bool = false,
    };

    /// Keep the web tool's snapshot pointing at the current fields. The
    /// snapshot's key slots borrow web_search_api_key's storage when only
    /// one key is configured; per-provider keys come from dedicated
    /// settings sub-fields when present (webSearch.tavilyKey etc.), else
    /// fall back to the shared apiKey.
    pub fn syncWebSettings(self: *Config) void {
        self.web_settings = .{
            .enabled = self.web_search_enabled,
            .pin = self.web_search_provider,
            .tavily_key = self.web_search_api_key,
            .brave_key = self.web_search_api_key,
            .bocha_key = self.web_search_api_key,
        };
    }

    pub fn deinit(self: *Config, alloc: std.mem.Allocator) void {
        self.permission.deinit(alloc);
        if (self.web_search_api_key) |k| alloc.free(k);
        if (self.enabled_models) |pats| {
            for (pats) |pat| alloc.free(pat);
            alloc.free(pats);
        }
        command_tools.freeAll(alloc, self.command_tools);
        for (self.models.items) |*m| freeModel(alloc, m);
        self.models.deinit();
        for (self.special_models.items) |*m| freeModel(alloc, m);
        self.special_models.deinit();
        if (self.default_provider) |dp| alloc.free(dp);
        if (self.default_model) |dm| alloc.free(dm);
        if (self.theme_name) |tn| alloc.free(tn);
        if (self.default_tools) |dt| {
            for (dt) |n| alloc.free(n);
            alloc.free(dt);
        }
        alloc.free(self.base_dir);
    }

    /// Find a model by "provider/id" or bare "id".
    /// Resolution outcome for a CLI / --model pattern (pi resolveModelReference):
    /// exact provider/id, exact id, provider-filtered fuzzy (substring),
    /// unfiltered fuzzy with ambiguity reporting, and custom-id fallback.
    pub const ModelResolution = union(enum) {
        resolved: *const Model,
        /// Same id offered by several providers — ask for provider/id.
        ambiguous_id: void,
        /// Fuzzy matched several models — picks the best (shortest id,
        /// alias over dated) but reports the rest.
        fuzzy: struct { model: *const Model, others: []*const Model },
        not_found: void,
    };

    fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (needle.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle.len <= haystack.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    /// pi bestFuzzyMatch: alias ids (no -YYYYMMDD date suffix) beat dated
    /// ones; then the lexicographically greatest id wins (latest).
    fn fuzzyBetter(a: *const Model, b: *const Model) bool {
        const a_alias = !hasDateSuffix(a.id);
        const b_alias = !hasDateSuffix(b.id);
        if (a_alias != b_alias) return a_alias;
        return std.mem.order(u8, a.id, b.id) == .gt;
    }

    fn hasDateSuffix(id: []const u8) bool {
        if (id.len < 9) return false;
        const tail = id[id.len - 8 ..];
        for (tail) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        return id[id.len - 9] == '-';
    }

    /// Resolve a model pattern (pi resolveModelReference, fuzzy=true):
    /// 1. "provider/id" exact → 2. id exact across providers (ambiguity if
    /// several) → 3. provider-scoped fuzzy substring → 4. global fuzzy
    /// substring with best-match pick.
    pub fn resolveModelPattern(
        self: *const Config,
        text: []const u8,
        provider_filter: ?[]const u8,
        alloc: std.mem.Allocator,
    ) ModelResolution {
        // provider/id exact (+ provider filter must agree)
        if (std.mem.indexOfScalar(u8, text, '/')) |slash| {
            const pid = text[0..slash];
            const mid = text[slash + 1 ..];
            var hit: ?*const Model = null;
            for (self.models.items) |*m| {
                if (std.mem.eql(u8, m.provider, pid) and std.mem.eql(u8, m.id, mid)) {
                    hit = m;
                    break;
                }
            }
            if (hit) |m| return .{ .resolved = m };
            // provider-scoped fuzzy on the id part
            var best: ?*const Model = null;
            for (self.models.items) |*m| {
                if (!std.mem.eql(u8, m.provider, pid)) continue;
                if (containsIgnoreCase(m.id, mid) or containsIgnoreCase(m.name, mid)) {
                    if (best == null or fuzzyBetter(m, best.?)) best = m;
                }
            }
            if (best) |m| return .{ .resolved = m };
            return .not_found;
        }

        // provider filter (case-insensitive match on provider id)
        var scoped: ?[]const u8 = null;
        if (provider_filter) |pf| {
            for (self.models.items) |*m| {
                if (std.ascii.eqlIgnoreCase(m.provider, pf)) {
                    scoped = m.provider;
                    break;
                }
            }
            if (scoped == null) return .not_found;
        }

        // exact id (within provider scope if any)
        var exact: ?*const Model = null;
        var multiple = false;
        for (self.models.items) |*m| {
            if (scoped) |sp| {
                if (!std.mem.eql(u8, m.provider, sp)) continue;
            }
            if (std.mem.eql(u8, m.id, text)) {
                if (exact == null) {
                    exact = m;
                } else {
                    multiple = true;
                }
            }
        }
        if (exact) |m| {
            if (multiple) return .ambiguous_id;
            return .{ .resolved = m };
        }

        // fuzzy substring on id/name
        var best: ?*const Model = null;
        var others = std.array_list.Managed(*const Model).init(alloc);
        for (self.models.items) |*m| {
            if (scoped) |sp| {
                if (!std.mem.eql(u8, m.provider, sp)) continue;
            }
            if (containsIgnoreCase(m.id, text) or containsIgnoreCase(m.name, text)) {
                if (best == null or fuzzyBetter(m, best.?)) {
                    if (best) |b| others.append(b) catch {};
                    best = m;
                } else {
                    others.append(m) catch {};
                }
            }
        }
        if (best) |m| {
            return .{ .fuzzy = .{ .model = m, .others = others.toOwnedSlice() catch &.{} } };
        }
        return .not_found;
    }

    pub fn findModel(self: *const Config, ref: []const u8) ?*const Model {
        for (self.models.items) |*m| {
            const full = std.fmt.allocPrint(self.models.allocator, "{s}/{s}", .{ m.provider, m.id }) catch continue;
            const match = std.mem.eql(u8, full, ref);
            self.models.allocator.free(full);
            if (match) return m;
        }
        for (self.models.items) |*m| {
            if (std.mem.eql(u8, m.id, ref)) return m;
        }
        return null;
    }

    /// Default model per settings.json: "defaultProvider/defaultModel", else
    /// first model of defaultProvider, else bare "defaultModel", else null.
    pub fn findDefaultModel(self: *const Config) ?*const Model {
        if (self.default_provider) |dp| {
            if (self.default_model) |dm| {
                const full = std.fmt.allocPrint(self.models.allocator, "{s}/{s}", .{ dp, dm }) catch null;
                if (full) |f| {
                    defer self.models.allocator.free(f);
                    if (self.findModel(f)) |m| return m;
                }
            }
            for (self.models.items) |*m| {
                if (std.mem.eql(u8, m.provider, dp)) return m;
            }
        }
        if (self.default_model) |dm| {
            if (self.findModel(dm)) |m| return m;
        }
        return null;
    }

    /// Set the default provider/model (owned copies).
    pub fn setDefaultProviderModel(self: *Config, alloc: std.mem.Allocator, provider: []const u8, model: []const u8) !void {
        if (self.default_provider) |dp| alloc.free(dp);
        if (self.default_model) |dm| alloc.free(dm);
        self.default_provider = try alloc.dupe(u8, provider);
        self.default_model = try alloc.dupe(u8, model);
    }

    /// Persist current settings (compaction, default model) to
    /// <agent-dir>/settings.json, preserving unrelated fields.
    /// Apply one settings.json JSON object (shared by the global agent-dir
    /// settings and the project `.ycode/settings.json`, which overrides — pi
    /// settings-manager project scope). Fields already set are freed/re-set.
    /// Test/diagnostic entry point: apply one settings JSON object exactly
    /// like a settings.json load does (applySettingsValue is private).
    pub fn applySettingsValuePub(self: *Config, alloc: std.mem.Allocator, root: std.json.ObjectMap) void {
        self.applySettingsValue(alloc, root);
    }

    fn applySettingsValue(self: *Config, alloc: std.mem.Allocator, root: std.json.ObjectMap) void {
        if (strIn(root, "defaultProvider")) |dp| {
            if (self.default_provider) |old| alloc.free(old);
            self.default_provider = alloc.dupe(u8, dp) catch null;
        }
        if (strIn(root, "defaultModel")) |dm| {
            if (self.default_model) |old| alloc.free(old);
            self.default_model = alloc.dupe(u8, dm) catch null;
        }
        // pi steeringMode / followUpMode: "all" | "one-at-a-time".
        if (strIn(root, "steeringMode")) |m| {
            self.steering_mode_all = std.mem.eql(u8, m, "all");
        }
        if (strIn(root, "followUpMode")) |m| {
            self.follow_up_mode_all = std.mem.eql(u8, m, "all");
        }
        // Fullscreen scrollbar: "auto" (pi default) | "always" | "hidden".
        if (strIn(root, "fullscreenScrollbar")) |sb| {
            if (std.mem.eql(u8, sb, "always")) self.fullscreen_scrollbar = .always;
            if (std.mem.eql(u8, sb, "hidden")) self.fullscreen_scrollbar = .hidden;
        }
        // Lines per wheel event; "auto" (or anything else) is velocity-based.
        if (root.get("fullscreenWheelScrollLines")) |wv| {
            if (numIn(root, "fullscreenWheelScrollLines")) |n| {
                if (n >= 1) self.fullscreen_wheel_lines = @intCast(n);
            } else if (wv == .string and std.mem.eql(u8, wv.string, "auto")) {
                self.fullscreen_wheel_lines = null;
            }
        }
        // Renderer: "fullscreen" (alt-screen, pi default) | "regular"
        // (native main screen + scrollback).
        if (strIn(root, "tuiMode")) |m| {
            if (std.mem.eql(u8, m, "regular")) self.tui_mode = .regular;
            if (std.mem.eql(u8, m, "fullscreen")) self.tui_mode = .fullscreen;
            if (std.mem.eql(u8, m, "auto")) self.tui_mode = .auto;
        }
        // (settings.json "codemode" is no longer read: the QuickJS codemode
        // engine is removed. Unknown-key preservation keeps old files intact.)
        // defaultProjectTrust: "ask" (default) | "always" | "never".
        if (strIn(root, "defaultProjectTrust")) |t| {
            if (std.mem.eql(u8, t, "always")) self.default_project_trust = .always;
            if (std.mem.eql(u8, t, "never")) self.default_project_trust = .never;
            if (std.mem.eql(u8, t, "ask")) self.default_project_trust = .ask;
        }
        // ---- Settings-menu values (pi settings-manager). Each key is
        // optional; absent keeps the pi default. ----
        if (root.get("hideThinkingBlock")) |v| {
            if (v == .bool) self.hide_thinking = v.bool;
        }
        if (root.get("toolOutputsExpanded")) |v| {
            if (v == .bool) self.tool_outputs_expanded = v.bool;
        }
        if (root.get("enableSkillCommands")) |v| {
            if (v == .bool) self.skill_commands = v.bool;
        }
        if (numIn(root, "editorPaddingX")) |n| self.editor_padding_x = @intCast(@min(n, 3));
        if (numIn(root, "outputPad")) |n| self.output_pad = if (n == 0) 0 else 1;
        if (numIn(root, "autocompleteMaxVisible")) |n| self.autocomplete_max_visible = @intCast(@min(@max(n, 3), 20));
        if (root.get("clearOnShrink")) |v| {
            if (v == .bool) self.clear_on_shrink = v.bool;
        }
        if (root.get("showTerminalProgress")) |v| {
            if (v == .bool) self.show_terminal_progress = v.bool;
        }
        if (root.get("quietStartup")) |v| switch (v) {
            .bool => |b| self.quiet_startup = if (b) .full else .off,
            .string => |sv| self.quiet_startup = if (std.mem.eql(u8, sv, "header")) .header else .off,
            else => {},
        };
        if (strIn(root, "doubleEscapeAction")) |a| {
            if (std.mem.eql(u8, a, "tree")) self.double_escape = .tree;
            if (std.mem.eql(u8, a, "fork")) self.double_escape = .fork;
            if (std.mem.eql(u8, a, "none")) self.double_escape = .none;
        }
        if (strIn(root, "treeFilterMode")) |m| {
            if (std.mem.eql(u8, m, "default")) self.tree_filter = .default;
            if (std.mem.eql(u8, m, "no-tools")) self.tree_filter = .no_tools;
            if (std.mem.eql(u8, m, "user-only")) self.tree_filter = .user_only;
            if (std.mem.eql(u8, m, "labeled-only")) self.tree_filter = .labeled_only;
            if (std.mem.eql(u8, m, "all")) self.tree_filter = .all;
        }
        if (numIn(root, "httpIdleTimeoutMs")) |n| self.http_idle_timeout_ms = @intCast(@min(n, 3_600_000));
        if (root.get("fullscreenCopyOnSelect")) |v| {
            if (v == .bool) self.fullscreen_copy_on_select = v.bool;
        }
        if (strIn(root, "fullscreenExitOutput")) |m| {
            if (std.mem.eql(u8, m, "resume-hint")) self.fullscreen_exit_output = .resume_hint;
            if (std.mem.eql(u8, m, "transcript")) self.fullscreen_exit_output = .transcript;
        }
        if (strIn(root, "transport")) |m| {
            if (std.mem.eql(u8, m, "sse")) self.transport = .sse;
            if (std.mem.eql(u8, m, "websocket")) self.transport = .websocket;
            if (std.mem.eql(u8, m, "websocket-cached")) self.transport = .websocket_cached;
            if (std.mem.eql(u8, m, "auto")) self.transport = .auto;
        }
        if (strIn(root, "cacheWarming")) |m| {
            if (std.mem.eql(u8, m, "off")) self.cache_warming = .off;
            if (std.mem.eql(u8, m, "streaming")) self.cache_warming = .streaming;
            if (std.mem.eql(u8, m, "idle")) self.cache_warming = .idle;
        }
        if (root.get("markdown")) |mv| {
            if (mv == .object) {
                if (strIn(mv.object, "mermaid")) |m| {
                    if (std.mem.eql(u8, m, "off")) self.mermaid = .off;
                    if (std.mem.eql(u8, m, "final")) self.mermaid = .final;
                    if (std.mem.eql(u8, m, "streaming")) self.mermaid = .streaming;
                }
            }
        }
        if (root.get("collapseChangelog")) |v| {
            if (v == .bool) self.collapse_changelog = v.bool;
        }
        if (root.get("images")) |iv| {
            if (iv == .object) {
                if (iv.object.get("autoResize")) |v| {
                    if (v == .bool) self.auto_resize_images = v.bool;
                }
                if (iv.object.get("blockImages")) |v| {
                    if (v == .bool) self.block_images = v.bool;
                }
            }
        }
        if (root.get("showHardwareCursor")) |v| {
            if (v == .bool) self.show_hardware_cursor = v.bool;
        }
        if (root.get("warnings")) |wv| {
            if (wv == .object) {
                if (wv.object.get("anthropicExtraUsage")) |v| {
                    if (v == .bool) self.warn_anthropic_extra_usage = v.bool;
                }
            }
        }
        if (root.get("notices")) |nv| {
            if (nv == .object) {
                if (nv.object.get("cacheMisses")) |v| {
                    if (v == .bool) self.notice_cache_misses = v.bool;
                }
                if (nv.object.get("cacheWarming")) |v| {
                    if (v == .bool) self.notice_cache_warming = v.bool;
                }
                if (nv.object.get("compactionCosts")) |v| {
                    if (v == .bool) self.notice_compaction_costs = v.bool;
                }
                if (nv.object.get("reasoningDrops")) |v| {
                    if (v == .bool) self.notice_reasoning_drops = v.bool;
                }
            }
        }
        // defaultTools: ["read", "+bash", ...] (may contain +name/-name modifiers)
        if (root.get("defaultTools")) |tv| {
            const arr = switch (tv) {
                .array => |a| a,
                // Explicit null (or a non-array) means "unset": a reload must
                // not keep a previously configured list when the file no
                // longer has one.
                else => {
                    if (self.default_tools) |old| freeDefaultTools(alloc, old);
                    self.default_tools = null;
                    return;
                },
            };
            if (self.default_tools) |old| freeDefaultTools(alloc, old);
            const names = alloc.alloc([]const u8, arr.items.len) catch return;
            var filled: usize = 0;
            var ok = true;
            for (arr.items, 0..) |item, idx| {
                const str = switch (item) {
                    .string => |str| str,
                    else => {
                        ok = false;
                        break;
                    },
                };
                names[idx] = alloc.dupe(u8, str) catch {
                    ok = false;
                    break;
                };
                filled = idx + 1;
            }
            if (ok) {
                self.default_tools = names;
            } else {
                for (0..filled) |idx| alloc.free(names[idx]);
                alloc.free(names);
            }
        }
        // compaction: { enabled, reserveTokens, keepRecentTokens }
        if (root.get("compaction")) |cv| {
            const obj = switch (cv) {
                .object => |o| o,
                else => return,
            };
            if (numIn(obj, "reserveTokens")) |n| self.compaction.reserve_tokens = @intCast(n);
            if (numIn(obj, "keepRecentTokens")) |n| self.compaction.keep_recent_tokens = @intCast(n);
            self.compaction.enabled = boolIn(obj, "enabled", self.compaction.enabled);
        }
        // retry: { enabled, maxRetries, baseDelayMs, maxAgentDelayMs,
        //          provider: { maxRetries, maxRetryDelayMs } }
        if (root.get("retry")) |rv| {
            if (rv == .object) {
                const robj = rv.object;
                self.retry.enabled = boolIn(robj, "enabled", self.retry.enabled);
                if (numIn(robj, "maxRetries")) |n| self.retry.max_retries = @intCast(@min(n, 20));
                if (numIn(robj, "baseDelayMs")) |n| self.retry.base_delay_ms = @intCast(@min(n, 600_000));
                if (numIn(robj, "maxAgentDelayMs")) |n| self.retry.max_agent_delay_ms = @intCast(@min(n, 3_600_000));
                if (robj.get("provider")) |pv| {
                    if (pv == .object) {
                        if (numIn(pv.object, "maxRetries")) |n| self.retry.provider_max_retries = @intCast(@min(n, 20));
                        if (numIn(pv.object, "maxRetryDelayMs")) |n| self.retry.provider_max_retry_delay_ms = @intCast(@min(n, 3_600_000));
                    }
                }
                // Legacy (pi: deprecated) retry.maxDelayMs → provider.maxRetryDelayMs.
                if (numIn(robj, "maxDelayMs")) |n| self.retry.provider_max_retry_delay_ms = @intCast(@min(n, 3_600_000));
            }
        }
        // defaultThinkingLevel: "off".."max" (pi defaultThinkingLevel).
        if (strIn(root, "defaultThinkingLevel")) |dl| {
            self.default_thinking_level = ThinkingLevel.fromStr(dl);
        }
        // theme (pi settings "theme"): active theme name.
        if (strIn(root, "theme")) |tn| {
            if (self.theme_name) |old| alloc.free(old);
            self.theme_name = alloc.dupe(u8, tn) catch null;
        }
        // showImages (pi terminal.showImages, default true).
        if (root.get("showImages")) |v| {
            if (v == .bool) self.show_images = v.bool;
        }
        // imageWidthCells (pi terminal.imageWidthCells, default 60).
        if (numIn(root, "imageWidthCells")) |n| {
            if (n >= 1) self.image_width_cells = @intCast(n);
        }
        // enabledModels: ["provider/id", "provider/*"] patterns.
        if (root.get("enabledModels")) |ev| {
            switch (ev) {
                .array => |arr| {
                    var pats = std.array_list.Managed([]const u8).init(alloc);
                    for (arr.items) |item| {
                        switch (item) {
                            .string => |str| pats.append(alloc.dupe(u8, str) catch continue) catch {},
                            else => {},
                        }
                    }
                    if (self.enabled_models) |old_pats| {
                        for (old_pats) |op| alloc.free(op);
                        alloc.free(old_pats);
                    }
                    self.enabled_models = pats.toOwnedSlice() catch null;
                },
                .null => {
                    if (self.enabled_models) |old_pats| {
                        for (old_pats) |op| alloc.free(op);
                        alloc.free(old_pats);
                    }
                    self.enabled_models = null;
                },
                else => {},
            }
        }
        // permission (native engine): project rules APPEND to the global
        // ones — last-match-wins means the project file shadows the global.
        permissions.parseSettings(alloc, root, &self.permission);
        if (strIn(root, "permissionMode")) |pm| {
            if (PermissionMode.fromStr(pm)) |m| self.permission_mode = m;
        }
        if (root.get("webSearch")) |wv| {
            if (wv == .object) {
                const wo = wv.object;
                if (wo.get("enabled")) |ev| {
                    if (ev == .bool) self.web_search_enabled = ev.bool;
                }
                if (strIn(wo, "provider")) |pv| {
                    if (WebSearchProvider.fromStr(pv)) |p| self.web_search_provider = p;
                }
                if (strIn(wo, "apiKey")) |kv| {
                    if (self.web_search_api_key) |old| alloc.free(old);
                    self.web_search_api_key = alloc.dupe(u8, kv) catch null;
                }
                self.syncWebSettings();
            }
        }
        if (root.get("contextFiles")) |v| {
            if (v == .bool) self.context_files_enabled = v.bool;
        }
        // memory: { enabled (default true), scope: "global"|"project" }.
        // Project settings override the global ones (applySettingsValue is
        // called twice), so a project can force-disable a globally enabled
        // memory and vice versa — last writer wins, like every other key.
        if (root.get("mcp")) |mv| {
            if (mv == .object) {
                const mo = mv.object;
                if (mo.get("useGlobal")) |gv| {
                    if (gv == .bool) self.mcp_use_global = gv.bool;
                }
            }
        }
        if (root.get("memory")) |mv| {
            if (mv == .object) {
                const mo = mv.object;
                if (mo.get("enabled")) |ev| {
                    if (ev == .bool) self.memory_enabled = ev.bool;
                }
                if (mo.get("useGlobal")) |gv| {
                    if (gv == .bool) self.memory_use_global = gv.bool;
                }
                if (mo.get("useProject")) |pv| {
                    if (pv == .bool) self.memory_use_project = pv.bool;
                }
                if (mo.get("allowSecret")) |av| {
                    if (av == .bool) self.memory_allow_secret = av.bool;
                }
                // Legacy "scope" (single-value) maps onto the pair.
                if (strIn(mo, "scope")) |sv| {
                    if (std.mem.eql(u8, sv, "project")) {
                        self.memory_use_global = false;
                        self.memory_use_project = true;
                    } else if (std.mem.eql(u8, sv, "global")) {
                        self.memory_use_global = true;
                        self.memory_use_project = false;
                    }
                }
                self.memory_scope_all = self.memory_use_project;
            }
        }
        // env: { KEY: value } for commandTools spawns (values support
        // literal / "$ENV" / "!command" like apiKey). Merged across global
        // + project settings; project keys override same-name globals.
        if (root.get("env")) |ev| {
            if (ev == .object) {
                var merged = std.array_list.Managed(command_tools.EnvVar).init(alloc);
                // carry existing entries over, then apply overrides
                for (self.command_env) |e| merged.append(e) catch {};
                for (ev.object.keys()) |k| {
                    const raw = switch (ev.object.get(k).?) {
                        .string => |sv| sv,
                        else => continue,
                    };
                    var replaced = false;
                    for (merged.items) |*m| {
                        if (std.mem.eql(u8, m.key, k)) {
                            alloc.free(m.raw);
                            m.raw = alloc.dupe(u8, raw) catch continue;
                            replaced = true;
                            break;
                        }
                    }
                    if (!replaced) {
                        merged.append(.{ .key = alloc.dupe(u8, k) catch continue, .raw = alloc.dupe(u8, raw) catch continue }) catch {};
                    }
                }
                if (self.command_env.len > 0) alloc.free(self.command_env);
                self.command_env = merged.toOwnedSlice() catch &.{};
            }
        }
        // commandTools (Phase I1): merged — project entries append to the
        // global ones (names later in the list shadow earlier duplicates).
        if (root.get("commandTools")) |_| {
            const extra = command_tools.parseSettings(alloc, root);
            // NOTE: entries are MOVED into the merged list below — do NOT
            // freeAll(extra) here (the strings now belong to cfg).
            var merged = std.array_list.Managed(command_tools.CommandTool).init(alloc);
            merged.appendSlice(self.command_tools) catch return;
            for (extra) |e| {
                // skip same-name duplicates (later wins — free the old entry)
                var replaced = false;
                for (merged.items) |*m| {
                    if (std.mem.eql(u8, m.name, e.name)) {
                        alloc.free(m.command);
                        alloc.free(m.description);
                        alloc.free(m.schema_json);
                        m.* = e;
                        replaced = true;
                        break;
                    }
                }
                if (!replaced) merged.append(e) catch {};
            }
            // entries moved into `merged`; drop the extra shell list
            if (extra.len > 0) alloc.free(extra);
            if (self.command_tools.len > 0) alloc.free(self.command_tools);
            self.command_tools = merged.toOwnedSlice() catch &.{};
        }
    }

    /// Write ONLY the project-scoped keys into <cwd>/.ycode/settings.json
    /// (the /project-settings menu's write-back). Unknown keys in the file
    /// are preserved. Caller gates on project trust.
    pub fn persistProjectSettings(
        self: *const Config,
        alloc: std.mem.Allocator,
        io: std.Io,
        cwd: []const u8,
        memory_enabled: bool,
        memory_use_global: bool,
        memory_use_project: bool,
        mcp_use_global: bool,
        context_files: bool,
        permission_mode: PermissionMode,
    ) !void {
        _ = self;
        const path = try std.fmt.allocPrint(alloc, "{s}/.ycode/settings.json", .{cwd});
        defer alloc.free(path);
        const buf: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch null;
        defer if (buf) |b| alloc.free(b);

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var root: std.json.Value = if (buf) |b| blk: {
            const parsed = std.json.parseFromSlice(std.json.Value, arena, b, .{}) catch break :blk .{ .object = std.json.ObjectMap.empty };
            break :blk parsed.value;
        } else .{ .object = std.json.ObjectMap.empty };

        // memory object: only the keys whose value differs from "inherit"
        // are written (absent key = inherit the global file's value), so a
        // project file that wants pure inheritance stays tiny.
        var mem_obj = std.json.ObjectMap.empty;
        if (root.object.get("memory")) |old_m| {
            if (old_m == .object) {
                var it = old_m.object.iterator();
                while (it.next()) |e| {
                    const keep = [_][]const u8{ "enabled", "useGlobal", "useProject", "scope" };
                    var known = false;
                    for (keep) |k| {
                        if (std.mem.eql(u8, e.key_ptr.*, k)) {
                            known = true;
                            break;
                        }
                    }
                    if (!known) try mem_obj.put(arena, e.key_ptr.*, e.value_ptr.*);
                }
            }
        }
        try mem_obj.put(arena, "enabled", .{ .bool = memory_enabled });
        try mem_obj.put(arena, "useGlobal", .{ .bool = memory_use_global });
        try mem_obj.put(arena, "useProject", .{ .bool = memory_use_project });
        try root.object.put(arena, "memory", .{ .object = mem_obj });

        if (!mcp_use_global) try root.object.put(arena, "mcp", .{ .object = blk: {
            var m = std.json.ObjectMap.empty;
            try m.put(arena, "useGlobal", .{ .bool = false });
            break :blk m;
        } }) else _ = root.object.orderedRemove("mcp");

        if (!context_files) try root.object.put(arena, "contextFiles", .{ .bool = false }) else _ = root.object.orderedRemove("contextFiles");

        try root.object.put(arena, "permissionMode", .{ .string = switch (permission_mode) {
            .off => "off",
            .strict => "strict",
            .custom => "custom",
        } });

        const dir_path = try std.fmt.allocPrint(alloc, "{s}/.ycode", .{cwd});
        defer alloc.free(dir_path);
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch {};

        const json_text = try std.json.Stringify.valueAlloc(arena, root, .{});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json_text });
    }

    /// Load `<cwd>/.ycode/settings.json` (project scope) on top of the global
    /// settings. Project-trust gated: the caller only invokes this when the
    /// project is trusted (pi settings-manager project scope).
    pub fn loadProjectSettings(self: *Config, alloc: std.mem.Allocator, io: std.Io, cwd: []const u8) !void {
        var buf: [1 << 20]u8 = undefined;
        const joined = std.fmt.allocPrint(alloc, "{s}/.ycode/settings.json", .{cwd}) catch return error.OutOfMemory;
        defer alloc.free(joined);
        const data = std.Io.Dir.cwd().readFile(io, joined, &buf) catch return error.NotFound;
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return error.InvalidJson;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => return error.InvalidJson,
        };
        self.applySettingsValue(alloc, root);
        // modelThinkingLevels need the model list (already loaded by now);
        // the project file is <cwd>/.ycode/settings.json.
        if (std.fmt.allocPrint(alloc, "{s}/.ycode", .{cwd})) |yc_dir| {
            defer alloc.free(yc_dir);
            applyModelThinkingOverrides(self, alloc, io, yc_dir);
        } else |_| {}
    }

    /// /reload: re-read settings.json (global, then the project overlay for
    /// trusted projects) into this Config, so runtime edits to commandTools,
    /// "env" and permission rules show up without a restart. RE-RUNS the
    /// append-merge for the three cumulative stores, so each must be reset
    /// to its startup state first or entries would double:
    ///   - permission rules (project appends to global),
    ///   - commandTools (project appends; same-name entries replace),
    ///   - "env" (project keys override same-name globals).
    /// Scalar keys are idempotent (free + re-set). The caller must
    /// re-register commandTools in the registry BEFORE freeing the old
    /// defs (the registry's Tool rows borrow these strings), then call
    /// command_tools.setEnv again (the resolved env map snapshots the old
    /// values until it does).
    pub fn reloadSettings(
        self: *Config,
        alloc: std.mem.Allocator,
        io: std.Io,
        cwd: []const u8,
        project_trusted: bool,
    ) !void {
        var buf: [1 << 20]u8 = undefined;

        // Reset the stores that a MISSING key must also clear. A reload
        // re-reads the file and applies what is there; a key that was
        // removed (the settings page writes null = "back to default") would
        // otherwise never be visited and the old value would survive.
        if (self.default_tools) |old_dt| freeDefaultTools(alloc, old_dt);
        self.default_tools = null;
        // Reset the three append-merged stores.
        self.permission.deinit(alloc);
        self.permission = permissions.Config.init(alloc);
        command_tools.freeAll(alloc, self.command_tools);
        self.command_tools = &.{};
        for (self.command_env) |e| {
            alloc.free(e.key);
            alloc.free(e.raw);
        }
        if (self.command_env.len > 0) alloc.free(self.command_env);
        self.command_env = &.{};

        // Same order as load(): global settings.json, then the project
        // overlay (which applies on top of the fresh globals).
        if (readAgentFile(alloc, io, self.base_dir, "settings.json", &buf)) |data| blk: {
            const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch break :blk;
            defer parsed.deinit();
            const root = switch (parsed.value) {
                .object => |o| o,
                else => break :blk,
            };
            self.applySettingsValue(alloc, root);
        }
        if (project_trusted) {
            // Missing file is fine (loadProjectSettings maps it to NotFound).
            self.loadProjectSettings(alloc, io, cwd) catch {};
        }
    }

    pub fn persistSettings(self: *Config, alloc: std.mem.Allocator, io: std.Io) !void {
        const path = try std.fmt.allocPrint(alloc, "{s}/settings.json", .{self.base_dir});
        defer alloc.free(path);
        const buf: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch null;
        defer if (buf) |b| alloc.free(b);

        // ONE arena owns parse + mutation + stringify (the setEntryField
        // lesson: an arena-owned ObjectMap must never be grown with another
        // allocator — gpa put on parsed keys/values panicked with
        // "free after resize" as soon as a real settings.json grew the map).
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var root: std.json.Value = if (buf) |b| blk: {
            const parsed = std.json.parseFromSlice(std.json.Value, arena, b, .{}) catch break :blk .{ .object = std.json.ObjectMap.empty };
            // NOT deinit'd: the outer arena frees everything at once.
            break :blk parsed.value;
        } else .{ .object = std.json.ObjectMap.empty };

        var comp = std.json.ObjectMap.empty;
        try comp.put(arena, "enabled", .{ .bool = self.compaction.enabled });
        try comp.put(arena, "reserveTokens", .{ .integer = @intCast(self.compaction.reserve_tokens) });
        try comp.put(arena, "keepRecentTokens", .{ .integer = @intCast(self.compaction.keep_recent_tokens) });
        // Preserve unknown compaction sub-fields.
        if (root.object.get("compaction")) |old_c| {
            if (old_c == .object) {
                var it = old_c.object.iterator();
                while (it.next()) |e| {
                    const keep = [_][]const u8{ "enabled", "reserveTokens", "keepRecentTokens" };
                    var known = false;
                    for (keep) |k| {
                        if (std.mem.eql(u8, e.key_ptr.*, k)) {
                            known = true;
                            break;
                        }
                    }
                    if (!known) try comp.put(arena, e.key_ptr.*, e.value_ptr.*);
                }
            }
        }
        try root.object.put(arena, "compaction", .{ .object = comp });
        // memory.allowSecret (the /settings "Memory credentials" row): merge
        // into the existing memory object so enabled/useGlobal/useProject
        // (written by the Web settings page or /project-settings) survive.
        // Absent = default false, so nothing is written when it's off and
        // no memory object exists yet.
        if (self.memory_allow_secret or (root.object.get("memory") != null)) {
            var mem = std.json.ObjectMap.empty;
            if (root.object.get("memory")) |om| {
                if (om == .object) {
                    var mit = om.object.iterator();
                    while (mit.next()) |e| {
                        mem.put(arena, e.key_ptr.*, e.value_ptr.*) catch {};
                    }
                }
            }
            try mem.put(arena, "allowSecret", .{ .bool = self.memory_allow_secret });
            try root.object.put(arena, "memory", .{ .object = mem });
        }
        if (self.default_provider) |dp| try root.object.put(arena, "defaultProvider", .{ .string = dp });
        if (self.default_model) |dm| try root.object.put(arena, "defaultModel", .{ .string = dm });
        if (self.default_thinking_level) |dtl| try root.object.put(arena, "defaultThinkingLevel", .{ .string = dtl.name() });
        if (self.theme_name) |tn| try root.object.put(arena, "theme", .{ .string = tn });
        try root.object.put(arena, "showImages", .{ .bool = self.show_images });
        try root.object.put(arena, "imageWidthCells", .{ .integer = @intCast(self.image_width_cells) });
        if (self.enabled_models) |pats| {
            var arr = std.json.Array.init(arena);
            for (pats) |pat| arr.append(.{ .string = pat }) catch {};
            try root.object.put(arena, "enabledModels", .{ .array = arr });
        }
        try root.object.put(arena, "tuiMode", .{ .string = switch (self.tui_mode) {
            .auto => "auto",
            .regular => "regular",
            .fullscreen => "fullscreen",
        } });
        // Every settings-menu value (pi writes each on change too). Only
        // keys that differ from the pi defaults are written, so a fresh
        // settings.json stays as small as pi's.
        if (self.steering_mode_all) try root.object.put(arena, "steeringMode", .{ .string = "all" });
        if (self.follow_up_mode_all) try root.object.put(arena, "followUpMode", .{ .string = "all" });
        if (self.fullscreen_scrollbar != .auto) try root.object.put(arena, "fullscreenScrollbar", .{ .string = switch (self.fullscreen_scrollbar) {
            .auto => "auto",
            .always => "always",
            .hidden => "hidden",
        } });
        if (self.fullscreen_wheel_lines) |wl| try root.object.put(arena, "fullscreenWheelScrollLines", .{ .integer = @intCast(wl) });
        if (self.default_project_trust != .ask) try root.object.put(arena, "defaultProjectTrust", .{ .string = switch (self.default_project_trust) {
            .ask => "ask",
            .always => "always",
            .never => "never",
        } });
        if (self.hide_thinking) try root.object.put(arena, "hideThinkingBlock", .{ .bool = true });
        if (self.tool_outputs_expanded) try root.object.put(arena, "toolOutputsExpanded", .{ .bool = true });
        if (!self.skill_commands) try root.object.put(arena, "enableSkillCommands", .{ .bool = false });
        if (self.editor_padding_x != 0) try root.object.put(arena, "editorPaddingX", .{ .integer = self.editor_padding_x });
        if (self.output_pad != 1) try root.object.put(arena, "outputPad", .{ .integer = self.output_pad });
        if (self.autocomplete_max_visible != 5) try root.object.put(arena, "autocompleteMaxVisible", .{ .integer = self.autocomplete_max_visible });
        if (self.clear_on_shrink) try root.object.put(arena, "clearOnShrink", .{ .bool = true });
        if (self.show_terminal_progress) try root.object.put(arena, "showTerminalProgress", .{ .bool = true });
        switch (self.quiet_startup) {
            .off => {},
            .header => try root.object.put(arena, "quietStartup", .{ .string = "header" }),
            .full => try root.object.put(arena, "quietStartup", .{ .bool = true }),
        }
        if (self.double_escape != .tree) try root.object.put(arena, "doubleEscapeAction", .{ .string = switch (self.double_escape) {
            .tree => "tree",
            .fork => "fork",
            .none => "none",
        } });
        if (self.tree_filter != .default) try root.object.put(arena, "treeFilterMode", .{ .string = switch (self.tree_filter) {
            .default => "default",
            .no_tools => "no-tools",
            .user_only => "user-only",
            .labeled_only => "labeled-only",
            .all => "all",
        } });
        if (self.http_idle_timeout_ms != 300_000) try root.object.put(arena, "httpIdleTimeoutMs", .{ .integer = self.http_idle_timeout_ms });
        // retry: only the sub-keys that differ from pi's defaults (nested
        // object merged over whatever is already in the file).
        {
            const d = RetrySettings{};
            var ro = std.json.ObjectMap.empty;
            if (root.object.get("retry")) |old_r| {
                if (old_r == .object) {
                    var it = old_r.object.iterator();
                    while (it.next()) |e| try ro.put(arena, e.key_ptr.*, e.value_ptr.*);
                }
            }
            if (self.retry.enabled != d.enabled) try ro.put(arena, "enabled", .{ .bool = self.retry.enabled });
            if (self.retry.max_retries != d.max_retries) try ro.put(arena, "maxRetries", .{ .integer = @intCast(self.retry.max_retries) });
            if (self.retry.base_delay_ms != d.base_delay_ms) try ro.put(arena, "baseDelayMs", .{ .integer = @intCast(self.retry.base_delay_ms) });
            if (self.retry.max_agent_delay_ms != d.max_agent_delay_ms) try ro.put(arena, "maxAgentDelayMs", .{ .integer = @intCast(self.retry.max_agent_delay_ms) });
            var po = std.json.ObjectMap.empty;
            if (ro.get("provider")) |old_p| {
                if (old_p == .object) {
                    var it = old_p.object.iterator();
                    while (it.next()) |e| try po.put(arena, e.key_ptr.*, e.value_ptr.*);
                }
            }
            if (self.retry.provider_max_retries != d.provider_max_retries) try po.put(arena, "maxRetries", .{ .integer = @intCast(self.retry.provider_max_retries) });
            if (self.retry.provider_max_retry_delay_ms != d.provider_max_retry_delay_ms) try po.put(arena, "maxRetryDelayMs", .{ .integer = @intCast(self.retry.provider_max_retry_delay_ms) });
            if (po.count() > 0) try ro.put(arena, "provider", .{ .object = po });
            if (ro.count() > 0) try root.object.put(arena, "retry", .{ .object = ro });
        }
        // permissionMode (only when not the default).
        if (self.permission_mode != .off) try root.object.put(arena, "permissionMode", .{ .string = self.permission_mode.name() });
        // webSearch: enabled/provider differ from defaults, or a key is set
        // (merged over the existing object, unknown sub-fields preserved).
        {
            var wo = std.json.ObjectMap.empty;
            if (root.object.get("webSearch")) |old_w| {
                if (old_w == .object) {
                    var it = old_w.object.iterator();
                    while (it.next()) |e| try wo.put(arena, e.key_ptr.*, e.value_ptr.*);
                }
            }
            if (!self.web_search_enabled) try wo.put(arena, "enabled", .{ .bool = false });
            if (self.web_search_provider != .auto) try wo.put(arena, "provider", .{ .string = self.web_search_provider.name() });
            if (self.web_search_api_key) |k| {
                if (k.len > 0) try wo.put(arena, "apiKey", .{ .string = k });
            }
            if (wo.count() > 0) try root.object.put(arena, "webSearch", .{ .object = wo });
        }
        if (!self.fullscreen_copy_on_select) try root.object.put(arena, "fullscreenCopyOnSelect", .{ .bool = false });
        if (self.fullscreen_exit_output == .resume_hint) try root.object.put(arena, "fullscreenExitOutput", .{ .string = "resume-hint" });
        if (self.transport != .auto) try root.object.put(arena, "transport", .{ .string = switch (self.transport) {
            .sse => "sse",
            .websocket => "websocket",
            .websocket_cached => "websocket-cached",
            .auto => "auto",
        } });
        if (self.cache_warming != .idle) try root.object.put(arena, "cacheWarming", .{ .string = switch (self.cache_warming) {
            .off => "off",
            .streaming => "streaming",
            .idle => "idle",
        } });
        if (self.mermaid != .streaming) {
            var md = std.json.ObjectMap.empty;
            try md.put(arena, "mermaid", .{ .string = switch (self.mermaid) {
                .off => "off",
                .final => "final",
                .streaming => "streaming",
            } });
            // Preserve other markdown.* keys (codeBlockIndent...).
            if (root.object.get("markdown")) |old_md| {
                if (old_md == .object) {
                    var it = old_md.object.iterator();
                    while (it.next()) |e| {
                        if (!std.mem.eql(u8, e.key_ptr.*, "mermaid")) try md.put(arena, e.key_ptr.*, e.value_ptr.*);
                    }
                }
            }
            try root.object.put(arena, "markdown", .{ .object = md });
        }
        if (self.collapse_changelog) try root.object.put(arena, "collapseChangelog", .{ .bool = true });
        if (!self.auto_resize_images or self.block_images) {
            var imgs = std.json.ObjectMap.empty;
            if (!self.auto_resize_images) try imgs.put(arena, "autoResize", .{ .bool = false });
            if (self.block_images) try imgs.put(arena, "blockImages", .{ .bool = true });
            try root.object.put(arena, "images", .{ .object = imgs });
        }
        if (self.show_hardware_cursor) try root.object.put(arena, "showHardwareCursor", .{ .bool = true });
        if (!self.warn_anthropic_extra_usage) {
            var w = std.json.ObjectMap.empty;
            try w.put(arena, "anthropicExtraUsage", .{ .bool = false });
            try root.object.put(arena, "warnings", .{ .object = w });
        }
        if (self.notice_cache_misses or self.notice_cache_warming or self.notice_compaction_costs or self.notice_reasoning_drops) {
            var n = std.json.ObjectMap.empty;
            if (self.notice_cache_misses) try n.put(arena, "cacheMisses", .{ .bool = true });
            if (self.notice_cache_warming) try n.put(arena, "cacheWarming", .{ .bool = true });
            if (self.notice_compaction_costs) try n.put(arena, "compactionCosts", .{ .bool = true });
            if (self.notice_reasoning_drops) try n.put(arena, "reasoningDrops", .{ .bool = true });
            try root.object.put(arena, "notices", .{ .object = n });
        }

        const json_text = try std.json.Stringify.valueAlloc(arena, root, .{});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json_text });
    }
    /// Re-run the model-list construction (models.json custom providers +
    /// built-in catalog + default-model synthesis) against the LIVE config.
    /// Used by the web settings page after editing models.json: it frees the
    /// current model list and rebuilds it from disk, so a newly added
    /// provider/model is selectable immediately (pi modelRuntime.refresh
    /// does the same after /login). Returns the number of models loaded.
    pub fn reloadModels(
        self: *Config,
        alloc: std.mem.Allocator,
        io: std.Io,
    ) !usize {
        const environ = self.environ;
        // Drop the current list (startup + any runtime additions).
        for (self.models.items) |*m| freeModel(alloc, m);
        self.models.deinit();
        self.models = .init(alloc);
        const cfg: *Config = self;
        var buf: [1 << 20]u8 = undefined;
        const auth = loadAuthList(alloc, io, self.base_dir) catch &.{};
        defer {
            for (auth) |a| {
                alloc.free(a.provider);
                alloc.free(a.key);
                if (a.env) |e| alloc.free(e);
            }
            if (auth.len > 0) alloc.free(auth);
        }
        // Catalog handle for env-var fallbacks in models.json providers.
        var cat_for_env_holder: ?Catalog = parseCatalog(alloc);
        defer if (cat_for_env_holder) |*c| c.parsed.deinit();
        const cat_for_env: *const Catalog = &(cat_for_env_holder.?);

        // 4. models.json — custom providers
        var provider_infos = std.array_list.Managed(ProviderInfo).init(alloc);
        defer {
            for (provider_infos.items) |pi| {
                alloc.free(pi.id);
                alloc.free(pi.base_url);
                alloc.free(pi.api_key);
            }
            provider_infos.deinit();
        }

        if (readAgentFile(alloc, io, cfg.base_dir, "models.json", &buf)) |data| blk: {
            const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch {
                std.debug.print("warning: invalid JSON in {s}/models.json\n", .{cfg.base_dir});
                break :blk;
            };
            defer parsed.deinit();
            const root = switch (parsed.value) {
                .object => |o| o,
                else => break :blk,
            };
            const providers = switch (root.get("providers") orelse break :blk) {
                .object => |o| o,
                else => break :blk,
            };

            var it = providers.iterator();
            while (it.next()) |e| {
                const pid = e.key_ptr.*;
                const p = switch (e.value_ptr.*) {
                    .object => |o| o,
                    else => continue,
                };

                const p_base = strIn(p, "baseUrl") orelse "";
                const p_auth_header = boolIn(p, "authHeader", false);

                // Resolve provider API key: apiKey → auth.json → built-in env
                var key: []u8 = "";
                if (strIn(p, "apiKey")) |raw| {
                    key = resolveValue(alloc, io, raw, environ) catch "";
                }
                if (key.len == 0) {
                    for (auth) |a| {
                        if (std.mem.eql(u8, a.provider, pid)) {
                            key = try alloc.dupe(u8, a.key);
                            break;
                        }
                    }
                }
                if (key.len == 0) {
                    if (cat_for_env.envVar(pid)) |env_name| {
                        if (platform.envGet(environ, env_name)) |v| {
                            key = try alloc.dupe(u8, std.mem.sliceTo(v, 0));
                        }
                    }
                }

                // Remember provider info for default-model synthesis
                provider_infos.append(.{
                    .id = try alloc.dupe(u8, pid),
                    .base_url = try alloc.dupe(u8, p_base),
                    .api_key = try alloc.dupe(u8, key),
                    .auth_header = p_auth_header,
                }) catch {};

                const models_v = p.get("models") orelse {
                    if (key.len > 0) alloc.free(key);
                    continue;
                };
                const arr = switch (models_v) {
                    .array => |a| a,
                    else => {
                        if (key.len > 0) alloc.free(key);
                        continue;
                    },
                };

                for (arr.items) |item| {
                    const mo = switch (item) {
                        .object => |o| o,
                        else => continue,
                    };
                    const mid = strIn(mo, "id") orelse continue;
                    const m_base = strIn(mo, "baseUrl") orelse p_base;
                    if (m_base.len == 0) continue; // no endpoint → unusable
                    // pi models.json `input: ["text","image"]` gates image
                    // content blocks. The field was never read here, so every
                    // custom model defaulted to supports_images=true — a
                    // text-only model (input:["text"]) then received image_url
                    // parts and GLM answered 400 1210 "messages.content.type
                    // 参数非法，取值范围 ['text']". Absent field = unknown →
                    // keep the permissive default (pi behavior).
                    const m_supports_images = blk_msi: {
                        const iv = mo.get("input") orelse break :blk_msi true;
                        switch (iv) {
                            .array => |inputs| {
                                for (inputs.items) |v| {
                                    switch (v) {
                                        .string => |s| if (std.mem.eql(u8, s, "image")) break :blk_msi true,
                                        else => {},
                                    }
                                }
                                break :blk_msi false;
                            },
                            else => break :blk_msi true,
                        }
                    };
                    try cfg.models.append(.{
                        .provider = try alloc.dupe(u8, pid),
                        .id = try alloc.dupe(u8, mid),
                        .name = try alloc.dupe(u8, strIn(mo, "name") orelse mid),
                        .base_url = try alloc.dupe(u8, m_base),
                        .api = blk_api: {
                            const a = strIn(mo, "api") orelse strIn(p, "api") orelse "openai-completions";
                            break :blk_api try alloc.dupe(u8, a);
                        },
                        .api_key = try alloc.dupe(u8, key),
                        .auth_header = strIn(mo, "authHeader") != null or p_auth_header,
                        .context_window = numIn(mo, "contextWindow") orelse 128000,
                        .max_tokens = numIn(mo, "maxTokens") orelse 16384,
                        .reasoning = boolIn(mo, "reasoning", false),
                        .thinking_level = ThinkingLevel.defaultFor(boolIn(mo, "reasoning", false), strIn(mo, "thinkingLevel")),
                        .thinking_format = blk_tf: {
                            // pi models.json nests this under compat.thinkingFormat.
                            const compat = if (mo.get("compat")) |c| blk_c: {
                                switch (c) {
                                    .object => |o| break :blk_c o,
                                    else => break :blk_c null,
                                }
                            } else null;
                            const tf = strIn(mo, "thinkingFormat") orelse (if (compat) |c| strIn(c, "thinkingFormat") else null) orelse break :blk_tf .default;
                            if (std.mem.eql(u8, tf, "zai")) break :blk_tf .zai;
                            if (std.mem.eql(u8, tf, "qwen")) break :blk_tf .qwen;
                            if (std.mem.eql(u8, tf, "qwen-chat-template")) break :blk_tf .qwen_chat_template;
                            break :blk_tf .default;
                        },
                        .supports_images = m_supports_images,
                        .supports_reasoning_effort = triBoolIn(mo, "supportsReasoningEffort"),
                        .thinking_level_map = blk_tm: {
                            var map = [6]?[]u8{ null, null, null, null, null, null };
                            if (mo.get("thinkingLevelMap")) |tm| {
                                if (tm == .object) {
                                    for (&map, 0..) |*slot, li| {
                                        const lv_name = @as(ThinkingLevel, @fromBackingInt(@intCast(li))).name();
                                        if (tm.object.get(lv_name)) |v| {
                                            if (v == .string) slot.* = alloc.dupe(u8, v.string) catch null;
                                        }
                                    }
                                }
                            }
                            break :blk_tm map;
                        },
                        .cost_input = costIn(mo, "input"),
                        .cost_output = costIn(mo, "output"),
                        .cost_cache_read = costIn(mo, "cacheRead"),
                        .cost_cache_write = costIn(mo, "cacheWrite"),
                    });
                }
                if (key.len > 0) alloc.free(key);
            }
        }

        // 5. Built-in catalog providers (auth.json / env credentials), not
        // overridden in models.json. The full generated catalog (~34 providers,
        // ~1300 models across the four wire protocols) is embedded. Reuses the
        // single parse from step 3 — parsing the ~300 KB catalog three times on
        // every startup was measurable (std.json is slow; ~3x the cost).
        if (cat_for_env.providers()) |cat_providers| {
            for (cat_providers.items) |item| {
                const po = switch (item) {
                    .object => |o| o,
                    else => continue,
                };
                const pid = Catalog.str(po, "id") orelse continue;

                var defined = false;
                for (provider_infos.items) |pi| {
                    if (std.mem.eql(u8, pi.id, pid)) {
                        defined = true;
                        break;
                    }
                }
                if (defined) continue;

                var key: []u8 = "";
                for (auth) |a| {
                    if (std.mem.eql(u8, a.provider, pid)) {
                        key = try alloc.dupe(u8, a.key);
                        break;
                    }
                }
                if (key.len == 0) {
                    if (Catalog.str(po, "env")) |env_name| {
                        if (platform.envGet(environ, env_name)) |v| {
                            key = try alloc.dupe(u8, std.mem.sliceTo(v, 0));
                        }
                    }
                }
                const is_default = cfg.default_provider != null and
                    std.mem.eql(u8, cfg.default_provider.?, pid);
                if (key.len == 0 and !is_default) {
                    if (key.len > 0) alloc.free(key);
                    continue;
                }

                const added = try appendCatalogModels(alloc, cfg, po, pid, key);
                if (added == 0 and is_default) {
                    if (cfg.default_model) |dm| {
                        try cfg.models.append(.{
                            .provider = try alloc.dupe(u8, pid),
                            .id = try alloc.dupe(u8, dm),
                            .name = try alloc.dupe(u8, dm),
                            .base_url = try alloc.dupe(u8, Catalog.str(po, "baseUrl") orelse ""),
                            .api = try alloc.dupe(u8, "openai-completions"),
                            .api_key = try alloc.dupe(u8, key),
                        });
                    }
                }
                if (key.len > 0) alloc.free(key);
            }
        }

        // 6. Synthesize settings default model if still missing
        if (cfg.default_provider != null and cfg.default_model != null) {
            const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cfg.default_provider.?, cfg.default_model.? });
            defer alloc.free(full);
            if (cfg.findModel(full) == null) {
                var base: []const u8 = "";
                var key: []const u8 = "";
                var auth_header = false;
                for (provider_infos.items) |pi| {
                    if (std.mem.eql(u8, pi.id, cfg.default_provider.?)) {
                        base = pi.base_url;
                        key = pi.api_key;
                        auth_header = pi.auth_header;
                        break;
                    }
                }
                if (base.len == 0) {
                    if (cat_for_env.baseUrl(cfg.default_provider.?)) |bb| {
                        base = bb;
                        if (cat_for_env.envVar(cfg.default_provider.?)) |env_name| {
                            if (platform.envGet(environ, env_name)) |v| {
                                key = std.mem.sliceTo(v, 0);
                            }
                        }
                    }
                }
                if (key.len == 0) {
                    for (auth) |a| {
                        if (std.mem.eql(u8, a.provider, cfg.default_provider.?)) {
                            key = a.key;
                            break;
                        }
                    }
                }
                if (base.len > 0) {
                    try cfg.models.append(.{
                        .provider = try alloc.dupe(u8, cfg.default_provider.?),
                        .id = try alloc.dupe(u8, cfg.default_model.?),
                        .name = try alloc.dupe(u8, cfg.default_model.?),
                        .base_url = try alloc.dupe(u8, base),
                        .api = try alloc.dupe(u8, "openai-completions"),
                        .api_key = try alloc.dupe(u8, key),
                        .auth_header = auth_header,
                    });
                }
            }
        }

        applyModelThinkingOverrides(self, alloc, io, self.base_dir);
        return self.models.items.len;
    }
};

/// Store (or update) an api_key credential in <agent-dir>/auth.json,
/// preserving unrelated fields (pi auth-storage semantics).
pub fn saveAuthEntry(alloc: std.mem.Allocator, io: std.Io, base_dir: []const u8, provider: []const u8, key: []const u8) !void {
    const path = try std.fmt.allocPrint(alloc, "{s}/auth.json", .{base_dir});
    defer alloc.free(path);
    var buf: [1 << 16]u8 = undefined;
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    try out.append('{');
    var wrote = false;
    // The existing entry keys alias the parsed arena, so the whole rebuild
    // must happen INSIDE the parse scope (a `defer parsed.deinit()` on the
    // inner if-block used to free the arena before the iterator ran — a
    // dangling ObjectMap on every save with a non-empty auth.json).
    if (std.Io.Dir.cwd().readFile(io, path, &buf)) |data| {
        if (std.json.parseFromSlice(std.json.Value, alloc, data, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                var it = parsed.value.object.iterator();
                while (it.next()) |e| {
                    if (std.mem.eql(u8, e.key_ptr.*, provider)) continue; // replaced below
                    if (wrote) try out.append(',');
                    wrote = true;
                    try appendJsonStringField(&out, e.key_ptr.*, e.value_ptr.*);
                }
            }
        } else |_| {}
    } else |_| {}
    if (wrote) try out.append(',');
    try out.append('"');
    try out.appendSlice(provider);
    try out.appendSlice("\":{\"type\":\"api_key\",\"key\":");
    try appendJsonString(&out, key);
    try out.append('}');
    try out.append('}');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

/// Remove a provider's credential from <agent-dir>/auth.json.
pub fn removeAuthEntry(alloc: std.mem.Allocator, io: std.Io, base_dir: []const u8, provider: []const u8) !void {
    const path = try std.fmt.allocPrint(alloc, "{s}/auth.json", .{base_dir});
    defer alloc.free(path);
    var buf: [1 << 16]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, path, &buf) catch return;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object;
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    try out.append('{');
    var wrote = false;
    var it = root.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, provider)) continue;
        if (wrote) try out.append(',');
        wrote = true;
        try appendJsonStringField(&out, e.key_ptr.*, e.value_ptr.*);
    }
    try out.append('}');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

/// All provider ids that have a stored credential in auth.json, sorted.
/// Owned slice; pi listCredentials (the /logout selector shows exactly
/// these — credentials saved by /login).
pub fn listAuthProviders(alloc: std.mem.Allocator, io: std.Io, base_dir: []const u8) ?[][]const u8 {
    const path = std.fmt.allocPrint(alloc, "{s}/auth.json", .{base_dir}) catch return null;
    defer alloc.free(path);
    var buf: [1 << 16]u8 = undefined;
    const data = std.Io.Dir.cwd().readFile(io, path, &buf) catch return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    var list = std.array_list.Managed([]const u8).init(alloc);
    var it = parsed.value.object.iterator();
    while (it.next()) |e| {
        const id = alloc.dupe(u8, e.key_ptr.*) catch continue;
        list.append(id) catch {
            alloc.free(id);
            continue;
        };
    }
    const items = list.toOwnedSlice() catch {
        for (list.items) |id| alloc.free(id);
        list.deinit();
        return null;
    };
    std.mem.sort([]const u8, items, {}, struct {
        fn f(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.f);
    return items;
}

/// The resolved llama.cpp credential (pi provider.js resolveServerUrl/resolve):
/// `server_url` from the stored `env.LLAMA_BASE_URL` (else the `LLAMA_BASE_URL`
/// env var, else null) and `api_key` from the stored key (else `LLAMA_API_KEY`,
/// else "local" when a server is configured). null when no server is
/// configured at all.
pub const LlamaAuth = struct {
    server_url: []const u8,
    api_key: []const u8,
};

/// Read the llama.cpp credential from auth.json + environment. The returned
/// strings alias `auth` (the caller's parsed entries) or are allocated by the
/// caller's `alloc` (for the env-var fallbacks). The caller frees `server_url`
/// and `api_key` with `alloc` when they are heap-allocated (the env-fallback
/// case); when they alias a stored entry they are NOT owned.
/// Returns null when no server URL is configured.
pub fn llamaAuth(alloc: std.mem.Allocator, io: std.Io, base_dir: []const u8, environ: std.process.Environ) !?LlamaAuth {
    const path = std.fmt.allocPrint(alloc, "{s}/auth.json", .{base_dir}) catch return null;
    defer alloc.free(path);
    var buf: [1 << 16]u8 = undefined;
    var server_url: ?[]const u8 = null;
    var api_key: ?[]const u8 = null;
    const data = std.Io.Dir.cwd().readFile(io, path, &buf) catch null;
    if (data) |d| blk: {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, d, .{}) catch break :blk;
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (parsed.value.object.get("llama.cpp")) |cred| {
                switch (cred) {
                    .object => |o| {
                        if (o.get("env")) |ev| switch (ev) {
                            .object => |envo| {
                                if (envo.get("LLAMA_BASE_URL")) |u| switch (u) {
                                    .string => |s| {
                                        server_url = alloc.dupe(u8, s) catch return null;
                                    },
                                    else => {},
                                };
                            },
                            else => {},
                        };
                        if (o.get("key")) |k| switch (k) {
                            .string => |s| {
                                if (s.len > 0) {
                                    api_key = alloc.dupe(u8, s) catch return null;
                                }
                            },
                            else => {},
                        };
                    },
                    else => {},
                }
            }
        }
    }
    // Env fallbacks (pi: credential ?? env.LLAMA_BASE_URL / LLAMA_API_KEY).
    if (server_url == null) {
        if (platform.envGet(environ, "LLAMA_BASE_URL")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) {
                server_url = alloc.dupe(u8, trimmed) catch return null;
            }
        }
    }
    if (server_url == null) return null;
    if (api_key == null) {
        if (platform.envGet(environ, "LLAMA_API_KEY")) |v| {
            api_key = alloc.dupe(u8, v) catch return null;
        } else {
            api_key = "local";
        }
    }
    return LlamaAuth{ .server_url = server_url.?, .api_key = api_key.? };
}

/// Store the llama.cpp credential in auth.json (pi provider.js login):
/// `{type:"api_key", key, env:{LLAMA_BASE_URL: server_url}}`. An empty key
/// stores no key (the router needs no auth by default).
pub fn saveLlamaAuth(alloc: std.mem.Allocator, io: std.Io, base_dir: []const u8, server_url: []const u8, api_key: []const u8) !void {
    const path = try std.fmt.allocPrint(alloc, "{s}/auth.json", .{base_dir});
    defer alloc.free(path);
    var buf: [1 << 16]u8 = undefined;
    var out = std.array_list.Managed(u8).init(alloc);
    defer out.deinit();
    try out.append('{');
    var wrote = false;
    if (std.Io.Dir.cwd().readFile(io, path, &buf)) |data| {
        if (std.json.parseFromSlice(std.json.Value, alloc, data, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                var it = parsed.value.object.iterator();
                while (it.next()) |e| {
                    if (std.mem.eql(u8, e.key_ptr.*, "llama.cpp")) continue;
                    if (wrote) try out.append(',');
                    wrote = true;
                    try appendJsonStringField(&out, e.key_ptr.*, e.value_ptr.*);
                }
            }
        } else |_| {}
    } else |_| {}
    if (wrote) try out.append(',');
    try out.appendSlice("\"llama.cpp\":{\"type\":\"api_key\"");
    if (api_key.len > 0) {
        try out.appendSlice(",\"key\":");
        try appendJsonString(&out, api_key);
    }
    try out.appendSlice(",\"env\":{\"LLAMA_BASE_URL\":");
    try appendJsonString(&out, server_url);
    try out.appendSlice("}}");
    try out.append('}');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

/// Copy a JSON value (from a parsed arena) into `out` as `"key":value`.
fn appendJsonStringField(out: *std.array_list.Managed(u8), key: []const u8, value: std.json.Value) !void {
    try out.append('"');
    try out.appendSlice(key);
    try out.appendSlice("\":");
    const rendered = std.json.Stringify.valueAlloc(out.allocator, value, .{}) catch "null";
    defer if (rendered.len > 0) out.allocator.free(@constCast(rendered));
    try out.appendSlice(rendered);
}

fn appendJsonString(out: *std.array_list.Managed(u8), s: []const u8) !void {
    try out.append('"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice("\\\""),
            '\\' => try out.appendSlice("\\\\"),
            '\n' => try out.appendSlice("\\n"),
            '\r' => try out.appendSlice("\\r"),
            '\t' => try out.appendSlice("\\t"),
            else => {
                if (c < 0x20) {
                    var buf: [8]u8 = undefined;
                    const w = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable;
                    try out.appendSlice(w);
                } else {
                    try out.append(c);
                }
            },
        }
    }
    try out.append('"');
}

// ── Built-in provider catalog (generated from pi-ai's model catalog) ──
// tools/gen_catalog.py regenerates src/ai/catalog.json from pi 1.9.1:
// chat models on the four wire protocols ycode implements, from providers
// that authenticate with a plain API-key env var (~34 providers, ~1300
// models: openai-completions / anthropic-messages / openai-responses /
// google-generative-ai).

const catalog_text = @embedFile("../ai/catalog.json");

/// Raw embedded catalog JSON (the web settings page renders it as the
/// "系统预设" section of the models editor). Borrowed for the process
/// lifetime.
pub const catalog_json_text: []const u8 = catalog_text;

/// Parsed catalog handle (valid while `parsed` is alive).
pub const Catalog = struct {
    parsed: std.json.Parsed(std.json.Value),

    fn providers(self: *const Catalog) ?std.json.Array {
        return switch (self.parsed.value) {
            .object => |o| switch (o.get("providers") orelse return null) {
                .array => |a| a,
                else => null,
            },
            else => null,
        };
    }

    fn find(self: *const Catalog, provider_id: []const u8) ?std.json.ObjectMap {
        const arr = self.providers() orelse return null;
        for (arr.items) |item| {
            switch (item) {
                .object => |o| {
                    const id = o.get("id") orelse continue;
                    switch (id) {
                        .string => |sid| if (std.mem.eql(u8, sid, provider_id)) return o,
                        else => {},
                    }
                },
                else => {},
            }
        }
        return null;
    }

    fn str(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
        const v = obj.get(key) orelse return null;
        return switch (v) {
            .string => |x| x,
            else => null,
        };
    }

    pub fn envVar(self: *const Catalog, provider_id: []const u8) ?[]const u8 {
        const o = self.find(provider_id) orelse return null;
        return str(o, "env");
    }

    fn baseUrl(self: *const Catalog, provider_id: []const u8) ?[]const u8 {
        const o = self.find(provider_id) orelse return null;
        return str(o, "baseUrl");
    }
};

pub fn parseCatalog(alloc: std.mem.Allocator) ?Catalog {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, catalog_text, .{}) catch return null;
    return .{ .parsed = parsed };
}

// ── JSON helpers ────────────────────────────────────────────────────

fn strIn(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// tri-state bool from a JSON object field: true/false/null (absent).
fn triBoolIn(o: std.json.ObjectMap, key: []const u8) ?bool {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn numIn(o: std.json.ObjectMap, key: []const u8) ?usize {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .float => |n| @as(usize, @intFromFloat(n)),
        .integer => |n| @as(usize, @intCast(n)),
        else => null,
    };
}

fn floatIn(o: std.json.ObjectMap, key: []const u8) ?f64 {
    const v = o.get(key) orelse return null;
    return switch (v) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn costIn(mo: std.json.ObjectMap, key: []const u8) ?f64 {
    const v = mo.get("cost") orelse return null;
    const co = switch (v) {
        .object => |o| o,
        else => return null,
    };
    return floatIn(co, key);
}

fn boolIn(o: std.json.ObjectMap, key: []const u8, default: bool) bool {
    const v = o.get(key) orelse return default;
    return switch (v) {
        .bool => |b| b,
        else => default,
    };
}

pub const AuthEntry = struct {
    provider: []const u8,
    key: []const u8,
    /// Optional `env` object from the credential (pi credential.env, e.g.
    /// llama.cpp's `LLAMA_BASE_URL`). Null when the credential has none.
    env: ?[]const u8 = null,
};

const ProviderInfo = struct {
    id: []u8,
    base_url: []u8,
    api_key: []u8,
    auth_header: bool,
};

/// Read a file under the agent dir into buf. Returns null if missing/unreadable.
pub fn readAgentFile(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8, buf: []u8) ?[]const u8 {
    const path = std.fs.path.join(alloc, &.{ dir, name }) catch return null;
    defer alloc.free(path);
    return std.Io.Dir.cwd().readFile(io, path, buf) catch null;
}

/// Resolve an apiKey-style config value: literal, "$ENV", or "!command".
pub fn resolveValue(alloc: std.mem.Allocator, io: std.Io, raw: []const u8, environ: std.process.Environ) ![]u8 {
    if (raw.len == 0) return "";
    if (raw[0] == '!') {
        var child = platform.spawnNoTty(alloc, io, .{
            .argv = &.{ "/bin/sh", "-c", raw[1..] },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch return "";
        const stdout_f = child.stdout orelse {
            child.kill(io);
            return "";
        };
        const stderr_f = child.stderr orelse {
            child.kill(io);
            return "";
        };
        defer stdout_f.close(io);
        defer stderr_f.close(io);
        child.stdout = null;
        child.stderr = null;
        var mr_buf: std.Io.File.MultiReader.Buffer(2) = undefined;
        var mr: std.Io.File.MultiReader = undefined;
        mr.init(alloc, io, mr_buf.toStreams(), &.{ stdout_f, stderr_f });
        defer mr.deinit();
        _ = mr.fill(0, .{ .duration = .{ .raw = .fromSeconds(15), .clock = .real } }) catch {
            child.kill(io);
            mr.fill(0, .none) catch {};
        };
        const term = child.wait(io) catch return "";
        switch (term) {
            .exited => |code| if (code != 0) return "",
            else => return "",
        }
        const out_slice = mr.reader(0).buffered();
        const trimmed = std.mem.trim(u8, out_slice, " \t\r\n");
        return alloc.dupe(u8, trimmed);
    }
    if (raw[0] == '$') {
        if (platform.envGet(environ, raw[1..])) |v| {
            return alloc.dupe(u8, std.mem.sliceTo(v, 0));
        }
        return "";
    }
    return alloc.dupe(u8, raw);
}

// ── Load ────────────────────────────────────────────────────────────

/// Create the agent dir (`~/.ycode`) if it does not exist yet. pi does
/// this on first launch (its first run also writes empty auth.json /
/// models-store.json there); ycode only needs the directory so that
/// settings.json, auth.json and sessions/ can be written later.
/// Errors are swallowed: a read-only home still allows a running session,
/// it just cannot persist anything.
pub fn ensureAgentDir(io: std.Io, base_dir: []const u8) void {
    if (base_dir.len == 0) return;
    std.Io.Dir.cwd().createDirPath(io, base_dir) catch {};
}

/// Load config from the pi agent dir (YCODE_AGENT_DIR or ~/.ycode).
/// Compute the base dir without loading models (for CLI subcommands like
/// `mcp list` that don't need a model configured).
pub fn baseDir(alloc: std.mem.Allocator, environ: std.process.Environ) ![]u8 {
    const env_dir = platform.envGet(environ, "YCODE_AGENT_DIR") orelse
        platform.envGet(environ, "RYCODE_AGENT_DIR");
    if (env_dir) |dir| return alloc.dupe(u8, std.mem.sliceTo(dir, 0));
    const home = platform.envGet(environ, "HOME") orelse
        platform.envGet(environ, "USERPROFILE") orelse return error.NoHome;
    return std.fs.path.join(alloc, &.{ std.mem.sliceTo(home, 0), ".ycode" });
}

pub fn load(io: std.Io, alloc: std.mem.Allocator, environ: std.process.Environ) !Config {
    var cfg = Config{
        .base_dir = "",
        .environ = environ,
        .models = .init(alloc),
        .special_models = .init(alloc),
        .permission = permissions.Config.init(alloc),
    };
    errdefer cfg.deinit(alloc);

    // 1. Determine base dir
    const env_dir = platform.envGet(environ, "YCODE_AGENT_DIR") orelse
        platform.envGet(environ, "RYCODE_AGENT_DIR");
    if (env_dir) |dir| {
        cfg.base_dir = try alloc.dupe(u8, std.mem.sliceTo(dir, 0));
    } else {
        // Windows has no HOME; USERPROFILE is the equivalent.
        const home = platform.envGet(environ, "HOME") orelse
            platform.envGet(environ, "USERPROFILE") orelse return error.NoHome;
        cfg.base_dir = try std.fs.path.join(alloc, &.{ std.mem.sliceTo(home, 0), ".ycode" });
    }

    var buf: [1 << 20]u8 = undefined;

    // 2. auth.json is loaded inside reloadModels (section 4-6).

    // 3. settings.json — defaultProvider / defaultModel
    if (readAgentFile(alloc, io, cfg.base_dir, "settings.json", &buf)) |data| blk: {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch break :blk;
        defer parsed.deinit();
        const root = switch (parsed.value) {
            .object => |o| o,
            else => break :blk,
        };
        cfg.applySettingsValue(alloc, root);
    }

    // 4-6. models.json + catalog + default-model synthesis.
    _ = try cfg.reloadModels(alloc, io);
    // Zero models is a valid state (pi: "No models available. Use /login …").
    // The interactive TUI starts anyway so /login, /model and /settings are
    // reachable; non-interactive modes check `models.items.len` and print
    // the guidance themselves.

    // settings.json "modelThinkingLevels" keys are "provider/id" — they can
    // only be matched once the model list exists, so they are applied last.
    // (loadProjectSettings re-applies on top for trusted projects.)
    applyModelThinkingOverrides(&cfg, alloc, io, cfg.base_dir);

    return cfg;
}

/// Read <dir>/settings.json → for each modelThinkingLevels entry that names
/// a known model, set its thinking_level_override. Public: main.zig calls
/// it again after loadProjectSettings (project scope overrides global).
pub fn applyModelThinkingOverrides(self: *Config, alloc: std.mem.Allocator, io: std.Io, dir: []const u8) void {
    var buf: [1 << 20]u8 = undefined;
    const path = std.fmt.allocPrint(alloc, "{s}/settings.json", .{dir}) catch return;
    defer alloc.free(path);
    const data = std.Io.Dir.cwd().readFile(io, path, &buf) catch return;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{}) catch return;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return,
    };
    const mtl = switch (root.get("modelThinkingLevels") orelse return) {
        .object => |o| o,
        else => return,
    };
    var it = mtl.iterator();
    while (it.next()) |e| {
        const level = switch (e.value_ptr.*) {
            .string => |sv| ThinkingLevel.fromStr(sv) orelse continue,
            else => continue,
        };
        const key = e.key_ptr.*;
        const slash = std.mem.indexOfScalar(u8, key, '/') orelse continue;
        const prov = key[0..slash];
        const mid = key[slash + 1 ..];
        for (self.models.items) |*m| {
            if (std.mem.eql(u8, m.provider, prov) and std.mem.eql(u8, m.id, mid)) {
                m.thinking_level_override = level;
            }
        }
    }
}

/// Append every catalog model of provider `pid` (object `po`) to `cfg.models`
/// with `key` as the resolved credential. Returns the number of models added.
/// Shared by loadConfig (startup) and addProviderModels (/login refresh,
/// pi modelRuntime.refresh for the freshly authenticated provider).
fn appendCatalogModels(alloc: std.mem.Allocator, cfg: *Config, po: std.json.ObjectMap, pid: []const u8, key: []const u8) !usize {
    const prov_base = Catalog.str(po, "baseUrl") orelse "";
    var added: usize = 0;
    switch (po.get("models") orelse .null) {
        .array => |a| for (a.items) |mi| switch (mi) {
            .object => |o| {
                if (try appendCatalogModel(alloc, cfg, o, pid, prov_base, key)) added += 1;
            },
            else => {},
        },
        else => {},
    }
    // Non-chat models (classifier + image): native classify/generate_image tools.
    switch (po.get("special") orelse .null) {
        .array => |a| for (a.items) |mi| switch (mi) {
            .object => |o| {
                if (try appendSpecialModel(alloc, cfg, o, pid, prov_base, key)) added += 1;
            },
            else => {},
        },
        else => {},
    }
    return added;
}

/// Append one catalog classifier/image model to cfg.special_models (the
/// native classify/generate_image registry); false when the object has no id/baseUrl.
fn appendSpecialModel(alloc: std.mem.Allocator, cfg: *Config, mo: std.json.ObjectMap, pid: []const u8, prov_base: []const u8, key: []const u8) !bool {
    const mid = Catalog.str(mo, "id") orelse return false;
    const m_api = Catalog.str(mo, "api") orelse "";
    const m_base = Catalog.str(mo, "baseUrl") orelse prov_base;
    if (m_base.len == 0) return false;
    const mtype: ModelType = if (std.mem.eql(u8, Catalog.str(mo, "type") orelse "", "image")) .image else .classifier;
    var input_image = false;
    var output_image = false;
    if (Catalog.str(mo, "input")) |inp| {
        input_image = std.mem.indexOf(u8, inp, "\"image\"") != null;
    }
    if (Catalog.str(mo, "output")) |outp| {
        output_image = std.mem.indexOf(u8, outp, "\"image\"") != null;
    }
    try cfg.special_models.append(.{
        .provider = try alloc.dupe(u8, pid),
        .id = try alloc.dupe(u8, mid),
        .name = try alloc.dupe(u8, Catalog.str(mo, "name") orelse mid),
        .base_url = try alloc.dupe(u8, m_base),
        .api = try alloc.dupe(u8, m_api),
        .api_key = try alloc.dupe(u8, key),
        .context_window = @intCast(numIn(mo, "ctx") orelse 128000),
        .model_type = mtype,
        .cost_input = floatIn(mo, "ci"),
        .cost_output = floatIn(mo, "co"),
        .cost_cache_read = floatIn(mo, "cr"),
        .cost_cache_write = floatIn(mo, "cw"),
        .cost_image_output = floatIn(mo, "io"),
        .input_image = input_image,
        .output_image = output_image,
        .image_input_compat = if (Catalog.str(mo, "imageInput")) |s| try alloc.dupe(u8, s) else null,
        .image_opt_in_header = boolIn(mo, "optIn", false),
    });
    return true;
}

/// Append one catalog model object to cfg.models; false when the object has
/// no usable id/baseUrl.
fn appendCatalogModel(alloc: std.mem.Allocator, cfg: *Config, mo: std.json.ObjectMap, pid: []const u8, prov_base: []const u8, key: []const u8) !bool {
    const mid = Catalog.str(mo, "id") orelse return false;
    const m_api = Catalog.str(mo, "api") orelse "openai-completions";
    const m_base = Catalog.str(mo, "baseUrl") orelse prov_base;
    if (m_base.len == 0) return false;
    try cfg.models.append(.{
        .provider = try alloc.dupe(u8, pid),
        .id = try alloc.dupe(u8, mid),
        .name = try alloc.dupe(u8, Catalog.str(mo, "name") orelse mid),
        .base_url = try alloc.dupe(u8, m_base),
        .api = try alloc.dupe(u8, m_api),
        .api_key = try alloc.dupe(u8, key),
        .context_window = @intCast(numIn(mo, "ctx") orelse 128000),
        .max_tokens = @intCast(numIn(mo, "max") orelse 16384),
        .reasoning = boolIn(mo, "reasoning", false),
        .thinking_level = if (boolIn(mo, "reasoning", false)) ThinkingLevel.high else .off,
        .thinking_format = blk_ctf: {
            const tf = Catalog.str(mo, "tf") orelse break :blk_ctf .default;
            if (std.mem.eql(u8, tf, "zai")) break :blk_ctf .zai;
            if (std.mem.eql(u8, tf, "qwen")) break :blk_ctf .qwen;
            if (std.mem.eql(u8, tf, "qwen-chat-template")) break :blk_ctf .qwen_chat_template;
            break :blk_ctf .default;
        },
        .supports_images = boolIn(mo, "images", true),
        .thinking_level_map = blk_cmap: {
            var map = [6]?[]u8{ null, null, null, null, null, null };
            if (mo.get("map")) |tm| {
                if (tm == .object) {
                    for (&map, 0..) |*slot, li| {
                        const lv_name = @as(ThinkingLevel, @fromBackingInt(@intCast(li))).name();
                        if (tm.object.get(lv_name)) |v| {
                            if (v == .string) slot.* = alloc.dupe(u8, v.string) catch null;
                        }
                    }
                }
            }
            break :blk_cmap map;
        },
        // catalog.json stores rates flat (USD per million), unlike
        // models.json's nested cost object.
        .cost_input = floatIn(mo, "ci"),
        .cost_output = floatIn(mo, "co"),
        .cost_cache_read = floatIn(mo, "cr"),
        .cost_cache_write = floatIn(mo, "cw"),
        .prompt_cache_short_s = promptCacheTier(mo, "short"),
        .prompt_cache_long_s = promptCacheTier(mo, "long"),
    });
    return true;
}

/// Read the `short`/`long` cache TTL (seconds) from a catalog model's
/// `pc` object (pi-ai promptCache). Returns null when absent.
fn promptCacheTier(mo: std.json.ObjectMap, tier: []const u8) ?u32 {
    if (mo.get("pc")) |pc| {
        if (pc == .object) {
            if (pc.object.get(tier)) |v| {
                switch (v) {
                    .integer => |n| {
                        if (n > 0 and n <= std.math.maxInt(u32)) return @intCast(n);
                    },
                    .float => |f| {
                        if (f > 0 and f <= std.math.maxInt(u32)) return @intFromFloat(f);
                    },
                    else => {},
                }
            }
        }
    }
    return null;
}

/// One row of the /login provider selector (pi OAuthSelectorComponent's
/// provider options): id, display name, env var, default model id.
pub const CatalogProvider = struct {
    id: []u8,
    name: []u8,
    env: []u8,
    default_model: []u8,
    base_url: []u8,
};

/// All built-in catalog providers, owned. null when the catalog is missing
/// or unreadable (TUI falls back to cfg.models providers only).
pub fn listCatalogProviders(alloc: std.mem.Allocator) ?[]CatalogProvider {
    var cat = parseCatalog(alloc) orelse return null;
    defer cat.parsed.deinit();
    const arr = cat.providers() orelse return null;
    var list = std.array_list.Managed(CatalogProvider).init(alloc);
    errdefer {
        for (list.items) |p| {
            alloc.free(p.id);
            alloc.free(p.name);
            alloc.free(p.env);
            alloc.free(p.default_model);
        }
        list.deinit();
    }
    for (arr.items) |item| {
        const po = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const pid = Catalog.str(po, "id") orelse continue;
        list.append(.{
            .id = alloc.dupe(u8, pid) catch continue,
            .name = alloc.dupe(u8, Catalog.str(po, "name") orelse pid) catch continue,
            .env = alloc.dupe(u8, Catalog.str(po, "env") orelse "") catch continue,
            .default_model = alloc.dupe(u8, Catalog.str(po, "defaultModel") orelse "") catch continue,
            .base_url = alloc.dupe(u8, Catalog.str(po, "baseUrl") orelse "") catch continue,
        }) catch break;
    }
    return list.toOwnedSlice() catch null;
}

pub fn freeCatalogProviders(alloc: std.mem.Allocator, list: []CatalogProvider) void {
    for (list) |p| {
        alloc.free(p.id);
        alloc.free(p.name);
        alloc.free(p.env);
        alloc.free(p.base_url);
        alloc.free(p.default_model);
    }
    alloc.free(list);
}

/// Load every catalog model of `provider_id` into cfg.models with `key` as
/// the credential (pi completeProviderAuthentication: the freshly stored
/// credential makes the provider's models available immediately). Models
/// already present for the provider keep their entries (dedup on id).
pub fn addProviderModels(alloc: std.mem.Allocator, cfg: *Config, provider_id: []const u8, key: []const u8) !usize {
    var cat = parseCatalog(alloc) orelse return error.NoCatalog;
    defer cat.parsed.deinit();
    const po = cat.find(provider_id) orelse return error.UnknownProvider;
    const prov_base = Catalog.str(po, "baseUrl") orelse "";
    var n: usize = 0;
    const mv = po.get("models") orelse return 0;
    const marr = switch (mv) {
        .array => |a| a,
        else => return 0,
    };
    for (marr.items) |mi| {
        const mo = switch (mi) {
            .object => |o| o,
            else => continue,
        };
        const mid = Catalog.str(mo, "id") orelse continue;
        // Skip ids the provider already has (e.g. a synthesized settings
        // default model from section 6 of loadConfig).
        var dup = false;
        for (cfg.models.items) |*m| {
            if (std.mem.eql(u8, m.provider, provider_id) and std.mem.eql(u8, m.id, mid)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (try appendCatalogModel(alloc, cfg, mo, provider_id, prov_base, key)) n += 1;
    }
    return n;
}

fn freeDefaultTools(alloc: std.mem.Allocator, tools_list: []const []const u8) void {
    for (tools_list) |t| alloc.free(t);
    alloc.free(tools_list);
}
