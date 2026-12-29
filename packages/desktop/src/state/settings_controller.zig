//! Settings, onboarding, hook, MCP, and updater controller state.

const std = @import("std");

const updater = @import("../app/updater.zig");
const update_installer = @import("../app/update_installer.zig");
const app_config = @import("../app/config.zig");
const chat_threads = @import("../chat/threads.zig");
const daemon_client = @import("../daemon/client.zig");
const headless = @import("headless");
const providers_protocol = headless.providers_protocol;
const profiler = @import("../runtime/profiler.zig");
const theme = @import("../ui/theme.zig");
const utils = @import("../utils.zig");
const provider_cli_version = @import("../providers/cli_version.zig");
const provider_models = @import("provider_models.zig");
const provider_setup = @import("provider_setup.zig");
const provider_controller = @import("provider_controller.zig");

const ModelOption = provider_models.ModelOption;
const Provider = provider_models.Provider;
const log = std.log.scoped(.native_shell);

const CHAT_TITLE_PROVIDER_OPTIONS = [_]app_config.ChatTitleProvider{
    .codex,
    .claude,
    .cursor,
    .opencode,
};
const NEW_CHAT_PROVIDER_OPTIONS = [_]app_config.ChatProvider{ .codex, .claude, .cursor, .opencode, .pi, .fx, .grok, .antigravity, .muse };
/// Settings > Providers rows, in display order: the "Connect an AI provider"
/// dialog's order (`onboarding_modal.PROVIDERS`), so both list providers alike.
pub const PROVIDER_OPTIONS = [_]app_config.ChatProvider{ .codex, .opencode, .claude, .cursor, .pi, .fx, .grok, .antigravity, .muse };
const NEW_CHAT_REASONING_OPTIONS = [_]app_config.ChatReasoning{ .provider_default, .minimal, .low, .medium, .high, .xhigh, .max, .ultra, .persistent };

fn monotonicMs() i64 {
    return @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms));
}

fn inspectProviderIntegrations(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
) !providers_protocol.IntegrationsInspectResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = arena.allocator(),
        .pref_path = pref_path,
    };
    var client = daemon_client.headlessClient(arena.allocator(), &transport);
    var parsed = try client.call(
        providers_protocol.METHOD_PROVIDER_INTEGRATIONS_INSPECT,
        providers_protocol.IntegrationsInspectRequest{},
    );
    defer parsed.deinit();
    return client.decodeProviderIntegrationsInspect(&parsed);
}

fn setProviderHooks(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    request: providers_protocol.HooksSetRequest,
) !providers_protocol.HooksSetResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = arena.allocator(),
        .pref_path = pref_path,
    };
    var client = daemon_client.headlessClient(arena.allocator(), &transport);
    var parsed = try client.call(providers_protocol.METHOD_PROVIDER_HOOKS_SET, request);
    defer parsed.deinit();
    return client.decodeProviderHooksSet(&parsed);
}

fn setProviderMcp(
    allocator: std.mem.Allocator,
    pref_path: []const u8,
    installed: bool,
) !providers_protocol.McpSetResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var transport: daemon_client.HeadlessTransport = .{
        .allocator = arena.allocator(),
        .pref_path = pref_path,
    };
    var client = daemon_client.headlessClient(arena.allocator(), &transport);
    var parsed = try client.call(
        providers_protocol.METHOD_PROVIDER_MCP_SET,
        providers_protocol.McpSetRequest{ .installed = installed },
    );
    defer parsed.deinit();
    return client.decodeProviderMcpSet(&parsed);
}

fn dbProviderForChatTitleProvider(provider: app_config.ChatTitleProvider) Provider {
    return switch (provider) {
        .codex => .codex,
        .claude => .claude,
        .cursor => .cursor,
        .opencode => .opencode,
    };
}

fn dbProviderForChatProvider(provider: app_config.ChatProvider) Provider {
    return switch (provider) {
        .codex => .codex,
        .claude => .claude,
        .cursor => .cursor,
        .opencode => .opencode,
        .pi => .pi,
        .fx => .fx,
        .antigravity => .antigravity,
        .grok => .grok,
        .muse => .muse,
        .custom_acp => .custom_acp,
    };
}

pub const OpenAction = enum {
    folder,
    editor,
    cursor,
    vscode,
    zed,
    custom,
};

pub const Category = enum(u8) {
    appearance,
    companion,
    workspace,
    chat,
    providers,
    usage,
    terminal,
    browser,
    connections,
    agents,
    app,

    pub const all = [_]Category{ .appearance, .companion, .workspace, .chat, .providers, .usage, .terminal, .browser, .connections, .agents, .app };

    pub fn label(self: Category) []const u8 {
        return switch (self) {
            .appearance => "Appearance",
            .companion => "Companion",
            .workspace => "Workspace",
            .chat => "Chat",
            .providers => "Providers",
            .usage => "Usage",
            .terminal => "Terminal",
            .browser => "Browser",
            .connections => "Machines",
            .agents => "Agents",
            .app => "App",
        };
    }
};

pub const Draft = struct {
    font_size: f32 = theme.DEFAULT_FONT_SIZE,
    terminal_font_size: f32 = app_config.DEFAULT_TERMINAL_FONT_SIZE,
    workspace_pane_gap: f32 = app_config.DEFAULT_WORKSPACE_PANE_GAP,
    workspace_panes_per_view: u8 = app_config.DEFAULT_WORKSPACE_PANES_PER_VIEW,
    workspace_split_default_pane: app_config.WorkspaceSplitDefaultPane = .chat,
    workspace_new_tab_pane: app_config.WorkspaceSplitDefaultPane = .chat,
    workspace_scroll_direction: app_config.WorkspaceScrollDirection = .horizontal,
    workspace_scroll_override_enabled: bool = false,
    workspace_scroll_mode: app_config.WorkspaceScrollMode = .disabled,
    workspace_scroll_threshold: u8 = app_config.DEFAULT_WORKSPACE_SCROLL_THRESHOLD,
    unzoom_on_pane_navigation: bool = false,
    reduced_motion: app_config.ReducedMotion = .{},
    workspace_tabs: app_config.WorkspaceTabsMode = .always,
    companion_enabled: bool = false,
    companion_match_theme_colors: bool = true,
    companion_sidebar_entry: bool = true,
    companion_palette_commands: bool = true,
    companion_header_details: bool = false,
    theme_source: theme.ThemeSource = .omarchy,
    theme_choice: usize = 0,
    open_action: OpenAction = .folder,
    link_open_target: app_config.LinkOpenTarget = .system_browser,
    chat_link_open_override: app_config.LinkOpenOverride = .global,
    terminal_link_open_override: app_config.LinkOpenOverride = .global,
    browser_scroll_speed: f32 = app_config.DEFAULT_BROWSER_SCROLL_SPEED,
    file_open_target: app_config.FileOpenTarget = .verde,
    tool_call_group_preference: app_config.ToolCallGroupPreference = .collapsed,
    diff_layout_preference: app_config.DiffLayoutPreference = .stacked,
    automatic_chat_titles_enabled: bool = true,
    auto_resume_interrupted_threads: bool = true,
    mid_task_replies: bool = true,
    terminal_program_resume: bool = false,
    chat_title_provider: app_config.ChatTitleProvider = .codex,
    new_chat_provider: app_config.ChatProvider = .codex,
    /// Indexed by `app_config.ChatProvider`, like `AppConfig.disabled_providers`.
    disabled_providers: [@typeInfo(app_config.ChatProvider).@"enum".field_names.len]bool = @splat(false),
    new_chat_reasoning: app_config.ChatReasoning = .provider_default,
    default_chat_access: app_config.ChatAccess = .full_access,
    new_chat_pane_behavior: app_config.NewChatPaneBehavior = .new_pane,
    check_for_updates_automatically: bool = true,
    notifications_enabled: bool = true,
};

pub const UpdateInstallerTerminalStatus = enum {
    running,
    succeeded,
    failed,
};

pub const UpdateInstallerTerminal = struct {
    project_index: usize,
    dock_id: u32,
    status: UpdateInstallerTerminalStatus = .running,
};

pub const ProviderInstallTerminal = struct {
    project_index: usize,
    dock_id: u32,
    provider: app_config.ChatProvider,
    missing: bool,
    /// Sign-in terminal rather than an install/update.
    login: bool = false,
    /// Settings > Providers > Update all: one terminal updating every
    /// outdated provider; `provider` is only the first of them.
    all: bool = false,
    status: UpdateInstallerTerminalStatus = .running,
};

pub const HookKind = providers_protocol.ManagedHookProvider;

pub fn hookDisplayName(kind: HookKind) []const u8 {
    return switch (kind) {
        .claude => "Claude",
        .codex => "Codex",
        .cursor => "Cursor",
        .grok => "Grok",
        .antigravity => "Antigravity",
        .amp => "Amp",
        .opencode => "OpenCode",
        .pi => "Pi",
    };
}

pub fn hookFailureNotice(kind: HookKind, installing: bool) []const u8 {
    return switch (kind) {
        .claude => if (installing) "Could not install Claude hooks." else "Could not remove Claude hooks.",
        .codex => if (installing) "Could not install Codex hooks." else "Could not remove Codex hooks.",
        .cursor => if (installing) "Could not install Cursor hooks." else "Could not remove Cursor hooks.",
        .grok => if (installing) "Could not install Grok hooks." else "Could not remove Grok hooks.",
        .antigravity => if (installing) "Could not install Antigravity hooks." else "Could not remove Antigravity hooks.",
        .amp => if (installing) "Could not install Amp hooks." else "Could not remove Amp hooks.",
        .opencode => if (installing) "Could not install OpenCode hooks." else "Could not remove OpenCode hooks.",
        .pi => if (installing) "Could not install Pi hooks." else "Could not remove Pi hooks.",
    };
}

pub fn hookSuccessNotice(kind: HookKind, installed: bool) []const u8 {
    return switch (kind) {
        .claude => if (installed) "Enabled global Claude status hooks." else "Disabled global Claude status hooks.",
        .codex => if (installed) "Enabled global Codex status hooks." else "Disabled global Codex status hooks.",
        .cursor => if (installed) "Enabled global Cursor status hooks." else "Disabled global Cursor status hooks.",
        .grok => if (installed) "Enabled global Grok status hooks." else "Disabled global Grok status hooks.",
        .antigravity => if (installed) "Enabled global Antigravity status hooks." else "Disabled global Antigravity status hooks.",
        .amp => if (installed) "Enabled global Amp status hooks." else "Disabled global Amp status hooks.",
        .opencode => if (installed) "Enabled global OpenCode status hooks." else "Disabled global OpenCode status hooks.",
        .pi => if (installed) "Enabled global Pi status hooks." else "Disabled global Pi status hooks.",
    };
}

pub const State = struct {
    phone: @import("phone_pairing.zig").State = .{},
    remote_access: @import("remote_access.zig").State = .{},
    /// Tracks window focus edge so returning from Tailscale/browser triggers an
    /// immediate re-check without modifying main.zig.
    last_window_focused: bool = true,
    /// Settings > Usage: plan limits from the local daemon's `providers.usage`.
    usage: @import("provider_usage.zig").State = .{},
    mcp_onboarding_visible: bool = false,
    /// macOS first-run step asking for Documents / Desktop / Downloads.
    folder_access_onboarding_visible: bool = false,
    /// Folder-access revision the UI last drew (see `folder_access.zig`).
    folder_access_seen_revision: u32 = 0,
    provider_onboarding_visible: bool = false,
    provider_onboarding_dismissed: bool = false,
    /// Scroll offset of the onboarding provider list (clamped when drawn).
    provider_onboarding_scroll_y: f32 = 0.0,
    /// Max scroll for that list from the last draw; bounds keyboard scrolling.
    provider_onboarding_max_scroll_y: f32 = 0.0,
    modal_visible: bool = false,
    active_category: Category = .appearance,
    /// Tests set this false so preference commits stay in-memory.
    persist_to_disk: bool = true,
    open_action_dropdown_open: bool = false,
    open_action_hover_index: ?usize = null,
    hover_category: ?u8 = null,
    modal_anim_progress: f32 = 0.0,
    modal_anim_last_ms: i64 = 0,
    modal_closing: bool = false,
    draft: Draft = .{},
    chat_title_model: ?[]u8 = null,
    new_chat_model: ?[]u8 = null,
    hook_claude_installed: bool = false,
    hook_codex_installed: bool = false,
    hook_cursor_installed: bool = false,
    hook_grok_installed: bool = false,
    hook_antigravity_installed: bool = false,
    hook_amp_installed: bool = false,
    hook_opencode_installed: bool = false,
    hook_pi_installed: bool = false,
    mcp_summary: providers_protocol.McpSummary = .{},
    scroll_y: f32 = 0.0,
    hover_control: ?u8 = null,
    /// Encoded `settings_runtime_action` index under the pointer.
    hover_runtime_action: ?usize = null,
    browser_scroll_speed_drag_active: bool = false,
    browser_scroll_speed_drag_x: f32 = 0.0,
    browser_scroll_speed_drag_w: f32 = 0.0,
    close_hovered: bool = false,
    theme_dropdown_open: bool = false,
    theme_hover_index: ?usize = null,
    theme_menu_scroll: usize = 0,
    title_provider_dropdown_open: bool = false,
    title_model_dropdown_open: bool = false,
    title_menu_hover_index: ?usize = null,
    title_model_menu_scroll: usize = 0,
    /// Open "Commit messages" dropdown, if any.
    commit_menu: ?CommitMenu = null,
    commit_menu_hover_index: ?usize = null,
    commit_model_menu_scroll: usize = 0,
    new_chat_provider_dropdown_open: bool = false,
    new_chat_model_dropdown_open: bool = false,
    new_chat_reasoning_dropdown_open: bool = false,
    new_chat_menu_hover_index: ?usize = null,
    new_chat_model_menu_scroll: usize = 0,
    update_notes_expanded: bool = false,
    update: updater.State = .{},
    update_installer_started: bool = false,
    package_update_probe: update_installer.PackageUpdateProbe = .{},
    /// Probe status last copied into the two fields below.
    package_update_synced_status: update_installer.PackageUpdateProbe.Status = .idle,
    package_update_command: ?[]const u8 = null,
    package_update_check_failed: bool = false,
    update_eligibility: update_installer.InstallEligibility = .unknown,
    update_relaunch_pending: bool = false,
    update_waiting_for_user_restart: bool = false,
    self_update_last_phase: update_installer.Phase = .idle,
    self_update_last_bytes: u64 = 0,
    update_installer_terminal: ?UpdateInstallerTerminal = null,
    provider_install_terminal: ?ProviderInstallTerminal = null,
    /// Inline sign-in / install terminal of the provider dialog.
    provider_setup: provider_setup.Setup = .{},
    /// The provider dialog was opened on purpose (Manage, model picker, Check
    /// again), so a ready provider must not auto-dismiss it.
    provider_onboarding_pinned: bool = false,
    /// Row the dialog was opened for (a model picked from an unconnected
    /// provider, or a Settings action); drawn highlighted while open.
    provider_onboarding_highlight: ?Provider = null,
    /// Scroll the highlighted row into view on the next layout pass.
    provider_onboarding_scroll_to_highlight: bool = false,
    /// Readiness generation answering the user's "Check again"; 0 when none
    /// is in flight. Drives the "Checking..." button label.
    provider_recheck_generation: u32 = 0,
    /// "Enable" found no provider (or "Not now" with none installed): hide
    /// the MCP dialog for this session without recording a choice.
    mcp_onboarding_snoozed: bool = false,
    update_exit_requested: bool = false,
};

/// Installs or removes the global Claude notify hooks and refreshes the
/// settings toggle state. Acts immediately (filesystem side effect).
pub fn toggleClaudeGlobalHooks(self: anytype) void {
    self.toggleProviderGlobalHooks(.claude, &self.settings_controller.hook_claude_installed);
}

/// Installs or removes the global Codex notify hooks and refreshes the
/// settings toggle state. Merges into ~/.codex/hooks.json, preserving any
/// user-owned hooks. Acts immediately (filesystem side effect).
pub fn toggleCodexGlobalHooks(self: anytype) void {
    self.toggleProviderGlobalHooks(.codex, &self.settings_controller.hook_codex_installed);
}

/// Installs or removes Cursor's user-scoped hooks. Cursor consumes the same
/// hook file in its terminal agent and desktop Agent UI.
pub fn toggleCursorGlobalHooks(self: anytype) void {
    self.toggleProviderGlobalHooks(.cursor, &self.settings_controller.hook_cursor_installed);
}

/// Installs or removes Grok's user-scoped status hook.
pub fn toggleGrokGlobalHooks(self: anytype) void {
    self.toggleProviderGlobalHooks(.grok, &self.settings_controller.hook_grok_installed);
}

/// Installs or removes Verde's named entry in Antigravity's global hooks.json,
/// shared by the agy TUI and `agy acp`.
pub fn toggleAntigravityGlobalHooks(self: anytype) void {
    self.toggleProviderGlobalHooks(.antigravity, &self.settings_controller.hook_antigravity_installed);
}

/// Installs or removes the global Amp notify plugin and refreshes the
/// settings toggle state. Acts immediately (filesystem side effect), like
/// the Claude/Codex toggles.
pub fn toggleAmpGlobalHooks(self: anytype) void {
    self.toggleProviderGlobalHooks(.amp, &self.settings_controller.hook_amp_installed);
}

/// Installs or removes the global OpenCode lifecycle plugin.
pub fn toggleOpencodeGlobalHooks(self: anytype) void {
    self.toggleProviderGlobalHooks(.opencode, &self.settings_controller.hook_opencode_installed);
}

/// Installs or removes the global Pi lifecycle extension.
pub fn togglePiGlobalHooks(self: anytype) void {
    self.toggleProviderGlobalHooks(.pi, &self.settings_controller.hook_pi_installed);
}

pub fn toggleProviderGlobalHooks(self: anytype, provider: HookKind, installed: *bool) void {
    const changing_to_installed = !installed.*;
    const result = setProviderHooks(self.allocator, self.storage.pref_path, .{
        .provider = provider,
        .installed = changing_to_installed,
        .by_user = true,
    }) catch |err| {
        log.warn("failed to {s} global {s} hooks: {s}", .{
            if (changing_to_installed) "install" else "remove",
            hookDisplayName(provider),
            @errorName(err),
        });
        self.setSidebarNotice(hookFailureNotice(provider, changing_to_installed));
        self.markDirty();
        return;
    };
    installed.* = result.installed;
    self.setSidebarNotice(hookSuccessNotice(provider, result.installed));
    self.markDirty();
}

pub fn replaceAppConfig(self: anytype, next_config: app_config.AppConfig) void {
    self.app_config.deinit(self.allocator);
    self.app_config = next_config;
    self.composer_controller.model_picker.invalidateItems();
    self.reconcileCompanionAvailability();
}

fn syncCompanionAppearanceDraft(settings: *State, config: *const app_config.AppConfig) void {
    inline for (COMPANION_APPEARANCE_PREFS) |field| @field(settings.draft, field) = @field(config, field);
}

/// Companion prefs Settings → Companion edits (draft ↔ config by name).
const COMPANION_APPEARANCE_PREFS = .{ "companion_match_theme_colors", "companion_sidebar_entry", "companion_palette_commands", "companion_header_details" };

fn isCompanionAppearanceDraftDirty(settings: *const State, config: *const app_config.AppConfig) bool {
    inline for (COMPANION_APPEARANCE_PREFS) |field| {
        if (@field(settings.draft, field) != @field(config, field)) return true;
    }
    return false;
}

fn applyCompanionAppearanceDraft(settings: *const State, config: *app_config.AppConfig) void {
    inline for (COMPANION_APPEARANCE_PREFS) |field| @field(config, field) = @field(settings.draft, field);
}

pub fn syncSettingsDraftFromConfig(self: anytype) void {
    // App settings edit the global defaults. Per-workspace scroll overrides
    // live on the workspace sheet, not in this draft.
    self.settings_controller.draft = .{
        .font_size = self.app_config.font_size,
        .terminal_font_size = self.app_config.terminal_font_size,
        .workspace_pane_gap = self.app_config.workspace_pane_gap,
        .workspace_panes_per_view = self.app_config.workspace_panes_per_view,
        .workspace_split_default_pane = self.app_config.workspace_split_default_pane,
        .workspace_new_tab_pane = self.app_config.workspace_new_tab_pane,
        .workspace_scroll_direction = self.app_config.workspace_scroll_direction,
        .workspace_scroll_override_enabled = false,
        .workspace_scroll_mode = self.app_config.workspace_scroll_mode,
        .workspace_scroll_threshold = self.app_config.workspace_scroll_threshold,
        .unzoom_on_pane_navigation = self.app_config.unzoom_on_pane_navigation,
        .reduced_motion = self.app_config.reduced_motion,
        .workspace_tabs = self.app_config.workspace_tabs,
        .companion_enabled = self.app_config.companion_enabled,
        .theme_source = self.app_config.theme_config.source,
        .theme_choice = self.app_config.themeChoiceIndex(),
        .open_action = settingsOpenActionFromConfig(self.app_config.default_open_action),
        .link_open_target = self.app_config.link_open_target,
        .chat_link_open_override = self.app_config.chat_link_open_override,
        .terminal_link_open_override = self.app_config.terminal_link_open_override,
        .browser_scroll_speed = self.app_config.browser_scroll_speed,
        .file_open_target = self.app_config.file_open_target,
        .tool_call_group_preference = self.app_config.tool_call_group_preference,
        .diff_layout_preference = self.app_config.diff_layout_preference,
        .automatic_chat_titles_enabled = self.app_config.automatic_chat_titles_enabled,
        .auto_resume_interrupted_threads = self.app_config.auto_resume_interrupted_threads,
        .mid_task_replies = self.app_config.mid_task_replies,
        .terminal_program_resume = self.app_config.terminal_program_resume,
        .chat_title_provider = self.app_config.chat_title_provider,
        .new_chat_provider = self.app_config.new_chat_provider,
        .disabled_providers = self.app_config.disabled_providers,
        .new_chat_reasoning = self.app_config.new_chat_reasoning,
        .default_chat_access = self.app_config.defaultChatAccess(),
        .new_chat_pane_behavior = self.app_config.new_chat_pane_behavior,
        .check_for_updates_automatically = self.app_config.check_for_updates_automatically,
        .notifications_enabled = self.app_config.notifications_enabled,
    };
    syncCompanionAppearanceDraft(&self.settings_controller, &self.app_config);
    replaceSettingsChatTitleModel(self, self.app_config.chatTitleModel()) catch {
        if (self.settings_controller.chat_title_model) |model| self.allocator.free(model);
        self.settings_controller.chat_title_model = null;
    };
    const new_chat_model = self.app_config.new_chat_model orelse defaultNewChatModelRef(self, self.app_config.new_chat_provider);
    replaceSettingsNewChatModel(self, new_chat_model) catch {
        if (self.settings_controller.new_chat_model) |model| self.allocator.free(model);
        self.settings_controller.new_chat_model = null;
    };
}

pub fn isSettingsDraftDirty(self: anytype) bool {
    const draft = self.settings_controller.draft;
    if (draft.font_size != self.app_config.font_size) return true;
    if (draft.terminal_font_size != self.app_config.terminal_font_size) return true;
    if (draft.workspace_pane_gap != self.app_config.workspace_pane_gap) return true;
    if (draft.workspace_panes_per_view != self.app_config.workspace_panes_per_view) return true;
    if (draft.workspace_split_default_pane != self.app_config.workspace_split_default_pane) return true;
    if (draft.workspace_new_tab_pane != self.app_config.workspace_new_tab_pane) return true;
    if (draft.workspace_scroll_direction != self.app_config.workspace_scroll_direction) return true;
    if (draft.workspace_scroll_mode != self.app_config.workspace_scroll_mode) return true;
    if (draft.workspace_scroll_threshold != self.app_config.workspace_scroll_threshold) return true;
    if (draft.unzoom_on_pane_navigation != self.app_config.unzoom_on_pane_navigation) return true;
    if (!draft.reduced_motion.eql(self.app_config.reduced_motion)) return true;
    if (draft.workspace_tabs != self.app_config.workspace_tabs) return true;
    if (draft.companion_enabled != self.app_config.companion_enabled) return true;
    if (isCompanionAppearanceDraftDirty(&self.settings_controller, &self.app_config)) return true;
    if (draft.theme_choice != self.app_config.themeChoiceIndex()) return true;
    if (draft.link_open_target != self.app_config.link_open_target) return true;
    if (draft.chat_link_open_override != self.app_config.chat_link_open_override) return true;
    if (draft.terminal_link_open_override != self.app_config.terminal_link_open_override) return true;
    if (draft.browser_scroll_speed != self.app_config.browser_scroll_speed) return true;
    if (draft.file_open_target != self.app_config.file_open_target) return true;
    if (draft.tool_call_group_preference != self.app_config.tool_call_group_preference) return true;
    if (draft.diff_layout_preference != self.app_config.diff_layout_preference) return true;
    if (draft.automatic_chat_titles_enabled != self.app_config.automatic_chat_titles_enabled) return true;
    if (draft.auto_resume_interrupted_threads != self.app_config.auto_resume_interrupted_threads) return true;
    if (draft.mid_task_replies != self.app_config.mid_task_replies) return true;
    if (draft.terminal_program_resume != self.app_config.terminal_program_resume) return true;
    if (draft.chat_title_provider != self.app_config.chat_title_provider) return true;
    if (draft.new_chat_provider != self.app_config.new_chat_provider) return true;
    if (!std.mem.eql(bool, &draft.disabled_providers, &self.app_config.disabled_providers)) return true;
    if (draft.new_chat_reasoning != self.app_config.new_chat_reasoning) return true;
    if (draft.default_chat_access != self.app_config.defaultChatAccess()) return true;
    const configured_new_chat_model = self.app_config.new_chat_model orelse defaultNewChatModelRef(self, self.app_config.new_chat_provider);
    if (!std.mem.eql(u8, self.settingsNewChatModelRef(), configured_new_chat_model)) return true;
    if (draft.new_chat_pane_behavior != self.app_config.new_chat_pane_behavior) return true;
    if (!std.mem.eql(u8, self.settingsChatTitleModelRef(), self.app_config.chatTitleModel())) return true;
    if (draft.check_for_updates_automatically != self.app_config.check_for_updates_automatically) return true;
    if (draft.notifications_enabled != self.app_config.notifications_enabled) return true;
    return draft.open_action != settingsOpenActionFromConfig(self.app_config.default_open_action);
}

pub fn openSettingsModal(self: anytype) void {
    if (self.settings_controller.modal_visible and !self.settings_controller.modal_closing) {
        closeSettingsPanel(self);
        return;
    }
    openSettingsToCategory(self, .appearance);
}

pub fn openSettingsToCategory(self: anytype, category: Category) void {
    if (self.settings_controller.modal_visible and !self.settings_controller.modal_closing) {
        selectSettingsCategory(self, category);
        return;
    }
    self.closeSidebarContextMenu();
    self.workspace_header_open_menu_open = false;
    self.workspace_header_open_menu_pane_id = null;
    self.browser_controller.inspector_menu_open = false;
    self.syncSettingsDraftFromConfig();
    const inspect_started_ms = monotonicMs();
    defer {
        const inspect_ms = monotonicMs() - inspect_started_ms;
        if (inspect_ms >= 100) log.warn("settings open blocked the UI thread for {d}ms (daemon integrations inspect + setup)", .{inspect_ms});
    }
    if (inspectProviderIntegrations(self.allocator, self.storage.pref_path)) |integrations| {
        self.settings_controller.hook_claude_installed = integrations.hooks.claude;
        self.settings_controller.hook_codex_installed = integrations.hooks.codex;
        self.settings_controller.hook_cursor_installed = integrations.hooks.cursor;
        self.settings_controller.hook_grok_installed = integrations.hooks.grok;
        self.settings_controller.hook_antigravity_installed = integrations.hooks.antigravity;
        self.settings_controller.hook_amp_installed = integrations.hooks.amp;
        self.settings_controller.hook_opencode_installed = integrations.hooks.opencode;
        self.settings_controller.hook_pi_installed = integrations.hooks.pi;
        self.settings_controller.mcp_summary = integrations.mcp;
    } else |err| {
        log.warn("failed to inspect provider integrations through daemon: {s}", .{@errorName(err)});
    }
    self.settings_controller.active_category = category;
    if (category == .connections) self.settings_controller.phone.start(self.storage.pref_path, .list, null);
    if (category == .usage) self.settings_controller.usage.start(self.storage.pref_path, false);
    self.settings_controller.scroll_y = 0.0;
    self.settings_controller.hover_control = null;
    self.settings_controller.hover_category = null;
    self.settings_controller.browser_scroll_speed_drag_active = false;
    self.settings_controller.close_hovered = false;
    closeSettingsDropdowns(self);
    // Normally already resolved at launch; the probe never blocks this path.
    self.settings_controller.package_update_probe.start();
    _ = syncPackageUpdateProbe(self);
    self.settings_controller.update_notes_expanded = false;
    self.settings_controller.modal_closing = false;
    self.settings_controller.modal_anim_progress = 0.0;
    self.settings_controller.modal_anim_last_ms = 0;
    self.settings_controller.modal_visible = true;
    if (self.app_config.check_for_updates_automatically and self.settings_controller.update.status == .idle) {
        self.settings_controller.update.start();
    }
    self.palette_modal_text_focus = .none;
    self.blurPaletteComposer();
    self.noteInteraction();
    self.markDirty();
}

pub fn selectSettingsCategory(self: anytype, category: Category) void {
    if (self.settings_controller.active_category != category) {
        self.settings_controller.active_category = category;
        self.settings_controller.scroll_y = 0.0;
        self.settings_controller.hover_control = null;
        // Install/sign-in state changes outside Verde; refresh it when the page opens.
        if (category == .providers) self.startProviderReadinessCheck();
    }
    if (category == .connections) {
        self.settings_controller.phone.start(self.storage.pref_path, .list, null);
    } else {
        self.settings_controller.phone.close();
        self.settings_controller.remote_access.cancelPairWait();
    }
    // The daemon caches for a minute, so reopening the page is cheap.
    if (category == .usage) self.settings_controller.usage.start(self.storage.pref_path, false);
    closeSettingsDropdowns(self);
    self.markDirty();
}

fn closeSettingsDropdowns(self: anytype) void {
    self.settings_controller.theme_dropdown_open = false;
    self.settings_controller.theme_hover_index = null;
    self.settings_controller.theme_menu_scroll = 0;
    self.settings_controller.title_provider_dropdown_open = false;
    self.settings_controller.title_model_dropdown_open = false;
    self.settings_controller.title_menu_hover_index = null;
    self.settings_controller.title_model_menu_scroll = 0;
    self.settings_controller.commit_menu = null;
    self.settings_controller.commit_menu_hover_index = null;
    self.settings_controller.commit_model_menu_scroll = 0;
    self.settings_controller.new_chat_provider_dropdown_open = false;
    self.settings_controller.new_chat_model_dropdown_open = false;
    self.settings_controller.new_chat_reasoning_dropdown_open = false;
    self.settings_controller.new_chat_menu_hover_index = null;
    self.settings_controller.new_chat_model_menu_scroll = 0;
    self.settings_controller.open_action_dropdown_open = false;
    self.settings_controller.open_action_hover_index = null;
}

/// Installs or removes Verde's user-scoped MCP registration across all
/// detected providers. Existing non-Verde entries are never overwritten.
pub fn toggleGlobalMcpIntegration(self: anytype) void {
    // A background registration for a newly installed provider must not land
    // after (and undo) this explicit choice.
    @import("provider_controller.zig").finishMcpSyncWorker(self);
    if (self.app_config.mcp_integration_enabled or self.settings_controller.mcp_summary.installedCount() > 0) {
        const result = setProviderMcp(self.allocator, self.storage.pref_path, false) catch |err| {
            log.warn("failed to remove provider MCP registrations: {s}", .{@errorName(err)});
            self.setSidebarNotice("Could not remove all Verde MCP registrations.");
            self.markDirty();
            return;
        };
        self.settings_controller.mcp_summary = result.summary;
        self.app_config.mcp_integration_enabled = self.settings_controller.mcp_summary.installedCount() > 0 or self.settings_controller.mcp_summary.failedCount() > 0;
        if (self.settings_controller.mcp_summary.failedCount() > 0) {
            self.setSidebarNotice("Removed Verde MCP where possible; some provider configs could not be updated.");
        } else {
            self.setSidebarNotice("Disabled Verde MCP tools in agent providers.");
        }
    } else {
        const result = setProviderMcp(self.allocator, self.storage.pref_path, true) catch |err| {
            log.warn("failed to install provider MCP registrations: {s}", .{@errorName(err)});
            self.setSidebarNotice("Could not enable Verde MCP tools.");
            self.markDirty();
            return;
        };
        const summary = result.summary;
        self.settings_controller.mcp_summary = summary;
        if (summary.detectedCount() == 0) {
            self.setSidebarNotice("No supported agent providers were detected.");
            self.markDirty();
            return;
        }
        self.app_config.mcp_integration_enabled = summary.installedCount() > 0;
        // Same wording as the onboarding dialog: says what was enabled,
        // including "nothing" when every provider kept its own entry.
        var notice_buf: [192]u8 = undefined;
        self.setSidebarNotice(@import("provider_controller.zig").mcpEnableNotice(&notice_buf, summary.installedCount(), summary.conflictCount(), summary.failedCount()));
    }
    self.app_config.mcp_onboarding_completed = true;
    if (app_config.saveAppConfig(self.allocator, &self.app_config)) |_| {
        // Our own write: the config watcher must not announce a reload.
        self.app_config_file_mtime = app_config.configFileMtime(self.allocator) catch self.app_config_file_mtime;
    } else |err| {
        log.warn("failed to persist MCP integration preference: {s}", .{@errorName(err)});
        self.setSidebarNotice("MCP change applied, but could not save Verde settings.");
    }
    self.markDirty();
}

pub fn cancelSettingsModal(self: anytype) void {
    closeSettingsPanel(self);
}

pub fn closeSettingsPanel(self: anytype) void {
    self.settings_controller.phone.close();
    self.settings_controller.remote_access.cancelPairWait();
    if (self.settings_controller.modal_closing) return;
    if (self.runtime_connections.wizard_open) self.cancelRuntimeConnectionWizard();
    beginSettingsModalClose(self);
    self.settings_controller.hover_control = null;
    self.settings_controller.hover_category = null;
    self.settings_controller.close_hovered = false;
    closeSettingsDropdowns(self);
    self.palette_modal_text_focus = .none;
    self.markDirty();
}

fn applySettingsDraftToConfig(self: anytype) !void {
    try self.app_config.selectThemeChoice(self.allocator, self.settings_controller.draft.theme_choice);
    self.app_config.font_size = theme.clampf(self.settings_controller.draft.font_size, app_config.MIN_FONT_SIZE, app_config.MAX_FONT_SIZE);
    self.app_config.terminal_font_size = theme.clampf(self.settings_controller.draft.terminal_font_size, app_config.MIN_TERMINAL_FONT_SIZE, app_config.MAX_TERMINAL_FONT_SIZE);
    self.app_config.workspace_pane_gap = theme.clampf(self.settings_controller.draft.workspace_pane_gap, app_config.MIN_WORKSPACE_PANE_GAP, app_config.MAX_WORKSPACE_PANE_GAP);
    const next_panes_per_view = std.math.clamp(self.settings_controller.draft.workspace_panes_per_view, app_config.MIN_WORKSPACE_PANES_PER_VIEW, app_config.MAX_WORKSPACE_PANES_PER_VIEW);
    const panes_per_view_changed = next_panes_per_view != self.app_config.workspace_panes_per_view;
    self.app_config.workspace_panes_per_view = next_panes_per_view;
    self.app_config.workspace_split_default_pane = self.settings_controller.draft.workspace_split_default_pane;
    self.app_config.workspace_new_tab_pane = self.settings_controller.draft.workspace_new_tab_pane;
    self.app_config.workspace_scroll_direction = self.settings_controller.draft.workspace_scroll_direction;
    self.app_config.unzoom_on_pane_navigation = self.settings_controller.draft.unzoom_on_pane_navigation;
    self.app_config.reduced_motion = self.settings_controller.draft.reduced_motion;
    if (self.settings_controller.draft.workspace_tabs != self.app_config.workspace_tabs) self.app_config.workspace_tabs_chosen = true;
    self.app_config.workspace_tabs = self.settings_controller.draft.workspace_tabs;
    self.app_config.companion_enabled = self.settings_controller.draft.companion_enabled;
    applyCompanionAppearanceDraft(&self.settings_controller, &self.app_config);
    self.app_config.workspace_scroll_mode = self.settings_controller.draft.workspace_scroll_mode;
    self.app_config.workspace_scroll_threshold = std.math.clamp(self.settings_controller.draft.workspace_scroll_threshold, app_config.MIN_WORKSPACE_SCROLL_THRESHOLD, app_config.MAX_WORKSPACE_SCROLL_THRESHOLD);
    self.app_config.link_open_target = self.settings_controller.draft.link_open_target;
    self.app_config.chat_link_open_override = self.settings_controller.draft.chat_link_open_override;
    self.app_config.terminal_link_open_override = self.settings_controller.draft.terminal_link_open_override;
    self.app_config.browser_scroll_speed = theme.clampf(self.settings_controller.draft.browser_scroll_speed, app_config.MIN_BROWSER_SCROLL_SPEED, app_config.MAX_BROWSER_SCROLL_SPEED);
    self.app_config.file_open_target = self.settings_controller.draft.file_open_target;
    self.app_config.tool_call_group_preference = self.settings_controller.draft.tool_call_group_preference;
    self.app_config.diff_layout_preference = self.settings_controller.draft.diff_layout_preference;
    self.app_config.automatic_chat_titles_enabled = self.settings_controller.draft.automatic_chat_titles_enabled;
    self.app_config.auto_resume_interrupted_threads = self.settings_controller.draft.auto_resume_interrupted_threads;
    self.app_config.mid_task_replies = self.settings_controller.draft.mid_task_replies;
    self.app_config.terminal_program_resume = self.settings_controller.draft.terminal_program_resume;
    self.app_config.chat_title_provider = self.settings_controller.draft.chat_title_provider;
    self.app_config.new_chat_provider = self.settings_controller.draft.new_chat_provider;
    self.app_config.disabled_providers = self.settings_controller.draft.disabled_providers;
    self.app_config.new_chat_reasoning = self.settings_controller.draft.new_chat_reasoning;
    if (self.settings_controller.draft.default_chat_access != self.app_config.defaultChatAccess()) {
        self.app_config.default_chat_access = self.settings_controller.draft.default_chat_access;
    }
    self.app_config.new_chat_pane_behavior = self.settings_controller.draft.new_chat_pane_behavior;
    try self.app_config.setChatTitleModel(self.allocator, self.settingsChatTitleModelRef());
    try self.app_config.setNewChatModel(self.allocator, self.settingsNewChatModelRef());
    self.app_config.check_for_updates_automatically = self.settings_controller.draft.check_for_updates_automatically;
    self.app_config.notifications_enabled = self.settings_controller.draft.notifications_enabled;
    try applySettingsDraftOpenAction(self);
    if (panes_per_view_changed) {
        for (self.project_controller.projects.items) |*project| {
            project.workspace_layout.clearScrollPaneExtents();
        }
    }
}

/// Applies the in-panel draft immediately. Disk persist is skipped in tests.
pub fn commitSettingsPreference(self: anytype) void {
    applySettingsDraftToConfig(self) catch |err| {
        log.warn("settings apply failed: {s}", .{@errorName(err)});
        if (self.settings_controller.persist_to_disk) self.setSidebarNotice("Could not apply settings.");
        self.markDirty();
        return;
    };
    if (!self.settings_controller.persist_to_disk) {
        self.markDirty();
        return;
    }
    self.reconcileCompanionAvailability();
    self.applyTerminalFontSizesFromConfig();
    app_config.saveAppConfig(self.allocator, &self.app_config) catch |err| {
        log.warn("failed to persist settings: {s}", .{@errorName(err)});
        self.setSidebarNotice("Preference applied, but could not save Verde settings.");
        self.markDirty();
        return;
    };
    self.app_config_file_mtime = app_config.configFileMtime(self.allocator) catch self.app_config_file_mtime;
    self.app_config_runtime_sync_pending = true;
    self.markDirty();
}

pub fn saveSettingsModal(self: anytype) !void {
    commitSettingsPreference(self);
    closeSettingsPanel(self);
}

pub fn setWorkspaceScrollMode(self: anytype, mode: ?app_config.WorkspaceScrollMode) void {
    if (self.project_controller.selected_index >= self.project_controller.projects.items.len) return;
    const layout = &self.project_controller.projects.items[self.project_controller.selected_index].workspace_layout;
    layout.scroll_mode_override = mode;
    if (mode == null) {
        layout.scroll_threshold_override = null;
    } else if (layout.scroll_threshold_override == null) {
        layout.scroll_threshold_override = self.app_config.workspace_scroll_threshold;
    }
    self.settings_controller.draft.workspace_scroll_override_enabled = mode != null;
    self.settings_controller.draft.workspace_scroll_mode = mode orelse self.app_config.workspace_scroll_mode;
    self.settings_controller.draft.workspace_scroll_threshold = layout.effectiveScrollThreshold(self.app_config.workspace_scroll_threshold);
    self.setSidebarNotice(if (mode) |workspace_mode| switch (workspace_mode) {
        .automatic => "Workspace scrolling set to Automatic.",
        .always => "Workspace scrolling pinned on.",
        .disabled => "Workspace scrolling off; tabs switch in place.",
    } else "Workspace scrolling now uses the global settings.");
    self.markDirty();
}

pub fn applyTerminalFontSizesFromConfig(self: anytype) void {
    for (self.project_controller.projects.items) |*project| {
        project.applyDefaultTerminalFontSize(self.app_config.terminal_font_size);
    }
}

pub fn reloadAppConfigFromDisk(self: anytype) !void {
    const next_config = try app_config.loadAppConfig(self.allocator);
    self.replaceAppConfig(next_config);
    self.applyTerminalFontSizesFromConfig();
    if (self.settings_controller.modal_visible) self.syncSettingsDraftFromConfig();
}

/// Starts the settings modal fade-out; the modal stays visible (input
/// blocked) until the fade completes in `tickSettingsModalAnimation`.
fn beginSettingsModalClose(self: anytype) void {
    if (!self.settings_controller.modal_visible) return;
    self.settings_controller.browser_scroll_speed_drag_active = false;
    self.settings_controller.modal_closing = true;
    self.settings_controller.modal_anim_last_ms = 0;
}

/// Advances the settings modal fade toward shown/hidden; called once per
/// rendered frame while the modal is visible.
pub fn tickSettingsModalAnimation(self: anytype) void {
    if (!self.settings_controller.modal_visible) return;
    const now = monotonicMs();
    const last = self.settings_controller.modal_anim_last_ms;
    self.settings_controller.modal_anim_last_ms = now;
    // First tick after open/close starts the clock without jumping.
    if (last == 0 or now <= last) return;
    // Clamp so a stalled frame advances the fade instead of skipping it.
    const elapsed: f32 = @floatFromInt(@min(now - last, 100));
    const duration_ms = theme.motionDurationMs(self.app_config.reduced_motion.chrome, theme.MOTION_BASE_MS);
    const step = elapsed / @as(f32, @floatFromInt(duration_ms));
    if (self.settings_controller.modal_closing) {
        self.settings_controller.modal_anim_progress -= step;
        if (self.settings_controller.modal_anim_progress <= 0.0) {
            self.settings_controller.modal_anim_progress = 0.0;
            self.settings_controller.modal_closing = false;
            self.settings_controller.modal_visible = false;
        }
    } else if (self.settings_controller.modal_anim_progress < 1.0) {
        self.settings_controller.modal_anim_progress = @min(self.settings_controller.modal_anim_progress + step, 1.0);
    }
}

/// True while the settings modal fade needs frames pumped.
pub fn settingsModalAnimating(self: anytype) bool {
    return self.settings_controller.modal_visible and (self.settings_controller.modal_closing or self.settings_controller.modal_anim_progress < 1.0);
}

pub fn settingsThemeChoiceCount(self: anytype) usize {
    return self.app_config.themeChoiceCount();
}

pub fn settingsThemeChoiceLabel(self: anytype, choice_index: usize) []const u8 {
    return self.app_config.themeChoiceLabel(choice_index);
}

pub fn selectSettingsThemeChoice(self: anytype, choice_index: usize) void {
    if (choice_index >= self.settingsThemeChoiceCount()) return;
    if (choice_index == self.settings_controller.draft.theme_choice) {
        self.settings_controller.theme_dropdown_open = false;
        self.settings_controller.theme_hover_index = null;
        self.markDirty();
        return;
    }
    self.settings_controller.draft.theme_choice = choice_index;
    if (self.app_config.installedThemeForChoice(choice_index)) |installed| {
        self.settings_controller.draft.theme_source = installed.theme_config.source;
        if (installed.font_size) |value| self.settings_controller.draft.font_size = value;
        if (installed.terminal_font_size) |value| self.settings_controller.draft.terminal_font_size = value;
    } else {
        self.settings_controller.draft.theme_source = self.app_config.builtinThemeChoices()[choice_index];
    }
    self.settings_controller.theme_dropdown_open = false;
    self.settings_controller.theme_hover_index = null;
    commitSettingsPreference(self);
}

pub fn settingsChatTitleProviderCount(self: anytype) usize {
    _ = self;
    return CHAT_TITLE_PROVIDER_OPTIONS.len;
}

pub fn settingsChatTitleProviderSelectedIndex(self: anytype) usize {
    for (CHAT_TITLE_PROVIDER_OPTIONS, 0..) |provider, index| {
        if (provider == self.settings_controller.draft.chat_title_provider) return index;
    }
    return 0;
}

pub fn settingsChatTitleProviderLabel(self: anytype, option_index: usize) []const u8 {
    _ = self;
    if (option_index >= CHAT_TITLE_PROVIDER_OPTIONS.len) return "Unknown provider";
    return switch (CHAT_TITLE_PROVIDER_OPTIONS[option_index]) {
        .codex => "Codex / ChatGPT",
        .claude => "Claude",
        .cursor => "Cursor",
        .opencode => "OpenCode",
    };
}

pub fn settingsChatTitleModelCount(self: anytype) usize {
    return settingsChatTitleModelOptions(self).len;
}

pub fn settingsChatTitleModelLabel(self: anytype, option_index: usize) []const u8 {
    const options = settingsChatTitleModelOptions(self);
    if (option_index >= options.len) return "Unknown model";
    if (self.settings_controller.draft.chat_title_provider == .codex) {
        if (options[option_index].value) |value| {
            if (std.mem.eql(u8, value, app_config.DEFAULT_CHAT_TITLE_MODEL)) return "GPT-6 Luna (default)";
        }
    }
    return options[option_index].label;
}

pub fn settingsChatTitleModelSelectedIndex(self: anytype) ?usize {
    const selected = self.settingsChatTitleModelRef();
    for (settingsChatTitleModelOptions(self), 0..) |option, index| {
        const value = option.value orelse continue;
        if (std.mem.eql(u8, value, selected)) return index;
    }
    return null;
}

pub fn settingsChatTitleModelSelectedLabel(self: anytype) []const u8 {
    if (self.settingsChatTitleModelSelectedIndex()) |index| return self.settingsChatTitleModelLabel(index);
    return self.settingsChatTitleModelRef();
}

pub fn selectSettingsChatTitleProvider(self: anytype, option_index: usize) void {
    if (option_index >= CHAT_TITLE_PROVIDER_OPTIONS.len) return;
    const provider = CHAT_TITLE_PROVIDER_OPTIONS[option_index];
    if (provider != self.settings_controller.draft.chat_title_provider) {
        const model_ref = defaultChatTitleModelRef(self, provider);
        replaceSettingsChatTitleModel(self, model_ref) catch return;
        self.settings_controller.draft.chat_title_provider = provider;
        switch (provider) {
            .codex => {},
            .claude => self.startClaudeModelOptionsRefresh(),
            .cursor => self.startCursorModelOptionsRefresh(),
            .opencode => self.startOpencodeModelOptionsRefresh(),
        }
    }
    self.settings_controller.title_provider_dropdown_open = false;
    self.settings_controller.title_menu_hover_index = null;
    self.settings_controller.title_model_menu_scroll = 0;
    commitSettingsPreference(self);
}

pub fn selectSettingsChatTitleModel(self: anytype, option_index: usize) void {
    const options = settingsChatTitleModelOptions(self);
    if (option_index >= options.len) return;
    const model_ref = options[option_index].value orelse return;
    replaceSettingsChatTitleModel(self, model_ref) catch return;
    self.settings_controller.title_model_dropdown_open = false;
    self.settings_controller.title_menu_hover_index = null;
    commitSettingsPreference(self);
}

pub fn settingsChatTitleModelRef(self: anytype) []const u8 {
    return self.settings_controller.chat_title_model orelse defaultChatTitleModelRef(self, self.settings_controller.draft.chat_title_provider);
}

fn settingsChatTitleModelOptions(self: anytype) []const ModelOption {
    return chat_threads.modelOptions(
        ModelOption,
        dbProviderForChatTitleProvider(self.settings_controller.draft.chat_title_provider),
        self.opencodeModelOptionsSnapshot(),
        self.codexModelOptionsSnapshot(),
        self.claudeModelOptionsSnapshot(),
        self.cursorModelOptionsSnapshot(),
        self.piModelOptionsSnapshot(),
        self.fxModelOptionsSnapshot(),
        self.grokModelOptionsSnapshot(),
        self.museModelOptionsSnapshot(),
        self.customAcpModelOptionsSnapshot(),
        self.antigravityModelOptionsSnapshot(),
    );
}

fn defaultChatTitleModelRef(self: anytype, provider: app_config.ChatTitleProvider) []const u8 {
    if (provider == .codex) return app_config.DEFAULT_CHAT_TITLE_MODEL;
    return switch (dbProviderForChatTitleProvider(provider)) {
        // ChatTitleProvider deliberately excludes pi, fx, and grok.
        .codex, .pi, .fx, .antigravity, .grok, .muse, .custom_acp => unreachable,
        .opencode => self.cachedDefaultModelRefForProvider(.opencode),
        // Titles use the fast tier, matching the daemon's fallback.
        .claude => app_config.DEFAULT_CLAUDE_FAST_MODEL,
        .cursor => provider_models.DEFAULT_CURSOR_MODEL,
    };
}

fn replaceSettingsChatTitleModel(self: anytype, model_ref: []const u8) !void {
    const owned_model = try self.allocator.dupe(u8, model_ref);
    if (self.settings_controller.chat_title_model) |previous| self.allocator.free(previous);
    self.settings_controller.chat_title_model = owned_model;
}

// ------------------------------------------------------------------
// Commit messages (config.commit.set; applied immediately, not drafted)
// ------------------------------------------------------------------

pub const CommitMenu = enum { provider, model };

const COMMIT_PROVIDER_OPTIONS = [_]app_config.CommitMessageProvider{ .auto, .codex, .claude, .cursor, .opencode };

pub fn settingsCommitProviderCount() usize {
    return COMMIT_PROVIDER_OPTIONS.len;
}

pub fn settingsCommitProviderSelectedIndex(self: anytype) usize {
    for (COMMIT_PROVIDER_OPTIONS, 0..) |provider, index| {
        if (provider == self.app_config.commit_message_provider) return index;
    }
    return 0;
}

pub fn settingsCommitProviderLabel(option_index: usize) []const u8 {
    if (option_index >= COMMIT_PROVIDER_OPTIONS.len) return "Unknown provider";
    return switch (COMMIT_PROVIDER_OPTIONS[option_index]) {
        .auto => "Auto",
        .codex => "Codex / ChatGPT",
        .claude => "Claude",
        .cursor => "Cursor",
        .opencode => "OpenCode",
    };
}

fn settingsCommitModelOptions(self: anytype) []const ModelOption {
    const provider = self.app_config.commit_message_provider.fixed() orelse return &.{};
    return chat_threads.modelOptions(
        ModelOption,
        dbProviderForChatTitleProvider(provider),
        self.opencodeModelOptionsSnapshot(),
        self.codexModelOptionsSnapshot(),
        self.claudeModelOptionsSnapshot(),
        self.cursorModelOptionsSnapshot(),
        self.piModelOptionsSnapshot(),
        self.fxModelOptionsSnapshot(),
        self.grokModelOptionsSnapshot(),
        self.museModelOptionsSnapshot(),
        self.customAcpModelOptionsSnapshot(),
        self.antigravityModelOptionsSnapshot(),
    );
}

/// Row 0 is always "provider default" (an empty model); the provider's
/// catalog follows. Auto has no fixed provider, so only row 0 exists.
pub fn settingsCommitModelCount(self: anytype) usize {
    return 1 + settingsCommitModelOptions(self).len;
}

pub fn settingsCommitModelLabel(self: anytype, option_index: usize, buf: []u8) []const u8 {
    if (option_index == 0) {
        const provider = self.app_config.commit_message_provider.fixed() orelse return "Provider default";
        return std.fmt.bufPrint(buf, "Default ({s})", .{app_config.defaultFastModel(provider)}) catch "Provider default";
    }
    const options = settingsCommitModelOptions(self);
    if (option_index - 1 >= options.len) return "Unknown model";
    return options[option_index - 1].label;
}

pub fn settingsCommitModelSelectedIndex(self: anytype) ?usize {
    const selected = self.app_config.commit_message_model orelse return 0;
    if (selected.len == 0) return 0;
    for (settingsCommitModelOptions(self), 0..) |option, index| {
        const value = option.value orelse continue;
        if (std.mem.eql(u8, value, selected)) return index + 1;
    }
    return null;
}

pub fn settingsCommitModelSelectedLabel(self: anytype, buf: []u8) []const u8 {
    if (settingsCommitModelSelectedIndex(self)) |index| return settingsCommitModelLabel(self, index, buf);
    return self.app_config.commit_message_model orelse "Provider default";
}

pub fn selectSettingsCommitProvider(self: anytype, option_index: usize) void {
    if (option_index >= COMMIT_PROVIDER_OPTIONS.len) return;
    const provider = COMMIT_PROVIDER_OPTIONS[option_index];
    if (provider != self.app_config.commit_message_provider) {
        self.setCommitSettings(provider, null, null);
        switch (provider) {
            .auto => {},
            .codex => self.startCodexModelOptionsRefresh(),
            .claude => self.startClaudeModelOptionsRefresh(),
            .cursor => self.startCursorModelOptionsRefresh(),
            .opencode => self.startOpencodeModelOptionsRefresh(),
        }
    }
    self.settings_controller.commit_menu = null;
    self.settings_controller.commit_menu_hover_index = null;
    self.settings_controller.commit_model_menu_scroll = 0;
}

pub fn selectSettingsCommitModel(self: anytype, option_index: usize) void {
    const model: []const u8 = if (option_index == 0) "" else blk: {
        const options = settingsCommitModelOptions(self);
        if (option_index - 1 >= options.len) return;
        break :blk options[option_index - 1].value orelse return;
    };
    self.setCommitSettings(null, model, null);
    self.settings_controller.commit_menu = null;
    self.settings_controller.commit_menu_hover_index = null;
}

pub fn selectSettingsCommitAction(self: anytype, action: app_config.CommitDefaultAction) void {
    if (self.app_config.commit_default_action == action) return;
    self.setCommitSettings(null, null, action);
}

pub fn settingsNewChatProviderCount(self: anytype) usize {
    _ = self;
    return NEW_CHAT_PROVIDER_OPTIONS.len;
}

pub fn settingsNewChatProviderSelectedIndex(self: anytype) usize {
    for (NEW_CHAT_PROVIDER_OPTIONS, 0..) |provider, index| {
        if (provider == self.settings_controller.draft.new_chat_provider) return index;
    }
    return 0;
}

pub fn settingsNewChatProviderLabel(self: anytype, option_index: usize) []const u8 {
    _ = self;
    if (option_index >= NEW_CHAT_PROVIDER_OPTIONS.len) return "Unknown provider";
    return switch (NEW_CHAT_PROVIDER_OPTIONS[option_index]) {
        .codex => "Codex / ChatGPT",
        .claude => "Claude",
        .cursor => "Cursor",
        .opencode => "OpenCode",
        .pi => "Pi",
        .fx => "FX",
        .antigravity => "Antigravity",
        .grok => "Grok",
        .muse => "Muse",
        .custom_acp => "Custom ACP agent",
    };
}

fn settingsNewChatModelOptions(self: anytype) []const ModelOption {
    return chat_threads.modelOptions(
        ModelOption,
        dbProviderForChatProvider(self.settings_controller.draft.new_chat_provider),
        self.opencodeModelOptionsSnapshot(),
        self.codexModelOptionsSnapshot(),
        self.claudeModelOptionsSnapshot(),
        self.cursorModelOptionsSnapshot(),
        self.piModelOptionsSnapshot(),
        self.fxModelOptionsSnapshot(),
        self.grokModelOptionsSnapshot(),
        self.museModelOptionsSnapshot(),
        self.customAcpModelOptionsSnapshot(),
        self.antigravityModelOptionsSnapshot(),
    );
}

fn defaultNewChatModelRef(self: anytype, provider: app_config.ChatProvider) []const u8 {
    return switch (dbProviderForChatProvider(provider)) {
        .codex => self.cachedDefaultModelRefForProvider(.codex),
        .opencode => self.cachedDefaultModelRefForProvider(.opencode),
        .claude => provider_models.DEFAULT_CLAUDE_MODEL,
        .cursor => provider_models.DEFAULT_CURSOR_MODEL,
        .pi => provider_models.DEFAULT_PI_MODEL,
        .fx => provider_models.DEFAULT_FX_MODEL,
        .antigravity => provider_models.DEFAULT_ANTIGRAVITY_MODEL,
        .grok => provider_models.DEFAULT_GROK_MODEL,
        .muse => provider_models.DEFAULT_MUSE_MODEL,
        .custom_acp => if (self.customAcpModelOptionsSnapshot().len > 0) self.customAcpModelOptionsSnapshot()[0].value orelse "default" else "default",
    };
}

pub fn settingsNewChatModelRef(self: anytype) []const u8 {
    return self.settings_controller.new_chat_model orelse defaultNewChatModelRef(self, self.settings_controller.draft.new_chat_provider);
}

pub fn settingsNewChatModelCount(self: anytype) usize {
    return settingsNewChatModelOptions(self).len;
}

pub fn settingsNewChatModelLabel(self: anytype, option_index: usize) []const u8 {
    const options = settingsNewChatModelOptions(self);
    if (option_index >= options.len) return "Unknown model";
    return options[option_index].label;
}

pub fn settingsNewChatModelSelectedIndex(self: anytype) ?usize {
    const selected = self.settingsNewChatModelRef();
    for (settingsNewChatModelOptions(self), 0..) |option, index| {
        const value = option.value orelse continue;
        if (std.mem.eql(u8, value, selected)) return index;
    }
    return null;
}

pub fn settingsNewChatModelSelectedLabel(self: anytype) []const u8 {
    if (self.settingsNewChatModelSelectedIndex()) |index| return self.settingsNewChatModelLabel(index);
    const ref = self.settingsNewChatModelRef();
    // A built-in model the live catalog omits (Claude's `fable[1m]`) keeps its name.
    const provider = dbProviderForChatProvider(self.settings_controller.draft.new_chat_provider);
    return @import("provider_controller.zig").knownModelLabel(provider, settingsNewChatModelOptions(self), ref) orelse ref;
}

fn replaceSettingsNewChatModel(self: anytype, model_ref: []const u8) !void {
    const owned_model = try self.allocator.dupe(u8, model_ref);
    if (self.settings_controller.new_chat_model) |previous| self.allocator.free(previous);
    self.settings_controller.new_chat_model = owned_model;
}

fn selectedNewChatModelOption(self: anytype) ?ModelOption {
    const index = self.settingsNewChatModelSelectedIndex() orelse return null;
    const options = settingsNewChatModelOptions(self);
    if (index >= options.len) return null;
    return options[index];
}

fn reasoningValueMatches(value: []const u8, reasoning: app_config.ChatReasoning) bool {
    if (reasoning == .provider_default) return false;
    if (std.mem.eql(u8, value, reasoning.configValue())) return true;
    return reasoning == .xhigh and std.mem.eql(u8, value, "extra-high");
}

fn settingsNewChatReasoningSupported(self: anytype, reasoning: app_config.ChatReasoning) bool {
    if (reasoning == .provider_default) return true;
    const provider = self.settings_controller.draft.new_chat_provider;
    const option = selectedNewChatModelOption(self) orelse return false;
    if (reasoning == .minimal and (provider != .muse or option.value == null or !std.mem.eql(u8, option.value.?, "muse-ember-1.0"))) return false;
    return switch (provider) {
        .codex => blk: {
            const effort = provider_models.parseReasoningEffort(reasoning.configValue()) orelse break :blk false;
            break :blk provider_models.codexEffortSupported(option, option.value, effort);
        },
        .claude => blk: {
            if (!option.reasoning_supported) break :blk false;
            const values = option.claude_effort_values orelse provider_models.CLAUDE_STANDARD_EFFORT_VALUES[0..];
            for (values) |value| if (reasoningValueMatches(value, reasoning)) break :blk true;
            break :blk false;
        },
        .cursor => blk: {
            const values = option.cursor_reasoning_values orelse break :blk false;
            for (values) |value| if (reasoningValueMatches(value, reasoning)) break :blk true;
            break :blk false;
        },
        // Pi accepts Verde's standard effort tags as thinking levels.
        .pi => blk: {
            const effort = provider_models.parseReasoningEffort(reasoning.configValue()) orelse break :blk false;
            break :blk provider_models.piEffortSupported(effort);
        },
        // fx tiers, narrowed to the selected model's probed catalog.
        .fx => blk: {
            const effort = provider_models.parseReasoningEffort(reasoning.configValue()) orelse break :blk false;
            break :blk provider_models.fxEffortSupported(option, effort);
        },
        // agy thinking tiers, narrowed to the selected model's catalog.
        .antigravity => blk: {
            const effort = provider_models.parseReasoningEffort(reasoning.configValue()) orelse break :blk false;
            break :blk provider_models.antigravityEffortSupported(option.grok_effort_values, effort);
        },
        // grok accepts Verde effort tags up to xhigh (no max tier), narrowed
        // to the tiers the selected model's catalog lists.
        .grok => blk: {
            const effort = provider_models.parseReasoningEffort(reasoning.configValue()) orelse break :blk false;
            break :blk provider_models.grokEffortSupported(option.grok_effort_values, effort);
        },
        .muse => blk: {
            const effort = provider_models.parseReasoningEffort(reasoning.configValue()) orelse break :blk false;
            break :blk provider_models.museEffortSupported(option.value, effort);
        },
        .custom_acp => false,
        .opencode => blk: {
            if (!option.reasoning_supported) break :blk false;
            const values = option.reasoning_variant_keys orelse break :blk false;
            for (values) |value| if (reasoningValueMatches(value, reasoning)) break :blk true;
            break :blk false;
        },
    };
}

fn settingsNewChatReasoningOptionAt(self: anytype, option_index: usize) ?app_config.ChatReasoning {
    var visible_index: usize = 0;
    for (NEW_CHAT_REASONING_OPTIONS) |reasoning| {
        if (!settingsNewChatReasoningSupported(self, reasoning)) continue;
        if (visible_index == option_index) return reasoning;
        visible_index += 1;
    }
    return null;
}

pub fn settingsNewChatReasoningCount(self: anytype) usize {
    var count: usize = 0;
    for (NEW_CHAT_REASONING_OPTIONS) |reasoning| if (settingsNewChatReasoningSupported(self, reasoning)) {
        count += 1;
    };
    return count;
}

pub fn settingsNewChatReasoningLabel(self: anytype, option_index: usize) []const u8 {
    const reasoning = settingsNewChatReasoningOptionAt(self, option_index) orelse return "Unknown";
    return switch (reasoning) {
        .provider_default => "Default",
        .minimal => "Minimal",
        .low => "Low",
        .medium => "Medium",
        .high => "High",
        .xhigh => "Xhigh",
        .max => "Max",
        .ultra => "Ultra",
        .persistent => "Persistent",
    };
}

pub fn settingsNewChatReasoningSelectedIndex(self: anytype) usize {
    const selected = self.settings_controller.draft.new_chat_reasoning;
    var visible_index: usize = 0;
    for (NEW_CHAT_REASONING_OPTIONS) |reasoning| {
        if (!settingsNewChatReasoningSupported(self, reasoning)) continue;
        if (reasoning == selected) return visible_index;
        visible_index += 1;
    }
    return 0;
}

pub fn settingsNewChatReasoningSelectedLabel(self: anytype) []const u8 {
    return self.settingsNewChatReasoningLabel(self.settingsNewChatReasoningSelectedIndex());
}

pub fn settingsProviderForRow(row: usize) Provider {
    return dbProviderForChatProvider(PROVIDER_OPTIONS[row]);
}

pub fn settingsProviderEnabled(self: anytype, row: usize) bool {
    return !self.settings_controller.draft.disabled_providers[@backingInt(PROVIDER_OPTIONS[row])];
}

/// Flips one provider's availability. The last enabled provider stays on so
/// new chats always have somewhere to go.
pub fn toggleSettingsProviderEnabled(self: anytype, row: usize) void {
    if (row >= PROVIDER_OPTIONS.len) return;
    const draft = &self.settings_controller.draft;
    const slot = &draft.disabled_providers[@backingInt(PROVIDER_OPTIONS[row])];
    if (!slot.*) {
        var enabled_count: usize = 0;
        for (PROVIDER_OPTIONS) |candidate| {
            if (!draft.disabled_providers[@backingInt(candidate)]) enabled_count += 1;
        }
        if (enabled_count <= 1) {
            self.setSidebarNotice("At least one provider must stay enabled.");
            return;
        }
    }
    slot.* = !slot.*;
    if (slot.* and draft.new_chat_provider == PROVIDER_OPTIONS[row]) {
        for (NEW_CHAT_PROVIDER_OPTIONS, 0..) |candidate, index| {
            if (draft.disabled_providers[@backingInt(candidate)]) continue;
            // Commits the draft, including the flipped toggle.
            selectSettingsNewChatProvider(self, index);
            return;
        }
    }
    commitSettingsPreference(self);
}

pub fn selectSettingsNewChatProvider(self: anytype, option_index: usize) void {
    if (option_index >= NEW_CHAT_PROVIDER_OPTIONS.len) return;
    const provider = NEW_CHAT_PROVIDER_OPTIONS[option_index];
    if (provider != self.settings_controller.draft.new_chat_provider) {
        replaceSettingsNewChatModel(self, defaultNewChatModelRef(self, provider)) catch return;
        self.settings_controller.draft.new_chat_provider = provider;
        self.settings_controller.draft.new_chat_reasoning = .provider_default;
        switch (provider) {
            .codex => self.startCodexModelOptionsRefresh(),
            .pi => self.startPiModelOptionsRefresh(),
            .fx => self.startFxModelOptionsRefresh(),
            .antigravity => self.startAntigravityModelOptionsRefresh(),
            .grok => self.startGrokModelOptionsRefresh(),
            .muse => self.startMuseModelOptionsRefresh(),
            .custom_acp => {},
            .claude => self.startClaudeModelOptionsRefresh(),
            .cursor => self.startCursorModelOptionsRefresh(),
            .opencode => self.startOpencodeModelOptionsRefresh(),
        }
    }
    self.settings_controller.new_chat_provider_dropdown_open = false;
    self.settings_controller.new_chat_menu_hover_index = null;
    self.settings_controller.new_chat_model_menu_scroll = 0;
    commitSettingsPreference(self);
}

pub fn selectSettingsNewChatModel(self: anytype, option_index: usize) void {
    const options = settingsNewChatModelOptions(self);
    if (option_index >= options.len) return;
    const model_ref = options[option_index].value orelse return;
    replaceSettingsNewChatModel(self, model_ref) catch return;
    if (!settingsNewChatReasoningSupported(self, self.settings_controller.draft.new_chat_reasoning)) {
        self.settings_controller.draft.new_chat_reasoning = .provider_default;
    }
    self.settings_controller.new_chat_model_dropdown_open = false;
    self.settings_controller.new_chat_menu_hover_index = null;
    commitSettingsPreference(self);
}

pub fn selectSettingsNewChatReasoning(self: anytype, option_index: usize) void {
    const reasoning = settingsNewChatReasoningOptionAt(self, option_index) orelse return;
    self.settings_controller.draft.new_chat_reasoning = reasoning;
    self.settings_controller.new_chat_reasoning_dropdown_open = false;
    self.settings_controller.new_chat_menu_hover_index = null;
    commitSettingsPreference(self);
}

fn providerInstallShell(provider: app_config.ChatProvider) ?[]const u8 {
    if (@import("builtin").os.tag == .windows) return headless.provider_install.installShellWindows(providerProtocol(provider));
    return headless.provider_install.installShell(providerProtocol(provider));
}

/// Install/sign-in commands run in a workspace terminal: bash on Linux and
/// macOS, PowerShell on Windows.
pub fn providerTerminalSupported() bool {
    return switch (@import("builtin").os.tag) {
        .linux, .macos, .windows => true,
        else => false,
    };
}

fn providerProtocol(provider: app_config.ChatProvider) headless.provider_types.Provider {
    return switch (provider) {
        .codex => .codex,
        .claude => .claude,
        .cursor => .cursor,
        .opencode => .opencode,
        .pi => .pi,
        .fx => .fx,
        .antigravity => .antigravity,
        .grok => .grok,
        .muse => .muse,
        .custom_acp => .custom_acp,
    };
}

fn providerLoginTerminalLabel(provider: app_config.ChatProvider) []const u8 {
    return switch (provider) {
        .codex => "Sign in to Codex",
        .claude => "Sign in to Claude",
        .cursor => "Sign in to Cursor",
        .opencode => "Sign in to OpenCode",
        .pi => "Sign in to Pi",
        .fx => "Sign in to FX",
        .antigravity => "Sign in to Antigravity",
        .grok => "Sign in to Grok",
        .muse => "Sign in to Muse",
        .custom_acp => "Sign in to custom ACP agents",
    };
}

fn providerInstallTerminalLabel(provider: app_config.ChatProvider, missing: bool) []const u8 {
    if (missing) return switch (provider) {
        .codex => "Install Codex",
        .claude => "Install Claude",
        .cursor => "Install Cursor",
        .opencode => "Install OpenCode",
        .pi => "Install Pi",
        .fx => "Install FX",
        .antigravity => "Install Antigravity",
        .grok => "Install Grok",
        .muse => "Install Muse",
        .custom_acp => "Install custom ACP agents",
    };
    return switch (provider) {
        .codex => "Update Codex",
        .claude => "Update Claude",
        .cursor => "Update Cursor",
        .opencode => "Update OpenCode",
        .pi => "Update Pi",
        .fx => "Update FX",
        .antigravity => "Update Antigravity",
        .grok => "Update Grok",
        .muse => "Update Muse",
        .custom_acp => "Update custom ACP agents",
    };
}

/// Opens an update in a workspace terminal. A missing CLI uses the official
/// installer. An installed CLI uses the package manager that owns that PATH
/// copy, so a mise or npm binary is not replaced by the curl installer.
pub fn installSettingsProvider(self: anytype, row: usize) void {
    if (row >= PROVIDER_OPTIONS.len) return;
    const provider = PROVIDER_OPTIONS[row];
    const installed = dbProviderForChatProvider(provider);
    const snapshot = self.providerReadinessSnapshot();
    const missing = snapshot.forProvider(installed) == .missing;
    if (!missing and snapshot.packageManagedForProvider(installed) and snapshot.updateShellForProvider(installed).len == 0) {
        self.setSidebarNotice("This copy is managed by another tool. Update it there so Verde keeps using the same binary.");
        self.markDirty();
        return;
    }
    const custom = if (missing) "" else snapshot.updateShellForProvider(installed);
    const shell = if (custom.len > 0) custom else providerInstallShell(provider) orelse {
        // No native Windows installer upstream (FX, Muse): point at the guide
        // rather than offering a bash one-liner PowerShell cannot run.
        var notice_buf: [160]u8 = undefined;
        self.setSidebarNotice(std.fmt.bufPrint(&notice_buf, "{s} has no Windows installer yet. See the setup guide.", .{providerDisplayName(provider)}) catch "No Windows installer for this provider yet.");
        self.markDirty();
        return;
    };
    if (!providerTerminalSupported()) {
        self.setSidebarNotice(if (self.setClipboardText(shell))
            "Install command copied. Run it in a terminal on this machine."
        else
            "Could not copy the install command.");
        return;
    }
    // Installs run in the provider dialog's own terminal, which needs no
    // workspace and rechecks the row when the command exits. Updates keep
    // using a workspace terminal when one exists, so the output stays around.
    if (missing or self.project_controller.projects.items.len == 0) {
        self.openProviderSetupCommand(installed, if (missing) .install else .update, shell);
        return;
    }
    startProviderInstallTerminal(self, provider, shell, missing, false) catch |err| {
        log.warn("failed to open provider installer terminal: {s}", .{@errorName(err)});
        self.setSidebarNotice("Could not open a terminal for the provider installer.");
        self.markDirty();
    };
}

/// The provider CLI update toast for this frame: the first enabled,
/// installed provider (Settings order) whose CLI is older than its published
/// release and that the user has not dismissed this session. Hidden while a
/// modal owns the window so its clicks cannot land underneath.
pub fn providerUpdateToastView(self: anytype) ?provider_controller.UpdateToastView {
    if (self.settings_controller.modal_visible or
        self.settings_controller.provider_onboarding_visible or
        self.settings_controller.mcp_onboarding_visible or
        self.settings_controller.folder_access_onboarding_visible) return null;
    const snapshot = self.providerReadinessSnapshot();
    const dismissed = &self.provider_controller.update_toast.dismissed;
    var view: ?provider_controller.UpdateToastView = null;
    for (PROVIDER_OPTIONS) |option| {
        if (!self.app_config.isProviderEnabled(option)) continue;
        const provider = dbProviderForChatProvider(option);
        if (dismissed[@backingInt(provider)]) continue;
        if (snapshot.releaseForProvider(provider) != .available) continue;
        if (!snapshot.installedForProvider(provider)) continue;
        if (view) |*first| {
            first.more += 1;
            continue;
        }
        view = .{
            .provider = provider,
            .name = provider_setup.displayName(provider),
            .installed = snapshot.versions[@backingInt(provider)],
            .latest = snapshot.latest_versions[@backingInt(provider)],
        };
    }
    return view;
}

/// × on the update toast: hide it for this provider until Verde restarts.
pub fn dismissProviderUpdateToast(self: anytype) void {
    const view = providerUpdateToastView(self) orelse return;
    self.provider_controller.update_toast.dismissed[@backingInt(view.provider)] = true;
    self.markDirty();
}

/// Update on the toast: the same command Settings > Providers > Update runs.
/// The toast steps aside for that provider; the recheck after the command
/// exits clears the release state if the update took.
pub fn updateProviderFromToast(self: anytype) void {
    const view = providerUpdateToastView(self) orelse return;
    self.provider_controller.update_toast.dismissed[@backingInt(view.provider)] = true;
    const row = for (PROVIDER_OPTIONS, 0..) |option, index| {
        if (dbProviderForChatProvider(option) == view.provider) break index;
    } else return;
    installSettingsProvider(self, row);
    self.markDirty();
}

/// Providers whose installed CLI is older than its published release and
/// that Update can act on: enabled, installed, and not owned by a tool Verde
/// cannot drive. Settings order.
fn providerUpdateCandidates(self: anytype, snapshot: *const provider_controller.ProviderReadinessSnapshot, out: *[PROVIDER_OPTIONS.len]app_config.ChatProvider) []const app_config.ChatProvider {
    var count: usize = 0;
    for (PROVIDER_OPTIONS) |option| {
        if (!self.app_config.isProviderEnabled(option)) continue;
        const provider = dbProviderForChatProvider(option);
        if (snapshot.releaseForProvider(provider) != .available) continue;
        if (!snapshot.installedForProvider(provider)) continue;
        if (snapshot.packageManagedForProvider(provider) and snapshot.updateShellForProvider(provider).len == 0) continue;
        if (snapshot.updateShellForProvider(provider).len == 0 and providerInstallShell(option) == null) continue;
        out[count] = option;
        count += 1;
    }
    return out[0..count];
}

/// How many providers Settings > Providers > Update all would update.
pub fn providerUpdatesAvailableCount(self: anytype) usize {
    const snapshot = self.providerReadinessSnapshot();
    var buf: [PROVIDER_OPTIONS.len]app_config.ChatProvider = undefined;
    return providerUpdateCandidates(self, &snapshot, &buf).len;
}

/// Settings > Providers > Update all: runs every outdated provider's own
/// Update command, one after another, in a single terminal. A failure does
/// not stop the rest; the terminal exits non-zero if any failed.
pub fn updateAllSettingsProviders(self: anytype) void {
    const snapshot = self.providerReadinessSnapshot();
    var buf: [PROVIDER_OPTIONS.len]app_config.ChatProvider = undefined;
    const providers = providerUpdateCandidates(self, &snapshot, &buf);
    if (providers.len == 0) {
        self.setSidebarNotice("Every provider is already up to date.");
        self.markDirty();
        return;
    }
    if (providers.len == 1) {
        for (PROVIDER_OPTIONS, 0..) |option, row| if (option == providers[0]) return installSettingsProvider(self, row);
    }
    const windows = @import("builtin").os.tag == .windows;
    var shell_buf: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&shell_buf);
    var overflow = false;
    if (!windows) writer.writeAll("failed=0") catch {
        overflow = true;
    };
    for (providers) |option| {
        const provider = dbProviderForChatProvider(option);
        const custom = snapshot.updateShellForProvider(provider);
        const shell = if (custom.len > 0) custom else providerInstallShell(option).?;
        const name = providerDisplayName(option);
        // Each command runs in its own subshell so an `exit` in one installer
        // cannot end the run before the next provider.
        if (windows) {
            writer.print("{s}Write-Host '==> Updating {s}'; & {{ {s} }}", .{ if (writer.end == 0) "" else "; ", name, shell }) catch {
                overflow = true;
            };
        } else {
            writer.print("; echo; echo '==> Updating {s}'; ( {s} ) || {{ failed=1; echo '==> {s} update failed'; }}", .{ name, shell, name }) catch {
                overflow = true;
            };
        }
    }
    if (!windows) writer.writeAll("; exit $failed") catch {
        overflow = true;
    };
    const combined = writer.buffered();
    if (overflow) {
        self.setSidebarNotice("Too many provider updates to run together. Update them one at a time.");
        self.markDirty();
        return;
    }
    for (providers) |option| self.provider_controller.update_toast.dismissed[@backingInt(dbProviderForChatProvider(option))] = true;
    if (!providerTerminalSupported()) {
        self.setSidebarNotice(if (self.setClipboardText(combined))
            "Update command copied. Run it in a terminal on this machine."
        else
            "Could not copy the update command.");
        return;
    }
    if (self.project_controller.projects.items.len == 0) {
        self.openProviderSetupCommand(dbProviderForChatProvider(providers[0]), .update, combined);
        return;
    }
    startProviderTerminal(self, providers[0], combined, false, false, true) catch |err| {
        log.warn("failed to open provider update terminal: {s}", .{@errorName(err)});
        self.setSidebarNotice("Could not open a terminal for the provider updates.");
        self.markDirty();
    };
}

/// First-run checklist button: the same Install / Sign in path as the
/// Settings > Providers row. When that opens a terminal, the checklist steps
/// aside so the terminal is visible; it reappears on the next readiness check
/// if no provider is ready yet.
pub fn runProviderOnboardingAction(self: anytype, provider: Provider) void {
    const row = for (PROVIDER_OPTIONS, 0..) |option, index| {
        if (dbProviderForChatProvider(option) == provider) break index;
    } else return;
    _ = row;
    // The dialog runs the command in its own inline terminal, so this works
    // before any workspace exists and the user never leaves the checklist.
    switch (provider_setup.readinessSnapshot(self).forProvider(provider)) {
        .missing, .signed_out, .unavailable => provider_setup.start(self, provider),
        .ready, .checking => {},
    }
    self.markDirty();
}

pub fn loginSettingsProvider(self: anytype, row: usize) void {
    if (row >= PROVIDER_OPTIONS.len) return;
    loginProvider(self, PROVIDER_OPTIONS[row]);
}

/// Opens the provider's own sign-in command in the provider dialog's setup
/// terminal, which works before any workspace exists. The CLI owns the flow
/// (browser OAuth, device code, or a TUI `/login`); the dialog rechecks
/// readiness when the command exits and closes once the provider is ready.
pub fn loginProvider(self: anytype, provider: app_config.ChatProvider) void {
    const shell = headless.provider_install.loginShell(providerProtocol(provider));
    if (!providerTerminalSupported()) {
        self.setSidebarNotice(if (self.setClipboardText(shell))
            "Sign-in command copied. Run it in a terminal on this machine."
        else
            "Could not copy the sign-in command.");
        return;
    }
    self.openProviderSetupCommand(dbProviderForChatProvider(provider), .sign_in, shell);
}

fn startProviderInstallTerminal(self: anytype, provider: app_config.ChatProvider, shell: []const u8, missing: bool, login: bool) !void {
    return startProviderTerminal(self, provider, shell, missing, login, false);
}

fn startProviderTerminal(self: anytype, provider: app_config.ChatProvider, shell: []const u8, missing: bool, login: bool, all: bool) !void {
    if (self.project_controller.projects.items.len == 0) return error.NoProjectSelected;
    self.ensureCurrentProjectWorkspace();
    const project_index = self.project_controller.selected_index;
    const dock_id = try self.createProjectTerminalDock(project_index);
    errdefer _ = self.project_controller.projects.items[project_index].removeTerminalDockById(self.allocator, dock_id);
    var dock = self.projectTerminalDockMutable(project_index, dock_id) orelse return error.NoProjectSelected;
    const project_path = self.project_controller.projects.items[project_index].path;
    // Windows: -ExecutionPolicy Bypass lets the upstream `irm … | iex`
    // installers run on a default-policy machine, scoped to this process.
    const command: []const []const u8 = if (@import("builtin").os.tag == .windows)
        &.{ "powershell.exe", "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", shell }
    else
        &.{ "bash", "-lc", shell };
    try dock.restartWithProfilePersistent(self.allocator, project_path, .{
        .kind = .custom,
        .label = if (all) "Update providers" else if (login) providerLoginTerminalLabel(provider) else providerInstallTerminalLabel(provider, missing),
        .command = command,
    }, self.storage.pref_path, dock_id);

    var layout = &self.project_controller.projects.items[project_index].workspace_layout;
    const pane_id = try layout.ensureTerminalPane(self.allocator, dock_id);
    const pane = layout.paneByIdMutable(pane_id) orelse return error.TerminalPaneUnavailable;
    switch (pane.ref) {
        .terminal => |*terminal_ref| terminal_ref.purpose = .editor,
        else => return error.TerminalPaneUnavailable,
    }
    layout.focusCreatedPane(pane_id, self.workspaceScrollingStripActive(layout));
    dock = self.projectTerminalDockMutable(project_index, dock_id) orelse return error.NoProjectSelected;
    dock.visible = false;
    if (dock.activePane()) |leaf| leaf.revive_policy = .attach_only;

    self.cancelSettingsModal();
    self.requestTerminalDockFocus(dock_id);
    self.settings_controller.provider_install_terminal = .{
        .project_index = project_index,
        .dock_id = dock_id,
        .provider = provider,
        .missing = missing,
        .login = login,
        .all = all,
    };
    self.setSidebarNotice(if (all)
        "Provider updates opened in a terminal. Verde checks again when they finish."
    else if (login)
        "Sign-in opened in a terminal. Verde checks again when it exits."
    else
        "Installer opened in a terminal. Check providers again when it finishes.");
    self.noteTerminalInputActivity();
    self.markDirty();
}

/// Settings > Usage refresh: asks the daemon to bypass its short cache.
pub fn refreshProviderUsage(self: anytype) void {
    self.settings_controller.usage.start(self.storage.pref_path, true);
    self.markDirty();
}

pub fn startUpdateCheck(self: anytype) void {
    self.settings_controller.update.start();
    self.markDirty();
}

pub fn startAutomaticUpdateCheck(self: anytype) void {
    // Finish or roll back any interrupted self-update before starting checks.
    update_installer.recoverPendingUpdateForCurrentExecutable(self.allocator);
    // Surface any saved Windows swap failure from the previous launch.
    if (@import("builtin").os.tag == .windows and update_installer.ENABLE_WINDOWS_SELF_UPDATE) {
        if (update_installer.consumeSavedUpdateErrorAlloc(self.allocator, null)) |saved_err| {
            defer self.allocator.free(saved_err);
            self.settings_controller.update.self_update.setSavedStartupFailure(saved_err);
            self.setSidebarNotice(saved_err);
            self.markDirty();
        }
    }
    // Remote access version sync runs on its own worker; startup never waits.
    self.settings_controller.remote_access.startStartup(self.storage.pref_path);
    self.settings_controller.package_update_probe.start();
    if (self.app_config.check_for_updates_automatically) self.startUpdateCheck();
}

pub fn pollUpdateCheck(self: anytype) void {
    const now_ms = @import("platform_runtime").unixTimestampMs();
    const machines_visible = self.settings_controller.modal_visible and self.settings_controller.active_category == .connections;
    const focused = self.window_input_focus;
    const gained_focus = focused and !self.settings_controller.last_window_focused;
    self.settings_controller.last_window_focused = focused;
    if (gained_focus) {
        if (self.settings_controller.remote_access.onWindowFocusGained(self.storage.pref_path)) self.markDirty();
        self.settings_controller.phone.onWindowFocusGained(self.storage.pref_path, machines_visible, now_ms);
    }
    if (self.settings_controller.phone.poll(now_ms, machines_visible)) self.markDirty();
    const usage_visible = self.settings_controller.modal_visible and self.settings_controller.active_category == .usage;
    if (self.settings_controller.usage.poll(now_ms, usage_visible)) self.markDirty();
    pollRemoteAccess(self);
    const previous = self.settings_controller.update.status;
    self.settings_controller.update.poll();
    if (self.settings_controller.update.status != previous) self.markDirty();
    if (syncPackageUpdateProbe(self)) self.markDirty();

    const finished = self.settings_controller.update.self_update.poll();
    const snap = self.settings_controller.update.self_update.snapshot();
    if (finished or snap.phase != self.settings_controller.self_update_last_phase or snap.bytes_done != self.settings_controller.self_update_last_bytes) {
        self.settings_controller.self_update_last_phase = snap.phase;
        self.settings_controller.self_update_last_bytes = snap.bytes_done;
        self.markDirty();
    }
    if (snap.phase == .ready_to_restart and !self.settings_controller.update_exit_requested and !self.settings_controller.update_waiting_for_user_restart) {
        if (hasActiveWorkBlockingAutoRestart(self)) {
            self.settings_controller.update_waiting_for_user_restart = true;
            self.markDirty();
        } else {
            self.settings_controller.update_relaunch_pending = true;
            self.settings_controller.update_exit_requested = true;
            self.markDirty();
        }
    }
}

/// Returns true when active in-window work (an answering chat, live voice,
/// or an in-progress provider setup/install) would be interrupted by an
/// automatic restart. When true, the update finishes installing on disk and
/// waits on "Restart to update" so the user decides when to restart.
pub fn hasActiveWorkBlockingAutoRestart(self: anytype) bool {
    for (self.project_controller.projects.items) |*project| {
        for (project.threads.items) |*thread| {
            const send = thread.send_state;
            if (send.status == .pending or
                send.active_turn_id != null or
                send.daemon_turn_id != null or
                send.acceptance_pending)
            {
                return true;
            }
        }
    }
    if (self.live_voice.engine != null) return true;
    const setup = &self.settings_controller.provider_setup;
    if (setup.status == .running) return true;
    if (setup.engine_active and !provider_setup.isTerminalPhase(setup.engine_snapshot.phase)) return true;
    if (self.settings_controller.provider_install_terminal != null) return true;
    return false;
}

/// Explicitly restarts into an already-installed update (used when auto-restart
/// waited for the user because active work was running).
pub fn restartForInstalledUpdate(self: anytype) void {
    const snap = self.settings_controller.update.self_update.snapshot();
    if (snap.phase != .ready_to_restart) return;
    self.settings_controller.update_waiting_for_user_restart = false;
    self.settings_controller.update_relaunch_pending = true;
    self.settings_controller.update_exit_requested = true;
    self.markDirty();
}

/// Quiet shell update notice state rendered in the top workspace strip.
pub const UpdateShellNoticeKind = enum {
    hidden,
    ready,
    running,
    ready_to_restart,
    failed,
};

pub const UpdateShellNotice = struct {
    kind: UpdateShellNoticeKind = .hidden,
    version: []const u8 = "",
    bytes_done: u64 = 0,
    bytes_total: ?u64 = null,
    can_cancel: bool = false,
    exchanging: bool = false,
    failure_text: []const u8 = "",
};

pub fn updateShellNotice(self: anytype) UpdateShellNotice {
    const snap = self.settings_controller.update.self_update.snapshot();
    if (snap.phase.isRunning()) {
        return .{
            .kind = .running,
            .version = snap.target_version,
            .bytes_done = snap.bytes_done,
            .bytes_total = snap.bytes_total,
            .can_cancel = snap.phase.canCancel(),
            .exchanging = snap.phase == .exchanging,
        };
    }
    if (snap.phase == .ready_to_restart) {
        if (self.settings_controller.update_waiting_for_user_restart) {
            return .{
                .kind = .ready_to_restart,
                .version = snap.target_version,
                .can_cancel = false,
                .exchanging = false,
            };
        }
        return .{
            .kind = .running,
            .version = snap.target_version,
            .can_cancel = false,
            .exchanging = true,
        };
    }
    if (snap.phase == .failed) {
        return .{
            .kind = .failed,
            .version = snap.target_version,
            .failure_text = if (snap.saved_error.len > 0)
                snap.saved_error
            else if (snap.failure) |f|
                f.plainSentence()
            else
                update_installer.Failure.install_failed.plainSentence(),
        };
    }
    if (self.settings_controller.update.status != .update_available) return .{};
    const release = self.settings_controller.update.release orelse return .{};
    if (self.app_config.dismissed_update_version) |dismissed| {
        if (std.mem.eql(u8, dismissed, release.version)) return .{};
    }
    // Only show the quiet one-button notice when one-click self-update is eligible.
    const elig = self.settings_controller.update_eligibility;
    if (elig != .self_updatable) return .{};
    if (release.asset_name == null or release.asset_url == null or release.checksums_url == null) return .{};
    return .{
        .kind = .ready,
        .version = release.version,
    };
}

/// Dismisses the quiet update notice until a newer version is announced.
pub fn dismissUpdateNotice(self: anytype) void {
    const snap = self.settings_controller.update.self_update.snapshot();
    if (snap.phase == .failed or snap.phase == .cancelled) {
        self.settings_controller.update.self_update.resetIdle();
        self.settings_controller.self_update_last_phase = .idle;
    }
    if (self.settings_controller.update.release) |release| {
        if (self.app_config.dismissed_update_version) |old| self.allocator.free(old);
        self.app_config.dismissed_update_version = self.allocator.dupe(u8, release.version) catch null;
        if (self.settings_controller.persist_to_disk) {
            if (app_config.saveAppConfig(self.allocator, &self.app_config)) |_| {
                self.app_config_file_mtime = app_config.configFileMtime(self.allocator) catch self.app_config_file_mtime;
            } else |err| {
                log.warn("failed to persist dismissed update version: {s}", .{@errorName(err)});
            }
        }
    }
    self.markDirty();
}

/// Cancels an active in-process self-update if it has not entered `.exchanging`.
pub fn cancelSelfUpdate(self: anytype) void {
    self.settings_controller.update.self_update.cancel();
    self.markDirty();
}

/// Spawns the newly installed Verde (or the small Windows swap helper) right
/// before the exiting process shuts down. Returns false if the new process
/// could not be started so the caller keeps the old Verde open instead of
/// closing into nothing.
pub fn spawnRelaunchIfRequested(self: anytype) bool {
    if (!self.settings_controller.update_relaunch_pending) return true;
    self.settings_controller.update_relaunch_pending = false;
    if (@import("builtin").os.tag == .windows and update_installer.ENABLE_WINDOWS_SELF_UPDATE) {
        if (self.settings_controller.update.self_update.windowsSwapPlan()) |plan| {
            update_installer.spawnWindowsSwapHelper(self.allocator, plan) catch |err| {
                log.warn("failed to launch Windows update swap helper: {s}", .{@errorName(err)});
                const msg = "The update could not be started. Your current version is still open.";
                self.settings_controller.update.self_update.setSavedStartupFailure(msg);
                self.setSidebarNotice(msg);
                self.markDirty();
                return false;
            };
            return true;
        }
    }
    const path = self.settings_controller.update.self_update.relaunchPath();
    update_installer.spawnRelaunch(self.allocator, path) catch |err| {
        log.warn("failed to relaunch updated Verde: {s}", .{@errorName(err)});
        const msg = "The update was installed, but Verde couldn't restart automatically. Please reopen Verde.";
        self.settings_controller.update.self_update.setSavedStartupFailure(msg);
        self.setSidebarNotice(msg);
        self.markDirty();
        return false;
    };
    return true;
}

/// Copies finished Remote access work and points phone pairing at its origin.
fn pollRemoteAccess(self: anytype) void {
    const controller = &self.settings_controller;
    if (controller.remote_access.poll()) self.markDirty();
    // The gateway serves this desktop's own daemon, so paired devices stay
    // listed; only the origin phones are given changes. Keeping the active QR
    // across a single missed check prevents transient blips from wiping it.
    if (controller.phone.useRemoteAccessState(controller.remote_access.origin(), controller.remote_access.originKeepingRecheck())) self.markDirty();
}

/// Copies a finished package-ownership probe into the settings fields.
/// Returns true when the visible state changed.
fn syncPackageUpdateProbe(self: anytype) bool {
    const controller = &self.settings_controller;
    const status = controller.package_update_probe.status();
    if (status == controller.package_update_synced_status) return false;
    controller.package_update_synced_status = status;
    controller.package_update_check_failed = status == .failed;
    controller.package_update_command = if (status == .done) controller.package_update_probe.command else null;
    controller.update_eligibility = if (status == .done) controller.package_update_probe.eligibility() else .unknown;
    return true;
}

fn packageUpdatePending(self: anytype) bool {
    return switch (self.settings_controller.package_update_probe.status()) {
        .idle, .running => true,
        .done, .failed => false,
    };
}

pub fn installAvailableUpdate(self: anytype) void {
    const snap = self.settings_controller.update.self_update.snapshot();
    if (snap.phase == .failed and snap.failure == .mixed_install_needs_reinstall) {
        self.setSidebarNotice(if (self.setClipboardText(update_installer.REINSTALL_COMMAND))
            "Install command copied. Run it in your terminal, then reopen Verde."
        else
            "Could not copy the install command.");
        self.markDirty();
        return;
    }
    if (snap.phase == .ready_to_restart and self.settings_controller.update_waiting_for_user_restart) {
        restartForInstalledUpdate(self);
        return;
    }
    if (snap.phase.canCancel()) {
        cancelSelfUpdate(self);
        return;
    }
    if (snap.phase.isRunning() or snap.phase == .ready_to_restart) return;

    if (self.settings_controller.update_installer_started) {
        _ = focusUpdateInstallerTerminal(self);
        return;
    }
    // Until ownership is known, the updater could clobber a package install.
    if (packageUpdatePending(self)) return;
    if (self.settings_controller.package_update_check_failed) return;
    if (self.settings_controller.package_update_command) |command| {
        const copied_msg = if (std.mem.startsWith(u8, command, "npm ") or std.mem.startsWith(u8, command, "brew "))
            "Update command copied. Run it in your terminal."
        else
            "Update command copied. Run it in your terminal; AUR packages require yay or paru.";
        self.setSidebarNotice(if (self.setClipboardText(command))
            copied_msg
        else
            "Could not copy the update command.");
        return;
    }
    const use_self_update = update_installer.isSelfUpdateEnabledForOs(@import("builtin").os.tag);
    if (use_self_update) {
        switch (self.settings_controller.update_eligibility) {
            .read_only => {
                self.setSidebarNotice(update_installer.Failure.permission_denied.plainSentence());
                self.markDirty();
                return;
            },
            .build_folder => {
                self.setSidebarNotice("This copy is running from a build folder. Rebuild it to update.");
                self.markDirty();
                return;
            },
            .unsupported => {
                self.setSidebarNotice("This copy was not installed by Verde's installer. Update it the way you installed it.");
                self.markDirty();
                return;
            },
            else => {},
        }
        const release = self.settings_controller.update.release orelse return;
        const asset_name = release.asset_name orelse {
            self.setSidebarNotice("This release does not include an installer for this system.");
            self.markDirty();
            return;
        };
        const asset_url = release.asset_url orelse {
            self.setSidebarNotice("This release does not include a download link for this system.");
            self.markDirty();
            return;
        };
        const checksums_url = release.checksums_url orelse {
            self.setSidebarNotice("This release is missing its checksum file. Your current version was not changed.");
            self.markDirty();
            return;
        };
        self.settings_controller.update_waiting_for_user_restart = false;
        self.settings_controller.update.self_update.start(self.allocator, .{
            .current_version = updater.State.installedVersion(),
            .target_version = release.version,
            .asset_name = asset_name,
            .asset_url = asset_url,
            .checksums_url = checksums_url,
            .allow_loopback_http = updater.loopbackApiOverride() != null,
        }) catch |err| {
            log.warn("failed to start in-process self-update: {s}", .{@errorName(err)});
            self.setSidebarNotice(update_installer.Failure.install_failed.plainSentence());
        };
        self.markDirty();
        return;
    }
    if (@import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos) {
        startUpdateTerminal(self) catch |err| {
            log.warn("failed to open update terminal: {s}", .{@errorName(err)});
            self.setSidebarNotice("Could not open updater terminal. Run the install command from verdeai.dev in your terminal.");
            self.markDirty();
        };
        return;
    }
    const launch = update_installer.launch(self.allocator) catch |err| {
        log.warn("failed to launch update installer: {s}", .{@errorName(err)});
        const url = self.settings_controller.update.downloadUrl() orelse updater.State.releasesUrl();
        utils.openUrlInDefaultBrowser(self.allocator, url) catch {
            self.setSidebarNotice("Could not start the installer or open the release download.");
            return;
        };
        self.setSidebarNotice("Could not start the installer; opened the release download instead.");
        return;
    };
    self.settings_controller.update_installer_started = true;
    self.settings_controller.update_exit_requested = launch == .started_and_exit_required;
    self.setSidebarNotice(if (self.settings_controller.update_exit_requested)
        "Restarting to install the Verde update…"
    else
        "Verde update installer started. Restart Verde when it completes.");
    self.markDirty();
}

pub fn updateInstallerButtonEnabled(self: anytype) bool {
    const snap = self.settings_controller.update.self_update.snapshot();
    if (snap.phase.canCancel()) return true;
    if (snap.phase == .ready_to_restart) return self.settings_controller.update_waiting_for_user_restart;
    if (snap.phase == .exchanging) return false;
    if (snap.phase == .failed) {
        if (snap.failure == .mixed_install_needs_reinstall) return true;
        return self.settings_controller.update.release != null;
    }

    if (packageUpdatePending(self)) return false;
    if (self.settings_controller.package_update_check_failed) return false;
    if (self.settings_controller.package_update_command != null) return true;
    const use_self_update = update_installer.isSelfUpdateEnabledForOs(@import("builtin").os.tag);
    if (use_self_update) {
        switch (self.settings_controller.update_eligibility) {
            .read_only, .build_folder, .unsupported => return false,
            else => {},
        }
    }
    if (self.settings_controller.update.status != .update_available) return false;
    return !self.settings_controller.update_installer_started or self.settings_controller.update_installer_terminal != null;
}

pub fn updateInstallerButtonLabel(self: anytype) []const u8 {
    const snap = self.settings_controller.update.self_update.snapshot();
    if (snap.phase.canCancel()) return "Cancel";
    if (snap.phase == .exchanging) return "Installing…";
    if (snap.phase == .ready_to_restart) {
        return if (self.settings_controller.update_waiting_for_user_restart)
            "Restart to update"
        else
            "Restarting…";
    }
    if (snap.phase == .failed) {
        return if (snap.failure == .mixed_install_needs_reinstall)
            "Copy install command"
        else
            "Try again";
    }

    if (packageUpdatePending(self)) return "Checking install…";
    if (self.settings_controller.package_update_check_failed) return "Install check failed";
    if (self.settings_controller.package_update_command != null) return "Copy update command";
    const use_self_update = update_installer.isSelfUpdateEnabledForOs(@import("builtin").os.tag);
    if (use_self_update) {
        switch (self.settings_controller.update_eligibility) {
            .read_only => return "Admin update required",
            .build_folder => return "Rebuild to update",
            .unsupported => return "Manual update required",
            else => {},
        }
    }
    if (self.settings_controller.update_installer_terminal) |update_terminal| {
        return switch (update_terminal.status) {
            .running => "Updating — view terminal",
            .succeeded => "Installed — restart Verde",
            .failed => "Update failed — view terminal",
        };
    }
    if (self.settings_controller.update_installer_started) return "Installer started";
    if (self.settings_controller.update.status == .update_available) {
        return if (use_self_update) "Restart to update" else "Install update";
    }
    return "No update available";
}

fn startUpdateTerminal(self: anytype) !void {
    const launcher = try update_installer.launcherPathAlloc(self.allocator);
    defer self.allocator.free(launcher);
    const command: []const []const u8 = &.{ launcher, "update" };
    if (self.project_controller.projects.items.len == 0) return error.NoProjectSelected;
    self.ensureCurrentProjectWorkspace();

    const project_index = self.project_controller.selected_index;
    const dock_id = try self.createProjectTerminalDock(project_index);
    errdefer _ = self.project_controller.projects.items[project_index].removeTerminalDockById(self.allocator, dock_id);
    var dock = self.projectTerminalDockMutable(project_index, dock_id) orelse return error.NoProjectSelected;
    const project_path = self.project_controller.projects.items[project_index].path;
    try dock.restartWithProfilePersistent(self.allocator, project_path, .{
        .kind = .custom,
        .label = "Update Verde",
        .command = command,
    }, self.storage.pref_path, dock_id);

    var layout = &self.project_controller.projects.items[project_index].workspace_layout;
    const pane_id = try layout.ensureTerminalPane(self.allocator, dock_id);
    const pane = layout.paneByIdMutable(pane_id) orelse return error.TerminalPaneUnavailable;
    switch (pane.ref) {
        .terminal => |*terminal_ref| terminal_ref.purpose = .editor,
        else => return error.TerminalPaneUnavailable,
    }
    layout.focusCreatedPane(pane_id, self.workspaceScrollingStripActive(layout));
    dock = self.projectTerminalDockMutable(project_index, dock_id) orelse return error.NoProjectSelected;
    dock.visible = false;
    // Reopening a saved terminal must never run the installer again.
    if (dock.activePane()) |leaf| leaf.revive_policy = .attach_only;

    self.settings_controller.update_installer_started = true;
    self.settings_controller.update_installer_terminal = .{
        .project_index = project_index,
        .dock_id = dock_id,
    };
    self.cancelSettingsModal();
    self.requestTerminalDockFocus(dock_id);
    self.setSidebarNotice("Installer opened in a terminal. Keep Verde open until it finishes.");
    self.noteTerminalInputActivity();
    self.markDirty();
}

fn focusUpdateInstallerTerminal(self: anytype) bool {
    const update_terminal = self.settings_controller.update_installer_terminal orelse return false;
    if (update_terminal.project_index >= self.project_controller.projects.items.len) return false;
    if (self.projectTerminalDock(update_terminal.project_index, update_terminal.dock_id) == null) return false;
    self.project_controller.selected_index = update_terminal.project_index;
    self.ensureCurrentProjectWorkspace();
    var layout = &self.project_controller.projects.items[update_terminal.project_index].workspace_layout;
    _ = layout.ensureTerminalPane(self.allocator, update_terminal.dock_id) catch return false;
    layout.maximized_pane_id = null;
    self.cancelSettingsModal();
    self.requestTerminalDockFocus(update_terminal.dock_id);
    self.markDirty();
    return true;
}

pub fn pollUpdateInstallerTerminal(self: anytype) bool {
    const update_terminal = self.settings_controller.update_installer_terminal orelse return false;
    if (update_terminal.status != .running) return false;
    const dock = self.projectTerminalDock(update_terminal.project_index, update_terminal.dock_id) orelse {
        self.settings_controller.update_installer_terminal.?.status = .failed;
        self.setSidebarNotice("The updater terminal was closed before it finished.");
        self.markDirty();
        return true;
    };
    const snapshot = dock.activeSessionSnapshot() orelse return false;
    if (snapshot.running) return false;
    if (snapshot.exit_code == null and snapshot.signal == null) return false;
    const succeeded = snapshot.exit_code != null and snapshot.exit_code.? == 0;
    self.settings_controller.update_installer_terminal.?.status = if (succeeded) .succeeded else .failed;
    self.setSidebarNotice(if (succeeded)
        "Verde was updated. Restart Verde to use the new version."
    else
        "The update failed. Review the updater terminal for details.");
    self.markDirty();
    return true;
}

pub fn pollProviderInstallTerminal(self: anytype) bool {
    const install = self.settings_controller.provider_install_terminal orelse return false;
    if (install.status != .running) return false;
    const dock = self.projectTerminalDock(install.project_index, install.dock_id) orelse {
        self.settings_controller.provider_install_terminal.?.status = .failed;
        self.setSidebarNotice("The installer terminal was closed before it finished.");
        self.markDirty();
        return true;
    };
    const snapshot = dock.activeSessionSnapshot() orelse return false;
    if (snapshot.running) return false;
    if (snapshot.exit_code == null and snapshot.signal == null) return false;
    const succeeded = snapshot.exit_code != null and snapshot.exit_code.? == 0;
    self.settings_controller.provider_install_terminal.?.status = if (succeeded) .succeeded else .failed;

    var notice_buf: [160]u8 = undefined;
    const name = providerDisplayName(install.provider);
    if (install.all) {
        // Some may have updated even if one failed; the recheck shows which.
        self.setSidebarNotice(if (succeeded) "Provider updates finished. Checking again…" else "Some provider updates failed. Review the terminal for details.");
        self.startProviderReadinessCheck();
        self.markDirty();
        return true;
    }
    if (install.login) {
        // Exit code is a weak signal for interactive logins (Pi's TUI exits 0
        // either way); the readiness recheck is the real answer.
        self.setSidebarNotice(if (succeeded)
            std.fmt.bufPrint(&notice_buf, "{s} sign-in finished. Checking again…", .{name}) catch "Sign-in finished."
        else
            std.fmt.bufPrint(&notice_buf, "{s} sign-in did not complete.", .{name}) catch "Sign-in did not complete.");
        self.startProviderReadinessCheck();
        self.markDirty();
        return true;
    }
    var version_buf: [48]u8 = undefined;
    const version = if (succeeded) installedProviderVersion(install.provider, &version_buf) else null;
    const notice = if (!succeeded)
        std.fmt.bufPrint(&notice_buf, "{s} {s} failed.", .{ name, if (install.missing) "install" else "update" }) catch "Provider update failed."
    else if (version) |installed|
        std.fmt.bufPrint(&notice_buf, "{s} Updated to {s}", .{ name, installed }) catch "Provider updated."
    else
        std.fmt.bufPrint(&notice_buf, "{s} updated.", .{name}) catch "Provider updated.";
    self.setSidebarNotice(notice);
    if (succeeded) self.startProviderReadinessCheck();
    self.markDirty();
    return true;
}

pub fn isProviderInstallTerminal(self: anytype, project_index: usize, dock_id: u32) bool {
    const install = self.settings_controller.provider_install_terminal orelse return false;
    return install.project_index == project_index and install.dock_id == dock_id;
}

fn installedProviderVersion(provider: app_config.ChatProvider, out: []u8) ?[]const u8 {
    const executable = provider_cli_version.executableForProvider(@tagName(provider)) orelse return null;
    const line = provider_cli_version.probe(std.heap.page_allocator, executable, out) orelse return null;
    return provider_cli_version.shortVersion(line);
}

fn providerDisplayName(provider: app_config.ChatProvider) []const u8 {
    return switch (provider) {
        .codex => "Codex",
        .claude => "Claude",
        .cursor => "Cursor",
        .opencode => "OpenCode",
        .pi => "Pi",
        .fx => "FX",
        .antigravity => "Antigravity",
        .grok => "Grok",
        .muse => "Muse",
        .custom_acp => "Custom ACP agents",
    };
}

pub fn isUpdateInstallerTerminal(self: anytype, project_index: usize, dock_id: u32) bool {
    const update_terminal = self.settings_controller.update_installer_terminal orelse return false;
    return update_terminal.project_index == project_index and update_terminal.dock_id == dock_id;
}

pub fn consumeUpdateExitRequest(self: anytype) bool {
    if (!self.settings_controller.update_exit_requested) return false;
    self.settings_controller.update_exit_requested = false;
    return true;
}

fn applySettingsDraftOpenAction(self: anytype) !void {
    if (self.settings_controller.draft.open_action == .custom) return;

    const next: app_config.DefaultOpenAction = switch (self.settings_controller.draft.open_action) {
        .folder => .folder,
        .editor => .editor,
        .cursor => .cursor,
        .vscode => .vscode,
        .zed => .zed,
        .custom => unreachable,
    };
    const next_tag = std.meta.activeTag(next);
    if (std.meta.activeTag(self.app_config.default_open_action) == next_tag) return;
    self.app_config.default_open_action.deinit(self.allocator);
    self.app_config.default_open_action = next;
}

fn settingsOpenActionFromConfig(action: app_config.DefaultOpenAction) OpenAction {
    return switch (action) {
        .folder => .folder,
        .editor => .editor,
        .cursor => .cursor,
        .vscode => .vscode,
        .zed => .zed,
        .custom => .custom,
    };
}
