//! Command palette overlay (Ctrl+Shift+P): a Raycast-style launcher mixing static
//! commands, thread history search, and workspace switching in one ranked
//! list. The static command set is the `STATIC_COMMANDS` table below — adding
//! a palette entry is adding one row there. Dynamic results (threads,
//! workspaces) come from the collector functions in `rebuildResults`.
//!
//! Input routing lives in `layout.zig` (modal hits, text editing) and
//! `main.zig` (keybind dispatch); this module owns result building, layout,
//! rendering, and activation.

const std = @import("std");
const palette = @import("palette");
const theme = @import("theme.zig");
const fuzzy_match = @import("fuzzy_match.zig");
const runtime = @import("runtime.zig");
const sidebar = @import("sidebar.zig");
const companion_ui = @import("companion.zig");
const workspace_panes = @import("workspace_panes.zig");
const workspace_identity = @import("workspace_identity.zig");
const text_measure = @import("text_measure.zig");
const native_state = @import("../state.zig");
const app_config = @import("../app/config.zig");
const keybinds = @import("../app/keybinds.zig");
const platform_runtime = @import("platform_runtime");
const settings_text = @import("settings_text_selection.zig");
const issue_controller = native_state.issue_controller;
const command_controller = @import("../state/command_controller.zig");
const Provider = native_state.Provider;
const AgentProvider = native_state.AgentTuiProvider;
const AgentTuiHistoryProvider = native_state.AgentTuiHistoryProvider;

const log = std.log.scoped(.native_ui_command_palette);

/// Hard cap on rendered rows per frame; results beyond this are reachable by
/// narrowing the query, matching how launcher UIs bound their lists.
const MAX_ROWS: usize = 128;
/// Row storage: the issue picker lists up to `MAX_LIST_LIMIT` issues plus
/// its "Load more" row; every other mode stays capped at `MAX_ROWS`.
const RESULT_CAPACITY: usize = 208;
/// Scratch candidate pool scored before the top results are taken.
const MAX_CANDIDATES: usize = 512;
const ROW_H_CSS: f32 = 42.0;
const HEADER_H_CSS: f32 = 26.0;
const INPUT_H_CSS: f32 = 38.0;
const FOOTER_H_CSS: f32 = 30.0;
const PAD_CSS: f32 = 14.0;
/// Section captions ("Recent chats", "Commands"): sentence case, sidebar size.
const SECTION_LABEL_FONT_CSS: f32 = 12.0;
/// Workspace switcher gear button (hit square and hover wash).
const SWITCHER_GEAR_CSS: f32 = 26.0;

const Section = enum { threads, panes, workspaces, app };

fn sectionName(section: Section) []const u8 {
    return switch (section) {
        .threads => "threads",
        .panes => "panes",
        .workspaces => "workspaces",
        .app => "app",
    };
}

/// One static palette entry. `keywords` are extra fuzzy-match terms beyond
/// the title; `keybind` selects which loaded accelerator to show as a hint.
const Command = struct {
    id: []const u8,
    title: []const u8,
    keywords: []const u8 = "",
    section: Section = .app,
    keybind: ?KeybindRef = null,
    enabled: *const fn (state: *runtime.AppState) bool = alwaysEnabled,
    run: *const fn (state: *runtime.AppState) void,
    /// History/scope commands re-target the palette instead of leaving it.
    keeps_open: bool = false,
};

/// Names the keybind-config slice used for a command's accelerator hint, so
/// hints stay correct when the user rebinds in verde.json.
const KeybindRef = enum {
    new_thread,
    chat_model_picker,
    chat_run_config,
    chat_directory_picker,
    settings,
    toggle_sidebar,
    toggle_side_panel,
    toggle_browser,
    toggle_terminal,
    workspace_close,
    workspace_close_current,
    workspace_toggle_maximize,
    workspace_toggle_quick_pane,
    workspace_split_chat_vertical,
    workspace_split_chat_horizontal,
    workspace_split_terminal_vertical,
    workspace_split_terminal_horizontal,
    workspace_previous_pane,
    workspace_next_pane,
    navigate_back,
    navigate_forward,
    start_from_issue,
};

/// Static command table — add a row here to add a palette entry.
const STATIC_COMMANDS = [_]Command{
    .{ .id = "companion.new", .title = "New companion\xE2\x80\xA6", .keywords = "companion create agent orchestrator cubby look", .run = runNewCompanion, .enabled = canCreateCompanion },
    .{ .id = "companion.open", .title = "Open companions", .keywords = "companion panel orchestrator crew", .run = runOpenCompanions, .enabled = companionCommandsShown },
    .{ .id = "thread.new", .title = "New chat", .keywords = "thread conversation start", .section = .threads, .keybind = .new_thread, .run = runNewChat, .enabled = hasProjects },
    .{ .id = "thread.to_review", .title = "To review", .keywords = "chats unread finished results filter", .section = .threads, .run = openReviewSearch, .enabled = hasProjects, .keeps_open = true },
    .{ .id = "thread.needs_input", .title = "Needs input", .keywords = "chats approval waiting filter", .section = .threads, .run = openNeedsInputSearch, .enabled = hasProjects, .keeps_open = true },
    .{ .id = "thread.failed", .title = "Failed chats", .keywords = "error filter", .section = .threads, .run = openFailedSearch, .enabled = hasProjects, .keeps_open = true },
    .{ .id = "thread.new_from_issue", .title = "Start from GitHub issue\xE2\x80\xA6", .keywords = "github issue gh ticket bug task work start", .section = .threads, .keybind = .start_from_issue, .run = runStartFromIssue, .enabled = hasProjects, .keeps_open = true },
    .{ .id = "thread.choose_model", .title = "Choose chat model", .keywords = "provider initial picker", .section = .threads, .keybind = .chat_model_picker, .run = runChooseChatModel, .enabled = hasFocusedGuiChat },
    .{ .id = "thread.run_config", .title = "Configure reasoning and run settings", .keywords = "effort speed access permissions", .section = .threads, .keybind = .chat_run_config, .run = runChatRunConfig, .enabled = hasFocusedGuiChat },
    .{ .id = "thread.choose_directory", .title = "Choose chat working directory", .keywords = "cwd folder path scratch home project", .section = .threads, .keybind = .chat_directory_picker, .run = runChooseChatDirectory, .enabled = hasFocusedGuiChat },
    .{ .id = "thread.rename_current", .title = "Rename current chat", .keywords = "thread title label", .section = .threads, .run = runRenameCurrentChat, .enabled = currentThreadCommitted },
    .{ .id = "thread.regenerate_title", .title = "Regenerate chat title", .keywords = "thread rename luna automatic", .section = .threads, .run = runRegenerateChatTitle, .enabled = canRegenerateChatTitle },
    .{ .id = "thread.sync_current", .title = "Sync current chat", .keywords = "refresh provider thread", .section = .threads, .run = runSyncCurrentThread, .enabled = canSyncCurrentThread },
    .{ .id = "thread.review_changes", .title = "Review & commit changes", .keywords = "git commit push diff changes stage", .section = .threads, .run = runReviewChanges, .enabled = hasFocusedCommittedGuiChat },
    .{ .id = "thread.commit_and_push", .title = "Commit & push", .keywords = "git commit push changes quick", .section = .threads, .run = runCommitAndPush, .enabled = hasFocusedCommittedGuiChat },
    .{ .id = "thread.push", .title = "Push", .keywords = "git push branch upstream publish", .section = .threads, .run = runPush, .enabled = hasFocusedCommittedGuiChat },
    .{ .id = "thread.pull_request", .title = "Create pull request", .keywords = "git github pr open gh review merge", .section = .threads, .run = runPullRequest, .enabled = canCreatePullRequest },
    .{ .id = "thread.pull_request_open", .title = "Open pull request", .keywords = "git github pr checks ci status merge failing", .section = .threads, .run = runPullRequest, .enabled = hasFocusedKnownPullRequest },
    .{ .id = "thread.handoff_current", .title = "Handoff current chat or TUI", .keywords = "transfer provider model agent continue context", .section = .threads, .run = runHandoffCurrent, .enabled = canHandoffFocusedPane },
    .{ .id = "thread.rewind_current", .title = "Rewind current chat to an earlier message", .keywords = "undo revert restore files checkpoint edit from here back", .section = .threads, .run = runRewindCurrent, .enabled = canRewindCurrent },
    .{ .id = "thread.open_current_codex_tui", .title = "Open Codex TUI for current chat", .keywords = "open codex tui current thread chat terminal resume active focused", .section = .threads, .run = runOpenCurrentThreadInTui, .enabled = canOpenFocusedCodexThreadInTui },
    .{ .id = "thread.open_current_tui", .title = "Open current chat in TUI", .keywords = "open agent tui current thread chat opencode claude cursor terminal resume active focused", .section = .threads, .run = runOpenCurrentThreadInTui, .enabled = canOpenFocusedNonCodexThreadInTui },
    .{ .id = "thread.archive_current", .title = "Archive current chat", .keywords = "delete remove chat thread", .section = .threads, .run = runArchiveCurrentThread, .enabled = currentThreadNotPending },
    .{ .id = "thread.import_codex", .title = "Import Codex chat", .keywords = "resume session thread", .section = .threads, .run = runImportCodex, .enabled = hasProjects },
    .{ .id = "thread.import_opencode", .title = "Import OpenCode chat", .keywords = "resume session thread", .section = .threads, .run = runImportOpencode, .enabled = hasProjects },
    .{ .id = "thread.import_claude", .title = "Import Claude chat", .keywords = "resume session thread", .section = .threads, .run = runImportClaude, .enabled = hasProjects },
    .{ .id = "pane.split_chat_right", .title = "Split chat right", .keywords = "vsplit vertical pane", .section = .panes, .keybind = .workspace_split_chat_vertical, .run = runSplitChatRight, .enabled = hasProjects },
    .{ .id = "pane.split_chat_down", .title = "Split chat down", .keywords = "hsplit horizontal pane stacked", .section = .panes, .keybind = .workspace_split_chat_horizontal, .run = runSplitChatDown, .enabled = hasProjects },
    .{ .id = "pane.split_terminal_right", .title = "Split terminal right", .keywords = "vsplit vertical shell", .section = .panes, .keybind = .workspace_split_terminal_vertical, .run = runSplitTerminalRight, .enabled = hasProjects },
    .{ .id = "pane.split_terminal_down", .title = "Split terminal down", .keywords = "hsplit horizontal shell stacked", .section = .panes, .keybind = .workspace_split_terminal_horizontal, .run = runSplitTerminalDown, .enabled = hasProjects },
    .{ .id = "pane.terminal", .title = "Open terminal pane", .keywords = "shell console", .section = .panes, .keybind = .toggle_terminal, .run = runOpenTerminal, .enabled = hasProjects },
    .{ .id = "pane.browser", .title = "Toggle browser", .keywords = "web url preview side panel", .section = .panes, .keybind = .toggle_browser, .run = runToggleBrowser, .enabled = hasProjects },
    .{ .id = "pane.side_panel", .title = "Toggle side panel", .keywords = "right panel browser agents linked chats preview", .section = .panes, .keybind = .toggle_side_panel, .run = runToggleSidePanel, .enabled = hasProjects },
    .{ .id = "pane.side_panel_agents", .title = "Show linked agents", .keywords = "side panel right linked chats subagents children", .section = .panes, .run = runShowSidePanelAgents, .enabled = hasProjects },
    .{ .id = "pane.side_panel_changes", .title = "Show changes", .keywords = "side panel right git diff uncommitted modified files review", .section = .panes, .run = runShowSidePanelChanges, .enabled = hasProjects },
    .{ .id = "pane.side_panel_files", .title = "Show files", .keywords = "side panel right file explorer tree browse workspace folders", .section = .panes, .run = runShowSidePanelFiles, .enabled = hasProjects },
    .{ .id = "browser.tab.new", .title = "Browser: New tab", .keywords = "web page create", .section = .panes, .run = runNewBrowserTab, .enabled = hasBrowserPane },
    .{ .id = "browser.tab.duplicate", .title = "Browser: Duplicate active tab", .keywords = "web page copy", .section = .panes, .run = runDuplicateBrowserTab, .enabled = hasBrowserTab },
    .{ .id = "browser.tab.pin", .title = "Browser: Pin or unpin active tab", .keywords = "web page keep", .section = .panes, .run = runToggleBrowserTabPinned, .enabled = hasBrowserTab },
    .{ .id = "browser.tab.move_left", .title = "Browser: Move active tab left", .keywords = "web page reorder", .section = .panes, .run = runMoveBrowserTabLeft, .enabled = canMoveBrowserTabLeft },
    .{ .id = "browser.tab.move_right", .title = "Browser: Move active tab right", .keywords = "web page reorder", .section = .panes, .run = runMoveBrowserTabRight, .enabled = canMoveBrowserTabRight },
    .{ .id = "browser.tab.close", .title = "Browser: Close active tab", .keywords = "web page remove", .section = .panes, .run = runCloseBrowserTab, .enabled = hasBrowserTab },
    .{ .id = "browser.cookies.import", .title = "Browser: Import cookies\xE2\x80\xA6", .keywords = "cookies login session import sign in firefox chrome", .section = .panes, .run = runImportCookies, .enabled = hasBrowserPane },
    .{ .id = "pane.close", .title = "Close pane", .section = .panes, .keybind = .workspace_close, .run = runClosePane, .enabled = hasProjects },
    .{ .id = "pane.zoom", .title = "Zoom pane", .keywords = "maximize restore fullscreen", .section = .panes, .keybind = .workspace_toggle_maximize, .run = runZoomPane, .enabled = canZoomFocusedPane },
    .{ .id = "pane.previous", .title = "Previous pane", .keywords = "niri scroll focus left up back", .section = .panes, .keybind = .workspace_previous_pane, .run = runPreviousPane, .enabled = canFocusPreviousPane },
    .{ .id = "pane.next", .title = "Next pane", .keywords = "niri scroll focus right down forward", .section = .panes, .keybind = .workspace_next_pane, .run = runNextPane, .enabled = canFocusNextPane },
    .{ .id = "pane.float", .title = "Float focused pane", .keywords = "quick scratch overlay", .section = .panes, .run = runFloatPane, .enabled = hasProjects },
    .{ .id = "pane.quick_toggle", .title = "New or toggle quick terminal", .keywords = "create show hide scratch floating overlay", .section = .panes, .keybind = .workspace_toggle_quick_pane, .run = runToggleQuickPane, .enabled = hasProjects },
    .{ .id = "pane.quick_maximize", .title = "Maximize or restore quick pane", .keywords = "floating overlay", .section = .panes, .run = runMaximizeQuickPane, .enabled = hasQuickPane },
    .{ .id = "pane.quick_minimize", .title = "Minimize quick pane", .keywords = "hide floating overlay", .section = .panes, .run = runMinimizeQuickPane, .enabled = hasQuickPane },
    .{ .id = "pane.quick_pin", .title = "Pin or unpin quick pane", .keywords = "floating dim backdrop", .section = .panes, .run = runPinQuickPane, .enabled = hasQuickPane },
    .{ .id = "pane.quick_tile", .title = "Return quick pane to tile", .keywords = "dock floating", .section = .panes, .run = runTileQuickPane, .enabled = hasQuickPane },
    .{ .id = "workspace.scrolling_use_global", .title = "Scrolling layout: Use global default", .keywords = "niri panes mode inherit reset", .section = .workspaces, .run = runScrollingUseGlobal, .enabled = hasProjects },
    .{ .id = "workspace.scrolling_automatic", .title = "Scrolling layout: Automatic", .keywords = "niri panes mode threshold tiled", .section = .workspaces, .run = runScrollingAutomatic, .enabled = hasProjects },
    .{ .id = "workspace.scrolling_always", .title = "Scrolling layout: Always", .keywords = "niri panes mode pin enable", .section = .workspaces, .run = runScrollingAlways, .enabled = hasProjects },
    .{ .id = "workspace.scrolling_disabled", .title = "Scrolling layout: Disabled", .keywords = "niri panes mode tiled off disable", .section = .workspaces, .run = runScrollingDisabled, .enabled = hasProjects },
    .{ .id = "workspace.scrolling_reset_column_width", .title = "Reset scrolling pane widths", .keywords = "niri panes resize default per view", .section = .workspaces, .run = runResetScrollingColumnWidth, .enabled = hasCustomScrollingColumnWidth },
    .{ .id = "workspace.runtime_default_current", .title = "Use current chat runtime as workspace default", .keywords = "local remote new chat thread route", .section = .workspaces, .run = runUseCurrentRuntimeDefault, .enabled = hasFocusedGuiChat },
    .{ .id = "workspace.runtime_default_local", .title = "Use Local as workspace runtime default", .keywords = "remote new chat thread route reset", .section = .workspaces, .run = runUseLocalRuntimeDefault, .enabled = hasProjects },
    .{ .id = "workspace.open_settings", .title = "Workspace: Open settings", .keywords = "default runtime local remote profile machines connections configure", .section = .workspaces, .run = runOpenWorkspaceSettings, .enabled = hasCommandTargetProject },
    .{ .id = "workspace.add", .title = "Add workspace", .keywords = "new project folder directory create", .section = .workspaces, .run = runAddWorkspace },
    .{ .id = "workspace.rename", .title = "Rename workspace", .keywords = "label", .section = .workspaces, .run = runRenameWorkspace, .enabled = hasProjects },
    .{ .id = "workspace.close", .title = "Close workspace", .keywords = "archive remove project save state", .section = .workspaces, .keybind = .workspace_close_current, .run = runCloseWorkspace, .enabled = workspaceNotBusy },
    .{ .id = "workspace.reopen", .title = "Reopen last closed workspace", .keywords = "restore archived project", .section = .workspaces, .run = runReopenWorkspace, .enabled = hasClosedWorkspaces },
    .{ .id = "workspace.codex_tui", .title = "Start new Codex TUI", .keywords = "agent terminal workspace fresh openai", .section = .workspaces, .run = runOpenCodexTui, .enabled = hasProjects },
    .{ .id = "workspace.claude_tui", .title = "Start new Claude TUI", .keywords = "agent terminal workspace fresh anthropic claude code", .section = .workspaces, .run = runOpenClaudeTui, .enabled = hasProjects },
    .{ .id = "workspace.opencode_tui", .title = "Start new OpenCode TUI", .keywords = "agent terminal workspace fresh opencode", .section = .workspaces, .run = runOpenOpencodeTui, .enabled = hasProjects },
    .{ .id = "workspace.cursor_tui", .title = "Start new Cursor TUI", .keywords = "agent terminal workspace fresh cursor agent", .section = .workspaces, .run = runOpenCursorTui, .enabled = hasProjects },
    .{ .id = "workspace.grok_tui", .title = "Start new Grok TUI", .keywords = "agent terminal workspace fresh xai grok build", .section = .workspaces, .run = runOpenGrokTui, .enabled = hasProjectsAndGrok },
    .{ .id = "workspace.muse_tui", .title = "Start new Muse TUI", .keywords = "agent terminal workspace fresh meta muse code", .section = .workspaces, .run = runOpenMuseTui, .enabled = hasProjects },
    .{ .id = "app.grok_setup", .title = "Set up Grok Build", .keywords = "install xai agent provider tui", .section = .app, .run = runGrokSetup, .enabled = grokSetupNeeded },
    .{ .id = "workspace.antigravity_tui", .title = "Start new Antigravity TUI", .keywords = "agent terminal workspace fresh google gemini agy antigravity", .section = .workspaces, .run = runOpenAntigravityTui, .enabled = hasProjectsAndAntigravity },
    .{ .id = "app.antigravity_setup", .title = "Set up Antigravity CLI", .keywords = "install google gemini agy agent provider tui", .section = .app, .run = runAntigravitySetup, .enabled = antigravitySetupNeeded },
    .{ .id = "app.antigravity_sign_in", .title = "Sign in to Antigravity", .keywords = "login google account gemini agy agent provider auth", .section = .app, .run = runAntigravitySignIn, .enabled = antigravityInstalled },
    .{ .id = "workspace.amp_tui", .title = "Start new Amp TUI", .keywords = "agent terminal workspace fresh amp sourcegraph", .section = .workspaces, .run = runOpenAmpTui, .enabled = hasProjects },
    .{ .id = "workspace.herdr_handoff", .title = "Handoff workspace to Herdr", .keywords = "runtime local terminal tui phone", .section = .workspaces, .run = runHerdrHandoffWorkspace, .enabled = hasProjects },
    .{ .id = "workspace.herdr_focus_terminal", .title = "Open/focus Herdr terminal", .keywords = "runtime terminal tui", .section = .workspaces, .run = runFocusHerdrTerminal, .enabled = currentWorkspaceHerdrLinked },
    .{ .id = "workspace.herdr_unlink", .title = "Run workspace locally", .keywords = "unlink herdr runtime local", .section = .workspaces, .run = runUnlinkHerdrWorkspace, .enabled = currentWorkspaceHerdrLinked },
    .{ .id = "app.navigate_back", .title = "Go back", .keywords = "previous history navigate recent chat workspace mouse", .section = .app, .keybind = .navigate_back, .run = runNavigateBack, .enabled = canNavigateBack },
    .{ .id = "app.navigate_forward", .title = "Go forward", .keywords = "next history navigate recent chat workspace mouse", .section = .app, .keybind = .navigate_forward, .run = runNavigateForward, .enabled = canNavigateForward },
    .{ .id = "app.history", .title = "History: This workspace", .keywords = "saved chats threads search recent", .section = .app, .run = runHistoryThisWorkspace, .enabled = hasProjects, .keeps_open = true },
    .{ .id = "app.settings", .title = "Open settings", .keywords = "preferences config options", .section = .app, .keybind = .settings, .run = runSettings },
    .{ .id = "app.machines", .title = "Open Machines & Usage", .keywords = "machines status cpu memory disk agents fleet monitor dashboard hosts", .section = .app, .run = runShowMachines },
    .{ .id = "app.machines_settings", .title = "Open Machines settings", .keywords = "connections paired devices remote access runtimes phone pair", .section = .app, .run = runOpenMachinesSettings },
    .{ .id = "app.restart_background_service", .title = "Restart background service now (ends running terminals and turns)", .keywords = "daemon update upgrade new features restart session service", .section = .app, .run = runRestartBackgroundService, .enabled = backgroundServiceRestartAvailable },
    .{ .id = "app.usage", .title = "Show usage", .keywords = "plan limits quota rate reset credits tokens cost spend claude codex providers", .section = .app, .run = runShowUsage },
    .{ .id = "app.report_bug", .title = "Report a bug\u{2026}", .keywords = "issue feedback problem crash logs triage github support diagnose", .section = .app, .run = runReportBug },
    .{ .id = "app.sidebar", .title = "Toggle sidebar", .keywords = "rail collapse", .section = .app, .keybind = .toggle_sidebar, .run = runToggleSidebar },
};

const ThreadRef = struct { project: usize, thread: usize };
const AgentTuiRef = struct { project: usize, dock: u32 };

const ResultRef = union(enum) {
    /// Non-selectable section label.
    header: []const u8,
    /// Index into `STATIC_COMMANDS`.
    command: usize,
    thread: ThreadRef,
    agent_tui: AgentTuiRef,
    /// Index into `state.paletteHistoryItems()`: a closed thread fetched on
    /// demand from the daemon (item 5b).
    history: usize,
    /// Project index for a "Switch to <workspace>" row.
    workspace: usize,
    /// Archived-project index for a "Reopen <workspace>" row.
    closed_workspace: usize,
    /// Workspace switcher: widen the sidebar list to every workspace.
    all_workspaces,
    /// Workspace switcher: collapsible "Closed workspaces" group header
    /// carrying how many closed workspaces it holds.
    closed_section: usize,
    /// Workspace switcher footer row: open the Add Workspace flow.
    new_workspace,
    /// Issue picker: index into the picker's fetched issues.
    issue: usize,
    /// Issue picker: "Load more" (larger list limit).
    issue_more,
};

const Result = struct {
    ref: ResultRef,
    score: i32 = 0,
};

const Candidate = struct {
    ref: ResultRef,
    score: i32,
};

const HistoryEntry = struct {
    ref: ResultRef,
    at: i64,
};

/// Per-frame layout + results, rebuilt by `computeLayout` (called both from
/// the pre-event hit registration and the render pass, so hits and visuals
/// agree even when state changed between the two).
var results: [RESULT_CAPACITY]Result = undefined;
var result_count: usize = 0;
/// Rows the current mode may hold (`MAX_ROWS`, or more for issues).
var result_cap: usize = MAX_ROWS;
var row_rects: [RESULT_CAPACITY]palette.Rect = undefined;
var modal_rect: palette.Rect = .{};
var input_rect: palette.Rect = .{};
var list_rect: palette.Rect = .{};
var scroll_y: f32 = 0.0;
var max_scroll_y: f32 = 0.0;
var hovered_row: ?usize = null;
/// Set by keyboard navigation so layout scrolls the selection into view once;
/// wheel scrolling must not be snapped back to the selection every frame.
var reveal_selected: bool = false;
/// Query snapshot used to detect edits and reset selection/scroll.
var last_query: [256]u8 = undefined;
var last_query_len: usize = 0;
var last_scope: ?usize = null;
var last_activity_filter: ?command_controller.ActivityFilter = null;
var last_mode: command_controller.PaletteMode = .commands;

/// Action submenu geometry (Tab on a thread row).
const MAX_ACTIONS: usize = 7;
const ThreadAction = enum { open_new, replace, open_tui, sync, handoff, archive, mark_reviewed, issue_new_chat, issue_attach, issue_open_github, issue_copy_link };
const ThreadOpenIntent = enum { new_pane, replace };
var action_rects: [MAX_ACTIONS]palette.Rect = undefined;
var action_kinds: [MAX_ACTIONS]ThreadAction = undefined;
var action_labels: [MAX_ACTIONS][]const u8 = undefined;
var action_enabled: [MAX_ACTIONS]bool = undefined;
var action_count: usize = 0;
var action_menu_rect: palette.Rect = .{};

/// Workspace switcher (sidebar dropdown) geometry: per-row gear buttons.
const SWITCHER_ROW_H_CSS: f32 = 34.0;
const SWITCHER_INPUT_H_CSS: f32 = 32.0;
const SWITCHER_PAD_CSS: f32 = 6.0;
var gear_rects: [RESULT_CAPACITY]?palette.Rect = undefined;
var hovered_gear: ?usize = null;

fn switcherMode(state: *runtime.AppState) bool {
    return state.command_controller.mode == .workspaces;
}

fn issueMode(state: *const runtime.AppState) bool {
    return state.command_controller.mode == .issues;
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

pub const StaticCommandInfo = struct {
    id: []const u8,
    title: []const u8,
    section: []const u8,
    enabled: bool,
};

pub const RunStaticCommandResult = enum {
    ran,
    not_found,
    disabled,
};

/// Returns the number of stable command-palette entries exposed to live IPC.
pub fn staticCommandCount() usize {
    return STATIC_COMMANDS.len;
}

/// Returns public metadata for one static command-palette entry.
pub fn staticCommandInfo(state: *runtime.AppState, index: usize) ?StaticCommandInfo {
    if (index >= STATIC_COMMANDS.len) return null;
    const command = STATIC_COMMANDS[index];
    return .{
        .id = command.id,
        .title = command.title,
        .section = sectionName(command.section),
        .enabled = command.enabled(state),
    };
}

/// Runs one static command-palette entry by stable id, mirroring UI activation.
pub fn runStaticCommandById(state: *runtime.AppState, id: []const u8) RunStaticCommandResult {
    const command_id = if (std.mem.eql(u8, id, "workspace.archive")) "workspace.close" else id;
    for (STATIC_COMMANDS) |command| {
        if (!std.mem.eql(u8, command.id, command_id)) continue;
        if (!command.enabled(state)) {
            state.setSidebarNotice(disabledNoticeForCommand(state, command.id));
            return .disabled;
        }
        if (!command.keeps_open) state.closeCommandPalette();
        command.run(state);
        state.markDirty();
        return .ran;
    }
    return .not_found;
}

/// Registers modal hit targets (scrim, input, rows, action submenu) for the
/// current frame. Mirrors the settings-modal pattern in `layout.zig`.
pub fn registerHits(
    state: *runtime.AppState,
    width: f32,
    height: f32,
    queueHit: *const fn (*runtime.AppState, palette.Rect, runtime.PaletteModalAction, usize) void,
) void {
    if (!state.command_controller.open) return;
    computeLayout(state, width, height);
    const scrim: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = width, .h = height };
    queueHit(state, scrim, .modal_dismiss, 0);
    queueHit(state, modal_rect, .modal_block, 0);
    queueHit(state, input_rect, .command_palette_input, 0);
    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        if (results[i].ref == .header) continue;
        if (!rowVisible(row_rects[i])) continue;
        // Clip to the list viewport like the row painting, so a half-scrolled
        // row never takes clicks over the search field.
        const row_hit = intersectRects(row_rects[i], list_rect);
        if (row_hit.w <= 0.0 or row_hit.h <= 0.0) continue;
        queueHit(state, row_hit, .command_palette_row, i);
        if (switcherMode(state)) {
            if (gear_rects[i]) |gear| {
                const gear_hit = intersectRects(gear, list_rect);
                if (gear_hit.w > 0.0 and gear_hit.h > 0.0) queueHit(state, gear_hit, .command_palette_row_settings, i);
            }
        }
    }
    if (issueMode(state)) registerIssueHits(state, queueHit);
    if (state.command_controller.action_menu_open) {
        var ai: usize = 0;
        while (ai < action_count) : (ai += 1) {
            queueHit(state, action_rects[ai], .command_palette_action_row, ai);
        }
    }
}

/// Updates the hovered result row from the retained modal hits.
pub fn updateHover(state: *runtime.AppState, x: f32, y: f32) void {
    if (!state.command_controller.open) {
        if (hovered_row != null or hovered_gear != null) {
            hovered_row = null;
            hovered_gear = null;
            state.markDirty();
        }
        return;
    }
    var new_hover: ?usize = null;
    var new_gear: ?usize = null;
    var i = state.palette_modal_hits.items.len;
    while (i > 0) {
        i -= 1;
        const hit = state.palette_modal_hits.items[i];
        if (!rectContainsPoint(hit.rect, x, y)) continue;
        if (hit.action == .command_palette_row_settings) {
            if (new_gear == null) new_gear = hit.index;
            continue;
        }
        if (hit.action != .command_palette_row) continue;
        new_hover = hit.index;
        break;
    }
    if (hovered_row == new_hover and hovered_gear == new_gear) return;
    hovered_row = new_hover;
    hovered_gear = new_gear;
    state.markDirty();
}

/// Routes wheel input to the result list while the palette is open.
pub fn handleWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (!state.command_controller.open) return false;
    _ = width;
    _ = height;
    if (!rectContainsPoint(modal_rect, x, y)) return true; // swallow: scrim owns the screen
    scroll_y = theme.clampf(scroll_y - wheel_y * theme.scaledUi(48.0), 0.0, max_scroll_y);
    state.markDirty();
    return true;
}

/// Palette-owned keys: navigation, activation, scope toggle, dismissal.
/// Returns false for keys the shared modal text-editing path should handle
/// (cursor movement, clipboard, backspace, character input).
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!state.command_controller.open) return false;
    if (issueMode(state)) return handleIssueKeyDown(state, event);
    const primary = event.mod.primary();
    switch (event.key) {
        .backspace => {
            if (state.command_controller.activity_filter == null or state.command_controller.action_menu_open or state.commandPaletteQuery().len != 0) return false;
            state.command_controller.activity_filter = null;
            state.command_controller.scope_project = null;
            state.markDirty();
            return true;
        },
        .escape => {
            if (state.command_controller.action_menu_open) {
                state.command_controller.action_menu_open = false;
            } else {
                state.closeCommandPalette();
            }
            state.markDirty();
            return true;
        },
        .up => {
            if (state.command_controller.action_menu_open) {
                moveActionSelection(state, -1);
            } else {
                moveSelection(state, -1);
            }
            return true;
        },
        .down => {
            if (state.command_controller.action_menu_open) {
                moveActionSelection(state, 1);
            } else {
                moveSelection(state, 1);
            }
            return true;
        },
        .tab => {
            if (!switcherMode(state)) toggleActionMenu(state);
            return true;
        },
        .@"return", .kp_enter => {
            if (state.command_controller.action_menu_open) {
                runActionRow(state, state.command_controller.action_selected);
            } else {
                activateRow(state, state.command_controller.selected, primary);
            }
            return true;
        },
        .p => {
            // Ctrl+Shift+P while open: scoped → widen to global; global → toggle off.
            if (primary) {
                if (switcherMode(state)) return true;
                if (state.command_controller.scope_project != null) {
                    state.command_controller.scope_project = null;
                    state.command_controller.selected = 0;
                    scroll_y = 0.0;
                    state.markDirty();
                } else {
                    state.closeCommandPalette();
                }
                return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Default activation for a result row (click or Enter). The primary modifier
/// reverses thread activation to replace/reuse a chat pane.
pub fn activateRow(state: *runtime.AppState, row_index: usize, replace: bool) void {
    if (row_index >= result_count) return;
    state.noteInteraction();
    switch (results[row_index].ref) {
        .header => {},
        .command => |ci| {
            const command = STATIC_COMMANDS[ci];
            if (!command.enabled(state)) {
                state.setSidebarNotice(disabledNoticeForCommand(state, command.id));
                return;
            }
            if (!command.keeps_open) state.closeCommandPalette();
            command.run(state);
            state.markDirty();
        },
        .thread => |tr| {
            state.closeCommandPalette();
            openThread(state, tr, threadOpenIntentForActivation(replace));
        },
        .history => |hi| {
            // The history cache is freed on close; open first, then close.
            state.openHistoryThread(hi);
            state.closeCommandPalette();
        },
        .agent_tui => |tui| {
            state.closeCommandPalette();
            openAgentTuiHistoryEntry(state, tui);
        },
        .workspace => |pi| {
            // Read the mode before closing: close resets palette state.
            const scoped = switcherMode(state);
            state.closeCommandPalette();
            if (scoped) {
                _ = state.selectProjectScoped(pi);
            } else {
                _ = state.selectProjectAtIndex(pi);
            }
        },
        .closed_workspace => |ai| {
            state.closeCommandPalette();
            if (switcherMode(state)) {
                _ = state.reopenClosedProjectScoped(ai);
            } else {
                _ = state.reopenClosedProjectAtIndex(ai);
            }
        },
        .all_workspaces => {
            state.closeCommandPalette();
            state.showAllWorkspacesInSidebar();
        },
        .closed_section => {
            // Toggle in place: the popover stays open on the header row.
            state.command_controller.switcher_closed_expanded = !state.command_controller.switcher_closed_expanded;
            rebuildResults(state);
            state.command_controller.selected = row_index;
            reveal_selected = true;
            state.markDirty();
        },
        .new_workspace => {
            state.closeCommandPalette();
            state.openAddWorkspace(false);
        },
        .issue => |ii| activateIssue(state, ii, .default),
        .issue_more => {
            state.issuePickerLoadMore(state.commandPaletteQuery());
            state.markDirty();
        },
    }
}

/// Switcher row gear: opens that workspace's settings.
pub fn openRowWorkspaceSettings(state: *runtime.AppState, row_index: usize) void {
    if (row_index >= result_count) return;
    switch (results[row_index].ref) {
        .workspace => |pi| {
            state.noteInteraction();
            state.closeCommandPalette();
            state.openWorkspaceSettingsForProject(pi);
        },
        else => {},
    }
}

/// Runs a row from the Tab action submenu against the selected thread.
pub fn runActionRow(state: *runtime.AppState, action_index: usize) void {
    if (action_index >= action_count) return;
    const selected = state.command_controller.selected;
    if (selected >= result_count) return;
    if (results[selected].ref == .issue) return runIssueAction(state, results[selected].ref.issue, action_index);
    const tr = switch (results[selected].ref) {
        .thread => |t| t,
        else => return,
    };
    if (!action_enabled[action_index]) return;
    state.command_controller.action_menu_open = false;
    state.noteInteraction();
    switch (action_kinds[action_index]) {
        .open_new => {
            state.closeCommandPalette();
            openThread(state, tr, .new_pane);
        },
        .replace => {
            state.closeCommandPalette();
            openThread(state, tr, .replace);
        },
        .open_tui => {
            state.closeCommandPalette();
            if (state.threadIsOpenInTui(tr.project, tr.thread)) {
                state.openThreadInChat(tr.project, tr.thread);
            } else {
                state.openThreadInTui(tr.project, tr.thread);
            }
        },
        .sync => {
            state.closeCommandPalette();
            state.syncThreadFromProvider(tr.project, tr.thread);
        },
        .handoff => {
            state.closeCommandPalette();
            // Handoff depends on the selected thread becoming the current
            // chat owner; preserve its existing replace/reuse behavior.
            openThread(state, tr, .replace);
            state.beginHandoffFromFocusedPane();
        },
        .mark_reviewed => state.markSidebarReviewed(tr.project, tr.thread, state.sidebarReviewAt(tr.project, tr.thread)),
        .archive => {
            state.archiveThreadAtIndex(tr.project, tr.thread);
            state.command_controller.selected = 0;
            state.markDirty();
        },
        .issue_new_chat, .issue_attach, .issue_open_github, .issue_copy_link => {},
    }
}

/// Renders the palette overlay: scrim, chrome, search field, scope line,
/// result rows, optional action submenu, footer key hints, and scrollbar.
pub fn render(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.command_controller.open) {
        switcher_seeded = false;
        if (issue_text_used) {
            issue_text_used = false;
            settings_text.reset();
        }
        return;
    }
    computeLayout(state, width, height);
    if (switcherMode(state)) return renderSwitcher(state, width, height);
    if (issueMode(state)) return renderIssuePicker(state, width, height);

    // Scrim + modal chrome. The panel fill derives from the dark `background`
    // via a small lighten, NOT COLOR_PANEL_ALT: under omarchy themes panel_alt /
    // panel_muted are sourced from terminal color0/color8, which can be *light*
    // mid-grays. Using them as the body-text backdrop produced light-text-on-
    // light-panel and made the palette unreadable. Lightening the (always dark)
    // background keeps a subtle elevation while guaranteeing the text tokens land
    // on a dark surface, matching the contrast the rest of the UI gets on PANEL.
    // The scrim is a touch heavier (0.55) so background content reads as dimmed.
    queueRect(state, .{ .x = 0.0, .y = 0.0, .w = width, .h = height }, paletteColor(theme.scrim(theme.ui.SCRIM_ALPHA)));
    state.palette_overlay_batch.panel(
        state.allocator,
        theme.ui.snapEdges(modal_rect),
        paletteColor(theme.ui.surfaceChrome()),
        paletteColor(theme.ui.borderSubtle()),
        theme.scaledUi(theme.ui.RADIUS_LG),
        theme.ui.hairlineWidth(),
    ) catch {};

    renderSearchField(state);
    renderScopeLine(state);
    renderRows(state);
    renderFooter(state);
    if (state.command_controller.action_menu_open) renderActionMenu(state);

    // Scrollbar on the list region when results overflow.
    if (max_scroll_y > 1.0 and list_rect.h > theme.scaledUi(32.0)) {
        const track: palette.Rect = .{
            .x = modal_rect.x + modal_rect.w - theme.scaledUi(8.0),
            .y = list_rect.y + theme.scaledUi(2.0),
            .w = theme.scaledUi(3.0),
            .h = list_rect.h - theme.scaledUi(4.0),
        };
        const thumb_h = @max(theme.scaledUi(28.0), track.h * (track.h / (track.h + max_scroll_y)));
        const thumb_y = track.y + (track.h - thumb_h) * (scroll_y / max_scroll_y);
        queueRoundedRect(state, track, paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 120)), theme.scaledUi(2.0));
        queueRoundedRect(state, .{ .x = track.x, .y = thumb_y, .w = track.w, .h = thumb_h }, paletteColor(theme.scrollbarThumb(listHovered(state))), theme.scaledUi(2.0));
    }
}

// ---------------------------------------------------------------------------
// Layout + result building
// ---------------------------------------------------------------------------

/// Recomputes the modal geometry and result rows for the current state. Pure
/// function of state + window size; cheap enough to run twice per frame.
fn computeLayout(state: *runtime.AppState, width: f32, height: f32) void {
    if (switcherMode(state)) return computeSwitcherLayout(state, width, height);
    if (issueMode(state)) return computeIssueLayout(state, width, height);
    switcher_seeded = false;
    const modal_w = theme.clampf(width * 0.46, theme.scaledUi(480.0), theme.scaledUi(720.0));
    const modal_h = theme.clampf(height * 0.62, theme.scaledUi(340.0), theme.scaledUi(640.0));
    // Anchored in the upper third like launcher UIs, so results grow downward
    // and the eye line stays stable while typing.
    const modal_y = @max(height * 0.14, theme.scaledUi(24.0));
    modal_rect = .{ .x = (width - modal_w) * 0.5, .y = modal_y, .w = modal_w, .h = modal_h };

    const pad = theme.scaledUi(PAD_CSS);
    input_rect = .{
        .x = modal_rect.x + pad,
        .y = modal_rect.y + pad,
        .w = modal_rect.w - pad * 2.0,
        .h = theme.scaledUi(INPUT_H_CSS),
    };
    // Only a scoped history view has a scope line; the global view needs no
    // caption (it was plain, non-interactive "All workspaces" text).
    const scope_h = if (state.command_controller.scope_project != null or state.command_controller.activity_filter != null) theme.scaledUi(22.0) else theme.scaledUi(4.0);
    const list_top = input_rect.y + input_rect.h + scope_h + theme.scaledUi(4.0);
    const footer_h = theme.scaledUi(FOOTER_H_CSS);
    list_rect = .{
        .x = modal_rect.x + pad,
        .y = list_top,
        .w = modal_rect.w - pad * 2.0,
        .h = @max(modal_rect.y + modal_rect.h - footer_h - list_top, 0.0),
    };

    rebuildResults(state);

    // Row geometry: headers are shorter than selectable rows. A leading
    // section label gets 8px of air below the scope line.
    const lead: f32 = if (result_count > 0 and results[0].ref == .header) theme.scaledUi(8.0) else 0.0;
    var content_h: f32 = lead;
    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        content_h += if (results[i].ref == .header) theme.scaledUi(HEADER_H_CSS) else theme.scaledUi(ROW_H_CSS);
    }
    max_scroll_y = @max(content_h - list_rect.h, 0.0);
    scroll_y = theme.clampf(scroll_y, 0.0, max_scroll_y);

    var y = list_rect.y - scroll_y + lead;
    i = 0;
    while (i < result_count) : (i += 1) {
        const h = if (results[i].ref == .header) theme.scaledUi(HEADER_H_CSS) else theme.scaledUi(ROW_H_CSS);
        row_rects[i] = .{ .x = list_rect.x, .y = y, .w = list_rect.w, .h = h };
        y += h;
    }

    if (reveal_selected) {
        reveal_selected = false;
        const prev_scroll_y = scroll_y;
        ensureSelectedVisible(state);
        if (scroll_y != prev_scroll_y) {
            // Re-derive row rects after scroll adjustment so hits match visuals.
            y = list_rect.y - scroll_y + lead;
            i = 0;
            while (i < result_count) : (i += 1) {
                const h = if (results[i].ref == .header) theme.scaledUi(HEADER_H_CSS) else theme.scaledUi(ROW_H_CSS);
                row_rects[i] = .{ .x = list_rect.x, .y = y, .w = list_rect.w, .h = h };
                y += h;
            }
        }
    }

    computeActionMenuLayout(state);
}

/// Workspace switcher popover: anchored under the sidebar trigger, sized to
/// its rows, no scope line or footer.
fn computeSwitcherLayout(state: *runtime.AppState, width: f32, height: f32) void {
    rebuildResults(state);
    if (!switcher_seeded) {
        switcher_seeded = true;
        seedSwitcherSelection(state);
    }
    const strip_anchor = @import("workspace_strip.zig").workspaceSwitcherAnchor();
    const sidebar_anchor = sidebar.workspaceSwitcherAnchor();
    const anchor = if (strip_anchor.w > 0.0)
        strip_anchor
    else
        sidebar_anchor;
    const margin = theme.scaledUi(8.0);
    const pad = theme.scaledUi(SWITCHER_PAD_CSS);
    const row_h = theme.scaledUi(SWITCHER_ROW_H_CSS);
    const input_h = theme.scaledUi(SWITCHER_INPUT_H_CSS);
    const popover_w = @min(@max(anchor.w, theme.scaledUi(300.0)), @max(width - margin * 2.0, theme.scaledUi(200.0)));
    const raw_x = if (anchor.w > 0.0) anchor.x else margin;
    const x = theme.clampf(raw_x, margin, @max(width - popover_w - margin, margin));
    const y = if (anchor.h > 0.0) anchor.y + anchor.h + theme.scaledUi(4.0) else theme.scaledUi(48.0);
    const content_h = row_h * @as(f32, @floatFromInt(@max(result_count, 1)));
    const max_h = @max(height - y - margin, theme.scaledUi(120.0));
    const popover_h = @min(pad * 3.0 + input_h + content_h, max_h);
    modal_rect = .{ .x = x, .y = y, .w = popover_w, .h = popover_h };
    input_rect = .{ .x = x + pad, .y = y + pad, .w = popover_w - pad * 2.0, .h = input_h };
    const list_top = input_rect.y + input_h + pad;
    list_rect = .{
        .x = x + pad,
        .y = list_top,
        .w = popover_w - pad * 2.0,
        .h = @max(y + popover_h - pad - list_top, 0.0),
    };
    max_scroll_y = @max(content_h - list_rect.h, 0.0);
    scroll_y = theme.clampf(scroll_y, 0.0, max_scroll_y);
    layoutSwitcherRows();
    if (reveal_selected) {
        reveal_selected = false;
        ensureSelectedVisible(state);
        layoutSwitcherRows();
    }
    action_count = 0;
    state.command_controller.action_menu_open = false;
}

/// Set once per switcher opening: the first frame highlights the row that
/// carries the check (the current workspace, or All workspaces), so the
/// keyboard starts where the user is instead of on the top row.
var switcher_seeded: bool = false;

fn seedSwitcherSelection(state: *runtime.AppState) void {
    if (state.commandPaletteQuery().len > 0) return;
    const active_ctx = state.contextWorkspaceIndex();
    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        const current = switch (results[i].ref) {
            .all_workspaces => !state.isSidebarHidden() and state.sidebar_all_workspaces,
            .workspace => |pi| if (state.isSidebarHidden())
                (active_ctx != null and active_ctx.? == pi)
            else
                (!state.sidebar_all_workspaces and pi == state.project_controller.selected_index),
            else => false,
        };
        if (!current) continue;
        state.command_controller.selected = i;
        reveal_selected = true;
        return;
    }
}

fn layoutSwitcherRows() void {
    const row_h = theme.scaledUi(SWITCHER_ROW_H_CSS);
    const gear_size = theme.scaledUi(SWITCHER_GEAR_CSS);
    var y = list_rect.y - scroll_y;
    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        row_rects[i] = .{ .x = list_rect.x, .y = y, .w = list_rect.w, .h = row_h };
        gear_rects[i] = switch (results[i].ref) {
            // Same fixed gear slot the row renderer uses (switcherSlots), so
            // the hit region, hover square and glyph always line up.
            .workspace => .{
                .x = switcherSlots(row_rects[i]).gear_x,
                .y = y + (row_h - gear_size) * 0.5,
                .w = gear_size,
                .h = gear_size,
            },
            else => null,
        };
        y += row_h;
    }
}

const SwitcherEntry = struct {
    ref: ResultRef,
    /// Recency in ms (0 = unknown).
    at: i64,
    score: i32,
    /// Tie-break: open before closed; open by index asc, closed newest-closed first.
    order: i64,
};

fn switcherEntryLessThan(has_query: bool, a: SwitcherEntry, b: SwitcherEntry) bool {
    if (has_query and a.score != b.score) return a.score > b.score;
    if (a.at != b.at) return a.at > b.at;
    return a.order < b.order;
}

/// Newest recency signal for an open workspace: GUI selection time or the
/// newest thread activity (seconds → ms), whichever is later.
fn openWorkspaceRecencyMs(project: *const native_state.Project) i64 {
    var at = workspace_identity.lastUsedMs(project.id);
    for (project.threads.items) |*thread| {
        if (thread.archived) continue;
        at = @max(at, thread.last_activity_at * std.time.ms_per_s);
    }
    return at;
}

/// Switcher rows: All workspaces, open workspaces by recency, New workspace,
/// then a collapsible "Closed workspaces" group (all filtered by the query).
fn buildWorkspaceSwitcher(state: *runtime.AppState, query: []const u8) void {
    const has_query = query.len > 0;
    if (!has_query or fuzzyScore("All workspaces", query) != null) appendResult(.all_workspaces);

    var entries: [MAX_CANDIDATES]SwitcherEntry = undefined;
    var entry_count: usize = 0;
    for (state.project_controller.projects.items, 0..) |*project, pi| {
        if (entry_count >= entries.len) break;
        if (!listedWorkspace(project)) continue;
        const score = if (has_query) (maxOptional(fuzzyScore(project.label, query), if (fuzzyScore(project.path, query)) |v| v - 50 else null) orelse continue) else 0;
        entries[entry_count] = .{
            .ref = .{ .workspace = pi },
            .at = openWorkspaceRecencyMs(project),
            .score = score,
            .order = @intCast(pi),
        };
        entry_count += 1;
    }
    std.sort.pdq(SwitcherEntry, entries[0..entry_count], has_query, switcherEntryLessThan);
    for (entries[0..entry_count]) |entry| {
        if (result_count + 2 >= MAX_ROWS) break;
        appendResult(entry.ref);
    }
    if (!has_query or fuzzyScore("New workspace", query) != null) appendResult(.new_workspace);

    // Closed workspaces sit in a collapsible group below; a query searches
    // them regardless so a match is never hidden behind the toggle.
    entry_count = 0;
    const archived = state.project_controller.archived_projects.items;
    for (archived, 0..) |*project, ai| {
        if (entry_count >= entries.len) break;
        const score = if (has_query) (maxOptional(fuzzyScore(project.label, query), if (fuzzyScore(project.path, query)) |v| v - 50 else null) orelse continue) else 0;
        entries[entry_count] = .{
            .ref = .{ .closed_workspace = ai },
            .at = workspace_identity.lastUsedMs(project.id),
            .score = score,
            // After every open workspace; newest-closed (highest index) first.
            .order = @as(i64, 1 << 32) + @as(i64, @intCast(archived.len - ai)),
        };
        entry_count += 1;
    }
    if (entry_count == 0) return;
    appendResult(.{ .closed_section = entry_count });
    if (!has_query and !state.command_controller.switcher_closed_expanded) return;
    std.sort.pdq(SwitcherEntry, entries[0..entry_count], has_query, switcherEntryLessThan);
    for (entries[0..entry_count]) |entry| {
        if (result_count >= MAX_ROWS) break;
        appendResult(entry.ref);
    }
}

/// Builds the result list for the current query + scope, resetting selection
/// when either changed since the last frame.
fn rebuildResults(state: *runtime.AppState) void {
    const query = state.commandPaletteQuery();
    const query_changed = query.len != last_query_len or
        !std.mem.eql(u8, last_query[0..last_query_len], query) or
        !scopeEq(last_scope, state.command_controller.scope_project) or
        last_activity_filter != state.command_controller.activity_filter or
        last_mode != state.command_controller.mode;
    if (query_changed) {
        const n = @min(query.len, last_query.len);
        @memcpy(last_query[0..n], query[0..n]);
        last_query_len = n;
        last_scope = state.command_controller.scope_project;
        last_activity_filter = state.command_controller.activity_filter;
        last_mode = state.command_controller.mode;
        state.command_controller.selected = 0;
        state.command_controller.action_menu_open = false;
        scroll_y = 0.0;
        if (issueMode(state)) {
            // Typing returns keyboard focus to the list; focus follows the
            // new top row, and the server search is debounced.
            state.command_controller.issue_focus = .list;
            state.issues.picker.focus_len = 0;
            state.issuePickerQueryChanged(query);
        }
    }

    result_count = 0;
    result_cap = if (issueMode(state)) RESULT_CAPACITY else MAX_ROWS;
    if (issueMode(state)) {
        buildIssueRows(state, query);
    } else if (switcherMode(state)) {
        buildWorkspaceSwitcher(state, query);
    } else if (state.command_controller.activity_filter) |filter| {
        buildActivityResults(state, filter, query);
    } else if (state.command_controller.scope_project) |pi| {
        buildScopedHistory(state, pi, query);
    } else if (query.len == 0) {
        buildSuggestions(state);
    } else {
        buildRanked(state, query);
    }
    clampSelection(state);
}

/// The sidebar count and the searchable command open the same scoped queue.
pub fn openReviewSearch(state: *runtime.AppState) void {
    openActivitySearch(state, .review);
}

fn openNeedsInputSearch(state: *runtime.AppState) void {
    openActivitySearch(state, .needs_input);
}

fn openFailedSearch(state: *runtime.AppState) void {
    openActivitySearch(state, .failed);
}

fn openActivitySearch(state: *runtime.AppState, filter: command_controller.ActivityFilter) void {
    const pi = state.sidebarProjectIndex();
    const scope = if (state.sidebar_all_workspaces or pi >= state.project_controller.projects.items.len) null else pi;
    if (!state.command_controller.open) state.openCommandPalette(scope) else state.command_controller.begin(scope);
    state.command_controller.activity_filter = filter;
    state.modal_text_selection_anchor = null;
    scroll_y = 0;
    state.markDirty();
}

fn buildActivityResults(state: *runtime.AppState, filter: command_controller.ActivityFilter, query: []const u8) void {
    for (state.project_controller.projects.items, 0..) |*project, pi| {
        if (!listedWorkspace(project)) continue;
        if (state.command_controller.scope_project) |scope| if (scope != pi) continue;
        for (project.threads.items, 0..) |*thread, ti| {
            if (thread.archived or thread.isSubagentView()) continue;
            const matches = switch (filter) {
                .review => sidebar.sidebarReviewEligible(state, pi, ti),
                .needs_input => thread.activityStatusForUi() == .waiting,
                .failed => thread.activityStatusForUi() == .@"error",
            };
            if (!matches) continue;
            if (query.len != 0 and fuzzy_match.indexOfIgnoreCase(project.label, query) == null and
                matchThread(thread, state.paletteThreadDescription(thread.local_thread_id), query) == null) continue;
            appendResult(.{ .thread = .{ .project = pi, .thread = ti } });
            if (result_count >= result_cap) return;
        }
    }
}

/// Empty-query global view: recent threads, then the command table, then
/// workspace switching — the palette's "home screen".
fn buildSuggestions(state: *runtime.AppState) void {
    var recent: [8]struct { ref: ThreadRef, at: i64 } = undefined;
    var recent_count: usize = 0;
    for (state.project_controller.projects.items, 0..) |*project, pi| {
        if (!listedWorkspace(project)) continue;
        for (project.threads.items, 0..) |*thread, ti| {
            if (!thread.committed or thread.archived) continue;
            const at = thread.last_activity_at;
            // Insertion sort into the small recency buffer.
            var pos = recent_count;
            while (pos > 0 and recent[pos - 1].at < at) : (pos -= 1) {}
            if (pos >= recent.len) continue;
            const tail = @min(recent_count, recent.len - 1);
            var j = tail;
            while (j > pos) : (j -= 1) recent[j] = recent[j - 1];
            recent[pos] = .{ .ref = .{ .project = pi, .thread = ti }, .at = at };
            if (recent_count < recent.len) recent_count += 1;
        }
    }
    if (recent_count > 0) {
        appendResult(.{ .header = "Recent chats" });
        for (recent[0..recent_count]) |entry| appendResult(.{ .thread = entry.ref });
    }
    var has_other_workspaces = false;
    for (state.project_controller.projects.items, 0..) |*project, pi| {
        if (pi != state.sidebarProjectIndex() and listedWorkspace(project)) {
            has_other_workspaces = true;
            break;
        }
    }
    if (has_other_workspaces) {
        appendResult(.{ .header = "Workspaces" });
        for (state.project_controller.projects.items, 0..) |*project, pi| {
            if (pi == state.sidebarProjectIndex() or !listedWorkspace(project)) continue;
            appendResult(.{ .workspace = pi });
        }
    }
    if (state.project_controller.archived_projects.items.len > 0) {
        appendResult(.{ .header = "Closed workspaces" });
        var remaining = state.project_controller.archived_projects.items.len;
        while (remaining > 0) {
            remaining -= 1;
            appendResult(.{ .closed_workspace = remaining });
        }
    }
    appendResult(.{ .header = "Commands" });
    for (STATIC_COMMANDS, 0..) |command, ci| {
        if (!command.enabled(state)) continue;
        appendResult(.{ .command = ci });
    }
}

/// Sidebar "History" scope: one workspace's agent TUIs and committed threads,
/// recency bucketed when browsing and filtered when searching.
fn buildScopedHistory(state: *runtime.AppState, project_index: usize, query: []const u8) void {
    if (project_index >= state.project_controller.projects.items.len) return;
    const project = &state.project_controller.projects.items[project_index];
    var entries: [MAX_CANDIDATES]HistoryEntry = undefined;
    var entry_count: usize = 0;

    const dock_count = project.terminal_docks.items.len + 1;
    for (0..dock_count) |dock_index| {
        const dock_id: u32 = if (dock_index == 0) 0 else project.terminal_docks.items[dock_index - 1].id;
        const activity_at_ms = state.workspaceAgentTuiHistoryAt(project_index, dock_id);
        if (activity_at_ms == 0) continue;
        const provider = state.workspaceAgentTuiProvider(project_index, dock_id) orelse continue;
        if (query.len > 0 and !matchAgentTui(state, project_index, dock_id, provider, query)) continue;
        if (entry_count >= entries.len) break;
        entries[entry_count] = .{
            .ref = .{ .agent_tui = .{ .project = project_index, .dock = dock_id } },
            .at = @divTrunc(activity_at_ms, std.time.ms_per_s),
        };
        entry_count += 1;
    }

    const sorted = project.sortedCommittedThreadIndices(state.allocator);
    for (sorted) |ti| {
        if (ti >= project.threads.items.len or entry_count >= entries.len) continue;
        const thread = &project.threads.items[ti];
        if (query.len > 0 and maxOptional(matchThread(thread, state.paletteThreadDescription(thread.local_thread_id), query), matchLinkedIssues(state.threadIssues(thread.local_thread_id), query)) == null) continue;
        entries[entry_count] = .{
            .ref = .{ .thread = .{ .project = project_index, .thread = ti } },
            .at = thread.last_activity_at,
        };
        entry_count += 1;
    }
    for (state.paletteHistoryItems(), 0..) |item, hi| {
        if (entry_count >= entries.len) break;
        if (!std.mem.eql(u8, item.workspace_id, project.id)) continue;
        if (query.len > 0 and matchHistoryItem(item, query) == null) continue;
        entries[entry_count] = .{
            .ref = .{ .history = hi },
            .at = item.last_activity_at orelse 0,
        };
        entry_count += 1;
    }

    std.sort.pdq(HistoryEntry, entries[0..entry_count], {}, historyEntryLessThan);
    const now = unixTimestampSeconds();
    var bucket: usize = 0; // 0 = none emitted, 1 = today, 2 = week, 3 = older
    for (entries[0..entry_count]) |entry| {
        if (query.len == 0) {
            const age = now - entry.at;
            const next_bucket: usize = if (age < 60 * 60 * 24) 1 else if (age < 60 * 60 * 24 * 7) 2 else 3;
            if (next_bucket > bucket) {
                bucket = next_bucket;
                appendResult(.{ .header = switch (next_bucket) {
                    1 => "TODAY",
                    2 => "THIS WEEK",
                    else => "OLDER",
                } });
            }
        }
        appendResult(entry.ref);
        if (result_count >= MAX_ROWS) break;
    }
}

fn historyEntryLessThan(_: void, a: HistoryEntry, b: HistoryEntry) bool {
    return a.at > b.at;
}

/// Query view: every source scored into one ranked list.
fn buildRanked(state: *runtime.AppState, query: []const u8) void {
    var candidates: [MAX_CANDIDATES]Candidate = undefined;
    var candidate_count: usize = 0;

    for (STATIC_COMMANDS, 0..) |command, ci| {
        if (!command.enabled(state)) continue;
        const fields = [_]fuzzy_match.Field{
            .{ .text = command.title },
            .{ .text = command.keywords, .penalty = 100 },
        };
        if (fuzzy_match.score(&fields, query)) |score| {
            appendCandidate(&candidates, &candidate_count, .{ .ref = .{ .command = ci }, .score = score + 50 });
        }
    }
    const now = unixTimestampSeconds();
    for (state.project_controller.projects.items, 0..) |*project, pi| {
        const label_score = fuzzyScore(project.label, query);
        if (label_score) |score| {
            if (pi != state.sidebarProjectIndex() and listedWorkspace(project)) {
                appendCandidate(&candidates, &candidate_count, .{ .ref = .{ .workspace = pi }, .score = score + 25 });
            }
        }
        // Companion conversations open from the COMPANIONS section, not as chats.
        if (!listedWorkspace(project)) continue;
        for (project.threads.items, 0..) |*thread, ti| {
            if (!thread.committed or thread.archived) continue;
            if (maxOptional(matchThread(thread, state.paletteThreadDescription(thread.local_thread_id), query), matchLinkedIssues(state.threadIssues(thread.local_thread_id), query))) |score| {
                // Mild recency boost keeps fresh threads above stale equal
                // matches without letting recency beat match quality.
                const age_days: i32 = @intCast(@min(@divTrunc(@max(now - thread.last_activity_at, 0), 60 * 60 * 24), 30));
                appendCandidate(&candidates, &candidate_count, .{
                    .ref = .{ .thread = .{ .project = pi, .thread = ti } },
                    .score = score + (30 - age_days),
                });
            }
        }
        const dock_count = project.terminal_docks.items.len + 1;
        for (0..dock_count) |dock_index| {
            const dock_id: u32 = if (dock_index == 0) 0 else project.terminal_docks.items[dock_index - 1].id;
            if (state.workspaceAgentTuiHistoryAt(pi, dock_id) == 0) continue;
            const provider = state.workspaceAgentTuiProvider(pi, dock_id) orelse continue;
            if (!matchAgentTui(state, pi, dock_id, provider, query)) continue;
            appendCandidate(&candidates, &candidate_count, .{
                .ref = .{ .agent_tui = .{ .project = pi, .dock = dock_id } },
                .score = fuzzyScore(agentTuiSearchLabel(provider), query) orelse 200,
            });
        }
    }
    for (state.paletteHistoryItems(), 0..) |item, hi| {
        const score = matchHistoryItem(item, query) orelse continue;
        const age_days: i32 = @intCast(@min(@divTrunc(@max(now - (item.last_activity_at orelse 0), 0), 60 * 60 * 24), 30));
        // Cold threads rank just under an equally matching open thread.
        appendCandidate(&candidates, &candidate_count, .{ .ref = .{ .history = hi }, .score = score + (30 - age_days) - 5 });
    }
    for (state.project_controller.archived_projects.items, 0..) |*project, ai| {
        const label_score = fuzzyScore(project.label, query);
        const path_score = fuzzyScore(project.path, query);
        const action_score = maxOptional(
            fuzzyScore("reopen workspace", query),
            fuzzyScore("closed workspace", query),
        );
        const best = maxOptional(
            maxOptional(label_score, if (path_score) |s| s - 50 else null),
            if (action_score) |s| s - @as(i32, @intCast(@min(ai, 40))) else null,
        );
        if (best) |score| {
            appendCandidate(&candidates, &candidate_count, .{ .ref = .{ .closed_workspace = ai }, .score = score + 20 });
        }
    }

    std.sort.pdq(Candidate, candidates[0..candidate_count], {}, candidateLessThan);
    for (candidates[0..@min(candidate_count, MAX_ROWS)]) |candidate| {
        appendResult(candidate.ref);
    }
}

fn candidateLessThan(_: void, a: Candidate, b: Candidate) bool {
    return a.score > b.score;
}

fn appendCandidate(buf: *[MAX_CANDIDATES]Candidate, count: *usize, candidate: Candidate) void {
    if (count.* >= buf.len) return;
    buf[count.*] = candidate;
    count.* += 1;
}

fn appendResult(ref: ResultRef) void {
    if (result_count >= result_cap) return;
    results[result_count] = .{ .ref = ref };
    result_count += 1;
}

/// Title/description penalty: a description hit ranks below an equal title
/// hit but above message-body matches.
const DESCRIPTION_PENALTY: i32 = 150;
const BODY_MATCH_SCORE: i32 = 200;

/// Scores a thread against the query: title and generated description
/// (typo-tolerant, any word order) first, then message bodies as a weaker
/// hit (every query word as a substring somewhere, words >= 3 bytes, capped
/// scan).
fn matchThread(thread: anytype, description: []const u8, query: []const u8) ?i32 {
    if (scoreTitleAndDescription(thread.title, description, query)) |score| return score;
    var token_buf: [fuzzy_match.MAX_TOKENS][]const u8 = undefined;
    const tokens = fuzzy_match.tokenize(query, &token_buf);
    if (tokens.len == 0) return null;
    for (tokens) |token| if (token.len < 3) return null;
    // Body scan budget: enough to cover long threads without making each
    // keystroke scan megabytes across every workspace.
    var budget: usize = 64 * 1024;
    var found = std.StaticBitSet(fuzzy_match.MAX_TOKENS).empty;
    for (thread.messages.items) |*message| {
        const body = message.body[0..@min(message.body.len, budget)];
        for (tokens, 0..) |token, index| {
            if (!found.isSet(index) and fuzzy_match.indexOfIgnoreCase(body, token) != null) found.set(index);
        }
        if (found.count() == tokens.len) return BODY_MATCH_SCORE;
        if (budget <= body.len) break;
        budget -= body.len;
    }
    return null;
}

fn matchHistoryItem(item: anytype, query: []const u8) ?i32 {
    return maxOptional(scoreTitleAndDescription(item.title, item.description, query), matchLinkedIssues(item.issues, query));
}

/// History search over a chat's linked issues: `#123` matches the number
/// exactly, other text the issue title (ranked like a description).
fn matchLinkedIssues(refs: []const issue_controller.IssueRef, query: []const u8) ?i32 {
    const trimmed = std.mem.trim(u8, query, " \t");
    var best: ?i32 = null;
    for (refs) |ref| {
        if (trimmed.len > 1 and trimmed[0] == '#') {
            if (std.mem.eql(u8, trimmed[1..], ref.key)) best = maxOptional(best, 1000);
            continue;
        }
        if (fuzzyScore(ref.title, trimmed)) |score| best = maxOptional(best, score - DESCRIPTION_PENALTY);
    }
    return best;
}

fn scoreTitleAndDescription(title: []const u8, description: []const u8, query: []const u8) ?i32 {
    const fields = [_]fuzzy_match.Field{
        .{ .text = title },
        .{ .text = description, .penalty = DESCRIPTION_PENALTY, .subsequence = false },
    };
    return fuzzy_match.score(&fields, query);
}

fn matchAgentTui(state: *runtime.AppState, project_index: usize, dock_id: u32, provider: AgentTuiHistoryProvider, query: []const u8) bool {
    if (fuzzyScore(agentTuiSearchLabel(provider), query) != null) return true;
    var title_buf: [96]u8 = undefined;
    const dock = state.projectTerminalDock(project_index, dock_id) orelse return false;
    return fuzzyScore(dock.activeProcessLabel(&title_buf), query) != null;
}

fn agentTuiSearchLabel(provider: AgentTuiHistoryProvider) []const u8 {
    return switch (provider) {
        .codex => "Codex TUI",
        .claude => "Claude TUI",
        .opencode => "OpenCode TUI",
        .cursor => "Cursor TUI",
        .pi => "Pi TUI",
        .fx => "FX TUI",
        .antigravity => "Antigravity TUI",
        .grok => "Grok TUI",
        .amp => "Amp TUI",
        .muse => "Muse TUI",
    };
}

/// Single-field palette score; see `fuzzy_match` for the ranking tiers.
fn fuzzyScore(haystack: []const u8, needle: []const u8) ?i32 {
    return fuzzy_match.scoreText(haystack, needle);
}

/// Wall-clock seconds; `std.time.timestamp` was removed in the Zig 0.16 std
/// reorganization, so this mirrors `state.zig`'s libc-based helper.
fn unixTimestampSeconds() i64 {
    return @divTrunc(platform_runtime.unixTimestampMs(), std.time.ms_per_s);
}

fn maxOptional(a: ?i32, b: ?i32) ?i32 {
    if (a == null) return b;
    if (b == null) return a;
    return @max(a.?, b.?);
}

fn scopeEq(a: ?usize, b: ?usize) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.? == b.?;
}

// ---------------------------------------------------------------------------
// Selection + action submenu
// ---------------------------------------------------------------------------

fn isSelectable(index: usize) bool {
    return index < result_count and results[index].ref != .header;
}

fn firstSelectable() ?usize {
    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        if (isSelectable(i)) return i;
    }
    return null;
}

fn clampSelection(state: *runtime.AppState) void {
    if (isSelectable(state.command_controller.selected)) return;
    state.command_controller.selected = firstSelectable() orelse 0;
}

/// Moves the selected row by `delta`, skipping section headers.
fn moveSelection(state: *runtime.AppState, delta: i32) void {
    if (result_count == 0) return;
    var index: i64 = @intCast(state.command_controller.selected);
    const count: i64 = @intCast(result_count);
    var remaining: usize = result_count;
    while (remaining > 0) : (remaining -= 1) {
        index += delta;
        if (index < 0) index = count - 1;
        if (index >= count) index = 0;
        if (isSelectable(@intCast(index))) {
            state.command_controller.selected = @intCast(index);
            state.command_controller.action_menu_open = false;
            reveal_selected = true;
            if (issueMode(state)) syncIssueFocus(state);
            state.markDirty();
            return;
        }
    }
}

fn moveActionSelection(state: *runtime.AppState, delta: i32) void {
    if (action_count == 0) return;
    var index: i64 = @intCast(state.command_controller.action_selected);
    const count: i64 = @intCast(action_count);
    index += delta;
    if (index < 0) index = count - 1;
    if (index >= count) index = 0;
    state.command_controller.action_selected = @intCast(index);
    state.markDirty();
}

/// Tab on a thread row opens the secondary action submenu; non-thread rows
/// have a single behavior so Tab is a no-op for them.
fn toggleActionMenu(state: *runtime.AppState) void {
    if (state.command_controller.action_menu_open) {
        state.command_controller.action_menu_open = false;
        state.markDirty();
        return;
    }
    const selected = state.command_controller.selected;
    if (selected >= result_count) return;
    if (results[selected].ref != .thread and results[selected].ref != .issue) return;
    state.command_controller.action_menu_open = true;
    state.command_controller.action_selected = 0;
    state.markDirty();
}

/// Rebuilds the action submenu rows + geometry for the selected thread row.
fn computeActionMenuLayout(state: *runtime.AppState) void {
    action_count = 0;
    if (!state.command_controller.action_menu_open) return;
    const selected = state.command_controller.selected;
    if (selected >= result_count) {
        state.command_controller.action_menu_open = false;
        return;
    }
    const tr = switch (results[selected].ref) {
        .thread => |t| t,
        .issue => {
            appendAction(.issue_new_chat, "New chat", true);
            appendAction(.issue_attach, "Attach to current chat", hasFocusedGuiChat(state));
            appendAction(.issue_open_github, "Open on GitHub", true);
            appendAction(.issue_copy_link, "Copy link", true);
            placeActionMenu(selected);
            return;
        },
        else => {
            state.command_controller.action_menu_open = false;
            return;
        },
    };
    if (tr.project >= state.project_controller.projects.items.len) return;
    const project = &state.project_controller.projects.items[tr.project];
    if (tr.thread >= project.threads.items.len) return;
    const thread = &project.threads.items[tr.thread];
    const pending = thread.isSendPendingForUi();
    const can_sync = thread.provider_thread_id != null and !pending;
    const in_tui = state.threadIsOpenInTui(tr.project, tr.thread);

    if (sidebar.sidebarReviewEligible(state, tr.project, tr.thread)) appendAction(.mark_reviewed, "Mark reviewed", true);
    appendAction(.open_new, "Open in new pane", true);
    appendAction(.replace, "Replace current pane", true);
    appendAction(.open_tui, if (in_tui) "Open as chat" else "Open in TUI", in_tui or can_sync);
    appendAction(.sync, "Sync chat", can_sync);
    appendAction(.handoff, "Handoff to another agent", !pending);
    appendAction(.archive, "Archive chat", !pending);
    placeActionMenu(selected);
}

/// Positions the submenu for `action_count` rows under (or above) a row.
fn placeActionMenu(selected: usize) void {
    const row_h = theme.scaledUi(32.0);
    const menu_w = theme.scaledUi(220.0);
    const menu_pad = theme.scaledUi(6.0);
    const menu_h = menu_pad * 2.0 + row_h * @as(f32, @floatFromInt(action_count));
    const anchor = row_rects[selected];
    var menu_x = anchor.x + anchor.w - menu_w - theme.scaledUi(8.0);
    var menu_y = anchor.y + anchor.h - theme.scaledUi(2.0);
    menu_x = theme.clampf(menu_x, modal_rect.x + theme.scaledUi(8.0), modal_rect.x + modal_rect.w - menu_w - theme.scaledUi(8.0));
    if (menu_y + menu_h > modal_rect.y + modal_rect.h) menu_y = anchor.y - menu_h + theme.scaledUi(2.0);
    action_menu_rect = .{ .x = menu_x, .y = menu_y, .w = menu_w, .h = menu_h };
    var i: usize = 0;
    while (i < action_count) : (i += 1) {
        action_rects[i] = .{
            .x = menu_x + theme.scaledUi(4.0),
            .y = menu_y + menu_pad + row_h * @as(f32, @floatFromInt(i)),
            .w = menu_w - theme.scaledUi(8.0),
            .h = row_h,
        };
    }
}

fn appendAction(kind: ThreadAction, label: []const u8, enabled: bool) void {
    if (action_count >= MAX_ACTIONS) return;
    action_kinds[action_count] = kind;
    action_labels[action_count] = label;
    action_enabled[action_count] = enabled;
    action_count += 1;
}

/// Keeps the keyboard selection inside the list viewport by nudging scroll.
fn ensureSelectedVisible(state: *runtime.AppState) void {
    const selected = state.command_controller.selected;
    if (selected >= result_count) return;
    const row = row_rects[selected];
    const top = list_rect.y;
    const bottom = list_rect.y + list_rect.h;
    if (row.y < top) {
        scroll_y = @max(scroll_y - (top - row.y), 0.0);
    } else if (row.y + row.h > bottom) {
        scroll_y = @min(scroll_y + (row.y + row.h - bottom), max_scroll_y);
    }
}

// ---------------------------------------------------------------------------
// Thread helpers
// ---------------------------------------------------------------------------

/// Pane id of the chat pane currently showing `thread_index`, if any.
fn threadOpenPaneId(project: *const native_state.Project, thread_index: usize) ?runtime.WorkspacePaneId {
    for (project.workspace_layout.panes.items) |*pane| {
        switch (pane.ref) {
            .chat => |ref| if (ref.thread_index == thread_index) return pane.id,
            else => {},
        }
    }
    return null;
}

fn threadOpenIntentForActivation(replace: bool) ThreadOpenIntent {
    return if (replace) .replace else .new_pane;
}

/// Enter opens a new pane; Ctrl/Cmd+Enter retains the former replace/reuse
/// behavior, including focusing an existing pane for the selected thread.
fn openThread(state: *runtime.AppState, tr: ThreadRef, intent: ThreadOpenIntent) void {
    if (tr.project >= state.project_controller.projects.items.len) return;
    if (intent == .new_pane) {
        state.openThreadInWorkspaceSplit(tr.project, tr.thread);
        return;
    }
    const project = &state.project_controller.projects.items[tr.project];
    if (threadOpenPaneId(project, tr.thread)) |pane_id| {
        state.focusWorkspaceOpenPane(tr.project, pane_id);
        state.markDirty();
        return;
    }
    state.selectThreadForProject(tr.project, tr.thread);
}

fn openAgentTuiHistoryEntry(state: *runtime.AppState, tui: AgentTuiRef) void {
    _ = state.openWorkspaceAgentTuiHistory(tui.project, tui.dock);
}

// ---------------------------------------------------------------------------
// Command run/enabled fns (thin wrappers over AppState)
// ---------------------------------------------------------------------------

fn alwaysEnabled(_: *runtime.AppState) bool {
    return true;
}

fn companionCommandsShown(state: *runtime.AppState) bool {
    return state.companionPaletteCommandsVisible();
}

fn canCreateCompanion(state: *runtime.AppState) bool {
    return companionCommandsShown(state) and !state.companion_roster.isFull();
}

fn runNewCompanion(state: *runtime.AppState) void {
    companion_ui.openNewCompanion(state);
}

fn runOpenCompanions(state: *runtime.AppState) void {
    companion_ui.openFromSidebar(state);
}

/// The daemon's Companions workspace is reached through the Companions
/// sidebar row and the panel, never listed as a workspace.
fn listedWorkspace(project: *const native_state.Project) bool {
    return !runtime.AppState.isCompanionsWorkspace(project);
}

/// Static workspace commands act on the currently selected workspace at
/// activation, like the other workspace entries. `scope_project` is
/// history-filter state that survives `closeCommandPalette`, so reading it
/// here could retarget a stale prior workspace (especially for live/daemon
/// `runStaticCommandById` while the palette is closed).
fn commandTargetProject(state: *runtime.AppState) ?usize {
    const index = state.sidebarProjectIndex();
    if (index >= state.project_controller.projects.items.len) return null;
    return index;
}

fn hasCommandTargetProject(state: *runtime.AppState) bool {
    return commandTargetProject(state) != null;
}

fn hasProjects(state: *runtime.AppState) bool {
    return state.project_controller.projects.items.len > 0;
}

fn hasCustomScrollingColumnWidth(state: *runtime.AppState) bool {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    return state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout.hasCustomScrollPaneExtent();
}

fn adjacentPaneForCommand(state: *runtime.AppState, previous: bool) ?runtime.WorkspacePaneId {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return null;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    const focused_pane_id = layout.focused_pane_id orelse return null;
    return layout.adjacentTiledPaneIdInSidebarOrder(
        focused_pane_id,
        paneTraversalDirection(state.app_config.workspace_scroll_direction, previous),
    );
}

fn canFocusPreviousPane(state: *runtime.AppState) bool {
    return adjacentPaneForCommand(state, true) != null;
}

fn canFocusNextPane(state: *runtime.AppState) bool {
    return adjacentPaneForCommand(state, false) != null;
}

fn hasProjectsAndGrok(state: *runtime.AppState) bool {
    return hasProjects(state) and native_state.AppState.grokTuiInstalled();
}

fn grokSetupNeeded(_: *runtime.AppState) bool {
    return !native_state.AppState.grokTuiInstalled();
}

fn hasProjectsAndAntigravity(state: *runtime.AppState) bool {
    return hasProjects(state) and native_state.AppState.antigravityTuiInstalled();
}

fn antigravityInstalled(_: *runtime.AppState) bool {
    return native_state.AppState.antigravityTuiInstalled();
}

fn antigravitySetupNeeded(_: *runtime.AppState) bool {
    return !native_state.AppState.antigravityTuiInstalled();
}

fn canZoomFocusedPane(state: *runtime.AppState) bool {
    return state.canToggleFocusedWorkspacePaneMaximized();
}

fn hasQuickPane(state: *runtime.AppState) bool {
    return state.currentProjectQuickPane() != null;
}

fn hasFocusedGuiChat(state: *runtime.AppState) bool {
    return focusedGuiThreadIndex(state) != null;
}

fn hasFocusedCommittedGuiChat(state: *runtime.AppState) bool {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    const index = focusedGuiThreadIndex(state) orelse return false;
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    return index < project.threads.items.len and project.threads.items[index].committed;
}

fn runReviewChanges(state: *runtime.AppState) void {
    if (!state.openCommitSheetForFocusedChat()) state.setSidebarNotice("Focus a chat to review its changes.");
}

fn runCommitAndPush(state: *runtime.AppState) void {
    if (!state.startCommitAndPushForFocusedChat()) state.setSidebarNotice("Focus a chat to commit its changes.");
}

fn runPush(state: *runtime.AppState) void {
    if (!state.startPushForFocusedChat()) state.setSidebarNotice("Focus a chat to push its branch.");
}

fn canCreatePullRequest(state: *runtime.AppState) bool {
    return hasFocusedCommittedGuiChat(state) and !state.focusedChatHasKnownPr();
}

/// The focused chat's branch has a PR this app opened or found.
fn hasFocusedKnownPullRequest(state: *runtime.AppState) bool {
    return hasFocusedCommittedGuiChat(state) and state.focusedChatHasKnownPr();
}

fn runPullRequest(state: *runtime.AppState) void {
    if (!state.startPullRequestForFocusedChat()) state.setSidebarNotice("Focus a chat to open a pull request for its branch.");
}

fn workspaceNotBusy(state: *runtime.AppState) bool {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    for (state.project_controller.projects.items[state.project_controller.selected_index].threads.items) |*thread| {
        if (thread.isSendPendingForUi()) return false;
    }
    return true;
}

fn hasClosedWorkspaces(state: *runtime.AppState) bool {
    return state.project_controller.archived_projects.items.len > 0;
}

fn hasBrowserPane(state: *runtime.AppState) bool {
    return state.currentProjectVisibleBrowserPaneId() != null;
}

fn hasBrowserTab(state: *runtime.AppState) bool {
    return hasBrowserPane(state) and state.browserTabCount() > 0;
}

fn canMoveBrowserTabLeft(state: *runtime.AppState) bool {
    return hasBrowserTab(state) and state.activeBrowserTabIndex() > 0;
}

fn canMoveBrowserTabRight(state: *runtime.AppState) bool {
    return hasBrowserTab(state) and state.activeBrowserTabIndex() + 1 < state.browserTabCount();
}

fn currentWorkspaceHerdrLinked(state: *runtime.AppState) bool {
    return state.project_controller.selected_index < state.project_controller.projects.items.len and
        state.project_controller.projects.items[state.project_controller.selected_index].herdr_link != null;
}

fn currentWorkspaceHasHerdrAttachTerminal(state: *runtime.AppState) bool {
    if (!currentWorkspaceHerdrLinked(state)) return false;
    const link = state.project_controller.projects.items[state.project_controller.selected_index].herdr_link.?;
    return link.attach_dock_id != null;
}

fn currentThreadNotPending(state: *runtime.AppState) bool {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    if (project.selected_thread_index >= project.threads.items.len) return false;
    const thread = &project.threads.items[project.selected_thread_index];
    return thread.committed and !thread.isSendPendingForUi();
}

fn currentThreadCommitted(state: *runtime.AppState) bool {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    if (project.selected_thread_index >= project.threads.items.len) return false;
    return project.threads.items[project.selected_thread_index].committed;
}

fn canRegenerateChatTitle(state: *runtime.AppState) bool {
    return state.canRegenerateCurrentThreadTitle();
}

fn canSyncCurrentThread(state: *runtime.AppState) bool {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    const thread_index = focusedGuiThreadIndex(state) orelse return false;
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    if (thread_index >= project.threads.items.len) return false;
    const thread = &project.threads.items[thread_index];
    return thread.provider_thread_id != null and !thread.isSendPendingForUi();
}

fn canOpenFocusedThreadInTui(state: *runtime.AppState) bool {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    const thread_index = focusedGuiThreadIndex(state) orelse return false;
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    if (thread_index >= project.threads.items.len) return false;
    const thread = &project.threads.items[thread_index];
    return thread.provider_thread_id != null;
}

fn canOpenFocusedCodexThreadInTui(state: *runtime.AppState) bool {
    return canOpenFocusedThreadInTui(state) and focusedGuiThreadProvider(state) == .codex;
}

fn canOpenFocusedNonCodexThreadInTui(state: *runtime.AppState) bool {
    const provider = focusedGuiThreadProvider(state) orelse return false;
    return provider != .codex and canOpenFocusedThreadInTui(state);
}

fn canHandoffFocusedPane(state: *runtime.AppState) bool {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    const pane_id = project.workspace_layout.focused_pane_id orelse return false;
    return switch (state.workspacePaneKindById(pane_id) orelse return false) {
        .chat => blk: {
            const thread_index = state.workspaceChatThreadIndexByPane(pane_id) orelse break :blk false;
            break :blk thread_index < project.threads.items.len and !project.threads.items[thread_index].isSendPendingForUi();
        },
        .terminal => blk: {
            const dock_id = state.workspaceTerminalDockIdByPane(pane_id) orelse break :blk false;
            break :blk state.projectTerminalSurface(state.project_controller.selected_index, dock_id) != null;
        },
        .browser, .file => false,
    };
}

fn disabledNoticeForCommand(state: *runtime.AppState, id: []const u8) []const u8 {
    if (std.mem.eql(u8, id, "thread.open_current_codex_tui") or std.mem.eql(u8, id, "thread.open_current_tui")) {
        const thread_index = focusedGuiThreadIndex(state) orelse return "Focus a GUI chat pane before opening a thread in TUI.";
        if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return "No workspace selected.";
        const project = &state.project_controller.projects.items[state.project_controller.selected_index];
        if (thread_index >= project.threads.items.len) return "Focused chat thread is unavailable.";
        const thread = &project.threads.items[thread_index];
        if (thread.provider_thread_id == null) return "Thread has no provider session id yet.";
    }
    if (std.mem.eql(u8, id, "workspace.reopen")) return "No closed workspaces to reopen.";
    if (std.mem.eql(u8, id, "workspace.grok_tui")) return "Grok Build is not installed. Run “Set up Grok Build” first.";
    if (std.mem.eql(u8, id, "app.grok_setup")) return "Grok Build is already installed.";
    if (std.mem.eql(u8, id, "workspace.antigravity_tui")) return "Antigravity CLI is not installed. Run “Set up Antigravity CLI” first.";
    if (std.mem.eql(u8, id, "app.antigravity_setup")) return "Antigravity CLI is already installed.";
    if (std.mem.eql(u8, id, "app.antigravity_sign_in")) return "Antigravity CLI is not installed. Run “Set up Antigravity CLI” first.";
    if (std.mem.eql(u8, id, "workspace.herdr_focus_terminal")) return "Current workspace is not linked to Herdr.";
    if (std.mem.eql(u8, id, "workspace.herdr_unlink")) return "Current workspace is already running locally.";
    return "Command is unavailable right now.";
}

fn focusedGuiThreadIndex(state: *runtime.AppState) ?usize {
    const pane_id = state.focusedWorkspaceChatPaneId() orelse return null;
    return state.workspaceChatThreadIndexByPane(pane_id);
}

fn focusedGuiThreadProvider(state: *runtime.AppState) ?Provider {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return null;
    const thread_index = focusedGuiThreadIndex(state) orelse return null;
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    if (thread_index >= project.threads.items.len) return null;
    return project.threads.items[thread_index].provider;
}

fn runStartFromIssue(state: *runtime.AppState) void {
    state.openIssuePalette();
}

fn runNewChat(state: *runtime.AppState) void {
    if (state.project_controller.projects.items.len == 0) return;
    state.createThreadForProject(@min(state.sidebarProjectIndex(), state.project_controller.projects.items.len - 1));
}

fn runChooseChatModel(state: *runtime.AppState) void {
    state.openPaletteModelPicker();
}

fn runChatRunConfig(state: *runtime.AppState) void {
    state.openRunConfigPopover();
}

fn runChooseChatDirectory(state: *runtime.AppState) void {
    state.openPaletteDirectoryPicker();
}

fn runSyncCurrentThread(state: *runtime.AppState) void {
    const thread_index = focusedGuiThreadIndex(state) orelse return;
    state.syncThreadFromProvider(state.project_controller.selected_index, thread_index);
}

fn canRewindCurrent(state: *runtime.AppState) bool {
    return state.canRewindCurrentChat();
}

fn runRewindCurrent(state: *runtime.AppState) void {
    state.openRewindForCurrentChat();
}

fn runHandoffCurrent(state: *runtime.AppState) void {
    state.beginHandoffFromFocusedPane();
}

fn runOpenCurrentThreadInTui(state: *runtime.AppState) void {
    const thread_index = focusedGuiThreadIndex(state) orelse return;
    state.openThreadInTui(state.project_controller.selected_index, thread_index);
}

fn runArchiveCurrentThread(state: *runtime.AppState) void {
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    state.archiveThreadAtIndex(state.project_controller.selected_index, project.selected_thread_index);
}

fn runImportCodex(state: *runtime.AppState) void {
    state.beginThreadImport(state.project_controller.selected_index, .codex);
}

fn runImportOpencode(state: *runtime.AppState) void {
    state.beginThreadImport(state.project_controller.selected_index, .opencode);
}

fn runImportClaude(state: *runtime.AppState) void {
    state.beginThreadImport(state.project_controller.selected_index, .claude);
}

fn runSplitChatRight(state: *runtime.AppState) void {
    _ = state.splitFocusedWorkspacePaneTiledWithChatPlacement(.vertical, true);
}

fn runSplitChatDown(state: *runtime.AppState) void {
    _ = state.splitFocusedWorkspacePaneTiledWithChatPlacement(.horizontal, true);
}

fn runSplitTerminalRight(state: *runtime.AppState) void {
    _ = state.splitFocusedWorkspacePaneTiledWithTerminalPlacement(.vertical, true);
}

fn runSplitTerminalDown(state: *runtime.AppState) void {
    _ = state.splitFocusedWorkspacePaneTiledWithTerminalPlacement(.horizontal, true);
}

fn runOpenTerminal(state: *runtime.AppState) void {
    _ = state.openTerminalPaneForProjectIndex(state.project_controller.selected_index);
}

fn runToggleBrowser(state: *runtime.AppState) void {
    state.toggleBrowser();
}

fn runToggleSidePanel(state: *runtime.AppState) void {
    state.toggleSidePanel();
}

fn runShowSidePanelAgents(state: *runtime.AppState) void {
    state.setSidePanelView(.agents);
}

fn runShowSidePanelChanges(state: *runtime.AppState) void {
    state.setSidePanelView(.changes);
}

fn runShowSidePanelFiles(state: *runtime.AppState) void {
    state.setSidePanelView(.files);
}

fn runNewBrowserTab(state: *runtime.AppState) void {
    state.createBrowserTab();
}

fn runImportCookies(state: *runtime.AppState) void {
    state.beginCookieImport();
}

fn runDuplicateBrowserTab(state: *runtime.AppState) void {
    state.duplicateBrowserTab(state.activeBrowserTabIndex());
}

fn runToggleBrowserTabPinned(state: *runtime.AppState) void {
    state.toggleBrowserTabPinned(state.activeBrowserTabIndex());
}

fn runMoveBrowserTabLeft(state: *runtime.AppState) void {
    const active = state.activeBrowserTabIndex();
    if (active > 0) state.moveBrowserTab(active, active - 1);
}

fn runMoveBrowserTabRight(state: *runtime.AppState) void {
    const active = state.activeBrowserTabIndex();
    if (active + 1 < state.browserTabCount()) state.moveBrowserTab(active, active + 1);
}

fn runCloseBrowserTab(state: *runtime.AppState) void {
    state.closeBrowserTab(state.activeBrowserTabIndex());
}

fn runClosePane(state: *runtime.AppState) void {
    _ = state.closeFocusedWorkspacePane();
}

fn runZoomPane(state: *runtime.AppState) void {
    _ = state.toggleFocusedWorkspacePaneMaximized();
}

fn runPreviousPane(state: *runtime.AppState) void {
    focusAdjacentPane(state, true);
}

fn runNextPane(state: *runtime.AppState) void {
    focusAdjacentPane(state, false);
}

fn focusAdjacentPane(state: *runtime.AppState, previous: bool) void {
    const pane_id = adjacentPaneForCommand(state, previous) orelse return;
    _ = state.focusCurrentProjectWorkspacePane(pane_id);
}

fn paneTraversalDirection(scroll_direction: app_config.WorkspaceScrollDirection, previous: bool) runtime.WorkspacePaneDirection {
    return switch (scroll_direction) {
        .horizontal => if (previous) .left else .right,
        .vertical => if (previous) .up else .down,
    };
}

fn runFloatPane(state: *runtime.AppState) void {
    _ = state.floatFocusedWorkspacePane();
}

fn runToggleQuickPane(state: *runtime.AppState) void {
    _ = state.toggleCurrentProjectQuickPane();
}

fn runMaximizeQuickPane(state: *runtime.AppState) void {
    _ = state.toggleCurrentProjectQuickPaneMaximized();
}

fn runMinimizeQuickPane(state: *runtime.AppState) void {
    _ = state.minimizeCurrentProjectQuickPane();
}

fn runPinQuickPane(state: *runtime.AppState) void {
    _ = state.toggleCurrentProjectQuickPanePinned();
}

fn runTileQuickPane(state: *runtime.AppState) void {
    _ = state.returnCurrentProjectQuickPaneToTile();
}

fn runScrollingAutomatic(state: *runtime.AppState) void {
    state.setWorkspaceScrollMode(.automatic);
}

fn runScrollingAlways(state: *runtime.AppState) void {
    state.setWorkspaceScrollMode(.always);
}

fn runScrollingDisabled(state: *runtime.AppState) void {
    state.setWorkspaceScrollMode(.disabled);
}

fn runScrollingUseGlobal(state: *runtime.AppState) void {
    state.setWorkspaceScrollMode(null);
}

fn runResetScrollingColumnWidth(state: *runtime.AppState) void {
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return;
    state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout.clearScrollPaneExtents();
    state.setSidebarNotice("Scrolling pane widths reset to Panes per view.");
    state.markDirty();
}

fn runUseCurrentRuntimeDefault(state: *runtime.AppState) void {
    state.useCurrentThreadRuntimeAsWorkspaceDefault();
}

fn runUseLocalRuntimeDefault(state: *runtime.AppState) void {
    state.useLocalAsWorkspaceRuntimeDefault();
}

fn runAddWorkspace(state: *runtime.AppState) void {
    state.openAddWorkspace(true);
}

fn runRenameWorkspace(state: *runtime.AppState) void {
    state.beginProjectRename(state.project_controller.selected_index);
}

fn runRenameCurrentChat(state: *runtime.AppState) void {
    state.beginCurrentThreadRename();
}

fn runRegenerateChatTitle(state: *runtime.AppState) void {
    state.regenerateCurrentThreadTitle();
}

fn runCloseWorkspace(state: *runtime.AppState) void {
    state.closeProjectAtIndex(state.project_controller.selected_index);
}

fn runReopenWorkspace(state: *runtime.AppState) void {
    _ = state.reopenLastClosedProject();
}

fn runOpenCodexTui(state: *runtime.AppState) void {
    runOpenAgentTui(state, .codex);
}

fn runOpenClaudeTui(state: *runtime.AppState) void {
    runOpenAgentTui(state, .claude);
}

fn runOpenOpencodeTui(state: *runtime.AppState) void {
    runOpenAgentTui(state, .opencode);
}

fn runOpenCursorTui(state: *runtime.AppState) void {
    runOpenAgentTui(state, .cursor);
}

fn runOpenGrokTui(state: *runtime.AppState) void {
    runOpenAgentTui(state, .grok);
}

fn runOpenMuseTui(state: *runtime.AppState) void {
    runOpenAgentTui(state, .muse);
}

fn runGrokSetup(state: *runtime.AppState) void {
    state.openGrokSetupGuide();
}

fn runOpenAntigravityTui(state: *runtime.AppState) void {
    runOpenAgentTui(state, .antigravity);
}

fn runAntigravitySetup(state: *runtime.AppState) void {
    state.openAntigravitySetupGuide();
}

/// Runs `agy login` in the provider dialog's setup terminal; agy owns
/// the Google sign-in and the dialog rechecks readiness when it exits.
fn runAntigravitySignIn(state: *runtime.AppState) void {
    state.loginProvider(.antigravity);
}

fn runOpenAmpTui(state: *runtime.AppState) void {
    runOpenAgentTui(state, .amp);
}

fn runHerdrHandoffWorkspace(state: *runtime.AppState) void {
    state.handoffProjectToLocalHerdrFromUi(state.project_controller.selected_index);
}

fn runFocusHerdrTerminal(state: *runtime.AppState) void {
    _ = state.focusProjectHerdrAttachTerminal(state.project_controller.selected_index);
}

fn runUnlinkHerdrWorkspace(state: *runtime.AppState) void {
    state.unlinkProjectHerdrFromUi(state.project_controller.selected_index);
}

fn runOpenAgentTui(state: *runtime.AppState, provider: AgentProvider) void {
    if (workspace_panes.gridNewPanePlacement(state)) |placement| {
        _ = state.openAgentTuiAtPlacement(state.project_controller.selected_index, provider, placement.pane_id, placement.axis, placement.new_after) catch false;
        return;
    }
    _ = state.openAgentTuiAtPlacement(state.project_controller.selected_index, provider, null, .horizontal, true) catch false;
}

fn runHistoryThisWorkspace(state: *runtime.AppState) void {
    state.command_controller.scope_project = state.project_controller.selected_index;
    state.command_controller.query_storage[0] = 0;
    state.command_controller.cursor = 0;
    state.command_controller.selected = 0;
    state.command_controller.action_menu_open = false;
    state.markDirty();
}

fn runSettings(state: *runtime.AppState) void {
    state.openSettingsModal();
}

/// Offered only while a Verde update waits on the old background service.
fn backgroundServiceRestartAvailable(state: *runtime.AppState) bool {
    return state.daemonRestartAvailable();
}

fn runRestartBackgroundService(state: *runtime.AppState) void {
    state.restartDaemonNow();
}

/// Settings > Machines: paired devices, remote access, and remote runtimes.
fn runShowMachines(state: *runtime.AppState) void {
    state.openInsights(.machines);
}

fn runOpenMachinesSettings(state: *runtime.AppState) void {
    state.openSettingsToCategory(.connections);
}

/// Every account's plan limits, tokens, and cost across machines.
fn runShowUsage(state: *runtime.AppState) void {
    state.openInsights(.usage);
}

fn runReportBug(state: *runtime.AppState) void {
    state.openBugReport();
}

fn runOpenWorkspaceSettings(state: *runtime.AppState) void {
    // The opener binds the modal by workspace id, so a later selection change
    // cannot retarget the settings surface this command aimed at.
    const index = commandTargetProject(state) orelse return;
    state.openWorkspaceSettingsForProject(index);
}

fn runNavigateBack(state: *runtime.AppState) void {
    _ = state.navigateHistory(.back);
}

fn runNavigateForward(state: *runtime.AppState) void {
    _ = state.navigateHistory(.forward);
}

fn canNavigateBack(state: *runtime.AppState) bool {
    return state.canNavigateHistory(.back);
}

fn canNavigateForward(state: *runtime.AppState) bool {
    return state.canNavigateHistory(.forward);
}

fn runToggleSidebar(state: *runtime.AppState) void {
    state.toggleSidebarCollapsed();
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

/// Search field with selection highlight + caret, matching the metrics
/// `layout.zig` uses for modal text hit-testing (font 14, +10px text inset).
/// Left/right text inset of the palette and switcher search field: at least
/// 12px, or the field's corner radius when larger, like the composers.
/// `layout.zig` maps clicks and drags with the same inset.
pub fn searchTextInset() f32 {
    return @max(theme.scaledUi(12.0), theme.scaledUi(SEARCH_FIELD_RADIUS_UI));
}

const SEARCH_FIELD_RADIUS_UI: f32 = theme.ui.RADIUS_SM;

fn renderSearchField(state: *runtime.AppState) void {
    const focused = state.palette_modal_text_focus == .command_palette;
    const value = state.commandPaletteQuery();
    const border = if (focused) theme.ui.borderFocus() else theme.ui.borderSubtle();
    // Single crisp panel command matching Files filter, Sidebar search, and modal inputs.
    state.palette_overlay_batch.panel(
        state.allocator,
        theme.ui.snapEdges(input_rect),
        paletteColor(theme.ui.surfaceInput()),
        paletteColor(border),
        theme.scaledUi(SEARCH_FIELD_RADIUS_UI),
        theme.ui.hairlineWidth(),
    ) catch {};

    const font_size = theme.scaledUi(14.0);
    const line_height = font_size * 1.25;
    const inset = searchTextInset();
    const text_x = input_rect.x + inset;
    const text_y = input_rect.y + (input_rect.h - line_height) * 0.5;
    const text_w = @max(input_rect.w - inset * 2.0, 1.0);
    const text_clip: palette.Rect = .{ .x = text_x, .y = input_rect.y, .w = text_w, .h = input_rect.h };
    const clamped_cursor = @min(state.command_controller.cursor, value.len);
    const caret_w = @max(@round(theme.scaledUi(1.0)), 1.0);
    const cursor_offset = if (value.len > 0) runtime.paletteUiTextPrefixWidth(value, font_size, clamped_cursor) else 0.0;
    const total_w = if (value.len > 0) runtime.paletteUiTextPrefixWidth(value, font_size, value.len) else 0.0;
    const scroll_margin = caret_w + theme.scaledUi(4.0);
    const hscroll: f32 = if (value.len == 0 or total_w + scroll_margin <= text_w)
        0.0
    else if (cursor_offset + scroll_margin > text_w)
        @min(cursor_offset + scroll_margin - text_w, @max(total_w + scroll_margin - text_w, 0.0))
    else
        0.0;

    if (focused) {
        state.modal_text_input_rect = input_rect;
        state.modal_text_input_font_size = font_size;
        if (state.modal_text_selection_anchor) |anchor| {
            const a = @min(anchor, value.len);
            if (a != clamped_cursor) {
                const start = @min(a, clamped_cursor);
                const end = @max(a, clamped_cursor);
                const x0 = text_x + runtime.paletteUiTextPrefixWidth(value, font_size, start) - hscroll;
                const x1 = text_x + runtime.paletteUiTextPrefixWidth(value, font_size, end) - hscroll;
                const clamped_x0 = @max(x0, text_x);
                const clamped_x1 = @min(x1, text_x + text_w);
                if (clamped_x1 > clamped_x0) {
                    queueRect(state, .{ .x = clamped_x0, .y = text_y, .w = clamped_x1 - clamped_x0, .h = line_height }, paletteColor(theme.withAlpha(theme.selection(), 200)));
                }
            }
        }
    }

    const placeholder = if (switcherMode(state))
        "Search workspaces"
    else if (issueMode(state))
        "Search issues (label:bug and other GitHub qualifiers work)"
    else
        "Search chats and commands\u{2026}";
    const shown = if (value.len > 0) value else placeholder;
    const color = if (value.len > 0) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE;
    // The placeholder starts one caret width plus 3px in, so the idle caret
    // never sits on its first letter (same as the shared composer).
    const shown_x = if (value.len > 0) text_x - hscroll else text_x + caret_w + theme.scaledUi(3.0);
    const shown_w = if (value.len > 0) @max(total_w + scroll_margin, text_w) else text_w - (shown_x - text_x);
    queueRoleText(state, .{ .x = shown_x, .y = text_y, .w = shown_w, .h = line_height }, shown, paletteColor(color), font_size, text_clip);

    if (focused) {
        const cursor_x = theme.clampf(text_x + cursor_offset - hscroll, text_x, text_x + text_w - caret_w);
        queueRect(state, .{ .x = cursor_x, .y = text_y, .w = caret_w, .h = line_height }, paletteColor(theme.COLOR_WHITE));
    }
}

/// Scope/status line between the search field and the results.
fn renderScopeLine(state: *runtime.AppState) void {
    var buf: [128]u8 = undefined;
    const label = blk: {
        if (state.command_controller.activity_filter) |filter| {
            const scope = if (state.command_controller.scope_project) |pi|
                if (pi < state.project_controller.projects.items.len) state.project_controller.projects.items[pi].label else "Workspace"
            else
                "All workspaces";
            break :blk std.fmt.bufPrint(&buf, "{s}  ·  {s}  ·  Backspace clears filter{s}", .{
                filter.label(), scope,
                if (state.command_controller.scope_project != null) "  ·  Ctrl+Shift+P for all" else "",
            }) catch filter.label();
        }
        if (state.command_controller.scope_project) |pi| {
            if (pi < state.project_controller.projects.items.len) {
                break :blk std.fmt.bufPrint(&buf, "{s} - history  (Ctrl+Shift+P for all)", .{state.project_controller.projects.items[pi].label}) catch "history";
            }
        }
        return;
    };
    queueText(state, .{
        .x = input_rect.x + theme.scaledUi(2.0),
        .y = input_rect.y + input_rect.h + theme.scaledUi(4.0),
        .w = input_rect.w - theme.scaledUi(4.0),
        .h = theme.scaledUi(16.0),
    }, label, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), modal_rect);
}

/// Result rows: section headers, command rows with keybind hints, thread rows
/// with provider glyph + workspace + "closed" label + relative time.
fn renderRows(state: *runtime.AppState) void {
    if (result_count == 0) {
        queueText(state, .{
            .x = list_rect.x + theme.scaledUi(8.0),
            .y = list_rect.y + theme.scaledUi(12.0),
            .w = list_rect.w - theme.scaledUi(16.0),
            .h = theme.scaledUi(20.0),
        }, "No matches.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), list_rect);
        return;
    }

    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        const rect = row_rects[i];
        if (!rowVisible(rect)) continue;
        // Partially-scrolled rows must clip to the list viewport so they
        // never paint over the scope line above or the footer hints below.
        const row_clip = intersectRects(rect, list_rect);
        if (row_clip.w <= 0.0 or row_clip.h <= 0.0) continue;
        switch (results[i].ref) {
            .header => |label| {
                queueText(state, .{
                    .x = rect.x + theme.scaledUi(4.0),
                    .y = rect.y + rect.h - theme.scaledUi(18.0),
                    .w = rect.w - theme.scaledUi(8.0),
                    .h = theme.scaledUi(16.0),
                    // Sentence case at 12px, like the sidebar's "Active" / "Open".
                }, label, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(SECTION_LABEL_FONT_CSS), row_clip);
            },
            .command => |ci| renderCommandRow(state, i, ci, rect, row_clip),
            .thread => |tr| renderThreadRow(state, i, tr, rect, row_clip),
            .history => |hi| renderHistoryRow(state, i, hi, rect, row_clip),
            .agent_tui => |tui| renderAgentTuiRow(state, i, tui, rect, row_clip),
            .workspace => |pi| renderWorkspaceRow(state, i, pi, rect, row_clip),
            .closed_workspace => |ai| renderClosedWorkspaceRow(state, i, ai, rect, row_clip),
            .issue => |ii| renderIssueRow(state, i, ii, rect, row_clip),
            .issue_more => renderIssueMoreRow(state, i, rect, row_clip),
            // Switcher-only rows; never produced in command mode.
            .all_workspaces, .new_workspace, .closed_section => {},
        }
    }
}

fn renderRowBackground(state: *runtime.AppState, row_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    const selected = state.command_controller.selected == row_index;
    const hovered = hovered_row != null and hovered_row.? == row_index;
    // Clamp the highlight to the viewport so a half-scrolled row's card
    // doesn't poke into the input/footer chrome.
    const bg_rect = intersectRects(rect, row_clip);
    if (bg_rect.w <= 0.0 or bg_rect.h <= 0.0) return;
    if (selected) {
        const snapped = theme.ui.snapEdges(bg_rect);
        state.palette_overlay_batch.panel(
            state.allocator,
            snapped,
            paletteColor(theme.ui.surfaceSelected()),
            paletteColor(theme.ui.borderSelected()),
            theme.scaledUi(theme.ui.RADIUS_SM),
            theme.ui.hairlineWidth(),
        ) catch {};
        return;
    }
    if (hovered) {
        queueRoundedRect(state, bg_rect, paletteColor(theme.ui.surfaceRowHover()), theme.scaledUi(theme.ui.RADIUS_SM));
    }
}

/// Shared list-row highlight for the palette, the workspace switcher and the
/// composer slash menu: a neutral tint of the text colour (works on dark and
/// light palettes), firmer for the keyboard selection than for hover, and
/// never an accent wash. Null when the row is neither.
pub fn rowHighlightFill(selected: bool, hovered: bool) ?[4]f32 {
    if (selected) return theme.withAlpha(theme.COLOR_WHITE, if (hovered) 34 else 28);
    if (hovered) return theme.withAlpha(theme.COLOR_WHITE, 16);
    return null;
}

/// Owning-workspace column sized to its label (12px UI text plus padding),
/// capped so long names still leave the title most of the row.
fn workspaceColumnWidth(label: []const u8, row_w: f32) f32 {
    const natural = text_measure.textWidth(.ui, theme.scaledUi(12.0), label) + theme.scaledUi(16.0);
    return @min(natural, row_w * 0.3);
}

fn renderCommandRow(state: *runtime.AppState, row_index: usize, command_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    renderRowBackground(state, row_index, rect, row_clip);
    const command = STATIC_COMMANDS[command_index];
    const emphasis = state.command_controller.selected == row_index;
    const font_size = theme.scaledUi(13.5);
    const text_y = rect.y + (rect.h - font_size * 1.3) * 0.5;

    // ">" glyph marks action rows apart from thread rows at a glance.
    queueText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = text_y, .w = theme.scaledUi(16.0), .h = font_size * 1.3 }, ">", paletteColor(theme.COLOR_GREEN), font_size, row_clip);

    const hint = keybindHintFor(state, command.keybind);
    const hint_w = if (hint.len > 0) theme.scaledUi(110.0) else theme.scaledUi(0.0);
    queueFittedText(state, .{
        .x = rect.x + theme.scaledUi(34.0),
        .y = text_y,
        .w = rect.w - theme.scaledUi(34.0) - hint_w - theme.scaledUi(12.0),
        .h = font_size * 1.3,
    }, command.title, paletteColor(if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font_size, row_clip);
    if (hint.len > 0) {
        queueText(state, .{
            .x = rect.x + rect.w - hint_w - theme.scaledUi(10.0),
            .y = text_y,
            .w = hint_w,
            .h = font_size * 1.3,
        }, hint, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    }
}

fn renderThreadRow(state: *runtime.AppState, row_index: usize, tr: ThreadRef, rect: palette.Rect, row_clip: palette.Rect) void {
    renderRowBackground(state, row_index, rect, row_clip);
    if (tr.project >= state.project_controller.projects.items.len) return;
    const project = &state.project_controller.projects.items[tr.project];
    if (tr.thread >= project.threads.items.len) return;
    const thread = &project.threads.items[tr.thread];
    const emphasis = state.command_controller.selected == row_index;
    const font_size = theme.scaledUi(13.5);
    const text_y = rect.y + (rect.h - font_size * 1.3) * 0.5;

    sidebar.queuePaletteProviderGlyph(state, thread.provider, rect.x + theme.scaledUi(10.0), rect.y + rect.h * 0.5, row_clip);

    // Most recent chats are open, so only the rarer state is labelled:
    // chats not open in any pane read "closed", like daemon history rows.
    const is_open = threadOpenPaneId(project, tr.thread) != null;
    const is_focused = tr.project == state.project_controller.selected_index and tr.thread == project.selected_thread_index and !state.companionMainViewActive();
    const has_draft = !is_focused and sidebar.threadHasUnsentDraft(thread);
    const time_w = theme.scaledUi(56.0);
    const open_w = if (!is_open) theme.scaledUi(48.0) else 0.0;
    const draft_w = if (has_draft) theme.scaledUi(48.0) else 0.0;
    // Show the owning workspace when results span workspaces (global scope).
    const show_workspace = state.command_controller.scope_project == null;
    const workspace_w = if (show_workspace) workspaceColumnWidth(project.label, rect.w) else 0.0;
    const title_x = rect.x + theme.scaledUi(42.0);
    queueFittedText(state, .{
        .x = title_x,
        .y = text_y,
        .w = rect.w - (title_x - rect.x) - workspace_w - draft_w - open_w - time_w - theme.scaledUi(16.0),
        .h = font_size * 1.3,
    }, thread.title, paletteColor(if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font_size, row_clip);

    var right = rect.x + rect.w - theme.scaledUi(8.0);
    var time_buf: [24]u8 = undefined;
    const relative_time = sidebar.formatRelativeTime(&time_buf, thread.last_activity_at);
    right -= time_w;
    queueText(state, .{ .x = right, .y = text_y, .w = time_w, .h = font_size * 1.3 }, relative_time, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    if (!is_open) {
        right -= open_w;
        queueText(state, .{ .x = right, .y = text_y, .w = open_w, .h = font_size * 1.3 }, "closed", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    }
    if (has_draft) {
        right -= draft_w;
        queueText(state, .{ .x = right, .y = text_y, .w = draft_w, .h = font_size * 1.3 }, "\u{270E} Draft", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.0), row_clip);
    }
    if (show_workspace) {
        right -= workspace_w;
        queueFittedText(state, .{ .x = right, .y = text_y, .w = workspace_w - theme.scaledUi(8.0), .h = font_size * 1.3 }, project.label, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    }
}

/// Row for a closed thread fetched from the daemon (item 5b).
fn renderHistoryRow(state: *runtime.AppState, row_index: usize, history_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    renderRowBackground(state, row_index, rect, row_clip);
    const items = state.paletteHistoryItems();
    if (history_index >= items.len) return;
    const item = items[history_index];
    const emphasis = state.command_controller.selected == row_index;
    const font_size = theme.scaledUi(13.5);
    const text_y = rect.y + (rect.h - font_size * 1.3) * 0.5;

    const provider = std.meta.stringToEnum(Provider, item.provider) orelse .opencode;
    sidebar.queuePaletteProviderGlyph(state, provider, rect.x + theme.scaledUi(10.0), rect.y + rect.h * 0.5, row_clip);

    const time_w = theme.scaledUi(56.0);
    const closed_w = theme.scaledUi(48.0);
    const show_workspace = state.command_controller.scope_project == null;
    var label: []const u8 = item.workspace_id;
    for (state.project_controller.projects.items) |*project| {
        if (std.mem.eql(u8, project.id, item.workspace_id)) {
            label = project.label;
            break;
        }
    }
    const workspace_w = if (show_workspace) workspaceColumnWidth(label, rect.w) else 0.0;
    const title_x = rect.x + theme.scaledUi(42.0);
    queueFittedText(state, .{
        .x = title_x,
        .y = text_y,
        .w = rect.w - (title_x - rect.x) - workspace_w - closed_w - time_w - theme.scaledUi(16.0),
        .h = font_size * 1.3,
    }, item.title, paletteColor(if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font_size, row_clip);

    var right = rect.x + rect.w - theme.scaledUi(8.0);
    var time_buf: [24]u8 = undefined;
    const relative_time = sidebar.formatRelativeTime(&time_buf, item.last_activity_at orelse 0);
    right -= time_w;
    queueText(state, .{ .x = right, .y = text_y, .w = time_w, .h = font_size * 1.3 }, relative_time, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    right -= closed_w;
    queueText(state, .{ .x = right, .y = text_y, .w = closed_w, .h = font_size * 1.3 }, "closed", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    if (show_workspace) {
        right -= workspace_w;
        queueFittedText(state, .{ .x = right, .y = text_y, .w = workspace_w - theme.scaledUi(8.0), .h = font_size * 1.3 }, label, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    }
}

// History row for a saved agent TUI terminal session.
fn renderAgentTuiRow(state: *runtime.AppState, row_index: usize, tui: AgentTuiRef, rect: palette.Rect, row_clip: palette.Rect) void {
    renderRowBackground(state, row_index, rect, row_clip);
    if (tui.project >= state.project_controller.projects.items.len) return;
    const project = &state.project_controller.projects.items[tui.project];
    const provider = state.workspaceAgentTuiProvider(tui.project, tui.dock) orelse return;
    const emphasis = state.command_controller.selected == row_index;
    const font_size = theme.scaledUi(13.5);
    const text_y = rect.y + (rect.h - font_size * 1.3) * 0.5;
    sidebar.queuePaletteAgentTuiProviderGlyph(state, provider, rect.x + theme.scaledUi(10.0), rect.y + rect.h * 0.5, row_clip);

    var title_buf: [96]u8 = undefined;
    const title = if (state.projectTerminalDock(tui.project, tui.dock)) |dock|
        dock.activeProcessLabel(&title_buf)
    else
        agentTuiSearchLabel(provider);
    var is_open = false;
    for (project.workspace_layout.panes.items) |pane| {
        switch (pane.ref) {
            .terminal => |ref| if (ref.dock_id == tui.dock) {
                is_open = true;
                break;
            },
            else => {},
        }
    }
    const status_w = theme.scaledUi(52.0);
    const time_w = theme.scaledUi(56.0);
    const workspace_w = if (state.command_controller.scope_project == null) workspaceColumnWidth(project.label, rect.w) else 0.0;
    const title_x = rect.x + theme.scaledUi(54.0);
    queueFittedText(state, .{
        .x = title_x,
        .y = text_y,
        .w = rect.w - (title_x - rect.x) - workspace_w - status_w - time_w - theme.scaledUi(16.0),
        .h = font_size * 1.3,
    }, title, paletteColor(if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font_size, row_clip);

    var right = rect.x + rect.w - theme.scaledUi(8.0);
    var time_buf: [24]u8 = undefined;
    const activity_at = @divTrunc(state.workspaceAgentTuiHistoryAt(tui.project, tui.dock), std.time.ms_per_s);
    const relative_time = sidebar.formatRelativeTime(&time_buf, activity_at);
    right -= time_w;
    queueText(state, .{ .x = right, .y = text_y, .w = time_w, .h = font_size * 1.3 }, relative_time, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    right -= status_w;
    // Same rule as chat rows: only the rarer, not-open state is labelled.
    if (!is_open) queueText(state, .{ .x = right, .y = text_y, .w = status_w, .h = font_size * 1.3 }, "saved", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    if (state.command_controller.scope_project == null) {
        right -= workspace_w;
        queueFittedText(state, .{ .x = right, .y = text_y, .w = workspace_w - theme.scaledUi(8.0), .h = font_size * 1.3 }, project.label, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    }
}

fn renderWorkspaceRow(state: *runtime.AppState, row_index: usize, project_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    renderRowBackground(state, row_index, rect, row_clip);
    if (project_index >= state.project_controller.projects.items.len) return;
    const emphasis = state.command_controller.selected == row_index;
    const font_size = theme.scaledUi(13.5);
    const text_y = rect.y + (rect.h - font_size * 1.3) * 0.5;
    var buf: [96]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "Switch to {s}", .{state.project_controller.projects.items[project_index].label}) catch "Switch workspace";
    queueText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = text_y, .w = theme.scaledUi(16.0), .h = font_size * 1.3 }, ">", paletteColor(theme.COLOR_GREEN), font_size, row_clip);
    var hint_buf_local: [32]u8 = undefined;
    const hint = workspaceSelectHintFor(state, &hint_buf_local, project_index);
    const hint_w = if (hint.len > 0) theme.scaledUi(110.0) else theme.scaledUi(0.0);
    queueText(state, .{
        .x = rect.x + theme.scaledUi(34.0),
        .y = text_y,
        .w = rect.w - theme.scaledUi(34.0) - hint_w - theme.scaledUi(12.0),
        .h = font_size * 1.3,
    }, label, paletteColor(if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font_size, row_clip);
    if (hint.len > 0) {
        queueText(state, .{
            .x = rect.x + rect.w - hint_w - theme.scaledUi(10.0),
            .y = text_y,
            .w = hint_w,
            .h = font_size * 1.3,
        }, hint, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
    }
}

fn renderClosedWorkspaceRow(state: *runtime.AppState, row_index: usize, archived_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    renderRowBackground(state, row_index, rect, row_clip);
    if (archived_index >= state.project_controller.archived_projects.items.len) return;
    const emphasis = state.command_controller.selected == row_index;
    const font_size = theme.scaledUi(13.5);
    const text_y = rect.y + (rect.h - font_size * 1.3) * 0.5;
    var buf: [96]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "Reopen {s}", .{state.project_controller.archived_projects.items[archived_index].label}) catch "Reopen workspace";
    queueText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = text_y, .w = theme.scaledUi(16.0), .h = font_size * 1.3 }, ">", paletteColor(theme.COLOR_GREEN), font_size, row_clip);
    queueText(state, .{
        .x = rect.x + theme.scaledUi(34.0),
        .y = text_y,
        .w = rect.w - theme.scaledUi(34.0) - theme.scaledUi(96.0),
        .h = font_size * 1.3,
    }, label, paletteColor(if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font_size, row_clip);
    queueText(state, .{
        .x = rect.x + rect.w - theme.scaledUi(88.0),
        .y = text_y,
        .w = theme.scaledUi(78.0),
        .h = font_size * 1.3,
    }, "closed", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), row_clip);
}

// ---------------------------------------------------------------------------
// Workspace switcher rendering
// ---------------------------------------------------------------------------

fn renderSwitcher(state: *runtime.AppState, width: f32, height: f32) void {
    // Light scrim: the popover is a dropdown, not a modal takeover.
    queueRect(state, .{ .x = 0.0, .y = 0.0, .w = width, .h = height }, paletteColor(theme.scrim(0.12)));
    const radius = theme.scaledUi(theme.ui.RADIUS_MD);
    state.palette_overlay_batch.panel(
        state.allocator,
        theme.ui.snapEdges(modal_rect),
        paletteColor(theme.ui.surfaceElevated()),
        paletteColor(theme.ui.borderSubtle()),
        radius,
        theme.ui.hairlineWidth(),
    ) catch {};
    renderSearchField(state);

    if (result_count == 0) {
        queueText(state, .{
            .x = list_rect.x + theme.scaledUi(8.0),
            .y = list_rect.y + theme.scaledUi(8.0),
            .w = list_rect.w - theme.scaledUi(16.0),
            .h = theme.scaledUi(18.0),
        }, "No workspaces match.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), list_rect);
        return;
    }
    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        const rect = row_rects[i];
        if (!rowVisible(rect)) continue;
        const row_clip = intersectRects(rect, list_rect);
        if (row_clip.w <= 0.0 or row_clip.h <= 0.0) continue;
        renderSwitcherRowBackground(state, i, rect, row_clip);
        renderSwitcherRow(state, i, rect, row_clip);
    }
    if (max_scroll_y > 1.0) {
        const track: palette.Rect = .{
            .x = modal_rect.x + modal_rect.w - theme.scaledUi(4.0),
            .y = list_rect.y,
            .w = theme.scaledUi(2.5),
            .h = list_rect.h,
        };
        const thumb_h = @max(theme.scaledUi(24.0), track.h * (track.h / (track.h + max_scroll_y)));
        const thumb_y = track.y + (track.h - thumb_h) * (scroll_y / max_scroll_y);
        queueRoundedRect(state, .{ .x = track.x, .y = thumb_y, .w = track.w, .h = thumb_h }, paletteColor(theme.scrollbarThumb(listHovered(state))), theme.scaledUi(2.0));
    }
}

const SWITCHER_CHECK_GLYPH = "\u{EAB2}";
const SWITCHER_GEAR_GLYPH = "\u{EB51}";
const SWITCHER_ADD_GLYPH = "\u{EA60}";
const SWITCHER_CHEVRON_RIGHT_GLYPH = "\u{EAB6}";
const SWITCHER_CHEVRON_DOWN_GLYPH = "\u{EAB4}";

/// Switcher highlight: a neutral tint (keyboard selection firmer than hover),
/// never the accent wash; the current workspace is marked only by its check.
fn renderSwitcherRowBackground(state: *runtime.AppState, row_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    const selected = state.command_controller.selected == row_index;
    const hovered = hovered_row != null and hovered_row.? == row_index;
    const fill = rowHighlightFill(selected, hovered) orelse return;
    const bg_rect = intersectRects(rect, row_clip);
    if (bg_rect.w <= 0.0 or bg_rect.h <= 0.0) return;
    queueRoundedRect(state, bg_rect, paletteColor(fill), theme.scaledUi(7.0));
}

/// Fixed trailing columns shared by every switcher row, right to left:
/// gear, an always-reserved check slot, then the shortcut, so "Alt+N" hints
/// line up whether or not a row is current or has a gear.
const SwitcherSlots = struct { gear_x: f32, check_x: f32, hint_x: f32, hint_w: f32 };

fn switcherSlots(rect: palette.Rect) SwitcherSlots {
    const gear_size = theme.scaledUi(SWITCHER_GEAR_CSS);
    const gear_x = rect.x + rect.w - gear_size - theme.scaledUi(4.0);
    const check_w = theme.scaledUi(20.0);
    const check_x = gear_x - theme.scaledUi(4.0) - check_w;
    const hint_w = theme.scaledUi(56.0);
    return .{ .gear_x = gear_x, .check_x = check_x, .hint_x = check_x - theme.scaledUi(4.0) - hint_w, .hint_w = hint_w };
}

fn renderSwitcherRow(state: *runtime.AppState, row_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    const emphasis = state.command_controller.selected == row_index or (hovered_row != null and hovered_row.? == row_index);
    const font_size = theme.scaledUi(13.0);
    const line_h = font_size * 1.3;
    const text_y = rect.y + (rect.h - line_h) * 0.5;
    const chip_size = theme.scaledUi(22.0);
    const chip_rect: palette.Rect = .{ .x = rect.x + theme.scaledUi(6.0), .y = rect.y + (rect.h - chip_size) * 0.5, .w = chip_size, .h = chip_size };
    const label_x = chip_rect.x + chip_size + theme.scaledUi(10.0);
    const right_edge = rect.x + rect.w - theme.scaledUi(6.0);
    const slots = switcherSlots(rect);
    // Labels in the primary text color on every row (muted read as disabled).
    const text_color = paletteColor(theme.COLOR_WHITE);

    switch (results[row_index].ref) {
        .all_workspaces => {
            sidebar.queueWorkspaceChip(state, chip_rect, null, false, row_clip);
            const hint = switcherShowAllHint(state);
            queueText(state, .{ .x = label_x, .y = text_y, .w = slots.hint_x - label_x - theme.scaledUi(4.0), .h = line_h }, "All workspaces", text_color, font_size, row_clip);
            if (!state.isSidebarHidden() and state.sidebar_all_workspaces) queueSwitcherIcon(state, slots.check_x, rect, SWITCHER_CHECK_GLYPH, theme.COLOR_GREEN, row_clip);
            if (hint.len > 0) queueSwitcherHint(state, slots, text_y, line_h, hint, row_clip);
        },
        .workspace => |pi| {
            if (pi >= state.project_controller.projects.items.len) return;
            const project = &state.project_controller.projects.items[pi];
            sidebar.queueWorkspaceChip(state, chip_rect, project, false, row_clip);
            const gear = gear_rects[row_index] orelse rect;
            const active_ctx = state.contextWorkspaceIndex();
            const current = if (state.isSidebarHidden())
                (active_ctx != null and active_ctx.? == pi)
            else
                (!state.sidebar_all_workspaces and pi == state.project_controller.selected_index);
            var hint_buf_local: [32]u8 = undefined;
            const hint = workspaceSelectHintFor(state, &hint_buf_local, pi);
            if (current) {
                queueSwitcherIcon(state, slots.check_x, rect, SWITCHER_CHECK_GLYPH, theme.COLOR_GREEN, row_clip);
            } else if (workspaceActivityDotColor(state, pi)) |dot_color| {
                // Rex-inspired glanceable activity dot: shows running/waiting work in
                // background workspaces right inside the filterable switcher.
                const dot_sz = theme.scaledUi(7.0);
                queueRoundedRect(state, .{
                    .x = @round(slots.check_x + (theme.scaledUi(20.0) - dot_sz) * 0.5),
                    .y = @round(rect.y + (rect.h - dot_sz) * 0.5),
                    .w = dot_sz,
                    .h = dot_sz,
                }, paletteColor(dot_color), dot_sz * 0.5);
            }
            if (hint.len > 0) queueSwitcherHint(state, slots, text_y, line_h, hint, row_clip);
            queueText(state, .{ .x = label_x, .y = text_y, .w = slots.hint_x - label_x - theme.scaledUi(4.0), .h = line_h }, project.label, text_color, font_size, row_clip);
            const gear_hovered = hovered_gear != null and hovered_gear.? == row_index;
            if (gear_hovered) queueRoundedRect(state, gear, paletteColor(theme.withAlpha(theme.COLOR_WHITE, 28)), theme.scaledUi(6.0));
            queueSwitcherIcon(state, gear.x + (gear.w - theme.scaledUi(20.0)) * 0.5, rect, SWITCHER_GEAR_GLYPH, if (gear_hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, row_clip);
        },
        .closed_workspace => |ai| {
            if (ai >= state.project_controller.archived_projects.items.len) return;
            const project = &state.project_controller.archived_projects.items[ai];
            // Grouped under the Closed Workspaces header, so no per-row tag.
            sidebar.queueWorkspaceChip(state, chip_rect, project, true, row_clip);
            queueText(state, .{ .x = label_x, .y = text_y, .w = right_edge - label_x, .h = line_h }, project.label, paletteColor(if (emphasis) theme.COLOR_TEXT_MUTED else theme.COLOR_TEXT_SUBTLE), font_size, row_clip);
        },
        .closed_section => |count| {
            const expanded = state.command_controller.switcher_closed_expanded or state.commandPaletteQuery().len > 0;
            const glyph = if (expanded) SWITCHER_CHEVRON_DOWN_GLYPH else SWITCHER_CHEVRON_RIGHT_GLYPH;
            queueSwitcherIcon(state, chip_rect.x + (chip_size - theme.scaledUi(20.0)) * 0.5, rect, glyph, if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, row_clip);
            var count_buf: [16]u8 = undefined;
            const count_text = std.fmt.bufPrint(&count_buf, "{d}", .{count}) catch "";
            const count_w = theme.scaledUi(32.0);
            queueText(state, .{ .x = label_x, .y = text_y, .w = right_edge - label_x - count_w, .h = line_h }, "Closed workspaces", paletteColor(if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE), font_size, row_clip);
            queueText(state, .{ .x = right_edge - count_w, .y = text_y, .w = count_w, .h = line_h }, count_text, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.5), row_clip);
        },
        .new_workspace => {
            queueSwitcherIcon(state, chip_rect.x + (chip_size - theme.scaledUi(20.0)) * 0.5, rect, SWITCHER_ADD_GLYPH, if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED, row_clip);
            queueText(state, .{ .x = label_x, .y = text_y, .w = right_edge - label_x, .h = line_h }, "New workspace", text_color, font_size, row_clip);
        },
        else => {},
    }
}

/// Scrollbar thumbs brighten while the pointer is over the result list.
fn listHovered(state: *const runtime.AppState) bool {
    const x = state.transcript_controller.palette_mouse_x;
    const y = state.transcript_controller.palette_mouse_y;
    return x >= list_rect.x and x <= list_rect.x + list_rect.w and y >= list_rect.y and y <= list_rect.y + list_rect.h;
}

/// Right-aligned shortcut hint inside the fixed hint column.
fn queueSwitcherHint(state: *runtime.AppState, slots: SwitcherSlots, text_y: f32, line_h: f32, hint: []const u8, clip: palette.Rect) void {
    const font = theme.scaledUi(12.0);
    const w = @min(text_measure.textWidth(.ui, font, hint), slots.hint_w);
    queueText(state, .{ .x = slots.hint_x + slots.hint_w - w, .y = text_y, .w = w + 1.0, .h = line_h }, hint, paletteColor(theme.COLOR_TEXT_MUTED), font, clip);
}

/// Codicon centered vertically in `row`, in a 20px square starting at `x`.
fn queueSwitcherIcon(state: *runtime.AppState, x: f32, row: palette.Rect, glyph: []const u8, color: [4]f32, clip: palette.Rect) void {
    const size = theme.scaledUi(15.0);
    const box = theme.scaledUi(20.0);
    const stable = stableText(state, glyph) orelse return;
    state.palette_overlay_batch.roleText(
        state.allocator,
        .{ .x = x + (box - size) * 0.5, .y = row.y + (row.h - size) * 0.5, .w = size, .h = size },
        stable,
        paletteColor(color),
        size,
        .icon,
        null,
        clip,
    ) catch |err| {
        log.warn("failed to queue switcher icon: {s}", .{@errorName(err)});
    };
}

fn workspaceActivityDotColor(state: *const runtime.AppState, project_index: usize) ?[4]f32 {
    if (project_index >= state.project_controller.projects.items.len) return null;
    const project = &state.project_controller.projects.items[project_index];
    var saw_working = false;
    for (project.threads.items) |*thread| {
        if (thread.isSubagentView() or thread.archived) continue;
        const activity = thread.activityStatusForUi();
        if (activity == .waiting) return theme.warning();
        if (activity == .working or activity == .background) saw_working = true;
    }
    for (project.terminal_docks.items) |*entry| {
        const surface = state.projectTerminalSurface(project_index, entry.id) orelse continue;
        switch (state.terminalSurfaceDisplayStatus(surface)) {
            .waiting => return theme.warning(),
            .working => saw_working = true,
            else => {},
        }
    }
    return if (saw_working) theme.statusRunning() else null;
}

fn switcherShowAllHint(state: *runtime.AppState) []const u8 {
    const config = state.command_controller.keyboard_config orelse return "";
    if (config.workspace_show_all.len == 0) return "";
    return formatKeybind(&hint_buf, config.workspace_show_all[0]);
}

fn renderActionMenu(state: *runtime.AppState) void {
    if (action_count == 0) return;
    // Lightened from the dark background (a bit more than the modal panel's
    // 0.04) so the submenu reads as a layer above it. Derived from background
    // rather than COLOR_PANEL_ALT for the same readability reason as the modal.
    queueRoundedRect(state, action_menu_rect, paletteColor(theme.raise(theme.background(), 0.07)), theme.scaledUi(10.0));
    queueBorder(state, action_menu_rect, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(10.0), theme.scaledUi(1.0));
    const font_size = theme.scaledUi(13.0);
    var i: usize = 0;
    while (i < action_count) : (i += 1) {
        const rect = action_rects[i];
        const selected = state.command_controller.action_selected == i;
        if (selected and action_enabled[i]) {
            queueRoundedRect(state, rect, paletteColor(rowHighlightFill(true, false).?), theme.scaledUi(7.0));
        }
        const color = if (!action_enabled[i])
            theme.COLOR_TEXT_SUBTLE
        else if (selected)
            theme.COLOR_WHITE
        else
            theme.COLOR_TEXT_MUTED;
        queueText(state, .{
            .x = rect.x + theme.scaledUi(10.0),
            .y = rect.y + (rect.h - font_size * 1.3) * 0.5,
            .w = rect.w - theme.scaledUi(16.0),
            .h = font_size * 1.3,
        }, action_labels[i], paletteColor(color), font_size, action_menu_rect);
    }
}

fn renderFooter(state: *runtime.AppState) void {
    const stroke = theme.ui.hairlineWidth();
    const footer_top = @round(modal_rect.y + modal_rect.h - theme.scaledUi(FOOTER_H_CSS));
    queueRect(state, .{
        .x = modal_rect.x + stroke,
        .y = footer_top,
        .w = @max(modal_rect.w - stroke * 2.0, 0.0),
        .h = stroke,
    }, paletteColor(theme.ui.dividerColor()));

    const key_font = theme.scaledUi(theme.ui.FONT_MICRO);
    const desc_font = theme.scaledUi(theme.ui.FONT_META);
    const chip_h = @round(theme.scaledUi(18.0));
    const chip_y = footer_top + @round((theme.scaledUi(FOOTER_H_CSS) - chip_h) * 0.5);
    const desc_y = footer_top + @round((theme.scaledUi(FOOTER_H_CSS) - desc_font * 1.3) * 0.5);
    const hints = [_]struct { key: []const u8, desc: []const u8 }{
        .{ .key = "Enter", .desc = "new pane" },
        .{ .key = keybinds.PRIMARY_MODIFIER_LABEL ++ "+Enter", .desc = "replace" },
        .{ .key = "Tab", .desc = "actions" },
        .{ .key = "Esc", .desc = "close" },
    };
    var x = modal_rect.x + theme.scaledUi(PAD_CSS);
    const max_x = modal_rect.x + modal_rect.w - theme.scaledUi(PAD_CSS);
    for (hints) |hint| {
        const key_w = text_measure.textWidth(.ui_bold, key_font, hint.key);
        const chip_w = @round(key_w + theme.scaledUi(12.0));
        const desc_w = text_measure.textWidth(.ui_bold, desc_font, hint.desc);
        if (x + chip_w + theme.scaledUi(6.0) + desc_w > max_x) break;
        const chip = theme.ui.snapEdges(palette.Rect{ .x = x, .y = chip_y, .w = chip_w, .h = chip_h });
        state.palette_overlay_batch.panel(
            state.allocator,
            chip,
            paletteColor(theme.ui.surfaceControl()),
            paletteColor(theme.ui.borderSubtle()),
            theme.scaledUi(4.0),
            stroke,
        ) catch {};
        queueText(state, .{
            .x = chip.x + @round((chip.w - key_w) * 0.5),
            .y = chip.y + @round((chip.h - key_font * 1.25) * 0.5),
            .w = key_w + theme.scaledUi(4.0),
            .h = key_font * 1.25,
        }, hint.key, paletteColor(theme.COLOR_WHITE), key_font, chip);
        x += chip.w + theme.scaledUi(6.0);
        queueText(state, .{
            .x = x,
            .y = desc_y,
            .w = desc_w + theme.scaledUi(4.0),
            .h = desc_font * 1.3,
        }, hint.desc, paletteColor(theme.COLOR_TEXT_SUBTLE), desc_font, modal_rect);
        x += desc_w + theme.scaledUi(14.0);
    }
}

// ---------------------------------------------------------------------------
// Issue picker (`.issues` mode): "Start from GitHub issue…"
// ---------------------------------------------------------------------------

const ISSUE_ROW_H_CSS: f32 = 52.0;
const ISSUE_CONTROL_H_CSS: f32 = 26.0;
const ISSUE_STATUS_H_CSS: f32 = 22.0;
const ISSUE_CONTROL_FONT_CSS: f32 = 12.5;
/// Square "⋯" actions button on the selected or hovered row.
const ISSUE_ACTIONS_W_CSS: f32 = 28.0;
/// Label chips shown per row; the rest are left out.
const ISSUE_MAX_LABELS: usize = 3;
/// `settings_text` block of the error line (Settings never uses it).
const ISSUE_ERROR_TEXT_BLOCK: u32 = 0xE1;
const ISSUE_ACTIONS_GLYPH = "\u{EA7C}";

const IssueIntent = enum { default, new_chat, attach_current, open_github, copy_link };

var issue_filter_rects: [issue_controller.Filter.all.len]palette.Rect = undefined;
var issue_repo_rect: ?palette.Rect = null;
var issue_refresh_rect: ?palette.Rect = null;
var issue_retry_rect: ?palette.Rect = null;
var issue_settings_rect: ?palette.Rect = null;
var issue_status_rect: palette.Rect = .{};
/// The palette drew selectable error text this session (reset on close).
var issue_text_used: bool = false;

fn registerIssueHits(
    state: *runtime.AppState,
    queueHit: *const fn (*runtime.AppState, palette.Rect, runtime.PaletteModalAction, usize) void,
) void {
    for (issue_filter_rects, 0..) |rect, index| queueHit(state, rect, .issue_palette_filter, index);
    if (issue_repo_rect) |rect| queueHit(state, rect, .issue_palette_repo, 0);
    if (issue_refresh_rect) |rect| queueHit(state, rect, .issue_palette_refresh, 0);
    if (issue_retry_rect) |rect| queueHit(state, rect, .issue_palette_retry, 0);
    if (issue_settings_rect) |rect| queueHit(state, rect, .issue_palette_settings, 0);
    // Registered after the rows, so the "⋯" button wins over its row.
    var index: usize = 0;
    while (index < result_count) : (index += 1) {
        if (results[index].ref != .issue or !issueRowActionsShown(state, index)) continue;
        const hit = intersectRects(issueActionsRect(row_rects[index]), list_rect);
        if (hit.w > 0.0 and hit.h > 0.0) queueHit(state, hit, .issue_palette_row_actions, index);
    }
}

fn issueRowActionsShown(state: *const runtime.AppState, index: usize) bool {
    return state.command_controller.selected == index or (hovered_row != null and hovered_row.? == index);
}

fn issueActionsRect(row: palette.Rect) palette.Rect {
    const size = theme.scaledUi(ISSUE_ACTIONS_W_CSS);
    return .{ .x = row.x + row.w - size - theme.scaledUi(8.0), .y = row.y + (row.h - size) * 0.5, .w = size, .h = size };
}

/// Pointer activation of a picker control (modal hit from `layout.zig`).
/// A click moves keyboard focus there without showing the ring.
pub fn activateIssueControl(state: *runtime.AppState, action: runtime.PaletteModalAction, index: usize) void {
    const cc = &state.command_controller;
    cc.issue_focus_visible = false;
    cc.action_menu_open = false;
    state.noteInteraction();
    const query = state.commandPaletteQuery();
    switch (action) {
        .issue_palette_filter => {
            cc.issue_focus = .filters;
            if (index < issue_controller.Filter.all.len) state.issuePickerSetFilter(issue_controller.Filter.all[index], query);
        },
        .issue_palette_repo => {
            cc.issue_focus = .repos;
            stepIssueRepo(state, 1);
        },
        .issue_palette_refresh => {
            cc.issue_focus = .refresh;
            state.issuePickerRefresh(query);
        },
        .issue_palette_retry => {
            cc.issue_focus = .retry;
            state.issuePickerRefresh(query);
        },
        .issue_palette_settings => openIssueSettings(state),
        .issue_palette_row_actions => {
            if (index >= result_count or results[index].ref != .issue) return;
            cc.issue_focus = .list;
            cc.selected = index;
            syncIssueFocus(state);
            toggleActionMenu(state);
        },
        else => {},
    }
    state.markDirty();
}

fn openIssueSettings(state: *runtime.AppState) void {
    state.closeCommandPalette();
    state.openSettingsToCategory(.connections);
}

/// Tab stops of the picker that exist right now, in visual order.
fn issueZones(buf: *[6]command_controller.IssueFocus) []const command_controller.IssueFocus {
    var count: usize = 0;
    buf[count] = .list;
    count += 1;
    buf[count] = .filters;
    count += 1;
    if (issue_repo_rect != null) {
        buf[count] = .repos;
        count += 1;
    }
    if (issue_refresh_rect != null) {
        buf[count] = .refresh;
        count += 1;
    }
    if (issue_settings_rect != null) {
        buf[count] = .settings;
        count += 1;
    }
    if (issue_retry_rect != null) {
        buf[count] = .retry;
        count += 1;
    }
    return buf[0..count];
}

fn nextIssueZone(current: command_controller.IssueFocus, backward: bool) command_controller.IssueFocus {
    var buf: [6]command_controller.IssueFocus = undefined;
    const zones = issueZones(&buf);
    var at: usize = 0;
    for (zones, 0..) |zone, index| {
        if (zone == current) at = index;
    }
    const next = if (backward) (at + zones.len - 1) % zones.len else (at + 1) % zones.len;
    return zones[next];
}

fn stepIssueFilter(state: *runtime.AppState, step: i32) void {
    const all = issue_controller.Filter.all;
    const current: i32 = @intCast(@backingInt(state.issues.picker.filter));
    const count: i32 = @intCast(all.len);
    const next: usize = @intCast(@mod(current + step, count));
    state.issuePickerSetFilter(all[next], state.commandPaletteQuery());
}

fn stepIssueRepo(state: *runtime.AppState, step: i32) void {
    const picker = &state.issues.picker;
    const candidates = picker.candidates();
    if (candidates.len < 2) return;
    const current_root = if (picker.repo()) |repo| repo.root else "";
    var at: usize = 0;
    for (candidates, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate.root, current_root)) at = index;
    }
    const count: i32 = @intCast(candidates.len);
    const next: usize = @intCast(@mod(@as(i32, @intCast(at)) + step, count));
    var root_buf: [4096]u8 = undefined;
    const root = copyText(&root_buf, candidates[next].root) orelse return;
    state.issuePickerSelectRepo(root, state.commandPaletteQuery());
}

fn activateIssueZone(state: *runtime.AppState) void {
    const query = state.commandPaletteQuery();
    switch (state.command_controller.issue_focus) {
        .list => activateRow(state, state.command_controller.selected, false),
        // Tab lists activate on arrow keys; Enter/Space re-applies.
        .filters => state.issuePickerSetFilter(state.issues.picker.filter, query),
        .repos => stepIssueRepo(state, 1),
        .refresh, .retry => state.issuePickerRefresh(query),
        .settings => openIssueSettings(state),
    }
    state.markDirty();
}

/// Picker keys. Typing, caret movement and clipboard in the search field
/// fall through to the shared modal text path (return false).
fn handleIssueKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    const cc = &state.command_controller;
    // Copy / select-all / Escape for a selected error line come first.
    if (!cc.action_menu_open and settings_text.handleKey(state, event)) return true;
    switch (event.key) {
        .escape => {
            if (cc.action_menu_open) cc.action_menu_open = false else state.closeCommandPalette();
            state.markDirty();
            return true;
        },
        .tab => {
            cc.action_menu_open = false;
            cc.issue_focus = nextIssueZone(cc.issue_focus, event.mod.shift);
            cc.issue_focus_visible = true;
            state.markDirty();
            return true;
        },
        .up, .down => {
            const delta: i32 = if (event.key == .up) -1 else 1;
            if (cc.action_menu_open) {
                moveActionSelection(state, delta);
            } else {
                cc.issue_focus = .list;
                moveSelection(state, delta);
            }
            return true;
        },
        .left, .right => {
            const step: i32 = if (event.key == .left) -1 else 1;
            switch (cc.issue_focus) {
                .list => return false,
                .filters => stepIssueFilter(state, step),
                .repos => stepIssueRepo(state, step),
                .refresh, .retry, .settings => {},
            }
            cc.issue_focus_visible = true;
            state.markDirty();
            return true;
        },
        .space => {
            if (cc.action_menu_open) {
                runActionRow(state, cc.action_selected);
                return true;
            }
            if (cc.issue_focus == .list) return false;
            activateIssueZone(state);
            return true;
        },
        .@"return", .kp_enter => {
            if (cc.action_menu_open) {
                runActionRow(state, cc.action_selected);
            } else if (cc.issue_focus != .list) {
                activateIssueZone(state);
            } else if (event.mod.shift) {
                toggleActionMenu(state);
            } else {
                activateRow(state, cc.selected, false);
            }
            return true;
        },
        .menu => {
            toggleActionMenu(state);
            return true;
        },
        .f10 => {
            if (!event.mod.shift) return false;
            toggleActionMenu(state);
            return true;
        },
        else => return false,
    }
}

/// Row activation. `.default` opens the issue's chat when one is linked,
/// else starts a new chat with the issue attached and an empty draft.
fn activateIssue(state: *runtime.AppState, index: usize, intent: IssueIntent) void {
    const picker = &state.issues.picker;
    const issues = picker.issues();
    if (index >= issues.len) return;
    const summary = issues[index];
    // Closing the palette frees the list: copy what the action needs first.
    var url_buf: [1024]u8 = undefined;
    const url = copyText(&url_buf, summary.ref.url) orelse return;
    var root_buf: [4096]u8 = undefined;
    const root: ?[]const u8 = if (picker.repo()) |repo| copyText(&root_buf, repo.root) else null;
    state.noteInteraction();
    switch (intent) {
        .default => {
            if (summary.chats.len > 0) {
                var workspace_buf: [512]u8 = undefined;
                var chat_buf: [512]u8 = undefined;
                const workspace_id = copyText(&workspace_buf, picker.workspace_id) orelse return;
                const chat_id = copyText(&chat_buf, summary.chats[0].local_thread_id) orelse return;
                state.closeCommandPalette();
                state.openLinkedChat(workspace_id, chat_id);
                return;
            }
            startIssueChat(state, url, root);
        },
        .new_chat => startIssueChat(state, url, root),
        .attach_current => {
            state.closeCommandPalette();
            if (state.attachIssueToCurrentChat(url, root, false)) state.requestComposerFocus();
        },
        .open_github => {
            state.closeCommandPalette();
            state.openConfiguredChatWebLink(url);
        },
        .copy_link => {
            state.setSidebarNotice(if (state.setClipboardText(url)) "Copied link." else "Failed to copy link.");
            state.command_controller.action_menu_open = false;
        },
    }
    state.markDirty();
}

fn startIssueChat(state: *runtime.AppState, url: []const u8, root: ?[]const u8) void {
    state.closeCommandPalette();
    runNewChat(state);
    if (state.attachIssueToCurrentChat(url, root, false)) state.requestComposerFocus();
}

fn runIssueAction(state: *runtime.AppState, issue_index: usize, action_index: usize) void {
    if (!action_enabled[action_index]) return;
    state.command_controller.action_menu_open = false;
    const intent: IssueIntent = switch (action_kinds[action_index]) {
        .issue_new_chat => .new_chat,
        .issue_attach => .attach_current,
        .issue_open_github => .open_github,
        .issue_copy_link => .copy_link,
        else => return,
    };
    activateIssue(state, issue_index, intent);
}

fn copyText(buf: []u8, value: []const u8) ?[]const u8 {
    if (value.len > buf.len) return null;
    @memcpy(buf[0..value.len], value);
    return buf[0..value.len];
}

/// Keeps the picker's focus identity (`repository#key`) on the selected row.
fn syncIssueFocus(state: *runtime.AppState) void {
    const selected = state.command_controller.selected;
    if (selected >= result_count) return;
    const picker = &state.issues.picker;
    switch (results[selected].ref) {
        .issue => |index| {
            const issues = picker.issues();
            if (index >= issues.len) return;
            var buf: [160]u8 = undefined;
            picker.setFocus(issue_controller.issueIdentity(&buf, issues[index].ref));
        },
        .issue_more => picker.setFocus("more"),
        else => {},
    }
}

/// Rows: the fetched list as is when it answers the typed query (or there
/// is none), else fuzzy-filtered locally while the server search waits.
/// Selection follows the focused issue's identity across refreshes.
fn buildIssueRows(state: *runtime.AppState, query: []const u8) void {
    const picker = &state.issues.picker;
    const issues = picker.issues();
    const trimmed = std.mem.trim(u8, query, " \t\r\n");
    const show_all = trimmed.len == 0 or issue_controller.serverAnswersQuery(picker.list_query, trimmed);
    if (show_all) {
        for (issues, 0..) |_, index| appendResult(.{ .issue = index });
        if (picker.truncated()) appendResult(.issue_more);
    } else {
        var candidates: [MAX_CANDIDATES]Candidate = undefined;
        var count: usize = 0;
        for (issues, 0..) |summary, index| {
            const score = issueMatchScore(summary, trimmed) orelse continue;
            appendCandidate(&candidates, &count, .{ .ref = .{ .issue = index }, .score = score });
        }
        std.sort.pdq(Candidate, candidates[0..count], {}, candidateLessThan);
        for (candidates[0..count]) |candidate| appendResult(candidate.ref);
    }
    const focus = picker.focus();
    if (focus.len == 0) return;
    var index: usize = 0;
    while (index < result_count) : (index += 1) {
        const matches = switch (results[index].ref) {
            .issue => |issue_index| blk: {
                var buf: [160]u8 = undefined;
                break :blk std.mem.eql(u8, issue_controller.issueIdentity(&buf, issues[issue_index].ref), focus);
            },
            .issue_more => std.mem.eql(u8, focus, "more"),
            else => false,
        };
        if (matches) {
            state.command_controller.selected = index;
            return;
        }
    }
}

/// Typo-tolerant match over "#123 Title", then label names (weaker).
pub fn issueMatchScore(summary: issue_controller.IssueSummary, query: []const u8) ?i32 {
    var buf: [512]u8 = undefined;
    const haystack = std.fmt.bufPrint(&buf, "#{s} {s}", .{ summary.ref.key, summary.ref.title }) catch summary.ref.title;
    var best = fuzzyScore(haystack, query);
    for (summary.labels) |label| {
        if (fuzzyScore(label.name, query)) |score| best = maxOptional(best, score - DESCRIPTION_PENALTY);
    }
    return best;
}

/// Picker geometry: search field, filter tab list (+ repository switcher
/// when the workspace has several GitHub repositories), one status or error
/// line with its buttons, then the rows.
fn computeIssueLayout(state: *runtime.AppState, width: f32, height: f32) void {
    switcher_seeded = false;
    const picker = &state.issues.picker;
    const modal_w = theme.clampf(width * 0.5, theme.scaledUi(520.0), theme.scaledUi(760.0));
    const modal_h = theme.clampf(height * 0.66, theme.scaledUi(360.0), theme.scaledUi(680.0));
    const modal_y = @max(height * 0.12, theme.scaledUi(24.0));
    modal_rect = .{ .x = (width - modal_w) * 0.5, .y = modal_y, .w = modal_w, .h = modal_h };
    const pad = theme.scaledUi(PAD_CSS);
    input_rect = .{ .x = modal_rect.x + pad, .y = modal_rect.y + pad, .w = modal_rect.w - pad * 2.0, .h = theme.scaledUi(INPUT_H_CSS) };

    const font = theme.scaledUi(ISSUE_CONTROL_FONT_CSS);
    const control_h = theme.scaledUi(ISSUE_CONTROL_H_CSS);
    const controls_y = input_rect.y + input_rect.h + theme.scaledUi(10.0);
    var x = input_rect.x;
    for (issue_controller.Filter.all, 0..) |filter, index| {
        const w = text_measure.textWidth(.prose_bold, font, filter.label()) + theme.scaledUi(24.0);
        issue_filter_rects[index] = .{ .x = x, .y = controls_y, .w = w, .h = control_h };
        x += w + theme.scaledUi(6.0);
    }
    issue_repo_rect = null;
    if (picker.candidates().len > 1) {
        var label_buf: [256]u8 = undefined;
        const label = issueRepoLabel(&label_buf, picker);
        const w = @min(text_measure.textWidth(.prose_bold, font, label) + theme.scaledUi(24.0), input_rect.x + input_rect.w - x);
        if (w > theme.scaledUi(60.0)) issue_repo_rect = .{ .x = input_rect.x + input_rect.w - w, .y = controls_y, .w = w, .h = control_h };
    }

    const status_h = theme.scaledUi(ISSUE_STATUS_H_CSS);
    const status_y = controls_y + control_h + theme.scaledUi(8.0);
    issue_status_rect = .{ .x = input_rect.x, .y = status_y, .w = input_rect.w, .h = status_h };
    issue_refresh_rect = null;
    issue_retry_rect = null;
    issue_settings_rect = null;
    var right = input_rect.x + input_rect.w;
    if (picker.err_message != null) {
        const retry_w = issueButtonWidth("Retry");
        issue_retry_rect = .{ .x = right - retry_w, .y = status_y, .w = retry_w, .h = status_h };
        right -= retry_w + theme.scaledUi(6.0);
        if (issue_controller.errorNeedsSettings(picker.err_code)) {
            const settings_w = issueButtonWidth("Settings \u{203A} Machines");
            issue_settings_rect = .{ .x = right - settings_w, .y = status_y, .w = settings_w, .h = status_h };
            right -= settings_w + theme.scaledUi(6.0);
        }
    } else if (picker.list != null and !picker.loading) {
        const refresh_w = issueButtonWidth("Refresh");
        issue_refresh_rect = .{ .x = right - refresh_w, .y = status_y, .w = refresh_w, .h = status_h };
        right -= refresh_w + theme.scaledUi(6.0);
    }
    issue_status_rect.w = @max(right - issue_status_rect.x, 0.0);

    const list_top = status_y + status_h + theme.scaledUi(8.0);
    const footer_h = theme.scaledUi(FOOTER_H_CSS);
    list_rect = .{ .x = modal_rect.x + pad, .y = list_top, .w = modal_rect.w - pad * 2.0, .h = @max(modal_rect.y + modal_rect.h - footer_h - list_top, 0.0) };

    rebuildResults(state);
    const row_h = theme.scaledUi(ISSUE_ROW_H_CSS);
    layoutIssueRows(row_h);
    const content_h = row_h * @as(f32, @floatFromInt(result_count));
    max_scroll_y = @max(content_h - list_rect.h, 0.0);
    scroll_y = theme.clampf(scroll_y, 0.0, max_scroll_y);
    if (reveal_selected) {
        reveal_selected = false;
        layoutIssueRows(row_h);
        ensureSelectedVisible(state);
    }
    layoutIssueRows(row_h);
    // The focused zone may have vanished (Refresh hides while loading).
    var zone_buf: [6]command_controller.IssueFocus = undefined;
    const zones = issueZones(&zone_buf);
    if (std.mem.indexOfScalar(command_controller.IssueFocus, zones, state.command_controller.issue_focus) == null) {
        state.command_controller.issue_focus = .list;
    }
    computeActionMenuLayout(state);
}

fn layoutIssueRows(row_h: f32) void {
    var y = list_rect.y - scroll_y;
    var index: usize = 0;
    while (index < result_count) : (index += 1) {
        row_rects[index] = .{ .x = list_rect.x, .y = y, .w = list_rect.w, .h = row_h };
        y += row_h;
    }
}

fn issueButtonWidth(label: []const u8) f32 {
    return text_measure.textWidth(.prose_bold, theme.scaledUi(ISSUE_CONTROL_FONT_CSS), label) + theme.scaledUi(20.0);
}

fn issueRepoLabel(buf: []u8, picker: *const issue_controller.Picker) []const u8 {
    const repo = picker.repo() orelse return "Repository";
    const candidates = picker.candidates();
    var at: usize = 0;
    for (candidates, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate.root, repo.root)) at = index;
    }
    return std.fmt.bufPrint(buf, "{s}  {d}/{d}", .{ repo.repository, at + 1, candidates.len }) catch repo.repository;
}

/// Renders the picker overlay. Chrome first, then rows, the action menu,
/// the keyboard focus ring and the error line's Copy menu on top.
fn renderIssuePicker(state: *runtime.AppState, width: f32, height: f32) void {
    settings_text.beginFrame(width, height);
    issue_text_used = true;
    queueRect(state, .{ .x = 0.0, .y = 0.0, .w = width, .h = height }, paletteColor(theme.scrim(theme.ui.SCRIM_ALPHA)));
    queuePanel(state, modal_rect, paletteColor(theme.ui.surfaceChrome()), paletteColor(theme.ui.borderSubtle()), theme.scaledUi(theme.ui.RADIUS_LG));
    renderSearchField(state);
    renderIssueControls(state);
    renderIssueStatus(state);
    if (result_count == 0) {
        const picker = &state.issues.picker;
        const empty: []const u8 = if (picker.loading or (picker.list == null and picker.err_message == null))
            "Loading issues\u{2026}"
        else if (picker.err_message != null)
            ""
        else if (std.mem.trim(u8, state.commandPaletteQuery(), " \t").len > 0)
            "No matching issues."
        else
            "No issues.";
        if (empty.len > 0) queueText(state, .{
            .x = list_rect.x + theme.scaledUi(8.0),
            .y = list_rect.y + theme.scaledUi(12.0),
            .w = list_rect.w - theme.scaledUi(16.0),
            .h = theme.scaledUi(20.0),
        }, empty, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), list_rect);
    } else {
        renderRows(state);
    }
    renderIssueFooter(state);
    if (state.command_controller.action_menu_open) renderActionMenu(state);
    if (max_scroll_y > 1.0 and list_rect.h > theme.scaledUi(32.0)) {
        const track: palette.Rect = .{
            .x = modal_rect.x + modal_rect.w - theme.scaledUi(8.0),
            .y = list_rect.y + theme.scaledUi(2.0),
            .w = theme.scaledUi(3.0),
            .h = list_rect.h - theme.scaledUi(4.0),
        };
        const thumb_h = @max(theme.scaledUi(28.0), track.h * (track.h / (track.h + max_scroll_y)));
        const thumb_y = track.y + (track.h - thumb_h) * (scroll_y / max_scroll_y);
        queueRoundedRect(state, .{ .x = track.x, .y = thumb_y, .w = track.w, .h = thumb_h }, paletteColor(theme.scrollbarThumb(listHovered(state))), theme.scaledUi(2.0));
    }
    renderIssueFocusRing(state);
    settings_text.drawMenu(state);
}

// Region: filter tab list and the repository switcher.
fn renderIssueControls(state: *runtime.AppState) void {
    const picker = &state.issues.picker;
    const font = theme.scaledUi(ISSUE_CONTROL_FONT_CSS);
    for (issue_controller.Filter.all, 0..) |filter, index| {
        const rect = issue_filter_rects[index];
        const selected = picker.filter == filter;
        const fill = if (selected) opaqueOver(theme.raise(theme.background(), 0.04), theme.withAlpha(theme.COLOR_WHITE, 34)) else theme.raise(theme.background(), 0.04);
        queuePanel(state, rect, paletteColor(fill), paletteColor(if (selected) theme.COLOR_TEXT_MUTED else theme.COLOR_PANEL_MUTED), rect.h * 0.5);
        queueCenteredLabel(state, rect, filter.label(), paletteColor(if (selected) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font);
    }
    if (issue_repo_rect) |rect| {
        var label_buf: [256]u8 = undefined;
        queuePanel(state, rect, paletteColor(theme.raise(theme.background(), 0.04)), paletteColor(theme.COLOR_PANEL_MUTED), rect.h * 0.5);
        queueCenteredLabel(state, rect, issueRepoLabel(&label_buf, picker), paletteColor(theme.COLOR_TEXT_MUTED), font);
    }
}

// Region: one line of status ("Updated 2 min ago", the fallback note,
// "Loading…") or a selectable error, with its Refresh / Retry / Settings
// buttons on the right.
fn renderIssueStatus(state: *runtime.AppState) void {
    const picker = &state.issues.picker;
    const font = theme.scaledUi(ISSUE_CONTROL_FONT_CSS);
    const text_rect: palette.Rect = .{
        .x = issue_status_rect.x + theme.scaledUi(2.0),
        .y = issue_status_rect.y + (issue_status_rect.h - font * 1.3) * 0.5,
        .w = @max(issue_status_rect.w - theme.scaledUi(8.0), 0.0),
        .h = font * 1.3,
    };
    if (picker.err_message) |message| {
        // Content text: selectable and copyable (one positioned line drives
        // the highlight, hit-testing and copy).
        var buf: [512]u8 = undefined;
        const line = ellipsizeToWidth(&buf, message, font, text_rect.w);
        settings_text.recordLine(state, ISSUE_ERROR_TEXT_BLOCK, 0, text_rect, line, font, modal_rect);
        queueText(state, text_rect, line, paletteColor(theme.COLOR_WHITE), font, modal_rect);
    } else {
        var buf: [256]u8 = undefined;
        var updated_buf: [64]u8 = undefined;
        const updated = if (picker.loading)
            "Loading issues\u{2026}"
        else
            issue_controller.updatedLabel(&updated_buf, picker.fetched_at_ms, platform_runtime.unixTimestampMs());
        const line = if (picker.note) |note|
            (if (updated.len > 0) std.fmt.bufPrint(&buf, "{s} \u{00B7} {s}", .{ note, updated }) catch note else note)
        else
            updated;
        var fitted: [512]u8 = undefined;
        queueText(state, text_rect, ellipsizeToWidth(&fitted, line, font, text_rect.w), paletteColor(theme.COLOR_TEXT_SUBTLE), font, modal_rect);
    }
    if (issue_refresh_rect) |rect| renderIssueButton(state, rect, "Refresh");
    if (issue_settings_rect) |rect| renderIssueButton(state, rect, "Settings \u{203A} Machines");
    if (issue_retry_rect) |rect| renderIssueButton(state, rect, "Retry");
}

fn renderIssueButton(state: *runtime.AppState, rect: palette.Rect, label: []const u8) void {
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const hovered = rectContainsPoint(rect, mx, my);
    const base = theme.raise(theme.background(), 0.04);
    queuePanel(state, rect, paletteColor(if (hovered) theme.raise(base, 0.06) else base), paletteColor(if (hovered) theme.COLOR_TEXT_MUTED else theme.COLOR_PANEL_MUTED), theme.scaledUi(6.0));
    queueCenteredLabel(state, rect, label, paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), theme.scaledUi(ISSUE_CONTROL_FONT_CSS));
}

/// Accent ring around the focused Tab stop, only after keyboard input.
fn renderIssueFocusRing(state: *runtime.AppState) void {
    const cc = &state.command_controller;
    if (!cc.issue_focus_visible or cc.action_menu_open) return;
    const target: palette.Rect = switch (cc.issue_focus) {
        .list => return,
        .filters => issue_filter_rects[@backingInt(state.issues.picker.filter)],
        .repos => issue_repo_rect orelse return,
        .refresh => issue_refresh_rect orelse return,
        .retry => issue_retry_rect orelse return,
        .settings => issue_settings_rect orelse return,
    };
    const ring_w = @max(1.0, @round(theme.scaledUi(2.0)));
    const gap = @max(@round(theme.scaledUi(2.0)), ring_w);
    const left = @round(target.x - gap);
    const top = @round(target.y - gap);
    const ring: palette.Rect = .{
        .x = left,
        .y = top,
        .w = @round(target.x + target.w + gap) - left,
        .h = @round(target.y + target.h + gap) - top,
    };
    state.palette_overlay_batch.panel(state.allocator, ring, paletteColor(.{ 0.0, 0.0, 0.0, 0.0 }), paletteColor(theme.accent()), @min(target.h * 0.5 + gap, theme.scaledUi(16.0)), ring_w) catch {};
}

// Region: issue row — "#123  Title" with label chips on the first line,
// "assigned @bob · 2d" and a "Chat: …" tag on the second, "⋯" on the
// selected or hovered row.
fn renderIssueRow(state: *runtime.AppState, row_index: usize, issue_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    renderRowBackground(state, row_index, rect, row_clip);
    const issues = state.issues.picker.issues();
    if (issue_index >= issues.len) return;
    const summary = issues[issue_index];
    const emphasis = state.command_controller.selected == row_index;
    const title_font = theme.scaledUi(13.5);
    const meta_font = theme.scaledUi(12.0);
    const inset = theme.scaledUi(12.0);
    const line1_y = rect.y + theme.scaledUi(7.0);
    const line2_y = rect.y + theme.scaledUi(28.0);
    const actions_w = if (issueRowActionsShown(state, row_index)) theme.scaledUi(ISSUE_ACTIONS_W_CSS + 12.0) else 0.0;
    var right = rect.x + rect.w - inset - actions_w;

    // Label chips, right-aligned on the first line.
    var shown: usize = 0;
    var label_index = summary.labels.len;
    while (label_index > 0 and shown < ISSUE_MAX_LABELS) {
        label_index -= 1;
        shown += 1;
        const name = summary.labels[label_index].name;
        const chip_w = @min(text_measure.textWidth(.prose_bold, meta_font, name) + theme.scaledUi(14.0), theme.scaledUi(120.0));
        if (right - chip_w < rect.x + rect.w * 0.45) break;
        right -= chip_w;
        const chip: palette.Rect = .{ .x = right, .y = line1_y + theme.scaledUi(1.0), .w = chip_w, .h = meta_font * 1.45 };
        const tint = labelColor(summary.labels[label_index].color);
        queuePanelClipped(state, chip, paletteColor(opaqueOver(theme.raise(theme.background(), 0.04), theme.withAlpha(tint, 70))), paletteColor(theme.withAlpha(tint, 200)), chip.h * 0.5, row_clip);
        var name_buf: [128]u8 = undefined;
        queueCenteredLabel(state, intersectRects(chip, row_clip), ellipsizeToWidth(&name_buf, name, meta_font, chip_w - theme.scaledUi(10.0)), paletteColor(theme.COLOR_WHITE), meta_font);
        right -= theme.scaledUi(5.0);
    }

    var number_buf: [32]u8 = undefined;
    const number = std.fmt.bufPrint(&number_buf, "#{s}", .{summary.ref.key}) catch "#";
    const number_w = text_measure.textWidth(.prose_bold, title_font, number) + theme.scaledUi(10.0);
    queueText(state, .{ .x = rect.x + inset, .y = line1_y, .w = number_w, .h = title_font * 1.3 }, number, paletteColor(theme.COLOR_TEXT_SUBTLE), title_font, row_clip);
    const title_x = rect.x + inset + number_w;
    queueFittedText(state, .{ .x = title_x, .y = line1_y, .w = @max(right - title_x - theme.scaledUi(8.0), 0.0), .h = title_font * 1.3 }, summary.ref.title, paletteColor(if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), title_font, row_clip);

    var meta_buf: [256]u8 = undefined;
    const meta = issue_controller.rowMeta(&meta_buf, summary, unixTimestampSeconds());
    const meta_w = @min(text_measure.textWidth(.prose_bold, meta_font, meta) + theme.scaledUi(12.0), rect.w * 0.45);
    queueFittedText(state, .{ .x = title_x, .y = line2_y, .w = meta_w, .h = meta_font * 1.3 }, meta, paletteColor(theme.COLOR_TEXT_SUBTLE), meta_font, row_clip);
    if (summary.chats.len > 0) {
        var chat_buf: [256]u8 = undefined;
        const tag = std.fmt.bufPrint(&chat_buf, "Chat: {s}", .{if (summary.chats[0].title.len > 0) summary.chats[0].title else "linked"}) catch "Chat";
        const tag_x = title_x + meta_w + theme.scaledUi(4.0);
        const tag_max = rect.x + rect.w - inset - actions_w - tag_x;
        if (tag_max > theme.scaledUi(60.0)) {
            var fitted: [256]u8 = undefined;
            const text = ellipsizeToWidth(&fitted, tag, meta_font, tag_max - theme.scaledUi(14.0));
            const tag_w = text_measure.textWidth(.prose_bold, meta_font, text) + theme.scaledUi(14.0);
            const tag_rect: palette.Rect = .{ .x = tag_x, .y = line2_y, .w = tag_w, .h = meta_font * 1.45 };
            queuePanelClipped(state, tag_rect, paletteColor(opaqueOver(theme.raise(theme.background(), 0.04), theme.withAlpha(theme.accent(), 40))), paletteColor(theme.withAlpha(theme.accent(), 160)), tag_rect.h * 0.5, row_clip);
            queueCenteredLabel(state, intersectRects(tag_rect, row_clip), text, paletteColor(theme.COLOR_WHITE), meta_font);
        }
    }
    if (actions_w > 0.0) {
        const button = issueActionsRect(rect);
        const mx = state.transcript_controller.palette_mouse_x;
        const my = state.transcript_controller.palette_mouse_y;
        if (rectContainsPoint(button, mx, my)) queueRoundedRect(state, intersectRects(button, row_clip), paletteColor(theme.withAlpha(theme.COLOR_WHITE, 22)), theme.scaledUi(6.0));
        queueSwitcherIcon(state, button.x + (button.w - theme.scaledUi(20.0)) * 0.5, button, ISSUE_ACTIONS_GLYPH, theme.COLOR_TEXT_MUTED, row_clip);
    }
}

fn renderIssueMoreRow(state: *runtime.AppState, row_index: usize, rect: palette.Rect, row_clip: palette.Rect) void {
    renderRowBackground(state, row_index, rect, row_clip);
    var buf: [64]u8 = undefined;
    const label = std.fmt.bufPrint(&buf, "Load more (showing {d})", .{state.issues.picker.issues().len}) catch "Load more";
    queueCenteredLabel(state, intersectRects(rect, row_clip), label, paletteColor(if (state.command_controller.selected == row_index) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), theme.scaledUi(13.0));
}

fn renderIssueFooter(state: *runtime.AppState) void {
    const font_size = theme.scaledUi(12.0);
    const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
    const divider_y = @round(modal_rect.y + modal_rect.h - theme.scaledUi(FOOTER_H_CSS));
    queueRect(state, .{ .x = modal_rect.x + stroke, .y = divider_y, .w = modal_rect.w - stroke * 2.0, .h = stroke }, paletteColor(theme.borderMuted()));
    queueText(state, .{
        .x = modal_rect.x + theme.scaledUi(PAD_CSS),
        .y = divider_y + theme.scaledUi(6.0),
        .w = modal_rect.w - theme.scaledUi(PAD_CSS) * 2.0,
        .h = font_size * 1.4,
    }, "Enter open    Shift+Enter actions    Tab filters    Esc close", paletteColor(theme.COLOR_TEXT_MUTED), font_size, modal_rect);
}

/// Translucent wash pre-flattened onto its opaque backdrop, so a bordered
/// panel composites one fill (see companion.zig).
fn opaqueOver(backdrop: [4]f32, layer: [4]f32) [4]f32 {
    return theme.mix(backdrop, .{ layer[0], layer[1], layer[2], 1.0 }, layer[3]);
}

/// GitHub label colour (`d73a4a`), or a neutral tint when missing.
fn labelColor(hex: []const u8) [4]f32 {
    if (hex.len != 6) return theme.COLOR_TEXT_SUBTLE;
    const value = std.fmt.parseInt(u24, hex, 16) catch return theme.COLOR_TEXT_SUBTLE;
    return .{
        @as(f32, @floatFromInt((value >> 16) & 0xff)) / 255.0,
        @as(f32, @floatFromInt((value >> 8) & 0xff)) / 255.0,
        @as(f32, @floatFromInt(value & 0xff)) / 255.0,
        1.0,
    };
}

fn queuePanel(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, border: palette.Color, radius: f32) void {
    const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
    state.palette_overlay_batch.panel(state.allocator, rect, fill, border, radius, stroke) catch |err| {
        log.warn("failed to queue palette panel: {s}", .{@errorName(err)});
    };
}

fn queuePanelClipped(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, border: palette.Color, radius: f32, clip: palette.Rect) void {
    const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
    state.palette_overlay_batch.panelClipped(state.allocator, rect, fill, border, radius, stroke, clip) catch |err| {
        log.warn("failed to queue palette panel: {s}", .{@errorName(err)});
    };
}

fn queueCenteredLabel(state: *runtime.AppState, rect: palette.Rect, label: []const u8, color: palette.Color, font: f32) void {
    const w = text_measure.textWidth(.prose_bold, font, label);
    queueText(state, .{
        .x = rect.x + @max((rect.w - w) * 0.5, 0.0),
        .y = rect.y + (rect.h - font * 1.3) * 0.5,
        .w = @min(w + font * 0.4, rect.w),
        .h = font * 1.3,
    }, label, color, font, rect);
}

/// Error-line selection, routed ahead of the shared modal hits.
pub fn handleTextMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!state.command_controller.open or !issueMode(state)) return false;
    return settings_text.handleMouseButton(state, x, y, button, down, clicks);
}

pub fn handleTextMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    if (!state.command_controller.open or !issueMode(state)) return false;
    return settings_text.handleMouseMotion(state, x, y);
}

/// I-beam over the picker's error line; null elsewhere.
pub fn textSystemCursorAt(state: *const runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!state.command_controller.open or !issueMode(state)) return null;
    return settings_text.systemCursorAt(x, y);
}

// ---------------------------------------------------------------------------
// Keybind hints
// ---------------------------------------------------------------------------

var hint_buf: [32]u8 = undefined;

/// Formats the first loaded accelerator for a command's keybind reference, so
/// hints track user rebinds. Returns "" when unbound.
fn keybindHintFor(state: *runtime.AppState, ref: ?KeybindRef) []const u8 {
    const keybind_ref = ref orelse return "";
    const config = state.command_controller.keyboard_config orelse return "";
    const bindings = switch (keybind_ref) {
        .new_thread => config.new_thread,
        .chat_model_picker => config.chat_model_picker,
        .chat_run_config => config.chat_run_config,
        .chat_directory_picker => config.chat_directory_picker,
        .settings => config.settings,
        .toggle_sidebar => config.toggle_sidebar,
        .toggle_side_panel => config.toggle_side_panel,
        .toggle_browser => config.toggle_browser,
        .toggle_terminal => config.toggle_terminal,
        .workspace_close => config.workspace_close,
        .workspace_close_current => config.workspace_close_current,
        .workspace_toggle_maximize => config.workspace_toggle_maximize,
        .workspace_toggle_quick_pane => config.workspace_toggle_quick_pane,
        .workspace_split_chat_vertical => config.workspace_split_chat_vertical,
        .workspace_split_chat_horizontal => config.workspace_split_chat_horizontal,
        .workspace_split_terminal_vertical => config.workspace_split_terminal_vertical,
        .workspace_split_terminal_horizontal => config.workspace_split_terminal_horizontal,
        .workspace_previous_pane => switch (state.app_config.workspace_scroll_direction) {
            .horizontal => config.workspace_focus_left,
            .vertical => config.workspace_focus_up,
        },
        .workspace_next_pane => switch (state.app_config.workspace_scroll_direction) {
            .horizontal => config.workspace_focus_right,
            .vertical => config.workspace_focus_down,
        },
        .navigate_back => config.navigate_back,
        .navigate_forward => config.navigate_forward,
        .start_from_issue => config.start_from_issue,
    };
    if (bindings.len == 0) return "";
    return formatKeybind(&hint_buf, bindings[0]);
}

fn workspaceSelectHintFor(state: *runtime.AppState, buf: []u8, project_index: usize) []const u8 {
    const config = state.command_controller.keyboard_config orelse return "";
    return indexedKeybindHint(buf, config.workspace_select, project_index);
}

fn indexedKeybindHint(buf: []u8, bindings: []const keybinds.Keybind, index: usize) []const u8 {
    if (index >= bindings.len) return "";
    return formatKeybind(buf, bindings[index]);
}

/// Formats the first loaded command-palette accelerator for UI hints (the
/// sidebar's search-trigger badge), so the label tracks user rebinds instead
/// of hardcoding the default. Returns "" when unbound.
pub fn commandPaletteShortcutHint(state: *runtime.AppState) []const u8 {
    const config = state.command_controller.keyboard_config orelse return "";
    if (config.command_palette.len == 0) return "";
    return formatKeybind(&hint_buf, config.command_palette[0]);
}

fn formatKeybind(buf: []u8, keybind: keybinds.Keybind) []const u8 {
    return keybinds.formatKeybind(buf, keybind);
}

fn copyInto(dest: []u8, src: []const u8) usize {
    const n = @min(dest.len, src.len);
    @memcpy(dest[0..n], src[0..n]);
    return n;
}

// ---------------------------------------------------------------------------
// Palette batch helpers (module-local mirrors of layout.zig's queue fns)
// ---------------------------------------------------------------------------

fn rowVisible(rect: palette.Rect) bool {
    return rect.y + rect.h >= list_rect.y and rect.y <= list_rect.y + list_rect.h;
}

fn rectContainsPoint(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn queueRect(state: *runtime.AppState, rect: palette.Rect, color: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, rect, color) catch |err| {
        log.warn("failed to queue palette rect: {s}", .{@errorName(err)});
    };
}

fn queueRoundedRect(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32) void {
    state.palette_overlay_batch.roundedRect(state.allocator, rect, color, radius) catch |err| {
        log.warn("failed to queue palette rounded rect: {s}", .{@errorName(err)});
    };
}

fn queueBorder(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32, width: f32) void {
    state.palette_overlay_batch.rectBorder(state.allocator, rect, color, radius, width) catch |err| {
        log.warn("failed to queue palette border: {s}", .{@errorName(err)});
    };
}

fn stableText(state: *runtime.AppState, value: []const u8) ?[]const u8 {
    return state.palette_frame_text_arena.allocator().dupe(u8, value) catch |err| {
        log.warn("failed to retain palette text: {s}", .{@errorName(err)});
        return null;
    };
}

fn intersectRects(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

fn queueText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    const stable_value = stableText(state, value) orelse return;
    // Clip to the text rect horizontally so long values truncate instead of
    // running under neighboring columns, but keep the caller's vertical clip
    // (descenders need more height than the tight text-line rect).
    const base = clip orelse rect;
    const effective_clip = intersectRects(.{ .x = rect.x, .y = base.y, .w = rect.w, .h = base.h }, base);
    if (effective_clip.w <= 0.0 or effective_clip.h <= 0.0) return;
    state.palette_overlay_batch.fixedText(
        state.allocator,
        rect,
        stable_value,
        color,
        font_size,
        effective_clip,
        .{},
        font_size * 0.55,
        font_size * 1.25,
        false,
    ) catch |err| {
        log.warn("failed to queue palette text: {s}", .{@errorName(err)});
    };
}

/// `queueText` that shortens `value` with a trailing ellipsis when it is
/// wider than `rect`, so long titles never end in a hard clip.
fn queueFittedText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    var buf: [512]u8 = undefined;
    queueText(state, rect, ellipsizeToWidth(&buf, value, font_size, rect.w), color, font_size, clip);
}

/// Longest UTF-8-safe prefix of `value` plus "…" that fits `max_w`, measured
/// with the face `fixedText` draws (as settings_modal does); `value` itself
/// when it already fits.
fn ellipsizeToWidth(buf: []u8, value: []const u8, font_size: f32, max_w: f32) []const u8 {
    if (text_measure.textWidth(.prose_bold, font_size, value) <= max_w) return value;
    const ellipsis = "\u{2026}";
    if (buf.len <= ellipsis.len or max_w <= 0.0) return "";
    const budget = max_w - text_measure.textWidth(.prose_bold, font_size, ellipsis);
    var lo: usize = 0;
    var hi: usize = @min(value.len, buf.len - ellipsis.len);
    while (lo < hi) {
        var mid = lo + (hi - lo + 1) / 2;
        while (mid > lo and mid < value.len and (value[mid] & 0xC0) == 0x80) mid -= 1;
        if (mid == lo) break;
        if (text_measure.textWidth(.prose_bold, font_size, value[0..mid]) <= budget) lo = mid else hi = mid - 1;
    }
    const kept = std.mem.trimEnd(u8, value[0..lo], " ");
    @memcpy(buf[0..kept.len], kept);
    @memcpy(buf[kept.len .. kept.len + ellipsis.len], ellipsis);
    return buf[0 .. kept.len + ellipsis.len];
}

fn queueRoleText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    const stable_value = stableText(state, value) orelse return;
    state.palette_overlay_batch.roleText(
        state.allocator,
        rect,
        stable_value,
        color,
        font_size,
        .ui,
        null,
        clip,
    ) catch |err| {
        log.warn("failed to queue palette role text: {s}", .{@errorName(err)});
    };
}

test "thread matching searches descriptions and multi-word bodies" {
    const Message = struct { body: []const u8 };
    const Thread = struct {
        title: []const u8,
        messages: struct { items: []const Message },
    };
    const thread: Thread = .{
        .title = "Palette tweaks",
        .messages = .{ .items = &.{ .{ .body = "we should add typo tolerance" }, .{ .body = "and rank the history rows" } } },
    };
    // Description hit ranks below the title but above bodies.
    const description_score = matchThread(&thread, "Typo-tolerant fuzzy matching for history search", "fuzzy history").?;
    try std.testing.expect(description_score > BODY_MATCH_SCORE);
    try std.testing.expect(matchThread(&thread, "", "palette").? > description_score);
    // Body words may be spread across messages, in any order.
    try std.testing.expectEqual(BODY_MATCH_SCORE, matchThread(&thread, "", "history typo").?);
    try std.testing.expect(matchThread(&thread, "", "history browser") == null);
}

test "issue links make chats findable by #number and title" {
    const refs = [_]issue_controller.IssueRef{.{ .host = "github.com", .repository = "acme/app", .key = "123", .url = "u", .title = "Dark mode toggle" }};
    try std.testing.expect(matchLinkedIssues(&refs, "#123") != null);
    try std.testing.expect(matchLinkedIssues(&refs, "#12") == null);
    try std.testing.expect(matchLinkedIssues(&refs, "dark mode") != null);
    try std.testing.expect(matchLinkedIssues(&.{}, "#123") == null);
}

test "issue rows match number, title and labels" {
    const labels = [_]issue_controller.Label{.{ .name = "regression" }};
    const summary: issue_controller.IssueSummary = .{
        .ref = .{ .host = "github.com", .repository = "acme/app", .key = "123", .url = "u", .title = "Dark mode toggle ignores system theme" },
        .state = "open",
        .labels = &labels,
    };
    try std.testing.expect(issueMatchScore(summary, "#123") != null);
    try std.testing.expect(issueMatchScore(summary, "dark mode") != null);
    try std.testing.expect(issueMatchScore(summary, "regression") != null);
    try std.testing.expect(issueMatchScore(summary, "zzqx") == null);
    try std.testing.expect(issueMatchScore(summary, "dark").? > issueMatchScore(summary, "regression").?);
}

test "companion palette commands list only while their setting is on" {
    var state: runtime.AppState = undefined;
    state.app_config = .{ .companion_enabled = true };
    state.companion_roster = .{};
    var new_index: ?usize = null;
    var open_index: ?usize = null;
    for (STATIC_COMMANDS, 0..) |command, index| {
        if (std.mem.eql(u8, command.id, "companion.new")) new_index = index;
        if (std.mem.eql(u8, command.id, "companion.open")) open_index = index;
    }
    try std.testing.expectEqualStrings("New companion\u{2026}", STATIC_COMMANDS[new_index.?].title);
    try std.testing.expect(STATIC_COMMANDS[new_index.?].enabled(&state));
    try std.testing.expect(STATIC_COMMANDS[open_index.?].enabled(&state));
    state.app_config.companion_palette_commands = false;
    try std.testing.expect(!STATIC_COMMANDS[new_index.?].enabled(&state));
    try std.testing.expect(!STATIC_COMMANDS[open_index.?].enabled(&state));
    // Companion turned off entirely: no commands either.
    state.app_config = .{ .companion_enabled = false };
    try std.testing.expect(!STATIC_COMMANDS[open_index.?].enabled(&state));
}

test "workspace switcher never lists the Companions workspace, even while its chat is open" {
    const storage_mod = @import("../state/storage.zig");
    const companion_roster = @import("../state/companion_roster.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_verde", "verde", "/tmp/verde", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_cloud", "cloud", "/tmp/cloud", 0));
    // The companion main view holds the Companions workspace; the user came from cloud.
    state.project_controller.selected_index = 0;
    state.companion_view_return_id.set("ws_cloud");
    try std.testing.expectEqual(@as(usize, 2), state.sidebarProjectIndex());
    // Without a remembered workspace the first listed one stands in.
    state.companion_view_return_id = .{};
    try std.testing.expectEqual(@as(usize, 1), state.sidebarProjectIndex());
    state.companion_view_return_id.set("ws_cloud");

    result_cap = MAX_ROWS;
    for ([_][]const u8{ "", "comp" }) |query| {
        result_count = 0;
        buildWorkspaceSwitcher(&state, query);
        for (results[0..result_count]) |row| switch (row.ref) {
            .workspace => |index| try std.testing.expect(index != 0),
            else => {},
        };
    }
    result_count = 0;
    buildWorkspaceSwitcher(&state, "");
    var listed: usize = 0;
    for (results[0..result_count]) |row| if (row.ref == .workspace) {
        listed += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), listed);
    result_count = 0;
}

test "empty-query palette excludes Companions chats from Recent and never buries Workspaces" {
    const storage_mod = @import("../state/storage.zig");
    const companion_roster = @import("../state/companion_roster.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_verde", "verde", "/tmp/verde", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_cloud", "cloud", "/tmp/cloud", 0));
    state.project_controller.projects.items[0].threads.items[0].committed = true;
    state.project_controller.projects.items[0].threads.items[0].last_activity_at = 9_999_999;
    state.project_controller.projects.items[1].threads.items[0].committed = true;
    state.project_controller.projects.items[1].threads.items[0].last_activity_at = 1_000;
    state.project_controller.selected_index = 1;

    result_cap = MAX_ROWS;
    result_count = 0;
    buildSuggestions(&state);
    var saw_workspace = false;
    var saw_real_recent = false;
    for (results[0..result_count]) |row| switch (row.ref) {
        .thread => |ref| {
            try std.testing.expect(ref.project != 0);
            if (ref.project == 1) saw_real_recent = true;
        },
        .workspace => |pi| {
            try std.testing.expect(pi != 0);
            if (pi == 2) saw_workspace = true;
        },
        else => {},
    };
    try std.testing.expect(saw_real_recent);
    try std.testing.expect(saw_workspace);
    result_count = 0;
}

test "sidebar review filters preserve pins and separate reading from review" {
    const storage_mod = @import("../state/storage.zig");
    const companion_roster = @import("../state/companion_roster.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_verde", "verde", "/tmp/verde", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_cloud", "cloud", "/tmp/cloud", 0));
    state.project_controller.projects.items[0].threads.items[0].committed = true;
    state.project_controller.projects.items[0].threads.items[0].last_activity_at = 9_999_999;
    state.project_controller.projects.items[1].threads.items[0].committed = true;
    state.project_controller.projects.items[1].threads.items[0].last_activity_at = 1_000;
    state.project_controller.selected_index = 1;

    const project = &state.project_controller.projects.items[1];
    const id = project.threads.items[0].local_thread_id;
    state.noteSidebarReview(1, 0, 42);
    state.noteSidebarReview(2, 0, 43);
    state.setSidebarThreadPinned(project.id, id, true);
    state.sidebar_all_workspaces = true;
    openReviewSearch(&state);
    defer state.closeCommandPalette();
    try std.testing.expect(state.isSidebarThreadPinned(project.id, id));
    rebuildResults(&state);
    try std.testing.expectEqual(@as(usize, 1), result_count);
    try std.testing.expectEqual(@as(usize, 2), results[0].ref.thread.project);
    state.setSidebarThreadPinned(project.id, id, false);
    state.sidebar_all_workspaces = false;
    openReviewSearch(&state);
    rebuildResults(&state);
    try std.testing.expectEqual(@as(usize, 1), result_count);
    try std.testing.expectEqual(@as(usize, 1), results[0].ref.thread.project);
    state.command_controller.scope_project = null;
    @memcpy(state.command_controller.query_storage[0..6], "cloud" ++ "\x00");
    rebuildResults(&state);
    try std.testing.expectEqual(@as(usize, 1), result_count);
    try std.testing.expectEqual(@as(usize, 2), results[0].ref.thread.project);
    try std.testing.expectEqual(@as(i64, 43), state.sidebarReviewAt(2, 0));
    state.markSidebarReviewed(2, 0, 43);
    rebuildResults(&state);
    try std.testing.expectEqual(@as(usize, 0), result_count);
    project.threads.items[0].send_state.last_turn_failed = true;
    openFailedSearch(&state);
    rebuildResults(&state);
    try std.testing.expectEqual(@as(usize, 1), result_count);
    try std.testing.expectEqual(@as(usize, 1), results[0].ref.thread.project);
    project.threads.items[0].send_state.last_turn_failed = false;
    try std.testing.expect(handleKeyDown(&state, &.{ .key = .backspace }));
    try std.testing.expect(state.command_controller.activity_filter == null);
    openNeedsInputSearch(&state);
    rebuildResults(&state);
    try std.testing.expectEqual(@as(usize, 0), result_count);
}

test "searching command palette for connections or machines offers the page and Machines settings" {
    const storage_mod = @import("../state/storage.zig");
    const settings_controller = @import("../state/settings_controller.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }

    try std.testing.expectEqualStrings("Machines", settings_controller.Category.connections.label());

    var machines_index: ?usize = null;
    for (STATIC_COMMANDS, 0..) |command, index| {
        if (std.mem.eql(u8, command.id, "app.machines_settings")) {
            machines_index = index;
            break;
        }
    }
    try std.testing.expect(machines_index != null);
    try std.testing.expectEqualStrings("Open Machines settings", STATIC_COMMANDS[machines_index.?].title);

    for ([_][]const u8{ "connections", "machines" }) |query| {
        state.openCommandPalette(null);
        @memcpy(state.command_controller.query_storage[0..query.len], query);
        state.command_controller.query_storage[query.len] = 0;
        rebuildResults(&state);
        var found = false;
        for (results[0..result_count]) |item| {
            if (item.ref == .command and item.ref.command == machines_index.?) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
        state.closeCommandPalette();
    }

    STATIC_COMMANDS[machines_index.?].run(&state);
    try std.testing.expect(state.settings_controller.modal_visible);
    try std.testing.expectEqual(settings_controller.Category.connections, state.settings_controller.active_category);
    settings_controller.cancelSettingsModal(&state);
    state.settings_controller.modal_visible = false;

    // The plain commands open the page on their own section instead.
    try std.testing.expectEqual(RunStaticCommandResult.ran, runStaticCommandById(&state, "app.machines"));
    try std.testing.expect(state.insights.open);
    try std.testing.expectEqual(.machines, state.insights.active_tab);
    try std.testing.expect(!state.settings_controller.modal_visible);
    try std.testing.expectEqual(RunStaticCommandResult.ran, runStaticCommandById(&state, "app.usage"));
    try std.testing.expect(state.insights.open);
    try std.testing.expectEqual(.usage, state.insights.active_tab);
    result_count = 0;
}

test {
    _ = sidebar;
    _ = text_measure;
    _ = @import("../theme/package.zig");
}

test "closing command palette clears hovered_gear alongside hovered_row" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
        hovered_row = null;
        hovered_gear = null;
    }

    state.command_controller.open = false;
    hovered_row = null;
    hovered_gear = 2;
    updateHover(&state, 0.0, 0.0);
    try std.testing.expectEqual(@as(?usize, null), hovered_gear);
}

test "command palette computeLayout clamps scroll_y before revealing selected row" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
        result_count = 0;
        scroll_y = 0.0;
        reveal_selected = false;
    }

    theme.applyTheme(1.0);
    state.openCommandPalette(null);
    // A low window, so the built-in rows alone need scrolling.
    computeLayout(&state, 1280.0, 400.0);
    try std.testing.expect(result_count > 6);
    try std.testing.expect(max_scroll_y > 0.0);

    // Select the last row and start with scroll_y far above max_scroll_y.
    const last_idx = result_count - 1;
    state.command_controller.selected = last_idx;
    scroll_y = max_scroll_y + 1000.0;
    reveal_selected = true;
    computeLayout(&state, 1280.0, 400.0);

    // After clamping and revealing the last row, it must remain visible inside list_rect.
    const row = row_rects[last_idx];
    try std.testing.expect(row.y >= list_rect.y - 0.5);
    try std.testing.expect(row.y + row.h <= list_rect.y + list_rect.h + 0.5);
}
