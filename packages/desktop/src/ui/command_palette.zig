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
const workspace_panes = @import("workspace_panes.zig");
const workspace_identity = @import("workspace_identity.zig");
const text_measure = @import("text_measure.zig");
const native_state = @import("../state.zig");
const app_config = @import("../app/config.zig");
const keybinds = @import("../app/keybinds.zig");
const platform_runtime = @import("platform_runtime");
const Provider = native_state.Provider;
const AgentProvider = native_state.AgentTuiProvider;
const AgentTuiHistoryProvider = native_state.AgentTuiHistoryProvider;

const log = std.log.scoped(.native_ui_command_palette);

/// Hard cap on rendered rows per frame; results beyond this are reachable by
/// narrowing the query, matching how launcher UIs bound their lists.
const MAX_ROWS: usize = 64;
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
};

/// Static command table — add a row here to add a palette entry.
const STATIC_COMMANDS = [_]Command{
    .{ .id = "thread.new", .title = "New chat", .keywords = "thread conversation start", .section = .threads, .keybind = .new_thread, .run = runNewChat, .enabled = hasProjects },
    .{ .id = "thread.choose_model", .title = "Choose chat model", .keywords = "provider initial picker", .section = .threads, .keybind = .chat_model_picker, .run = runChooseChatModel, .enabled = hasFocusedGuiChat },
    .{ .id = "thread.run_config", .title = "Configure reasoning and run settings", .keywords = "effort speed access permissions", .section = .threads, .keybind = .chat_run_config, .run = runChatRunConfig, .enabled = hasFocusedGuiChat },
    .{ .id = "thread.choose_directory", .title = "Choose chat working directory", .keywords = "cwd folder path scratch home project", .section = .threads, .keybind = .chat_directory_picker, .run = runChooseChatDirectory, .enabled = hasFocusedGuiChat },
    .{ .id = "thread.rename_current", .title = "Rename current chat", .keywords = "thread title label", .section = .threads, .run = runRenameCurrentChat, .enabled = currentThreadCommitted },
    .{ .id = "thread.regenerate_title", .title = "Regenerate chat title", .keywords = "thread rename luna automatic", .section = .threads, .run = runRegenerateChatTitle, .enabled = canRegenerateChatTitle },
    .{ .id = "thread.sync_current", .title = "Sync current thread", .keywords = "refresh provider", .section = .threads, .run = runSyncCurrentThread, .enabled = canSyncCurrentThread },
    .{ .id = "thread.review_changes", .title = "Review & commit changes", .keywords = "git commit push diff changes stage", .section = .threads, .run = runReviewChanges, .enabled = hasFocusedCommittedGuiChat },
    .{ .id = "thread.commit_and_push", .title = "Commit & push", .keywords = "git commit push changes quick", .section = .threads, .run = runCommitAndPush, .enabled = hasFocusedCommittedGuiChat },
    .{ .id = "thread.push", .title = "Push", .keywords = "git push branch upstream publish", .section = .threads, .run = runPush, .enabled = hasFocusedCommittedGuiChat },
    .{ .id = "thread.pull_request", .title = "Create pull request", .keywords = "git github pr open gh review merge", .section = .threads, .run = runPullRequest, .enabled = canCreatePullRequest },
    .{ .id = "thread.pull_request_open", .title = "Open pull request", .keywords = "git github pr checks ci status merge failing", .section = .threads, .run = runPullRequest, .enabled = hasFocusedKnownPullRequest },
    .{ .id = "thread.handoff_current", .title = "Handoff current chat or TUI", .keywords = "transfer provider model agent continue context", .section = .threads, .run = runHandoffCurrent, .enabled = canHandoffFocusedPane },
    .{ .id = "thread.open_current_codex_tui", .title = "Open Codex TUI for current thread", .keywords = "open codex tui current thread terminal resume active focused", .section = .threads, .run = runOpenCurrentThreadInTui, .enabled = canOpenFocusedCodexThreadInTui },
    .{ .id = "thread.open_current_tui", .title = "Open current thread in TUI", .keywords = "open agent tui current thread opencode claude cursor terminal resume active focused", .section = .threads, .run = runOpenCurrentThreadInTui, .enabled = canOpenFocusedNonCodexThreadInTui },
    .{ .id = "thread.archive_current", .title = "Archive current thread", .keywords = "delete remove chat", .section = .threads, .run = runArchiveCurrentThread, .enabled = currentThreadNotPending },
    .{ .id = "thread.import_codex", .title = "Import Codex thread", .keywords = "resume session", .section = .threads, .run = runImportCodex, .enabled = hasProjects },
    .{ .id = "thread.import_opencode", .title = "Import OpenCode thread", .keywords = "resume session", .section = .threads, .run = runImportOpencode, .enabled = hasProjects },
    .{ .id = "thread.import_claude", .title = "Import Claude thread", .keywords = "resume session", .section = .threads, .run = runImportClaude, .enabled = hasProjects },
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
    .{ .id = "workspace.open_settings", .title = "Workspace: Open settings", .keywords = "default runtime local remote profile connections configure", .section = .workspaces, .run = runOpenWorkspaceSettings, .enabled = hasCommandTargetProject },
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
    .{ .id = "app.usage", .title = "Show usage", .keywords = "plan limits quota rate reset credits claude codex providers", .section = .app, .run = runShowUsage },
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
var results: [MAX_ROWS]Result = undefined;
var result_count: usize = 0;
var row_rects: [MAX_ROWS]palette.Rect = undefined;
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

/// Action submenu geometry (Tab on a thread row).
const MAX_ACTIONS: usize = 6;
const ThreadAction = enum { open_new, replace, open_tui, sync, handoff, archive };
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
var gear_rects: [MAX_ROWS]?palette.Rect = undefined;
var hovered_gear: ?usize = null;

fn switcherMode(state: *runtime.AppState) bool {
    return state.command_controller.mode == .workspaces;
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
        if (hovered_row != null) {
            hovered_row = null;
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
    const primary = event.mod.primary();
    switch (event.key) {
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
        .archive => {
            state.archiveThreadAtIndex(tr.project, tr.thread);
            state.command_controller.selected = 0;
            state.markDirty();
        },
    }
}

/// Renders the palette overlay: scrim, chrome, search field, scope line,
/// result rows, optional action submenu, footer key hints, and scrollbar.
pub fn render(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.command_controller.open) {
        switcher_seeded = false;
        return;
    }
    computeLayout(state, width, height);
    if (switcherMode(state)) return renderSwitcher(state, width, height);

    // Scrim + modal chrome. The panel fill derives from the dark `background`
    // via a small lighten, NOT COLOR_PANEL_ALT: under omarchy themes panel_alt /
    // panel_muted are sourced from terminal color0/color8, which can be *light*
    // mid-grays. Using them as the body-text backdrop produced light-text-on-
    // light-panel and made the palette unreadable. Lightening the (always dark)
    // background keeps a subtle elevation while guaranteeing the text tokens land
    // on a dark surface, matching the contrast the rest of the UI gets on PANEL.
    // The scrim is a touch heavier (0.55) so background content reads as dimmed.
    queueRect(state, .{ .x = 0.0, .y = 0.0, .w = width, .h = height }, paletteColor(theme.scrim(0.55)));
    queueRoundedRect(state, modal_rect, paletteColor(theme.raise(theme.background(), 0.04)), theme.scaledUi(16.0));
    queueBorder(state, modal_rect, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(16.0), theme.scaledUi(1.0));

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
    const scope_h = if (state.command_controller.scope_project != null) theme.scaledUi(22.0) else theme.scaledUi(4.0);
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
    var y = list_rect.y - scroll_y + lead;
    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        const h = if (results[i].ref == .header) theme.scaledUi(HEADER_H_CSS) else theme.scaledUi(ROW_H_CSS);
        row_rects[i] = .{ .x = list_rect.x, .y = y, .w = list_rect.w, .h = h };
        y += h;
    }
    const content_h = y + scroll_y - list_rect.y;
    max_scroll_y = @max(content_h - list_rect.h, 0.0);
    scroll_y = theme.clampf(scroll_y, 0.0, max_scroll_y);

    if (reveal_selected) {
        reveal_selected = false;
        ensureSelectedVisible(state);
    }

    // Re-derive row rects after any scroll adjustment so hits match visuals.
    y = list_rect.y - scroll_y + lead;
    i = 0;
    while (i < result_count) : (i += 1) {
        const h = if (results[i].ref == .header) theme.scaledUi(HEADER_H_CSS) else theme.scaledUi(ROW_H_CSS);
        row_rects[i] = .{ .x = list_rect.x, .y = y, .w = list_rect.w, .h = h };
        y += h;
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
    const anchor = sidebar.workspaceSwitcherAnchor();
    const margin = theme.scaledUi(8.0);
    const pad = theme.scaledUi(SWITCHER_PAD_CSS);
    const row_h = theme.scaledUi(SWITCHER_ROW_H_CSS);
    const input_h = theme.scaledUi(SWITCHER_INPUT_H_CSS);
    const popover_w = @min(@max(anchor.w, theme.scaledUi(300.0)), @max(width - margin * 2.0, theme.scaledUi(200.0)));
    const x = if (anchor.w > 0.0) anchor.x else margin;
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
    var i: usize = 0;
    while (i < result_count) : (i += 1) {
        const current = switch (results[i].ref) {
            .all_workspaces => state.sidebar_all_workspaces,
            .workspace => |pi| !state.sidebar_all_workspaces and pi == state.project_controller.selected_index,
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
        !scopeEq(last_scope, state.command_controller.scope_project);
    if (query_changed) {
        const n = @min(query.len, last_query.len);
        @memcpy(last_query[0..n], query[0..n]);
        last_query_len = n;
        last_scope = state.command_controller.scope_project;
        state.command_controller.selected = 0;
        state.command_controller.action_menu_open = false;
        scroll_y = 0.0;
    }

    result_count = 0;
    if (switcherMode(state)) {
        buildWorkspaceSwitcher(state, query);
    } else if (state.command_controller.scope_project) |pi| {
        buildScopedHistory(state, pi, query);
    } else if (query.len == 0) {
        buildSuggestions(state);
    } else {
        buildRanked(state, query);
    }
    clampSelection(state);
}

/// Empty-query global view: recent threads, then the command table, then
/// workspace switching — the palette's "home screen".
fn buildSuggestions(state: *runtime.AppState) void {
    var recent: [8]struct { ref: ThreadRef, at: i64 } = undefined;
    var recent_count: usize = 0;
    for (state.project_controller.projects.items, 0..) |*project, pi| {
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
    appendResult(.{ .header = "Commands" });
    for (STATIC_COMMANDS, 0..) |command, ci| {
        if (!command.enabled(state)) continue;
        appendResult(.{ .command = ci });
    }
    if (state.project_controller.projects.items.len > 1) {
        appendResult(.{ .header = "Workspaces" });
        for (state.project_controller.projects.items, 0..) |_, pi| {
            if (pi == state.project_controller.selected_index) continue;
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
        if (query.len > 0 and matchThread(thread, state.paletteThreadDescription(thread.local_thread_id), query) == null) continue;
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
            if (pi != state.project_controller.selected_index) {
                appendCandidate(&candidates, &candidate_count, .{ .ref = .{ .workspace = pi }, .score = score + 25 });
            }
        }
        for (project.threads.items, 0..) |*thread, ti| {
            if (!thread.committed or thread.archived) continue;
            if (matchThread(thread, state.paletteThreadDescription(thread.local_thread_id), query)) |score| {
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
    if (result_count >= MAX_ROWS) return;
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
    var found = std.StaticBitSet(fuzzy_match.MAX_TOKENS).initEmpty();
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
    return scoreTitleAndDescription(item.title, item.description, query);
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
    if (results[selected].ref != .thread) return;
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

    appendAction(.open_new, "Open in new pane", true);
    appendAction(.replace, "Replace current pane", true);
    appendAction(.open_tui, if (in_tui) "Open as chat" else "Open in TUI", in_tui or can_sync);
    appendAction(.sync, "Sync thread", can_sync);
    appendAction(.handoff, "Handoff to another agent", !pending);
    appendAction(.archive, "Archive thread", !pending);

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

/// Static workspace commands act on the currently selected workspace at
/// activation, like the other workspace entries. `scope_project` is
/// history-filter state that survives `closeCommandPalette`, so reading it
/// here could retarget a stale prior workspace (especially for live/daemon
/// `runStaticCommandById` while the palette is closed).
fn commandTargetProject(state: *runtime.AppState) ?usize {
    const index = state.project_controller.selected_index;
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

fn runNewChat(state: *runtime.AppState) void {
    if (state.project_controller.projects.items.len == 0) return;
    state.createThreadForProject(@min(state.project_controller.selected_index, state.project_controller.projects.items.len - 1));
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

/// Runs `agy acp --login` in the provider dialog's setup terminal; agy owns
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

/// Settings > Usage: every provider's plan limits at once.
fn runShowUsage(state: *runtime.AppState) void {
    state.openSettingsToCategory(.usage);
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

const SEARCH_FIELD_RADIUS_UI: f32 = 7.0;

fn renderSearchField(state: *runtime.AppState) void {
    const focused = state.palette_modal_text_focus == .command_palette;
    const value = state.commandPaletteQuery();
    const border = if (focused) theme.COLOR_GREEN else theme.COLOR_PANEL_MUTED;
    // Recessed field: darker than the (opaque) panel so it reads as an input,
    // matching the sidebar's selected-workspace card treatment.
    queueRoundedRect(state, input_rect, paletteColor(theme.background()), theme.scaledUi(SEARCH_FIELD_RADIUS_UI));
    queueBorder(state, input_rect, paletteColor(border), theme.scaledUi(SEARCH_FIELD_RADIUS_UI), theme.scaledUi(1.0));

    const font_size = theme.scaledUi(14.0);
    const line_height = font_size * 1.25;
    const inset = searchTextInset();
    const text_x = input_rect.x + inset;
    const text_y = input_rect.y + (input_rect.h - line_height) * 0.5;
    const text_w = input_rect.w - inset * 2.0;

    if (focused) {
        state.modal_text_input_rect = input_rect;
        state.modal_text_input_font_size = font_size;
        if (state.modal_text_selection_anchor) |anchor| {
            const cursor = @min(state.command_controller.cursor, value.len);
            const a = @min(anchor, value.len);
            if (a != cursor) {
                const start = @min(a, cursor);
                const end = @max(a, cursor);
                const x0 = text_x + runtime.paletteUiTextPrefixWidth(value, font_size, start);
                const x1 = text_x + runtime.paletteUiTextPrefixWidth(value, font_size, end);
                const clamped_x0 = @max(x0, text_x);
                const clamped_x1 = @min(x1, text_x + text_w);
                if (clamped_x1 > clamped_x0) {
                    queueRect(state, .{ .x = clamped_x0, .y = text_y, .w = clamped_x1 - clamped_x0, .h = line_height }, paletteColor(theme.withAlpha(theme.selection(), 200)));
                }
            }
        }
    }

    const placeholder = if (switcherMode(state)) "Search workspaces" else "Search threads and commands...";
    const shown = if (value.len > 0) value else placeholder;
    const color = if (value.len > 0) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE;
    const caret_w = @max(@round(theme.scaledUi(1.0)), 1.0);
    // The placeholder starts one caret width plus 3px in, so the idle caret
    // never sits on its first letter (same as the shared composer).
    const shown_x = if (value.len > 0) text_x else text_x + caret_w + theme.scaledUi(3.0);
    queueRoleText(state, .{ .x = shown_x, .y = text_y, .w = text_w - (shown_x - text_x), .h = line_height }, shown, paletteColor(color), font_size, input_rect);

    if (focused) {
        const clamped_cursor = @min(state.command_controller.cursor, value.len);
        const cursor_x = text_x + runtime.paletteUiTextPrefixWidth(value, font_size, clamped_cursor);
        queueRect(state, .{ .x = cursor_x, .y = text_y, .w = caret_w, .h = line_height }, paletteColor(theme.COLOR_WHITE));
    }
}

/// Scope/status line between the search field and the results.
fn renderScopeLine(state: *runtime.AppState) void {
    var buf: [128]u8 = undefined;
    const label = blk: {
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
    const fill = rowHighlightFill(selected, hovered) orelse return;
    queueRoundedRect(state, bg_rect, paletteColor(fill), theme.scaledUi(7.0));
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
    const time_w = theme.scaledUi(56.0);
    const open_w = if (!is_open) theme.scaledUi(48.0) else 0.0;
    // Show the owning workspace when results span workspaces (global scope).
    const show_workspace = state.command_controller.scope_project == null;
    const workspace_w = if (show_workspace) workspaceColumnWidth(project.label, rect.w) else 0.0;
    const title_x = rect.x + theme.scaledUi(42.0);
    queueFittedText(state, .{
        .x = title_x,
        .y = text_y,
        .w = rect.w - (title_x - rect.x) - workspace_w - open_w - time_w - theme.scaledUi(16.0),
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
    const radius = theme.scaledUi(10.0);
    queueRoundedRect(state, modal_rect, paletteColor(theme.raise(theme.background(), 0.06)), radius);
    queueBorder(state, modal_rect, paletteColor(theme.COLOR_PANEL_MUTED), radius, theme.scaledUi(1.0));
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
            if (state.sidebar_all_workspaces) queueSwitcherIcon(state, slots.check_x, rect, SWITCHER_CHECK_GLYPH, theme.COLOR_GREEN, row_clip);
            if (hint.len > 0) queueSwitcherHint(state, slots, text_y, line_h, hint, row_clip);
        },
        .workspace => |pi| {
            if (pi >= state.project_controller.projects.items.len) return;
            const project = &state.project_controller.projects.items[pi];
            sidebar.queueWorkspaceChip(state, chip_rect, project, false, row_clip);
            const gear = gear_rects[row_index] orelse rect;
            const current = !state.sidebar_all_workspaces and pi == state.project_controller.selected_index;
            var hint_buf_local: [32]u8 = undefined;
            const hint = workspaceSelectHintFor(state, &hint_buf_local, pi);
            if (current) queueSwitcherIcon(state, slots.check_x, rect, SWITCHER_CHECK_GLYPH, theme.COLOR_GREEN, row_clip);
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
    const font_size = theme.scaledUi(12.0);
    const y = modal_rect.y + modal_rect.h - theme.scaledUi(FOOTER_H_CSS) + theme.scaledUi(6.0);
    queueRect(state, .{
        .x = modal_rect.x + theme.scaledUi(1.0),
        .y = modal_rect.y + modal_rect.h - theme.scaledUi(FOOTER_H_CSS),
        .w = modal_rect.w - theme.scaledUi(2.0),
        .h = theme.scaledUi(1.0),
    }, paletteColor(theme.borderMuted()));
    queueText(state, .{
        .x = modal_rect.x + theme.scaledUi(PAD_CSS),
        .y = y,
        .w = modal_rect.w - theme.scaledUi(PAD_CSS) * 2.0,
        .h = font_size * 1.4,
    }, "Enter new pane    " ++ keybinds.PRIMARY_MODIFIER_LABEL ++ "+Enter replace    Tab actions    Esc close", paletteColor(theme.COLOR_TEXT_MUTED), font_size, modal_rect);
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
