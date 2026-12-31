//! Root native UI composition and modal routing.

const std = @import("std");
const host = @import("host.zig");
const palette = @import("palette");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const colors = @import("colors.zig");
const sidebar = @import("sidebar.zig");
const workspace_identity = @import("workspace_identity.zig");
const workspace_panes = @import("workspace_panes.zig");
const workspace_strip = @import("workspace_strip.zig");
const runtime = @import("runtime.zig");
const keybinds = @import("../app/keybinds.zig");
const debug_window = @import("debug.zig");
const settings_modal = @import("settings_modal.zig");
const runtime_connections = @import("../state/runtime_connections_controller.zig");
const pairing_approvals = @import("../state/pairing_approvals.zig");
const platform_runtime = @import("platform_runtime");
const command_palette = @import("command_palette.zig");
const folder_browser = @import("folder_browser.zig");
const custom_agent_form_ui = @import("custom_agent_form.zig");
const custom_agent_form_state = @import("../state/custom_agent_form.zig");
const onboarding_modal = @import("onboarding_modal.zig");
const terminal_panel = @import("terminal_panel.zig");
const agent_prompt_popover = @import("agent_prompt_popover.zig");
const companion = @import("companion.zig");
const needs_you_view = @import("needs_you_view.zig");
const insights_view = @import("insights_view.zig");
const approval_card = @import("approval_card.zig");
const companion_chat_bits = @import("companion_chat_bits.zig");
const companion_transcript = @import("companion_transcript.zig");
const companion_rules_panel = @import("companion_rules_panel.zig");
const companion_delegations_panel = @import("companion_delegations_panel.zig");
const reaction_picker = @import("reaction_picker.zig");
const chat_panel = @import("chat_panel.zig");
const side_panel = @import("side_panel.zig");
const handoff_sheet = @import("handoff_sheet.zig");
const rewind_sheet = @import("rewind_sheet.zig");
const bug_report_sheet = @import("bug_report_sheet.zig");
const bug_report_controller = @import("../state/bug_report_controller.zig");
const rewind_controller = @import("../state/rewind_controller.zig");
const commit_sheet = @import("commit_sheet.zig");
const git_changes = @import("../state/git_changes_controller.zig");
const companion_controller = @import("../state/companion_controller.zig");
const cookie_import_controller = @import("../state/cookie_import_controller.zig");
const profiler = @import("../runtime/profiler.zig");
const app_config = @import("../app/config.zig");
const provider_cli_version = @import("../providers/cli_version.zig");
const utils = @import("../utils.zig");
const tooltip = @import("tooltip.zig");

const RootLayout = struct {
    sidebar: palette.Rect,
    workspace: palette.Rect,
    target_workspace_width: f32,
};

/// Above composer overlays (150), pane menus (180), and model cascade (1400).
const PALETTE_MODAL_Z: i32 = 2000;
/// Persistent root overlay below true modal ownership and above pane content.
const COMPANION_Z: i32 = 1550;
const NOTICE_TOAST_Z: i32 = PALETTE_MODAL_Z + 100;

var sidebar_anim_width: f32 = -1.0;
var sidebar_anim_x: f32 = 0.0;
var sidebar_anim_last_ms: i64 = 0;
var sidebar_animating: bool = false;

/// Updates settings-modal hover using hits from `refreshPaletteModalHits`.
pub fn updateSettingsModalHover(state: *runtime.AppState, x: f32, y: f32) void {
    settings_modal.updateHover(state, x, y);
}

/// Routes wheel input to the workspace-settings or settings modal body.
pub fn handleSettingsModalWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (handleWorkspaceSettingsWheel(state, width, height, x, y, wheel_y)) return true;
    return settings_modal.handleWheel(state, width, height, x, y, wheel_y);
}

/// Zooms the attachment preview while the pointer is over its canvas.
pub fn handleImageModalWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (state.modal_image_path == null) return false;
    if (!pointInRect(x, y, imageModalCanvasRect(width, height))) return false;
    if (wheel_y > 0.0) {
        state.adjustImageModalZoom(1);
    } else if (wheel_y < 0.0) {
        state.adjustImageModalZoom(-1);
    }
    return true;
}

/// Rebuilds palette modal hit targets from the current window size **before** SDL input is
/// processed. `renderRoot` runs after `processEvents`, so hits must not depend on that order.
pub fn refreshPaletteModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    companion.refreshHits(state, width, height);
    state.palette_modal_hits.clearRetainingCapacity();
    // Inline handoff sheet: hits come from the source pane's last-rendered
    // rect (layout is stable across frames; same staleness as pane hits).
    // The sheet dies with its source: a project switch or closed pane would
    // leave it invisible but still key-capturing, so cancel instead.
    if (state.handoff_controller.sheet_open) {
        if (state.handoff_controller.project_index != state.project_controller.selected_index) {
            state.cancelHandoff();
        } else if (workspace_panes.recordedPaneRect(state.handoff_controller.source_pane_id)) |pane_rect| {
            handoff_sheet.registerHitsForPane(state, pane_rect);
        }
    }
    // Rewind sheet: same pane-local rules as the handoff sheet.
    if (state.rewind_controller.phase != .closed) {
        if (state.rewind_controller.project_index != state.project_controller.selected_index) {
            state.cancelRewind();
        } else if (workspace_panes.recordedPaneRect(state.rewind_controller.pane_id)) |pane_rect| {
            rewind_sheet.registerHits(state, pane_rect);
        }
    }
    onboarding_modal.registerHits(state, width, height, queueModalHit);
    registerImageModalHits(state, width, height);
    registerTranscriptSelectionModalHits(state, width, height);
    registerWorkspaceAddModalHits(state, width, height);
    registerWorkspaceRenameModalHits(state, width, height);
    registerThreadImportModalHits(state, width, height);
    registerCookieImportModalHits(state, width, height);
    commit_sheet.registerHits(state, width, height, queueModalHit);
    bug_report_sheet.registerHits(state, width, height);
    settings_modal.registerHits(state, width, height, queueModalHit);
    registerWorkspaceSettingsModalHits(state, width, height);
    registerRuntimeWizardModalHits(state, width, height);
    command_palette.registerHits(state, width, height, queueModalHit);
    // Above the Add Workspace / settings modals that open it.
    folder_browser.registerHits(state, width, height, queueModalHit);
    // Opened from Settings > Providers; sits above the settings modal.
    custom_agent_form_ui.registerHits(state, width, height, queueModalHit);
    registerRuntimeCredentialModalHits(state, width, height);
    registerRuntimeTrustModalHits(state, width, height);
    registerPairingApprovalHits(state, width, height);
}

/// Updates command-palette row hover using hits from `refreshPaletteModalHits`.
pub fn updateCommandPaletteHover(state: *runtime.AppState, x: f32, y: f32) void {
    command_palette.updateHover(state, x, y);
    folder_browser.updateHover(state, x, y);
}

/// Routes wheel input to the command palette result list when it is open.
pub fn handleCommandPaletteWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (folder_browser.handleWheel(state, x, y, wheel_y)) return true;
    if (bug_report_sheet.handleWheel(state, width, height, x, y, wheel_y)) return true;
    if (rewind_sheet.isOpen(state) and !state.command_controller.open) {
        if (workspace_panes.recordedPaneRect(state.rewind_controller.pane_id)) |pane_rect| {
            if (rewind_sheet.handleWheel(state, pane_rect, x, y, wheel_y)) return true;
        }
    }
    return command_palette.handleWheel(state, width, height, x, y, wheel_y);
}

/// Routes pointer buttons to the visible Companion surface only.
pub fn handleCompanionMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    // The inspector's open More menu covers the companion panel.
    if (down and side_panel.companionMoreMenuOpen(state)) return false;
    if (insightsFirst(state) and insights_view.handleMouseButton(state, x, y, button, down, clicks)) return true;
    // The main-area Needs-you list sits under the Companion surface. The
    // Rules tab's selectable text sits on the panel's body hit, so it goes first.
    return companion_rules_panel.handleMouseButton(state, x, y, button, down, clicks) or companion_delegations_panel.handleMouseButton(state, x, y, button, down, clicks) or companion.handleMouseButton(state, x, y, button, down, clicks) or reaction_picker.handleMouseButton(state, x, y, button, down) or needs_you_view.handleMouseButton(state, x, y, button, down, clicks) or
        companion_transcript.handleMouseButton(state, x, y, button, down, clicks);
}

/// Machines & Usage covers the panes, the side panel, and the companion main
/// view, so it answers before their hits. An open Companion popover is drawn
/// above the page and stays first.
fn insightsFirst(state: *const runtime.AppState) bool {
    const menu = state.companion_controller.menu;
    return insights_view.isOpen(state) and (menu == .none or menu.isSheet());
}

/// Copy / select-all shortcuts for the Companion conversation text.
pub fn handleCompanionTextShortcut(state: *runtime.AppState, event: *const palette.event.KeyEvent, primary: bool) bool {
    return companion_rules_panel.handleKey(state, event) or companion_delegations_panel.handleKey(state, event) or companion.handleTextShortcut(state, event, primary) or reaction_picker.handleKeyDown(state, event) or needs_you_view.handleKeyDown(state, event) or
        companion_transcript.handleKey(state, event) or companion_chat_bits.handleKeyDown(state, event);
}

/// Routes pointer motion to the visible Companion surface only.
pub fn handleCompanionMouseMotion(state: *runtime.AppState, x: f32, y: f32, dragging: bool) bool {
    if (insightsFirst(state) and insights_view.handleMouseMotion(state, x, y, dragging)) {
        // The page ends the motion here; the bars beside it still drop a
        // hover the pointer has left.
        workspace_strip.handlePaletteMouseMotion(state, x, y);
        sidebar.handlePaletteMouseMotion(state, x, y);
        return true;
    }
    return companion_rules_panel.handleMouseMotion(state, x, y) or companion_delegations_panel.handleMouseMotion(state, x, y) or companion.handleMouseMotion(state, x, y, dragging) or needs_you_view.handleMouseMotion(state, x, y, dragging) or
        companion_transcript.handleMouseMotion(state, x, y, dragging);
}

/// Routes wheel input to the sidecar without occluding outside content.
pub fn handleCompanionWheel(state: *runtime.AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (insightsFirst(state) and insights_view.handleWheel(state, x, y, wheel_y)) return true;
    return companion.handleWheel(state, x, y, wheel_y) or needs_you_view.handleWheel(state, x, y, wheel_y) or
        companion_transcript.handleWheel(state, x, y, wheel_y);
}

/// Owns a Companion Escape sequence through its matching key-up.
pub fn handleCompanionEscapeKey(state: *runtime.AppState, down: bool) bool {
    return companion.handleEscapeKey(state, down);
}

pub fn companionOwnsEscapeKey(state: *const runtime.AppState) bool {
    return companion.ownsEscapeKey(state);
}

pub fn companionOwnsPointerRelease(state: *const runtime.AppState, button: u8) bool {
    return companion.ownsPointerRelease(state, button);
}

pub fn resetCompanionInputCaptures(state: *runtime.AppState) void {
    companion.resetInputCaptures(state);
}

pub fn companionHitAt(state: *const runtime.AppState, x: f32, y: f32) ?companion_controller.HitAction {
    return companion.hitAt(state, x, y);
}

/// OS cursor for the Companion surface under (x, y), null when not hit.
pub fn companionSystemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (insightsFirst(state)) if (insights_view.systemCursorAt(state, x, y)) |cursor| return cursor;
    return companion_rules_panel.systemCursorAt(state, x, y) orelse companion_delegations_panel.systemCursorAt(state, x, y) orelse companion.systemCursorAt(state, x, y) orelse reaction_picker.systemCursorAt(x, y) orelse needs_you_view.systemCursorAt(x, y) orelse companion_transcript.systemCursorAt(state, x, y);
}

/// Updates import-modal thread list hover using hits from `refreshPaletteModalHits`.
pub fn updateThreadImportModalHover(state: *runtime.AppState, x: f32, y: f32) void {
    if (state.thread_import_provider == null) {
        if (state.thread_import_hover_index != null) {
            state.thread_import_hover_index = null;
            state.markDirty();
        }
        return;
    }

    var new_hover: ?usize = null;
    var i = state.palette_modal_hits.items.len;
    while (i > 0) {
        i -= 1;
        const hit = state.palette_modal_hits.items[i];
        if (hit.action != .thread_import_select) continue;
        if (!rectContainsModalPoint(hit.rect, x, y)) continue;
        new_hover = hit.index;
        break;
    }
    if (new_hover) |hi| {
        if (hi >= state.thread_import_threads.items.len) new_hover = null;
    }

    if (state.thread_import_hover_index == new_hover) return;
    state.thread_import_hover_index = new_hover;
    state.markDirty();
}

fn rectContainsModalPoint(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

/// Lays out the root window and routes to the main UI regions.
pub fn renderRoot(state: *runtime.AppState, width: f32, height: f32) void {
    state.resetUiDebugFrame();
    needs_you_view.beginFrame();
    approval_card.beginFrame();
    // Keep companion window dimensions current before panes lay out composers
    // so the composer's outside footer strip clears any floating corner dock.
    state.companion_controller.frame_width = width;
    state.companion_controller.frame_height = height;
    state.reconcileCompanionMainViewIdentity();
    // Re-armed by the sidebar pass when it draws a pulsing pip; the main loop
    // reads the previous frame's value to pace its animation tick.
    state.sidebar_pulse_animating = false;
    const root_layout = computeRootLayout(state, width, height);
    queueRootBackground(state, width, height);
    // When the top tab strip is active, it spans the full window width at y=0
    // so sidebar-open and sidebar-closed states show the exact same top strip
    // without shifting tabs or controls; the sidebar and panes sit beneath it.
    const content_rect: palette.Rect = if (workspace_strip.isVisible(state)) blk: {
        const strip_h = @min(workspace_strip.height(), height);
        const sidebar_right: f32 = if (state.isSidebarHidden()) 0.0 else root_layout.sidebar.x + root_layout.sidebar.w;
        workspace_strip.renderBesideSidebar(state, .{ .x = 0.0, .y = 0.0, .w = width, .h = strip_h }, sidebar_right);
        break :blk root_layout.workspace;
    } else blk: {
        const split = workspace_strip.splitWorkspaceRect(state, root_layout.workspace);
        break :blk split.content;
    };
    if (state.isSidebarHidden()) {
        workspace_panes.renderAtWithTranscriptLayoutWidth(state, content_rect, root_layout.target_workspace_width);
        sidebar.renderPalette(state, root_layout.sidebar);
    } else {
        sidebar.renderPalette(state, root_layout.sidebar);
        workspace_panes.renderAtWithTranscriptLayoutWidth(state, content_rect, root_layout.target_workspace_width);
    }
    // Queue this root overlay only after scrolling panes have clipped their
    // local command range; the batch is z-sorted, so pre-queued high-z menu
    // commands otherwise move into that range and inherit the workspace clip.
    sidebar.renderContextMenuOverlay(state);
    workspace_panes.renderPaneDragPreview(state);
    sidebar.renderFloatingDragPreview(state);
    needs_you_button = workspace_strip.renderNeedsYouOverlay(state, toastArea(state, content_rect), chat_panel.paneHeaderHeight(content_rect));
    // Needs-you list (sidebar "Needs you"): over the panes, under the Companion.
    needs_you_view.render(state, content_rect);
    // Machines & Usage: same layer, never both.
    insights_view.render(state, content_rect);
    // R8 reaction picker: over the panes.
    reaction_picker.render(state);
    const companion_z = state.palette_overlay_batch.setZIndex(COMPANION_Z);
    // The expanded Companion covers the workspace area but not the sidebar.
    state.companion_controller.workspace_left = root_layout.workspace.x;
    // The floating panel starts below the pane header row so the header's
    // actions (Commit, folder, split, more) stay visible and clickable.
    companion.pane_header_bottom = content_rect.y + chat_panel.paneHeaderHeight(content_rect);
    // ...and docks inside the pane area left of an open right side panel,
    // never over its rows (panes give up `companion.paneReserve`).
    companion.pane_area = side_panel.split(state, content_rect).content;
    companion.render(state, width, height);
    state.palette_overlay_batch.restoreZIndex(companion_z);
    // The which-key panel must sit above pane-local layers (composer, pane
    // chrome) that queue at higher z than the workspace body.
    const which_key_z = state.palette_overlay_batch.setZIndex(PALETTE_MODAL_Z);
    // Ask-agent popover floats over panes and the side panel, under modals.
    agent_prompt_popover.render(state, width, height);
    renderPrefixStatusBar(state, content_rect);
    renderPrefixWhichKey(state, content_rect);
    state.palette_overlay_batch.restoreZIndex(which_key_z);
    const modal_z = state.palette_overlay_batch.setZIndex(PALETTE_MODAL_Z);
    defer state.palette_overlay_batch.restoreZIndex(modal_z);
    renderImageModal(state, width, height);
    renderTranscriptSelectionModal(state, width, height);
    renderWorkspaceAddModal(state, width, height);
    renderWorkspaceRenameModal(state, width, height);
    renderThreadImportModal(state, width, height);
    renderCookieImportModal(state, width, height);
    commit_sheet.render(state, width, height);
    renderBugReportSheet(state, width, height);
    onboarding_modal.render(state, width, height);
    settings_modal.render(state, width, height);
    renderWorkspaceSettingsModal(state, width, height);
    renderRuntimeWizardModal(state, width, height);
    command_palette.render(state, width, height);
    folder_browser.render(state, width, height);
    custom_agent_form_ui.render(state, width, height);
    renderRuntimeCredentialModal(state, width, height);
    renderRuntimeTrustModal(state, width, height);
    renderPairingApprovalModal(state, width, height);
    debug_window.render(state, width, height);
    renderToasts(state, toastArea(state, content_rect), width, height);
}

/// Toasts sit just above pane content and composer overlays but below every
/// popover, menu, picker, tooltip, the Companion and modals, so an open menu
/// is never covered by a toast.
const TOAST_Z: i32 = 132;

/// Top-right stack for the git and provider-update cards: just under the
/// focused pane's header row (clear of its Commit / folder / split / more
/// buttons), left of an open right panel and the Companion, stacking down.
/// `bottom` is the lowest edge a card may reach (above the composer).
const ToastStack = struct {
    right: f32,
    /// Top of the next card; moves down as cards are placed.
    top: f32,
    bottom: f32,
    max_w: f32,

    /// Claims a `w` by `h` slot at the stack's top-right and moves the
    /// anchor below it.
    fn place(self: *ToastStack, w: f32, h: f32) palette.Rect {
        const rect: palette.Rect = .{ .x = self.right - w, .y = self.top, .w = w, .h = h };
        self.top = rect.y + h + theme.scaledUi(TOAST_STACK_GAP_UI);
        return rect;
    }

    fn fits(self: *const ToastStack, h: f32) bool {
        return self.top + h <= self.bottom;
    }
};
const TOAST_STACK_GAP_UI: f32 = 8.0;
/// Gap between the pane header row and the first card.
const TOAST_HEADER_GAP_UI: f32 = 8.0;
/// Space between the toast stack and the composer card below it.
const TOAST_COMPOSER_GAP_UI: f32 = 12.0;

/// Right edge and first top of the stack for the focused `pane` inside the
/// toast `area` (the pane area left of the right panel and the docked
/// Companion): the pane's top-right corner under its header row.
fn toastStackAnchor(pane: palette.Rect, area: palette.Rect, header_h: f32) struct { right: f32, top: f32 } {
    const margin = theme.scaledUi(NOTICE_TOAST_MARGIN_UI);
    const pane_right = @min(pane.x + pane.w, area.x + area.w);
    return .{ .right = pane_right - margin, .top = pane.y + header_h + theme.scaledUi(TOAST_HEADER_GAP_UI) };
}

/// Height of the band the floating top-right git / provider-update cards
/// occupy over `pane_rect` (the pane's full rect, header included): from the
/// top of the pane's body (under its header row) to 8px below the last card;
/// zero when none is shown. Header tooltips steer clear of it. Uses the cards drawn last frame (toasts are drawn after
/// the panes), so it trails a newly shown card by one frame.
pub fn topCardReserve(state: *runtime.AppState, pane_rect: palette.Rect) f32 {
    if (state.gitToastView() == null and state.providerUpdateToastView() == null and question_cue.card == null) return 0.0;
    return cardStackReserve(&.{ git_toast_card, question_cue.card, provider_update_toast_card }, pane_rect, chat_panel.paneHeaderHeight(pane_rect));
}

fn cardStackReserve(cards: []const ?palette.Rect, pane_rect: palette.Rect, header_h: f32) f32 {
    var stack_bottom: ?f32 = null;
    for (cards) |maybe_card| {
        const card = maybe_card orelse continue;
        // Only cards drawn over this pane.
        if (card.x >= pane_rect.x + pane_rect.w or card.x + card.w <= pane_rect.x) continue;
        if (card.y < pane_rect.y or card.y >= pane_rect.y + pane_rect.h) continue;
        stack_bottom = @max(stack_bottom orelse card.y + card.h, card.y + card.h);
    }
    const bottom = stack_bottom orelse return 0.0;
    return @max(bottom + theme.scaledUi(TOAST_STACK_GAP_UI) - (pane_rect.y + header_h), 0.0);
}

test "top card reserve covers the card stack over its own pane only" {
    theme.applyTheme(1.0);
    const pane: palette.Rect = .{ .x = 380.0, .y = 0.0, .w = 1200.0, .h = 900.0 };
    const other: palette.Rect = .{ .x = 1580.0, .y = 0.0, .w = 400.0, .h = 900.0 };
    const git: palette.Rect = .{ .x = 1200.0, .y = 68.0, .w = 360.0, .h = 70.0 };
    const update: palette.Rect = .{ .x = 1220.0, .y = 146.0, .w = 340.0, .h = 90.0 };
    // Header 60px: body starts at 60, stack ends at 236, plus the 8px gap.
    try std.testing.expectApproxEqAbs(@as(f32, 236.0 + 8.0 - 60.0), cardStackReserve(&.{ git, update }, pane, 60.0), 0.01);
    try std.testing.expectEqual(@as(f32, 0.0), cardStackReserve(&.{ git, update }, other, 60.0));
    try std.testing.expectEqual(@as(f32, 0.0), cardStackReserve(&.{ null, null }, pane, 60.0));
}

fn toastStack(state: *runtime.AppState, area: palette.Rect, width: f32, height: f32) ToastStack {
    const margin = theme.scaledUi(NOTICE_TOAST_MARGIN_UI);
    const reserve = if (state.prefix_armed or state.prefix_navigate) prefixBarHeight() else 0.0;
    var pane = focusedPane(state, area).pane;
    // The focused pane rect may extend under the side panel's split edge;
    // the area already stops left of it.
    if (pane.w <= 0.0 or pane.x >= area.x + area.w) pane = area;
    const anchor = toastStackAnchor(pane, area, chat_panel.paneHeaderHeight(pane));
    var right = anchor.right;
    const top = anchor.top;
    var bottom = @min(pane.y + pane.h, area.y + area.h) - reserve - margin;
    const composer = &state.composer_controller;
    if (composer.toolbar_overlay_valid and composer.input_bounds_valid and
        composer.input_max[0] > pane.x and composer.input_min[0] < pane.x + pane.w)
    {
        bottom = @min(bottom, composer.input_min[1] - theme.scaledUi(TOAST_COMPOSER_GAP_UI));
    }
    if (companion.occupiedRect(state, width, height)) |occupied| {
        // A floating Companion panel sharing the stack's band pushes it left.
        if (occupied.y < bottom and occupied.y + occupied.h > top and occupied.x < right) {
            right = @min(right, occupied.x - margin);
        }
    }
    return .{ .right = right, .top = top, .bottom = bottom, .max_w = @max(right - pane.x - margin, 0.0) };
}

fn renderToasts(state: *runtime.AppState, area: palette.Rect, width: f32, height: f32) void {
    var stack = toastStack(state, area, width, height);
    // Notices and git results report actions taken inside modals (Settings,
    // provider setup, folder browser): while a modal is open they draw above
    // it and its backdrop; otherwise they stay under menus and popovers.
    // Machines & Usage reports through them too ("Copied selection.").
    const notice_z = state.palette_overlay_batch.setZIndex(if (hasPaletteModal(state)) NOTICE_TOAST_Z else if (insights_view.isOpen(state)) insights_view.NOTICE_Z else TOAST_Z);
    // The floating Needs-you button keeps the corner; cards go below it.
    if (needs_you_button) |button| {
        const below = button.y + button.h + theme.scaledUi(TOAST_STACK_GAP_UI);
        if (stack.right > button.x and stack.top < below) stack.top = below;
    }
    renderNoticeToast(state, &stack, area);
    state.palette_overlay_batch.restoreZIndex(notice_z);
    const cue_z = state.palette_overlay_batch.setZIndex(TOAST_Z);
    renderQuestionCue(state, &stack);
    state.palette_overlay_batch.restoreZIndex(cue_z);
    // The provider update card never outranks a dialog or palette.
    const provider_z = state.palette_overlay_batch.setZIndex(TOAST_Z);
    renderProviderUpdateToast(state, &stack);
    state.palette_overlay_batch.restoreZIndex(provider_z);
    header_update_slot = null;
}

// Notice toast (item 11): `setSidebarNotice` text ("Copied selection.",
// "Chat pane closed.", ...) as a small pill centred above the composer
// stack (see `noticeAnchor`); the git and provider cards stack top-right.
// Timing and
// frame pacing live in AppState (`noticeToast*`); this only draws.
// Compact (about 26px tall) so it fits the gap above the composer stack.
const NOTICE_TOAST_FONT_UI: f32 = 12.5;
const NOTICE_TOAST_PAD_X_UI: f32 = 12.0;
const NOTICE_TOAST_PAD_Y_UI: f32 = 5.0;
const NOTICE_TOAST_MARGIN_UI: f32 = 18.0;
const NOTICE_TOAST_RISE_UI: f32 = 10.0;
const NOTICE_TOAST_MAX_W_UI: f32 = 560.0;
const NOTICE_TOAST_MAX_LINES: f32 = 4.0;

/// Toasts sit over the pane area left of an open right side panel, so they
/// never cover the panel's header or its first rows.
fn toastArea(state: *runtime.AppState, workspace: palette.Rect) palette.Rect {
    var panes = side_panel.split(state, workspace).content;
    // ...and left of the docked Companion column.
    panes.w = @max(panes.w - companion.paneReserve(state, panes), 0.0);
    return panes;
}

/// Neutral toast edge (accent is reserved for focus and primary actions).
fn toastBorder() [4]f32 {
    return theme.COLOR_PANEL_MUTED;
}

/// One bordered toast shell with a whole-pixel stroke (crisp chrome: a single
/// `panel` command rather than a border fill under an inset fill).
fn queueToastShell(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, border: palette.Color, radius: f32) void {
    state.palette_overlay_batch.panel(state.allocator, rect, fill, border, radius, @max(@round(theme.scaledUi(1.0)), 1.0)) catch |err| {
        runtime.log.warn("failed to queue toast shell: {s}", .{@errorName(err)});
    };
}

/// Ghost close button: a 28px hit square that shows a hover wash over the
/// whole target, with a muted glyph that brightens on hover.
fn queueToastCloseButton(state: *runtime.AppState, close: palette.Rect, alpha: f32, clip: palette.Rect) void {
    const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, close);
    if (hovered) {
        // An opaque, clearly lighter square over the card fill (panel_muted
        // nearly matched panel_alt on some palettes and the hover vanished).
        var hover_bg = paletteColor(theme.mix(theme.COLOR_PANEL_ALT, theme.COLOR_WHITE, 0.14));
        hover_bg.a *= alpha;
        queuePaletteRoundedRect(state, close, hover_bg, theme.scaledUi(6.0));
    }
    var close_color = paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED);
    close_color.a *= alpha;
    const glyph = theme.scaledUi(14.0);
    queuePaletteRoleText(state, .{ .x = close.x + (close.w - glyph) * 0.5, .y = close.y + (close.h - glyph) * 0.5, .w = glyph, .h = glyph }, NF_COD_CLOSE, close_color, glyph, .icon, clip, false);
}

/// Where a short notice pill sits: centred on `center_x`, its bottom at
/// `bottom`, never wider than `max_w`.
const NoticeAnchor = struct {
    center_x: f32,
    bottom: f32,
    max_w: f32,
    /// Anchored on the focused chat's visible transcript.
    chat: bool = false,
    /// Right-align the pill to this x instead of centring on `center_x`.
    right_edge: ?f32 = null,
    /// Place the pill's top here instead of its bottom at `bottom`.
    top: ?f32 = null,
};

/// Centres the pill on the anchor's column and keeps it inside `area`.
fn noticePillRect(anchor: NoticeAnchor, area: palette.Rect, pill_w: f32, pill_h: f32) palette.Rect {
    const wanted_x = if (anchor.right_edge) |right| right - pill_w else anchor.center_x - pill_w * 0.5;
    const x = std.math.clamp(wanted_x, area.x, @max(area.x + area.w - pill_w, area.x));
    const y = if (anchor.top) |top| top else anchor.bottom - pill_h;
    return .{ .x = x, .y = y, .w = pill_w, .h = pill_h };
}

/// Anchor for a chat pane: centred on its content column, just above the
/// transcript viewport's bottom edge, which sits above the composer row and
/// everything stacked on it (waiting banner, background commands, follow-up
/// and approval cards), so the pill never covers those.
fn chatNoticeAnchor(column: palette.Rect, transcript_clip: palette.Rect) NoticeAnchor {
    return .{
        .center_x = column.x + column.w * 0.5,
        .bottom = transcript_clip.y + transcript_clip.h - theme.scaledUi(NOTICE_TOAST_GAP_UI),
        .max_w = column.w,
        .chat = true,
    };
}

/// The focused pane's notice anchor: its chat content column, else the
/// bottom centre of the focused pane (terminal, browser, file), else the
/// bottom centre of the pane area.
/// The focused pane's rect and, when it is a chat whose transcript geometry
/// was laid out inside it this frame, that transcript's content column and
/// viewport (`clip`, which ends where the composer stack begins).
const FocusedPane = struct { pane: palette.Rect, chat: ?struct { column: palette.Rect, clip: palette.Rect } = null };

fn focusedPane(state: *runtime.AppState, area: palette.Rect) FocusedPane {
    var result: FocusedPane = .{ .pane = area };
    if (state.project_controller.projects.items.len == 0) return result;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    const focused = layout.focusedPane() orelse return result;
    if (workspace_panes.recordedPaneRect(focused.id)) |rect| result.pane = rect;
    if (focused.ref != .chat) return result;
    const transcript = &state.transcript_controller;
    const column = transcript.palette_column;
    const clip = transcript.palette_clip;
    const pane = result.pane;
    if (column.w > 0.0 and clip.h > 0.0 and clip.x >= pane.x - 1.0 and clip.x + clip.w <= pane.x + pane.w + 1.0) {
        result.chat = .{ .column = column, .clip = clip };
    }
    return result;
}

fn noticeAnchor(state: *runtime.AppState, area: palette.Rect) NoticeAnchor {
    const margin = theme.scaledUi(NOTICE_TOAST_MARGIN_UI);
    const reserve = if (state.prefix_armed or state.prefix_navigate) prefixBarHeight() else 0.0;
    const focused = focusedPane(state, area);
    if (focused.chat) |chat| {
        // Following the tail, the transcript's bottom spacing is the free
        // gap above the composer stack. Scrolled up there is no gap, so the
        // pill tucks into the composer card's top padding band instead.
        if (state.transcript_controller.auto_follow_suspended) {
            if (composerBandAnchor(state, focused.pane)) |anchor| return anchor;
        }
        return chatNoticeAnchor(chat.column, chat.clip);
    }
    const pane = focused.pane;
    return .{ .center_x = pane.x + pane.w * 0.5, .bottom = pane.y + pane.h - reserve - margin, .max_w = pane.w - margin * 2.0 };
}

/// Inside the focused composer's top padding band, right-aligned so it stays
/// clear of the placeholder / first words; null without a live composer.
fn composerBandAnchor(state: *runtime.AppState, pane: palette.Rect) ?NoticeAnchor {
    const composer = &state.composer_controller;
    if (!composer.toolbar_overlay_valid or !composer.input_bounds_valid) return null;
    const left = composer.input_min[0];
    const right = composer.input_max[0];
    if (right <= pane.x or left >= pane.x + pane.w or right - left < theme.scaledUi(200.0)) return null;
    const inset = theme.scaledUi(6.0);
    return .{
        .center_x = right - inset,
        .bottom = 0.0,
        .max_w = (right - left) * 0.5,
        .chat = true,
        .right_edge = right - inset * 2.0,
        .top = composer.input_min[1] + inset,
    };
}

/// Pill colours with the text held at 4.5:1 or better against the opaque
/// fill (theme panel roles can sit close to the text colour on some
/// Omarchy palettes, which left notices faint).
fn noticeColors() struct { fill: [4]f32, text: [4]f32 } {
    const fill = theme.raise(theme.background(), 0.08);
    const text = if (theme.contrastRatio(theme.COLOR_WHITE, fill) >= 4.5) theme.COLOR_WHITE else theme.foregroundOn(fill);
    return .{ .fill = fill, .text = text };
}

/// Space between the pill and the composer stack below it: the pill sits in
/// the transcript's bottom spacing, never over the last card's border.
const NOTICE_TOAST_GAP_UI: f32 = 4.0;

/// The send path's "Waiting for <provider> reply..." notice repeats what the
/// focused chat already shows as its pending "Working · Waiting for streamed
/// output..." card, so it is dropped while that card is on screen.
fn noticeDuplicatesPendingCard(state: *runtime.AppState, text: []const u8, anchor: NoticeAnchor) bool {
    if (!anchor.chat) return false;
    if (!std.mem.startsWith(u8, text, "Waiting for ") or !std.mem.endsWith(u8, text, " reply...")) return false;
    if (state.project_controller.projects.items.len == 0) return false;
    const send_state = state.currentThread().send_state;
    send_state.mutex.lock();
    defer send_state.mutex.unlock();
    return send_state.status == .pending;
}

test "only the provider wait notice can duplicate the pending card" {
    const chat_anchor: NoticeAnchor = .{ .center_x = 0.0, .bottom = 0.0, .max_w = 100.0, .chat = true };
    // Other notices and non-chat anchors never qualify (no state access).
    var state: runtime.AppState = undefined;
    try std.testing.expect(!noticeDuplicatesPendingCard(&state, "Terminal pane created.", chat_anchor));
    try std.testing.expect(!noticeDuplicatesPendingCard(&state, "Waiting for Claude reply...", .{ .center_x = 0.0, .bottom = 0.0, .max_w = 100.0 }));
}

fn avoidGitToastCard(slot: palette.Rect, card: palette.Rect, gap: f32) palette.Rect {
    const overlaps_x = slot.x < card.x + card.w and slot.x + slot.w > card.x;
    const overlaps_y = slot.y < card.y + card.h and slot.y + slot.h > card.y;
    if (!overlaps_x or !overlaps_y) return slot;
    var adjusted = slot;
    adjusted.y = card.y + card.h + gap;
    return adjusted;
}

fn renderNoticeToast(state: *runtime.AppState, stack: *ToastStack, area: palette.Rect) void {
    // Git actions (Commit, Commit & push, Push, Pull & push) draw their own
    // card in the bottom-right stack.
    renderGitToast(state, stack);
    const toast = state.noticeToast() orelse return;
    const anchor = noticeAnchor(state, area);
    if (anchor.max_w <= theme.scaledUi(80.0)) return;
    if (noticeDuplicatesPendingCard(state, toast.text, anchor)) return;
    const font_size = theme.scaledUi(NOTICE_TOAST_FONT_UI);
    const text_h = font_size * 1.25;
    const pad_x = theme.scaledUi(NOTICE_TOAST_PAD_X_UI);
    const pad_y = theme.scaledUi(NOTICE_TOAST_PAD_Y_UI);
    const max_w = @min(anchor.max_w, theme.scaledUi(NOTICE_TOAST_MAX_W_UI));
    const avail_w = max_w - pad_x * 2.0;
    // Measure with the `.ui` role and draw with the same role below; the
    // untyped overlay text path falls back to the prose face, which is wider
    // than the UI face and clipped the tail of longer notices.
    const measured_w = runtime.paletteUiTextPrefixWidth(toast.text, font_size, toast.text.len) + font_size * 0.35;
    // Long notices wrap onto extra lines (word wrap in the text engine) and
    // the pill grows with them rather than clipping. Line count is estimated
    // from the flat width with one line of headroom for ragged breaks.
    const wrap = measured_w > avail_w;
    const lines: f32 = if (wrap) @min(@ceil(measured_w / avail_w) + 1.0, NOTICE_TOAST_MAX_LINES) else 1.0;
    const text_w = if (wrap) avail_w else measured_w;
    const pill_w = text_w + pad_x * 2.0;
    const pill_h = text_h * lines + pad_y * 2.0;
    var slot = noticePillRect(anchor, area, pill_w, pill_h);
    // Stay clear of a top-right git card only if the pill actually overlaps it.
    if (git_toast_card) |card| {
        slot = avoidGitToastCard(slot, card, theme.scaledUi(TOAST_STACK_GAP_UI));
    }
    const rise_offset = (1.0 - toast.rise) * theme.scaledUi(NOTICE_TOAST_RISE_UI);
    const pill: palette.Rect = .{ .x = slot.x, .y = slot.y + rise_offset, .w = pill_w, .h = pill_h };
    // Only the short slide-in / fade-out (`noticeToastPhase`) lowers alpha;
    // held notices draw at full opacity.
    const alpha = std.math.clamp(toast.alpha, 0.0, 1.0);
    if (alpha <= 0.0) return;
    const notice_colors = noticeColors();
    var bg = paletteColor(notice_colors.fill);
    bg.a *= alpha;
    var border = paletteColor(if (toast.persistent) theme.COLOR_YELLOW else toastBorder());
    border.a *= alpha;
    var fg = paletteColor(notice_colors.text);
    fg.a *= alpha;
    // A multi-line card keeps a single-line pill's corner radius instead of
    // turning into a stadium.
    const radius = (text_h + pad_y * 2.0) * 0.5;
    queueToastShell(state, pill, bg, border, radius);
    const text_rect: palette.Rect = .{ .x = pill.x + pad_x, .y = pill.y + pad_y, .w = text_w, .h = text_h * lines };
    queuePaletteRoleText(state, text_rect, toast.text, fg, font_size, .ui, pill, wrap);
}

// Git outcome card: the first slot of the top-right toast stack. A spinner while a
// git action runs, then a green check (auto-dismisses), amber warning or red
// error (stay until dismissed). Title, muted detail, × and, for a rejected
// push, a Pull & push button (or, for a push to a GitHub feature branch, a
// Create PR button; for a watched PR whose checks settled, Send to chat or
// View PR). State and timing live in
// git_changes_controller (`gitToastView`); this draws and records hit rects.
const GIT_TOAST_TITLE_FONT_UI: f32 = 13.5;
const GIT_TOAST_DETAIL_FONT_UI: f32 = 12.0;
const GIT_TOAST_ICON_UI: f32 = 16.0;
const GIT_TOAST_PAD_UI: f32 = 12.0;
const GIT_TOAST_GAP_UI: f32 = 10.0;
const GIT_TOAST_MAX_W_UI: f32 = 480.0;
const GIT_TOAST_MIN_W_UI: f32 = 260.0;
const GIT_TOAST_RADIUS_UI: f32 = 10.0;
/// Ghost close button hit square (at least 24px; hover wash covers it).
const GIT_TOAST_CLOSE_UI: f32 = 28.0;
const GIT_TOAST_BUTTON_H_UI: f32 = 26.0;
const GIT_TOAST_DETAIL_MAX_LINES: f32 = 3.0;
const GIT_TOAST_SPINNER_DOTS: usize = 8;
const NF_COD_CHECK = "\u{EAB2}";
const NF_COD_WARNING = "\u{EA6C}";
const NF_COD_ERROR = "\u{EA87}";
const NF_COD_CLOSE = "\u{EA76}";
const NF_COD_BELL = "\u{EAA2}";

/// Gap between a toast's close hit square and the card's top/right edges.
fn toastCloseInset() f32 {
    return theme.scaledUi(6.0);
}

/// Last drawn card geometry, for pointer routing (`handleGitToastMouseButton`).
var git_toast_card: ?palette.Rect = null;
var git_toast_close: ?palette.Rect = null;
var git_toast_action: ?palette.Rect = null;
var git_toast_dismissible: bool = false;
/// What the card's action button runs.
const GitToastAction = enum { pull_push, pull_request, pr_checks };
var git_toast_action_kind: GitToastAction = .pull_push;

/// Draws the git card into the bottom slot of the toast stack.
fn renderGitToast(state: *runtime.AppState, stack: *ToastStack) void {
    git_toast_card = null;
    git_toast_close = null;
    git_toast_action = null;
    const view = state.gitToastView() orelse return;
    if (stack.max_w <= theme.scaledUi(120.0) or stack.bottom <= stack.top) return;
    const alpha = std.math.clamp(view.alpha, 0.0, 1.0);
    if (alpha <= 0.0) return;
    const pad = theme.scaledUi(GIT_TOAST_PAD_UI);
    const gap = theme.scaledUi(GIT_TOAST_GAP_UI);
    const icon_size = theme.scaledUi(GIT_TOAST_ICON_UI);
    const title_font = theme.scaledUi(GIT_TOAST_TITLE_FONT_UI);
    const detail_font = theme.scaledUi(GIT_TOAST_DETAIL_FONT_UI);
    const title_h = title_font * 1.25;
    const detail_line_h = detail_font * 1.25;
    const close_size = if (view.dismissible) theme.scaledUi(GIT_TOAST_CLOSE_UI) else 0.0;
    const has_action = view.pull_push or view.pull_request or view.pr_checks != null;
    const button_label: []const u8 = if (view.pull_push) "Pull & push" else if (view.pr_checks) |label| label else "Create PR";
    const button_font = theme.scaledUi(12.5);
    const button_w = if (has_action)
        runtime.paletteUiTextPrefixWidth(button_label, button_font, button_label.len) + theme.scaledUi(22.0)
    else
        0.0;

    // Width: fit the title/detail, clamped to the workspace and a max.
    const max_w = @min(stack.max_w, theme.scaledUi(GIT_TOAST_MAX_W_UI));
    const chrome_w = pad * 2.0 + icon_size + gap + (if (has_action) button_w + gap else 0.0) + (if (view.dismissible) close_size + gap * 0.5 else 0.0);
    const title_w = runtime.paletteUiTextPrefixWidth(view.title, title_font, view.title.len) + title_font * 0.35;
    const detail_w = if (view.detail.len > 0) runtime.paletteUiTextPrefixWidth(view.detail, detail_font, view.detail.len) + detail_font * 0.35 else 0.0;
    const card_w = std.math.clamp(chrome_w + @max(title_w, detail_w), @min(theme.scaledUi(GIT_TOAST_MIN_W_UI), max_w), max_w);
    const text_w = @max(card_w - chrome_w, theme.scaledUi(40.0));
    // Long details (git errors) wrap onto a few lines; one line of headroom
    // for ragged breaks, as the notice pill does.
    const detail_wrap = detail_w > text_w;
    const detail_lines: f32 = if (view.detail.len == 0) 0.0 else if (detail_wrap) @min(@ceil(detail_w / text_w) + 1.0, GIT_TOAST_DETAIL_MAX_LINES) else 1.0;
    const text_block_h = title_h + (if (detail_lines > 0.0) theme.scaledUi(2.0) + detail_line_h * detail_lines else 0.0);
    const card_h = @max(text_block_h, @max(icon_size, if (has_action) theme.scaledUi(GIT_TOAST_BUTTON_H_UI) else 0.0)) + pad * 2.0;

    if (!stack.fits(card_h)) return;
    const slot = stack.place(card_w, card_h);
    // Drops in from just above its slot (the stack hangs from the header).
    const card: palette.Rect = snapRect(.{
        .x = slot.x,
        .y = slot.y - (1.0 - view.rise) * theme.scaledUi(NOTICE_TOAST_RISE_UI),
        .w = card_w,
        .h = card_h,
    });

    const tone_color: [4]f32 = switch (view.tone) {
        .running => theme.COLOR_TEXT_MUTED,
        .success => theme.success(),
        .warning => theme.warning(),
        .failure => theme.danger(),
    };
    var bg = paletteColor(theme.COLOR_PANEL_ALT);
    bg.a *= alpha;
    var border = paletteColor(if (view.tone == .running or view.tone == .success) toastBorder() else tone_color);
    border.a *= alpha;
    var accent = paletteColor(tone_color);
    accent.a *= alpha;
    var title_color = paletteColor(theme.COLOR_WHITE);
    title_color.a *= alpha;
    var detail_color = paletteColor(theme.COLOR_TEXT_MUTED);
    detail_color.a *= alpha;

    queueToastShell(state, card, bg, border, theme.scaledUi(GIT_TOAST_RADIUS_UI));

    // State icon, vertically centred on the title line.
    const icon_rect: palette.Rect = .{ .x = card.x + pad, .y = card.y + pad + (title_h - icon_size) * 0.5, .w = icon_size, .h = icon_size };
    switch (view.tone) {
        .running => drawGitToastSpinner(state, icon_rect, tone_color, alpha),
        .success => queuePaletteRoleText(state, icon_rect, NF_COD_CHECK, accent, icon_size, .icon, card, false),
        .warning => queuePaletteRoleText(state, icon_rect, NF_COD_WARNING, accent, icon_size, .icon, card, false),
        .failure => queuePaletteRoleText(state, icon_rect, NF_COD_ERROR, accent, icon_size, .icon, card, false),
    }

    const text_x = icon_rect.x + icon_size + gap;
    const text_y = card.y + (card.h - text_block_h) * 0.5;
    const text_clip: palette.Rect = .{ .x = text_x, .y = card.y, .w = text_w, .h = card.h };
    queuePaletteRoleText(state, .{ .x = text_x, .y = text_y, .w = text_w, .h = title_h }, view.title, title_color, title_font, .ui, text_clip, false);
    if (detail_lines > 0.0) {
        queuePaletteRoleText(state, .{
            .x = text_x,
            .y = text_y + title_h + theme.scaledUi(2.0),
            .w = text_w,
            .h = detail_line_h * detail_lines,
        }, view.detail, detail_color, detail_font, .ui, text_clip, detail_wrap);
    }

    var right = card.x + card.w - pad;
    if (view.dismissible) {
        // The larger hit square tucks into the right padding so the glyph
        // stays where the old 20px button drew it.
        const close: palette.Rect = snapRect(.{ .x = card.x + card.w - toastCloseInset() - close_size, .y = card.y + @max(pad + (title_h - close_size) * 0.5, toastCloseInset()), .w = close_size, .h = close_size });
        queueToastCloseButton(state, close, alpha, card);
        git_toast_close = close;
        right = close.x - gap * 0.5;
    }
    if (has_action) {
        const button_h = theme.scaledUi(GIT_TOAST_BUTTON_H_UI);
        const button: palette.Rect = snapRect(.{ .x = right - button_w, .y = card.y + (card.h - button_h) * 0.5, .w = button_w, .h = button_h });
        const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, button);
        const base_color = if (view.pull_push) theme.warning() else theme.accent();
        const fill_color = if (hovered) theme.raise(base_color, 0.06) else base_color;
        var fill = paletteColor(fill_color);
        fill.a *= alpha;
        queuePaletteRoundedRect(state, button, fill, theme.scaledUi(6.0));
        var label_color = paletteColor(theme.foregroundOn(fill_color));
        label_color.a *= alpha;
        const label_w = runtime.paletteUiTextPrefixWidth(button_label, button_font, button_label.len) + button_font * 0.35;
        queuePaletteRoleText(state, .{
            .x = button.x + (button.w - label_w) * 0.5,
            .y = button.y + (button.h - button_font * 1.25) * 0.5,
            .w = label_w,
            .h = button_font * 1.25,
        }, button_label, label_color, button_font, .ui, button, false);
        git_toast_action = button;
    }
    git_toast_card = card;
    git_toast_dismissible = view.dismissible;
    git_toast_action_kind = if (view.pull_push) .pull_push else if (view.pr_checks != null) .pr_checks else .pull_request;
}

/// Eight dots on a ring, the head brightest; steps on the toast's wake tick
/// (`TOAST_SPINNER_STEP_MS`) rather than display-rate frames.
fn drawGitToastSpinner(state: *runtime.AppState, rect: palette.Rect, color: [4]f32, alpha: f32) void {
    const step_ns: i128 = @as(i128, git_changes.TOAST_SPINNER_STEP_MS) * std.time.ns_per_ms;
    const head: usize = @intCast(@mod(@divTrunc(profiler.nowNs(), step_ns), GIT_TOAST_SPINNER_DOTS));
    const cx = rect.x + rect.w * 0.5;
    const cy = rect.y + rect.h * 0.5;
    const ring = rect.w * 0.36;
    const dot = @max(rect.w * 0.17, 2.0);
    for (0..GIT_TOAST_SPINNER_DOTS) |index| {
        const angle = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(GIT_TOAST_SPINNER_DOTS)) * std.math.tau - std.math.pi * 0.5;
        const behind = (head + GIT_TOAST_SPINNER_DOTS - index) % GIT_TOAST_SPINNER_DOTS;
        const strength = 1.0 - @as(f32, @floatFromInt(behind)) / @as(f32, @floatFromInt(GIT_TOAST_SPINNER_DOTS));
        var dot_color = paletteColor(color);
        dot_color.a *= alpha * (0.18 + 0.82 * strength * strength);
        queuePaletteRoundedRect(state, .{
            .x = cx + @cos(angle) * ring - dot * 0.5,
            .y = cy + @sin(angle) * ring - dot * 0.5,
            .w = dot,
            .h = dot,
        }, dot_color, dot * 0.5);
    }
}

/// Pointer input on the git card: Pull & push (or Create PR) runs, × or
/// any other click on a finished card dismisses it. Consumes presses inside
/// the card.
pub fn handleGitToastMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool) bool {
    const card = git_toast_card orelse return false;
    if (!pointInRect(x, y, card)) return false;
    if (!down) return true;
    if (git_toast_action) |rect| if (pointInRect(x, y, rect)) {
        switch (git_toast_action_kind) {
            .pull_push => state.gitToastPullPush(),
            .pull_request => state.gitToastPullRequest(),
            .pr_checks => state.gitToastPrChecks(),
        }
        return true;
    };
    if (git_toast_dismissible) state.dismissGitToast();
    return true;
}

// Provider CLI update card: in the top-right toast stack under the pane
// header (see `ToastStack`), below a git card when both show, clear of the
// header buttons, the composer, the side panel and the Companion.
// Says which provider CLI is out of date (installed → latest); the Update
// button or a click anywhere on the card runs the same command as Settings >
// Providers > Update, and × hides it for this session. State lives in
// settings_controller (`providerUpdateToastView`); this draws and records
// hit rects.
const PROVIDER_UPDATE_TOAST_W_UI: f32 = 340.0;
const NF_COD_CLOUD_DOWNLOAD = "\u{EAC2}";

/// Last drawn card geometry, for pointer routing (`handleProviderUpdateToastMouseButton`).
var provider_update_toast_card: ?palette.Rect = null;
var provider_update_toast_close: ?palette.Rect = null;
var provider_update_toast_action: ?palette.Rect = null;

/// The provider's own logo, as in the model picker; the download glyph
/// stands in until its texture is loaded.
fn queueProviderUpdateLogo(state: *runtime.AppState, provider: anytype, icon_rect: palette.Rect, clip: palette.Rect) void {
    const logo = state.providerLogoTexture(provider);
    if (logo != null and logo.?.valid and logo.?.texture_id != 0) {
        const cached = logo.?;
        const r = utils.snapImageRectToPixels(utils.imageRectContain(cached.width, cached.height, icon_rect.x, icon_rect.y, icon_rect.w, icon_rect.h));
        const tint = theme.providerLogoTint(@tagName(provider));
        state.palette_overlay_batch.image(state.allocator, snapRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h }), palette.TextureId.init(cached.texture_id), .{
            .x = 0.0,
            .y = 0.0,
            .w = 1.0,
            .h = 1.0,
        }, .{ .r = tint[0], .g = tint[1], .b = tint[2], .a = tint[3] }, clip) catch {};
    } else {
        queuePaletteRoleText(state, icon_rect, NF_COD_CLOUD_DOWNLOAD, paletteColor(theme.accent()), icon_rect.w, .icon, clip, false);
    }
}

// Header form of the provider update notice: a split chip
// (`[logo Update Grok 1.0.77 | ×]`) in the focused chat pane's header row,
// left of the git button and styled like it. The pane header reserves its
// slot (`setHeaderUpdateSlot`) when the row has room; otherwise the card
// floats in the top-right stack. Living in the header, it covers no
// transcript.
pub const HEADER_UPDATE_CHIP_H_UI: f32 = 28.0;
const HEADER_UPDATE_CHIP_PAD_X_UI: f32 = 10.0;
const HEADER_UPDATE_CHIP_ICON_UI: f32 = 14.0;
const HEADER_UPDATE_CHIP_GAP_UI: f32 = 6.0;
const HEADER_UPDATE_CHIP_FONT_UI: f32 = 12.5;
const HEADER_UPDATE_CHIP_VERSION_FONT_UI: f32 = 11.5;
const HEADER_UPDATE_CHIP_CLOSE_W_UI: f32 = 28.0;

/// Set by the focused chat pane's header this frame (headers draw before
/// toasts); consumed and cleared by `renderToasts`.
var header_update_slot: ?palette.Rect = null;

pub fn setHeaderUpdateSlot(rect: palette.Rect) void {
    header_update_slot = rect;
}

/// Width the header must leave for the update chip, or 0 when no provider
/// update is shown.
pub fn headerUpdateChipWidth(state: *runtime.AppState) f32 {
    const view = state.providerUpdateToastView() orelse return 0.0;
    var label_buf: [96]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "Update {s}", .{view.name}) catch "Update";
    return headerUpdateChipMainWidth(label, view.latest.slice()) + theme.scaledUi(HEADER_UPDATE_CHIP_CLOSE_W_UI);
}

fn headerUpdateChipMainWidth(label: []const u8, version: []const u8) f32 {
    const gap = theme.scaledUi(HEADER_UPDATE_CHIP_GAP_UI);
    const font = theme.scaledUi(HEADER_UPDATE_CHIP_FONT_UI);
    const version_font = theme.scaledUi(HEADER_UPDATE_CHIP_VERSION_FONT_UI);
    var w = theme.scaledUi(HEADER_UPDATE_CHIP_PAD_X_UI) * 2.0 + theme.scaledUi(HEADER_UPDATE_CHIP_ICON_UI) + gap +
        runtime.paletteUiTextPrefixWidth(label, font, label.len);
    if (version.len > 0) w += gap + runtime.paletteUiTextPrefixWidth(version, version_font, version.len);
    return @ceil(w);
}

fn renderProviderUpdateChip(state: *runtime.AppState, view: anytype, slot: palette.Rect) void {
    var label_buf: [96]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "Update {s}", .{view.name}) catch "Update";
    const version = view.latest.slice();
    const close_w = theme.scaledUi(HEADER_UPDATE_CHIP_CLOSE_W_UI);
    const main_w = @max(slot.w - close_w, 0.0);
    const main: palette.Rect = .{ .x = slot.x, .y = slot.y, .w = main_w, .h = slot.h };
    const close: palette.Rect = .{ .x = slot.x + main_w, .y = slot.y, .w = close_w, .h = slot.h };
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const mouse_ok = state.transcript_controller.palette_mouse_in_workspace;
    const main_hover = mouse_ok and pointInRect(mx, my, main);
    const close_hover = mouse_ok and pointInRect(mx, my, close);

    // Same split-button shell as the header's git button.
    const radius = theme.scaledUi(7.0);
    const hairline = paletteColor(theme.withAlpha(theme.COLOR_WHITE, 28));
    const hover_fill = paletteColor(theme.mix(theme.background(), theme.COLOR_WHITE, 0.13));
    queuePaletteRoundedRect(state, slot, paletteColor(theme.mix(theme.background(), theme.COLOR_WHITE, 0.07)), radius);
    if (main_hover) state.palette_overlay_batch.roundedRectClipped(state.allocator, slot, hover_fill, radius, main) catch {};
    if (close_hover) state.palette_overlay_batch.roundedRectClipped(state.allocator, slot, hover_fill, radius, close) catch {};
    queuePaletteBorder(state, slot, hairline, radius, theme.scaledUi(1.0));
    queuePaletteRoundedRect(state, .{ .x = close.x, .y = slot.y + theme.scaledUi(6.0), .w = theme.scaledUi(1.0), .h = slot.h - theme.scaledUi(12.0) }, hairline, 0.0);

    const pad_x = theme.scaledUi(HEADER_UPDATE_CHIP_PAD_X_UI);
    const gap = theme.scaledUi(HEADER_UPDATE_CHIP_GAP_UI);
    const icon = theme.scaledUi(HEADER_UPDATE_CHIP_ICON_UI);
    var x = main.x + pad_x;
    queueProviderUpdateLogo(state, view.provider, .{ .x = x, .y = slot.y + (slot.h - icon) * 0.5, .w = icon, .h = icon }, slot);
    x += icon + gap;
    const font = theme.scaledUi(HEADER_UPDATE_CHIP_FONT_UI);
    const label_w = runtime.paletteUiTextPrefixWidth(label, font, label.len);
    const label_color = if (main_hover) theme.COLOR_WHITE else theme.mix(theme.COLOR_WHITE, theme.COLOR_TEXT_MUTED, 0.25);
    queuePaletteRoleText(state, .{ .x = x, .y = slot.y + (slot.h - font * 1.25) * 0.5, .w = label_w + font * 0.35, .h = font * 1.25 }, label, paletteColor(label_color), font, .ui, main, false);
    x += label_w + gap;
    if (version.len > 0) {
        const version_font = theme.scaledUi(HEADER_UPDATE_CHIP_VERSION_FONT_UI);
        const version_w = runtime.paletteUiTextPrefixWidth(version, version_font, version.len) + version_font * 0.35;
        queuePaletteRoleText(state, .{ .x = x, .y = slot.y + (slot.h - version_font * 1.25) * 0.5, .w = version_w, .h = version_font * 1.25 }, version, paletteColor(theme.COLOR_TEXT_MUTED), version_font, .ui, main, false);
    }
    const glyph = theme.scaledUi(12.0);
    queuePaletteRoleText(state, .{ .x = close.x + (close.w - glyph) * 0.5, .y = close.y + (close.h - glyph) * 0.5, .w = glyph, .h = glyph }, NF_COD_CLOSE, paletteColor(if (close_hover) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE), glyph, .icon, slot, false);

    // The chip drops the card's detail line; its tooltip carries it.
    var tip_buf: [224]u8 = undefined;
    const installed = provider_cli_version.shortVersion(view.installed.slice());
    const more_suffix: []const u8 = if (view.more == 0) "" else if (view.more == 1) " · 1 more provider has an update" else " · more providers have updates";
    const tip = if (installed.len > 0 and version.len > 0)
        std.fmt.bufPrint(&tip_buf, "{s} CLI {s} \u{2192} {s}{s}", .{ view.name, installed, version, more_suffix }) catch label
    else
        std.fmt.bufPrint(&tip_buf, "A newer {s} CLI is published{s}", .{ view.name, more_suffix }) catch label;
    tooltip.queue(state, main, tip);
    tooltip.queue(state, close, "Hide for this session");

    provider_update_toast_card = slot;
    provider_update_toast_close = close;
    provider_update_toast_action = main;
}

/// Where the floating Needs-you button was drawn this frame.
var needs_you_button: ?palette.Rect = null;

// "Moss asks: Map size": a card in the top-right stack for questions that are
// new since this machine's list was first read (`state/needs_cue.zig`). It
// never takes focus and never answers: Answer opens the Needs-you list at the
// question, Dismiss hides the card only.
const QuestionCue = struct {
    card: ?palette.Rect = null,
    answer: palette.Rect = .{},
    dismiss: palette.Rect = .{},
};
var question_cue: QuestionCue = .{};
const QUESTION_CUE_W_UI: f32 = 340.0;

fn renderQuestionCue(state: *runtime.AppState, stack: *ToastStack) void {
    question_cue = .{};
    const cue = &state.questions.cue;
    var text_buf: [320]u8 = undefined;
    const text = cue.text(&text_buf) orelse return;
    const pad = theme.scaledUi(GIT_TOAST_PAD_UI);
    const gap = theme.scaledUi(GIT_TOAST_GAP_UI);
    const card_w = @min(theme.scaledUi(QUESTION_CUE_W_UI), stack.max_w);
    if (card_w < theme.scaledUi(200.0)) return;
    const icon_size = theme.scaledUi(GIT_TOAST_ICON_UI);
    const font = theme.scaledUi(GIT_TOAST_TITLE_FONT_UI);
    const line_h = font * 1.25;
    const text_w = card_w - pad * 2.0 - icon_size - gap;
    const flat_w = runtime.paletteUiTextPrefixWidth(text, font, text.len) + font * 0.35;
    // One line of headroom for ragged breaks, as notices do.
    const lines: f32 = if (flat_w > text_w) @min(@ceil(flat_w / text_w) + 1.0, NOTICE_TOAST_MAX_LINES) else 1.0;
    const button_h = theme.scaledUi(GIT_TOAST_BUTTON_H_UI);
    const card_h = pad * 2.0 + line_h * lines + gap + button_h;
    if (!stack.fits(card_h)) return;
    const card = snapRect(stack.place(card_w, card_h));
    queueToastShell(state, card, paletteColor(theme.COLOR_PANEL_ALT), paletteColor(toastBorder()), theme.scaledUi(GIT_TOAST_RADIUS_UI));
    queuePaletteRoleText(state, .{ .x = card.x + pad, .y = card.y + pad + (line_h - icon_size * 1.25) * 0.5, .w = icon_size * 1.25, .h = icon_size * 1.25 }, NF_COD_BELL, paletteColor(theme.warning()), icon_size, .icon, card, false);
    const text_x = card.x + pad + icon_size + gap;
    queuePaletteRoleText(state, .{ .x = text_x, .y = card.y + pad, .w = text_w, .h = line_h * lines }, text, paletteColor(theme.COLOR_WHITE), font, .ui, card, lines > 1.0);

    question_cue = .{ .card = card };
    const answer_label = if (cue.items().len > 1) "Show" else "Answer";
    question_cue.answer = queueCueButton(state, answer_label, text_x, card.y + card.h - pad - button_h, true);
    question_cue.dismiss = queueCueButton(state, "Dismiss", question_cue.answer.x + question_cue.answer.w + theme.scaledUi(8.0), question_cue.answer.y, false);
}

fn queueCueButton(state: *runtime.AppState, label: []const u8, x: f32, y: f32, raised: bool) palette.Rect {
    const font = theme.scaledUi(12.5);
    const label_w = runtime.paletteUiTextPrefixWidth(label, font, label.len) + font * 0.35;
    const button = snapRect(.{ .x = x, .y = y, .w = label_w + theme.scaledUi(22.0), .h = theme.scaledUi(GIT_TOAST_BUTTON_H_UI) });
    const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, button);
    // Same raised neutral button as the provider update card's.
    if (raised or hovered) {
        const lift: f32 = if (!raised) 0.13 else if (hovered) 0.22 else 0.16;
        queueToastShell(state, button, paletteColor(theme.mix(theme.background(), theme.COLOR_WHITE, lift)), paletteColor(theme.withAlpha(theme.COLOR_WHITE, 30)), theme.scaledUi(6.0));
    }
    queuePaletteRoleText(state, .{ .x = button.x + (button.w - label_w) * 0.5, .y = button.y + (button.h - font * 1.25) * 0.5, .w = label_w, .h = font * 1.25 }, label, paletteColor(if (raised or hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, .ui, button, false);
    return button;
}

/// Pointer input on the new-question card. Consumes presses inside it.
pub fn handleQuestionCueMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool) bool {
    const card = question_cue.card orelse return false;
    if (!pointInRect(x, y, card)) return false;
    if (!down) return true;
    const cue = &state.questions.cue;
    if (pointInRect(x, y, question_cue.answer)) {
        if (cue.items().len > 0) needs_you_view.openCard(state, cue.items()[0].key);
    } else if (pointInRect(x, y, question_cue.dismiss)) {
        cue.dismiss();
    } else return true;
    question_cue = .{};
    state.markDirty();
    return true;
}

/// Cursor over the new-question card: its buttons, else the plain arrow.
pub fn questionCueSystemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    if (!pointInRect(x, y, question_cue.card orelse return null)) return null;
    return if (pointInRect(x, y, question_cue.answer) or pointInRect(x, y, question_cue.dismiss)) .pointer else .default;
}

fn renderProviderUpdateToast(state: *runtime.AppState, stack: *ToastStack) void {
    provider_update_toast_card = null;
    provider_update_toast_close = null;
    provider_update_toast_action = null;
    const view = state.providerUpdateToastView() orelse return;
    if (header_update_slot) |slot| {
        renderProviderUpdateChip(state, view, slot);
        return;
    }
    const pad = theme.scaledUi(GIT_TOAST_PAD_UI);
    const gap = theme.scaledUi(GIT_TOAST_GAP_UI);
    const card_w = @min(theme.scaledUi(PROVIDER_UPDATE_TOAST_W_UI), stack.max_w);
    if (card_w < theme.scaledUi(200.0)) return;
    const icon_size = theme.scaledUi(GIT_TOAST_ICON_UI);
    const title_font = theme.scaledUi(GIT_TOAST_TITLE_FONT_UI);
    const detail_font = theme.scaledUi(GIT_TOAST_DETAIL_FONT_UI);
    const title_h = title_font * 1.25;
    const detail_h = detail_font * 1.25;
    const close_size = theme.scaledUi(GIT_TOAST_CLOSE_UI);
    const button_h = theme.scaledUi(GIT_TOAST_BUTTON_H_UI);
    const button_font = theme.scaledUi(12.5);
    const button_label = "Update";
    const button_w = runtime.paletteUiTextPrefixWidth(button_label, button_font, button_label.len) + theme.scaledUi(22.0);

    var title_buf: [96]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s} update available", .{view.name}) catch "Provider update available";
    var detail_buf: [192]u8 = undefined;
    const installed = provider_cli_version.shortVersion(view.installed.slice());
    const latest = view.latest.slice();
    const more_suffix: []const u8 = if (view.more == 0) "" else if (view.more == 1) " · 1 more provider" else " · more providers";
    const detail = if (installed.len > 0 and latest.len > 0)
        std.fmt.bufPrint(&detail_buf, "{s} \u{2192} {s}{s}", .{ installed, latest, more_suffix }) catch ""
    else
        std.fmt.bufPrint(&detail_buf, "A newer CLI is published{s}", .{more_suffix}) catch "";

    const text_x_offset = pad + icon_size + gap;
    const text_w = @max(card_w - text_x_offset - pad - close_size - gap * 0.5, theme.scaledUi(40.0));
    const text_block_h = title_h + theme.scaledUi(2.0) + detail_h;
    const card_h = pad * 2.0 + text_block_h + gap + button_h;
    if (!stack.fits(card_h)) return;
    const card: palette.Rect = snapRect(stack.place(card_w, card_h));
    const mouse_x = state.transcript_controller.palette_mouse_x;
    const mouse_y = state.transcript_controller.palette_mouse_y;

    queueToastShell(state, card, paletteColor(theme.COLOR_PANEL_ALT), paletteColor(toastBorder()), theme.scaledUi(GIT_TOAST_RADIUS_UI));

    const icon_rect: palette.Rect = .{ .x = card.x + pad, .y = card.y + pad + (title_h - icon_size) * 0.5, .w = icon_size, .h = icon_size };
    queueProviderUpdateLogo(state, view.provider, icon_rect, card);

    const text_x = card.x + text_x_offset;
    const text_y = card.y + pad;
    const text_clip: palette.Rect = .{ .x = text_x, .y = card.y, .w = text_w, .h = card.h };
    queuePaletteRoleText(state, .{ .x = text_x, .y = text_y, .w = text_w, .h = title_h }, title, paletteColor(theme.COLOR_WHITE), title_font, .ui, text_clip, false);
    queuePaletteRoleText(state, .{ .x = text_x, .y = text_y + title_h + theme.scaledUi(2.0), .w = text_w, .h = detail_h }, detail, paletteColor(theme.COLOR_TEXT_MUTED), detail_font, .ui, text_clip, false);

    const close: palette.Rect = snapRect(.{ .x = card.x + card.w - toastCloseInset() - close_size, .y = card.y + @max(pad + (title_h - close_size) * 0.5, toastCloseInset()), .w = close_size, .h = close_size });
    const close_hovered = pointInRect(mouse_x, mouse_y, close);
    queueToastCloseButton(state, close, 1.0, card);

    const button: palette.Rect = snapRect(.{ .x = text_x, .y = card.y + card.h - pad - button_h, .w = button_w, .h = button_h });
    const button_hovered = pointInRect(mouse_x, mouse_y, card) and !close_hovered;
    // Same secondary button as Settings › Providers "Update" (one style for
    // one action): raised neutral fill, faint hairline, primary text.
    const fill_color = theme.mix(theme.background(), theme.COLOR_WHITE, if (button_hovered) 0.22 else 0.16);
    queueToastShell(state, button, paletteColor(fill_color), paletteColor(theme.withAlpha(theme.COLOR_WHITE, 30)), theme.scaledUi(6.0));
    const label_w = runtime.paletteUiTextPrefixWidth(button_label, button_font, button_label.len) + button_font * 0.35;
    queuePaletteRoleText(state, .{
        .x = button.x + (button.w - label_w) * 0.5,
        .y = button.y + (button.h - button_font * 1.25) * 0.5,
        .w = label_w,
        .h = button_font * 1.25,
    }, button_label, paletteColor(theme.COLOR_WHITE), button_font, .ui, button, false);

    provider_update_toast_card = card;
    provider_update_toast_close = close;
    provider_update_toast_action = button;
}

/// Pointer input on the provider update card: × dismisses, anything else on
/// the card (including Update) starts the update. Consumes presses inside it.
pub fn handleProviderUpdateToastMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool) bool {
    const card = provider_update_toast_card orelse return false;
    if (!pointInRect(x, y, card)) return false;
    if (!down) return true;
    if (provider_update_toast_close) |rect| if (pointInRect(x, y, rect)) {
        state.dismissProviderUpdateToast();
        return true;
    };
    state.updateProviderFromToast();
    return true;
}

/// The whole provider update card is clickable.
pub fn providerUpdateToastSystemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    const card = provider_update_toast_card orelse return null;
    return if (pointInRect(x, y, card)) .pointer else null;
}

// Which-key overlay: while a tmux-style prefix chord is armed, a bottom-anchored
// panel lists every second key and what it does (neovim which-key style), so
// the user never has to remember the table. Hidden the moment the chord resolves.
const WHICH_KEY_MAX_HEIGHT_RATIO: f32 = 0.55;

// Prefix status bar: herdr-style one-line strip along the bottom the moment a
// chord arms — a PREFIX pill plus `esc cancel`, `<chord> send prefix`, and
// `? keybinds` hints. Instant and unobtrusive; the full table stays behind `?`.
const PREFIX_BAR_HEIGHT_UI: f32 = 26.0;
const PREFIX_PILL_FONT_UI: f32 = 11.0;
const PREFIX_PILL_PAD_X_UI: f32 = 9.0;
const PREFIX_PILL_PAD_Y_UI: f32 = 2.5;

/// Prefix bar/which-key text, drawn with the `.ui` role its widths are measured with.
fn queuePrefixText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    queuePaletteRoleText(state, rect, value, color, font_size, .ui, clip, false);
}

fn snapRect(rect: palette.Rect) palette.Rect {
    return .{ .x = @round(rect.x), .y = @round(rect.y), .w = @round(rect.w), .h = @round(rect.h) };
}

fn prefixBarHeight() f32 {
    return theme.scaledUi(PREFIX_BAR_HEIGHT_UI);
}

fn renderPrefixStatusBar(state: *runtime.AppState, workspace: palette.Rect) void {
    if (!state.prefix_armed and !state.prefix_navigate) return;
    const config = state.command_controller.keyboard_config orelse return;
    const navigate = state.prefix_navigate and !state.prefix_armed;
    const bar_h = prefixBarHeight();
    const bar: palette.Rect = .{ .x = workspace.x, .y = workspace.y + workspace.h - bar_h, .w = workspace.w, .h = bar_h };
    queuePaletteRoundedRect(state, bar, paletteColor(theme.COLOR_PANEL_ALT), 0.0);
    queuePaletteBorder(state, .{ .x = bar.x, .y = bar.y, .w = bar.w, .h = theme.scaledUi(1.0) }, paletteColor(theme.borderMuted()), 0.0, theme.scaledUi(1.0));

    const font_size = theme.scaledUi(12.0);
    const text_h = font_size * 1.25;
    const text_y = bar.y + (bar_h - text_h) * 0.5;
    const gap = theme.scaledUi(8.0);
    const hint_gap = theme.scaledUi(18.0);
    var x = bar.x + theme.scaledUi(12.0);

    const chevron = "\u{00bb}";
    queuePrefixText(state, .{ .x = x, .y = text_y, .w = runtime.paletteUiTextPrefixWidth(chevron, font_size, chevron.len), .h = text_h }, chevron, paletteColor(theme.current_colors.text_subtle), font_size, bar);
    x += runtime.paletteUiTextPrefixWidth(chevron, font_size, chevron.len) + gap;

    // The pill is sized from the same bold face it draws with and centred in
    // the bar; measuring `.ui` while drawing the untyped (bold prose)
    // fallback left the label crowding the pill's right edge.
    const pill_label: []const u8 = if (navigate) "NAVIGATE" else "PREFIX";
    const pill_font = theme.scaledUi(PREFIX_PILL_FONT_UI);
    const pill_text_h = pill_font * 1.25;
    const pill_pad_x = theme.scaledUi(PREFIX_PILL_PAD_X_UI);
    const pill_label_w = text_measure.textWidth(.ui_bold, pill_font, pill_label);
    const pill_h = @min(pill_text_h + theme.scaledUi(PREFIX_PILL_PAD_Y_UI) * 2.0, bar_h - theme.scaledUi(4.0));
    const pill = snapRect(.{ .x = x, .y = bar.y + (bar_h - pill_h) * 0.5, .w = pill_label_w + pill_pad_x * 2.0, .h = pill_h });
    queuePaletteRoundedRect(state, pill, paletteColor(theme.accent()), theme.scaledUi(4.0));
    queuePaletteRoleText(state, .{
        .x = pill.x + (pill.w - pill_label_w) * 0.5,
        .y = pill.y + (pill.h - pill_text_h) * 0.5,
        .w = pill_label_w + theme.scaledUi(2.0),
        .h = pill_text_h,
    }, pill_label, paletteColor(theme.background()), pill_font, .ui_bold, bar, false);
    x += pill.w + hint_gap;

    var chord_buf: [32]u8 = undefined;
    const chord = keybinds.formatFirstKeybind(&chord_buf, config.prefix.keys);
    const help_key = prefixHelpKeyLabel(config, if (navigate) config.prefix.navigate.items else config.prefix.bindings.items);
    const help_label: []const u8 = if (state.prefix_help_visible) "hide keybinds" else "keybinds";
    if (navigate) {
        x = queuePrefixHint(state, x, text_y, text_h, font_size, gap, hint_gap, bar, "esc", "back");
        // Navigate hints come straight from the table so remaps show up;
        // positional selects and the help key are folded into fixed hints.
        var key_buf: [32]u8 = undefined;
        var label_buf: [96]u8 = undefined;
        for (config.prefix.navigate.items) |binding| {
            switch (binding.target) {
                .workspace_select, .pane_select, .active_select, .show_keybinds, .navigate => continue,
                else => {},
            }
            if (x > bar.x + bar.w) break;
            const key = keybinds.formatKeybind(&key_buf, binding.key);
            const label = keybinds.prefixTargetLabel(&label_buf, binding.target);
            x = queuePrefixHint(state, x, text_y, text_h, font_size, gap, hint_gap, bar, key, label);
        }
        x = queuePrefixHint(state, x, text_y, text_h, font_size, gap, hint_gap, bar, "1-0", "workspace");
        _ = queuePrefixHint(state, x, text_y, text_h, font_size, gap, hint_gap, bar, help_key, help_label);
    } else {
        x = queuePrefixHint(state, x, text_y, text_h, font_size, gap, hint_gap, bar, "esc", "cancel");
        x = queuePrefixHint(state, x, text_y, text_h, font_size, gap, hint_gap, bar, chord, "send prefix");
        x = queuePrefixHint(state, x, text_y, text_h, font_size, gap, hint_gap, bar, prefixNavigateKeyLabel(config), "workspace nav");
        _ = queuePrefixHint(state, x, text_y, text_h, font_size, gap, hint_gap, bar, help_key, help_label);
    }
}

/// Queues one `key label` pair and returns the next x. Empty keys are skipped.
fn queuePrefixHint(state: *runtime.AppState, x_in: f32, text_y: f32, text_h: f32, font_size: f32, gap: f32, hint_gap: f32, clip: palette.Rect, key: []const u8, label: []const u8) f32 {
    if (key.len == 0) return x_in;
    var x = x_in;
    const key_w = runtime.paletteUiTextPrefixWidth(key, font_size, key.len);
    queuePrefixText(state, .{ .x = x, .y = text_y, .w = key_w, .h = text_h }, key, paletteColor(theme.accent()), font_size, clip);
    x += key_w + gap * 0.6;
    const label_w = runtime.paletteUiTextPrefixWidth(label, font_size, label.len);
    queuePrefixText(state, .{ .x = x, .y = text_y, .w = label_w, .h = text_h }, label, paletteColor(theme.current_colors.text_muted), font_size, clip);
    return x + label_w + hint_gap;
}

fn prefixNavigateKeyLabel(config: *const keybinds.NativeKeyboardConfig) []const u8 {
    for (config.prefix.bindings.items) |binding| {
        if (binding.target != .navigate) continue;
        return keybinds.formatKeybind(&prefix_navigate_key_buf, binding.key);
    }
    return "";
}
var prefix_navigate_key_buf: [32]u8 = undefined;

/// Label for whichever chord is bound to the cheat sheet (default `?`), so a
/// remapped help key is advertised correctly. Empty when unbound.
fn prefixHelpKeyLabel(config: *const keybinds.NativeKeyboardConfig, table: []const keybinds.PrefixBinding) []const u8 {
    _ = config;
    for (table) |binding| {
        if (binding.target != .show_keybinds) continue;
        if (binding.key.shift and binding.key.key == .slash and !binding.key.ctrl and !binding.key.alt and !binding.key.meta and !binding.key.primary) return "?";
        return keybinds.formatKeybind(&prefix_help_key_buf, binding.key);
    }
    return "";
}
var prefix_help_key_buf: [32]u8 = undefined;

fn prefixWhichKeyGrid(
    workspace: palette.Rect,
    col_w: f32,
    line_h: f32,
    pad: f32,
    margin: f32,
    col_gap: f32,
) struct { panel_w: f32, columns: usize, max_rows: usize } {
    const panel_w = @max(workspace.w - margin * 2.0, theme.scaledUi(320.0));
    const inner_w = panel_w - pad * 2.0;
    const columns: usize = @intFromFloat(@max(1.0, @floor((inner_w + col_gap) / (col_w + col_gap))));
    const available_h = (workspace.h - prefixBarHeight()) * WHICH_KEY_MAX_HEIGHT_RATIO - pad * 2.0 - line_h * 1.5;
    const max_rows: usize = @intFromFloat(@max(1.0, @floor(available_h / line_h)));
    return .{ .panel_w = panel_w, .columns = columns, .max_rows = max_rows };
}

// Prefix cheat sheet: full which-key table above the status bar, only after `?`.
// `/` filters rows by label or key; arrows move a selection that Enter runs.
fn renderPrefixWhichKey(state: *runtime.AppState, workspace: palette.Rect) void {
    if (!state.prefix_help_visible or (!state.prefix_armed and !state.prefix_navigate)) return;
    const config = state.command_controller.keyboard_config orelse return;
    const navigate = state.prefix_navigate and !state.prefix_armed;
    const bindings = prefixHelpBindings(state) orelse return;
    const query = state.prefixHelpQuery();

    const font_size = theme.scaledUi(12.0);
    const header_size = theme.scaledUi(12.5);
    const text_h = font_size * 1.25;
    const line_h = text_h + theme.scaledUi(6.0);
    const pad = theme.scaledUi(14.0);
    const margin = theme.scaledUi(12.0);
    const key_gap = theme.scaledUi(10.0);
    const col_gap = theme.scaledUi(22.0);
    const cell_pad_x = theme.scaledUi(6.0);

    // Column geometry comes from measured text over the whole table (not
    // just the matches) so columns stay put while the filter is typed.
    var key_buf: [32]u8 = undefined;
    var label_buf: [96]u8 = undefined;
    var key_w: f32 = 0.0;
    var label_w: f32 = 0.0;
    for (bindings) |binding| {
        const key = keybinds.formatKeybind(&key_buf, binding.key);
        const label = keybinds.prefixTargetLabel(&label_buf, binding.target);
        key_w = @max(key_w, runtime.paletteUiTextPrefixWidth(key, font_size, key.len));
        label_w = @max(label_w, runtime.paletteUiTextPrefixWidth(label, font_size, label.len));
    }
    label_w = @min(label_w, theme.scaledUi(180.0));
    const col_w = cell_pad_x * 2.0 + key_w + key_gap + label_w;

    var matches: [PREFIX_HELP_MAX_ROWS]usize = undefined;
    const match_count = prefixHelpMatchIndexes(bindings, query, &matches);

    const grid = prefixWhichKeyGrid(workspace, col_w, line_h, pad, margin, col_gap);
    const panel_w = grid.panel_w;
    const inner_w = panel_w - pad * 2.0;
    const columns = grid.columns;
    const max_rows = grid.max_rows;
    // Size the grid from the unfiltered table so the panel does not jump as rows filter out.
    const wanted_rows = (bindings.len + columns - 1) / columns;
    const rows = @max(@min(wanted_rows, max_rows), 1);
    const page_size = @max(rows * columns, 1);
    const total_pages = if (match_count == 0) 1 else (match_count + page_size - 1) / page_size;
    prefix_help_rows = rows;
    prefix_help_shown = match_count;
    if (match_count == 0) {
        state.prefix_help_selected = 0;
    } else if (state.prefix_help_selected >= match_count) {
        state.prefix_help_selected = match_count - 1;
    }
    const page = if (match_count == 0) 0 else state.prefix_help_selected / page_size;
    const page_start = page * page_size;
    const page_end = @min(page_start + page_size, match_count);

    const panel_h = pad * 2.0 + line_h * 1.5 + line_h * @as(f32, @floatFromInt(rows));
    const rect = theme.ui.snapEdges(palette.Rect{ .x = workspace.x + margin, .y = workspace.y + workspace.h - prefixBarHeight() - margin - panel_h, .w = panel_w, .h = panel_h });
    const radius = theme.scaledUi(theme.ui.RADIUS_MD);
    state.palette_overlay_batch.panel(
        state.allocator,
        rect,
        paletteColor(theme.withAlpha(theme.ui.surfaceElevated(), 248)),
        paletteColor(theme.ui.borderFocus()),
        radius,
        theme.ui.hairlineWidth(),
    ) catch {};

    var chord_buf: [32]u8 = undefined;
    const chord = keybinds.formatFirstKeybind(&chord_buf, config.prefix.keys);
    var header_buf: [96]u8 = undefined;
    const header = if (total_pages > 1)
        std.fmt.bufPrint(&header_buf, "{s} keybinds  (page {d}/{d})", .{
            if (navigate) "Workspace nav" else chord,
            page + 1,
            total_pages,
        }) catch chord
    else
        std.fmt.bufPrint(&header_buf, "{s} keybinds", .{
            if (navigate) "Workspace nav" else chord,
        }) catch chord;
    const header_h = header_size * 1.25;
    const header_w = runtime.paletteUiTextPrefixWidth(header, header_size, header.len);
    queuePrefixText(state, .{ .x = rect.x + pad, .y = rect.y + pad, .w = header_w, .h = header_h }, header, paletteColor(theme.current_colors.text_muted), header_size, rect);
    renderPrefixWhichKeySearch(state, .{
        .x = rect.x + pad + header_w + theme.scaledUi(16.0),
        .y = rect.y + pad - theme.scaledUi(3.0),
        .w = @max(rect.x + rect.w - pad - (rect.x + pad + header_w + theme.scaledUi(16.0)), 0.0),
        .h = header_h + theme.scaledUi(6.0),
    }, query, font_size, rect);

    const grid_y = rect.y + pad + line_h * 1.5;
    if (match_count == 0) {
        const empty = "No keybinds match";
        queuePrefixText(state, .{ .x = rect.x + pad + cell_pad_x, .y = grid_y + (line_h - text_h) * 0.5, .w = inner_w, .h = text_h }, empty, paletteColor(theme.current_colors.text_subtle), font_size, rect);
        return;
    }
    for (matches[page_start..page_end], 0..) |binding_index, local_index| {
        const binding = bindings[binding_index];
        const col = local_index / rows;
        const row = local_index % rows;
        const cell: palette.Rect = .{
            .x = rect.x + pad + @as(f32, @floatFromInt(col)) * (col_w + col_gap),
            .y = grid_y + @as(f32, @floatFromInt(row)) * line_h,
            .w = col_w,
            .h = line_h,
        };
        const selected = (page_start + local_index) == state.prefix_help_selected;
        if (selected) {
            queuePaletteRoundedRect(state, snapRect(cell), paletteColor(theme.withAlpha(theme.accent(), 38)), theme.scaledUi(5.0));
        }
        const text_y = cell.y + (line_h - text_h) * 0.5;
        const x = cell.x + cell_pad_x;
        const key = keybinds.formatKeybind(&key_buf, binding.key);
        const label = keybinds.prefixTargetLabel(&label_buf, binding.target);
        const this_key_w = runtime.paletteUiTextPrefixWidth(key, font_size, key.len);
        // Right-align keys inside the key column so labels start on one edge.
        queuePrefixText(state, .{ .x = x + key_w - this_key_w, .y = text_y, .w = this_key_w, .h = text_h }, key, paletteColor(theme.accent()), font_size, rect);
        queuePrefixText(state, .{ .x = x + key_w + key_gap, .y = text_y, .w = label_w, .h = text_h }, label, paletteColor(if (selected) theme.COLOR_WHITE else theme.current_colors.text), font_size, rect);
    }
}

// Header search affordance: a `/ search` hint, or the live query with a caret
// once `/` has been pressed.
fn renderPrefixWhichKeySearch(state: *runtime.AppState, area: palette.Rect, query: []const u8, font_size: f32, clip: palette.Rect) void {
    const text_h = font_size * 1.25;
    const pad_x = theme.scaledUi(8.0);
    const text_y = area.y + (area.h - text_h) * 0.5;
    if (!state.prefix_help_search_active) {
        var x = area.x;
        const hints = [_][2][]const u8{
            .{ "/", "search" },
            .{ "arrows", "select" },
            .{ "enter", "run" },
        };
        for (hints) |hint| {
            const key_w = runtime.paletteUiTextPrefixWidth(hint[0], font_size, hint[0].len);
            const label_w = runtime.paletteUiTextPrefixWidth(hint[1], font_size, hint[1].len);
            if (x + key_w + label_w > area.x + area.w) break;
            queuePrefixText(state, .{ .x = x, .y = text_y, .w = key_w, .h = text_h }, hint[0], paletteColor(theme.accent()), font_size, clip);
            x += key_w + theme.scaledUi(5.0);
            queuePrefixText(state, .{ .x = x, .y = text_y, .w = label_w, .h = text_h }, hint[1], paletteColor(theme.current_colors.text_subtle), font_size, clip);
            x += label_w + theme.scaledUi(14.0);
        }
        return;
    }

    const field_w = @min(area.w, theme.scaledUi(260.0));
    if (field_w <= pad_x * 2.0) return;
    const field = theme.ui.snapEdges(palette.Rect{ .x = area.x, .y = area.y, .w = field_w, .h = area.h });
    state.palette_overlay_batch.panel(
        state.allocator,
        field,
        paletteColor(theme.ui.surfaceInput()),
        paletteColor(theme.ui.borderFocus()),
        theme.scaledUi(theme.ui.RADIUS_SM),
        theme.ui.hairlineWidth(),
    ) catch {};
    const slash_w = runtime.paletteUiTextPrefixWidth("/", font_size, 1);
    queuePrefixText(state, .{ .x = field.x + pad_x, .y = text_y, .w = slash_w, .h = text_h }, "/", paletteColor(theme.accent()), font_size, field);
    const text_x = field.x + pad_x + slash_w + theme.scaledUi(5.0);
    const text_max_w = field.x + field.w - pad_x - text_x;
    const query_w = runtime.paletteUiTextPrefixWidth(query, font_size, query.len);
    if (query.len == 0) {
        queuePrefixText(state, .{ .x = text_x, .y = text_y, .w = text_max_w, .h = text_h }, "filter keybinds", paletteColor(theme.current_colors.text_subtle), font_size, field);
    } else {
        queuePrefixText(state, .{ .x = text_x, .y = text_y, .w = text_max_w, .h = text_h }, query, paletteColor(theme.COLOR_WHITE), font_size, field);
    }
    const caret_x = @min(text_x + query_w, field.x + field.w - pad_x);
    queuePaletteRoundedRect(state, snapRect(.{ .x = caret_x, .y = text_y + theme.scaledUi(1.0), .w = @max(theme.scaledUi(1.0), 1.0), .h = text_h - theme.scaledUi(2.0) }), paletteColor(theme.accent()), 0.0);
}

/// Upper bound on cheat-sheet rows considered for filtering and selection.
const PREFIX_HELP_MAX_ROWS = 256;
/// Grid geometry from the last rendered cheat sheet, read by arrow-key
/// navigation so Left/Right jump whole columns and selection never lands on a
/// truncated row.
var prefix_help_rows: usize = 1;
var prefix_help_shown: usize = 0;

/// The table the cheat sheet is showing, or null when no config is loaded.
fn prefixHelpBindings(state: *const runtime.AppState) ?[]const keybinds.PrefixBinding {
    const config = state.command_controller.keyboard_config orelse return null;
    const navigate = state.prefix_navigate and !state.prefix_armed;
    return if (navigate) config.prefix.navigate.items else config.prefix.bindings.items;
}

/// Case-insensitive match of the `/` filter against a row's label or key.
fn prefixHelpMatches(binding: keybinds.PrefixBinding, query: []const u8) bool {
    if (query.len == 0) return true;
    var key_buf: [32]u8 = undefined;
    var label_buf: [96]u8 = undefined;
    const label = keybinds.prefixTargetLabel(&label_buf, binding.target);
    if (std.ascii.findIgnoreCase(label, query) != null) return true;
    const key = keybinds.formatKeybind(&key_buf, binding.key);
    return std.ascii.findIgnoreCase(key, query) != null;
}

/// Writes the indexes of rows matching `query` into `out`, in table order.
fn prefixHelpMatchIndexes(bindings: []const keybinds.PrefixBinding, query: []const u8, out: *[PREFIX_HELP_MAX_ROWS]usize) usize {
    var count: usize = 0;
    for (bindings, 0..) |binding, index| {
        if (count >= out.len) break;
        if (!prefixHelpMatches(binding, query)) continue;
        out[count] = index;
        count += 1;
    }
    return count;
}

/// Moves the cheat-sheet selection. `rows` steps jump a whole column, since
/// the grid fills column-major.
pub fn movePrefixHelpSelection(state: *runtime.AppState, direction: enum { up, down, left, right }) void {
    if (prefix_help_shown == 0) return;
    const last = prefix_help_shown - 1;
    const current = @min(state.prefix_help_selected, last);
    state.prefix_help_selected = switch (direction) {
        .up => if (current > 0) current - 1 else current,
        .down => @min(current + 1, last),
        .left => if (current >= prefix_help_rows) current - prefix_help_rows else current,
        .right => if (current + prefix_help_rows <= last) current + prefix_help_rows else current,
    };
}

/// The binding under the cheat-sheet selection after filtering, if any.
pub fn selectedPrefixHelpTarget(state: *const runtime.AppState) ?keybinds.PrefixTarget {
    const bindings = prefixHelpBindings(state) orelse return null;
    var matches: [PREFIX_HELP_MAX_ROWS]usize = undefined;
    const count = @min(prefixHelpMatchIndexes(bindings, state.prefixHelpQuery(), &matches), prefix_help_shown);
    if (state.prefix_help_selected >= count) return null;
    return bindings[matches[state.prefix_help_selected]].target;
}

test "scrolled-up notice pill tucks into the composer's top band" {
    theme.applyTheme(1.0);
    const area: palette.Rect = .{ .x = 380.0, .y = 0.0, .w = 1600.0, .h = 800.0 };
    // Composer card from x 700 to 1660, its top edge at y 610.
    const anchor: NoticeAnchor = .{ .center_x = 0.0, .bottom = 0.0, .max_w = 480.0, .chat = true, .right_edge = 1648.0, .top = 616.0 };
    const pill = noticePillRect(anchor, area, 180.0, 26.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1648.0), pill.x + pill.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 616.0), pill.y, 0.01);
    try std.testing.expect(pill.y > 610.0);
}

test "git and provider cards stack down from under the pane header" {
    theme.applyTheme(1.0);
    // Pane 380..2000 wide, but a right panel starts at 1640: the toast area
    // stops there, so cards stay left of the panel.
    const pane: palette.Rect = .{ .x = 380.0, .y = 0.0, .w = 1620.0, .h = 1000.0 };
    const area: palette.Rect = .{ .x = 380.0, .y = 0.0, .w = 1260.0, .h = 1000.0 };
    const header_h: f32 = 60.0;
    const anchor = toastStackAnchor(pane, area, header_h);
    try std.testing.expect(anchor.right <= area.x + area.w);
    // Clear of the header row and its buttons.
    try std.testing.expect(anchor.top >= pane.y + header_h);
    var stack: ToastStack = .{ .right = anchor.right, .top = anchor.top, .bottom = 900.0, .max_w = 600.0 };
    const git = stack.place(320.0, 70.0);
    const provider = stack.place(340.0, 90.0);
    try std.testing.expectApproxEqAbs(anchor.top, git.y, 0.01);
    try std.testing.expect(provider.y >= git.y + git.h);
    try std.testing.expectApproxEqAbs(anchor.right, git.x + git.w, 0.01);
    try std.testing.expectApproxEqAbs(anchor.right, provider.x + provider.w, 0.01);
    try std.testing.expect(stack.fits(100.0));
    try std.testing.expect(!stack.fits(800.0));
}

test "notice pill centres on the chat content column above the composer stack" {
    theme.applyTheme(1.0);
    // Content column 700..1660, transcript viewport ending at y=560; the
    // composer (and its waiting banner) start below that, at y=610.
    const column: palette.Rect = .{ .x = 700.0, .y = 60.0, .w = 960.0, .h = 500.0 };
    const clip: palette.Rect = .{ .x = 380.0, .y = 60.0, .w = 1600.0, .h = 500.0 };
    const composer_top: f32 = 610.0;
    const area: palette.Rect = .{ .x = 380.0, .y = 0.0, .w = 1600.0, .h = 800.0 };
    const anchor = chatNoticeAnchor(column, clip);
    const pill = noticePillRect(anchor, area, 200.0, 30.0);
    try std.testing.expectApproxEqAbs(column.x + column.w * 0.5, pill.x + pill.w * 0.5, 0.01);
    try std.testing.expect(pill.y + pill.h <= clip.y + clip.h);
    try std.testing.expect(pill.y + pill.h < composer_top);
    try std.testing.expect(anchor.max_w <= column.w);
    // Near a pane edge the pill shifts inside the area instead of clipping.
    const edge = noticePillRect(.{ .center_x = area.x + 20.0, .bottom = 500.0, .max_w = 400.0 }, area, 200.0, 30.0);
    try std.testing.expectApproxEqAbs(area.x, edge.x, 0.01);
    // Held notices are readable: text at 4.5:1 or better on the opaque fill.
    const notice_colors = noticeColors();
    try std.testing.expect(theme.contrastRatio(notice_colors.text, notice_colors.fill) >= 4.5);
}

test "prefix cheat-sheet filter matches labels and keys case-insensitively" {
    const binding: keybinds.PrefixBinding = .{ .key = .{ .key = .t }, .target = .new_terminal };
    var label_buf: [96]u8 = undefined;
    const label = keybinds.prefixTargetLabel(&label_buf, binding.target);
    try std.testing.expect(prefixHelpMatches(binding, ""));
    try std.testing.expect(prefixHelpMatches(binding, label[0..@min(label.len, 3)]));
    try std.testing.expect(!prefixHelpMatches(binding, "zzqx-no-such-keybind"));
}

pub fn isSidebarAnimating() bool {
    return sidebar_animating or sidebar.isAttentionMotionAnimating();
}

pub fn snapSidebarAnimationForTest() void {
    sidebar_anim_width = -1.0;
    sidebar_anim_x = 0.0;
    sidebar_animating = false;
}

fn computeRootLayout(state: *runtime.AppState, width: f32, height: f32) RootLayout {
    const gap: f32 = 0.0;
    const target_sidebar_width = if (state.isSidebarCollapsed())
        theme.clampf(width * 0.07, theme.scaledUi(60.0), theme.scaledUi(76.0))
    else if (width < theme.scaledUi(900.0))
        theme.clampf(width * 0.34, theme.scaledUi(180.0), theme.scaledUi(240.0))
    else
        // The compacted rail (tight padding, no History rows, hover-only
        // actions, ~96px status column) reads comfortably well below the old
        // 465px cap; keep width for the workspace panes instead.
        theme.clampf(width * 0.19, theme.scaledUi(260.0), @min(theme.scaledUi(360.0), width * 0.32));

    const hidden = state.isSidebarHidden();
    const target_sidebar_x = if (hidden and !state.isSidebarHoverRevealed()) -target_sidebar_width else 0.0;
    const now_ms: i64 = @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms));
    if (sidebar_anim_width < 0.0) {
        sidebar_anim_width = target_sidebar_width;
        sidebar_anim_x = target_sidebar_x;
        sidebar_anim_last_ms = now_ms;
    }
    const dt_ms = @max(now_ms - sidebar_anim_last_ms, 0);
    sidebar_anim_last_ms = now_ms;
    const duration_ms = theme.motionDurationMs(state.app_config.reduced_motion.chrome, theme.MOTION_BASE_MS);
    const step = if (duration_ms <= 0)
        1.0
    else
        theme.clampf(@as(f32, @floatFromInt(dt_ms)) / @as(f32, @floatFromInt(duration_ms)), 0.0, 1.0);
    const eased = theme.easeOutCubic(step);
    sidebar_anim_width = approach(sidebar_anim_width, target_sidebar_width, eased);
    sidebar_anim_x = approach(sidebar_anim_x, target_sidebar_x, eased);
    sidebar_animating = @abs(sidebar_anim_width - target_sidebar_width) > 0.5 or @abs(sidebar_anim_x - target_sidebar_x) > 0.5;
    if (!sidebar_animating) {
        sidebar_anim_width = target_sidebar_width;
        sidebar_anim_x = target_sidebar_x;
    }

    const strip_h: f32 = if (workspace_strip.isVisible(state)) @min(workspace_strip.height(), height) else 0.0;
    const body_h = @max(height - strip_h, 0.0);
    const layout_sidebar_width = if (hidden) 0.0 else sidebar_anim_width;
    const target_layout_sidebar_width = if (hidden) 0.0 else target_sidebar_width;
    const workspace_width = @max(width - layout_sidebar_width - gap, theme.scaledUi(320.0));
    return .{
        .sidebar = .{ .x = sidebar_anim_x, .y = strip_h, .w = sidebar_anim_width, .h = body_h },
        .workspace = .{ .x = layout_sidebar_width + gap, .y = strip_h, .w = workspace_width, .h = body_h },
        .target_workspace_width = @max(width - target_layout_sidebar_width - gap, theme.scaledUi(320.0)),
    };
}

fn approach(current: f32, target: f32, t: f32) f32 {
    return current + (target - current) * t;
}

fn queueRootBackground(state: *runtime.AppState, width: f32, height: f32) void {
    state.palette_overlay_batch.rect(state.allocator, .{ .x = 0.0, .y = 0.0, .w = width, .h = height }, paletteColor(theme.background())) catch |err| {
        runtime.log.warn("failed to queue root palette background: {s}", .{@errorName(err)});
    };
}

fn queuePaletteRoundedRect(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32) void {
    state.palette_overlay_batch.roundedRect(state.allocator, rect, color, radius) catch |err| {
        runtime.log.warn("failed to queue layout palette rounded rect: {s}", .{@errorName(err)});
    };
}

fn queuePaletteBorder(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32, width: f32) void {
    state.palette_overlay_batch.rectBorder(state.allocator, rect, color, radius, width) catch |err| {
        runtime.log.warn("failed to queue layout palette border: {s}", .{@errorName(err)});
    };
}

fn queuePaletteText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    const stable_value = stablePaletteText(state, value) catch |err| {
        runtime.log.warn("failed to retain layout palette text: {s}", .{@errorName(err)});
        return;
    };
    state.palette_overlay_batch.fixedText(
        state.allocator,
        rect,
        stable_value,
        color,
        font_size,
        clip,
        .{},
        font_size * 0.55,
        font_size * 1.25,
        false,
    ) catch |err| {
        runtime.log.warn("failed to queue layout palette text: {s}", .{@errorName(err)});
    };
}

/// Overlay text drawn with an explicit font role so callers that measured
/// with that role (see `runtime.paletteUiTextPrefixWidth`) get matching
/// glyph advances; `queuePaletteText` leaves the role unset and the renderer
/// then falls back to its default (prose) face.
fn queuePaletteRoleText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, font_role: palette.FontRole, clip: ?palette.Rect, wrap: bool) void {
    const stable_value = stablePaletteText(state, value) catch |err| {
        runtime.log.warn("failed to retain layout palette text: {s}", .{@errorName(err)});
        return;
    };
    state.palette_overlay_batch.fixedRoleText(
        state.allocator,
        rect,
        stable_value,
        color,
        font_size,
        font_role,
        null,
        clip,
        .{},
        font_size * 0.55,
        font_size * 1.25,
        wrap,
    ) catch |err| {
        runtime.log.warn("failed to queue layout palette text: {s}", .{@errorName(err)});
    };
}

fn stablePaletteText(state: *runtime.AppState, value: []const u8) ![]const u8 {
    return try state.palette_frame_text_arena.allocator().dupe(u8, value);
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn queueModalHit(state: *runtime.AppState, rect: palette.Rect, action: runtime.PaletteModalAction, index: usize) void {
    state.palette_modal_hits.append(state.allocator, .{ .rect = rect, .action = action, .index = index }) catch |err| {
        runtime.log.warn("failed to retain layout modal hit: {s}", .{@errorName(err)});
    };
}

fn drawActionButton(state: *runtime.AppState, rect: palette.Rect, label: []const u8, color: [4]f32) void {
    const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
    const fill = if (hovered) theme.raise(color, 0.055) else color;
    const is_neutral = std.meta.eql(color, theme.COLOR_PANEL_ALT) or std.meta.eql(color, theme.COLOR_PANEL);
    const resolved_fill = if (is_neutral) (if (hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceControl()) else fill;
    const border = if (is_neutral)
        (if (hovered) theme.ui.borderControlHover() else theme.ui.borderControl())
    else if (hovered)
        theme.raise(color, 0.14)
    else
        theme.raise(color, 0.06);
    state.palette_overlay_batch.panel(
        state.allocator,
        theme.ui.snapEdges(rect),
        paletteColor(resolved_fill),
        paletteColor(border),
        theme.scaledUi(theme.ui.RADIUS_SM),
        theme.ui.hairlineWidth(),
    ) catch {};
    const font_size = theme.scaledUi(theme.ui.FONT_BODY);
    const measured_w = runtime.paletteUiTextPrefixWidth(label, font_size, label.len);
    const text_h = font_size * 1.25;
    queuePaletteText(state, .{
        .x = @round(rect.x + @max((rect.w - measured_w) * 0.5, theme.scaledUi(6.0))),
        .y = @round(rect.y + (rect.h - text_h) * 0.5),
        .w = @max(@min(measured_w + theme.scaledUi(2.0), rect.w - theme.scaledUi(12.0)), theme.scaledUi(8.0)),
        .h = text_h,
    }, label, paletteColor(theme.foregroundOn(resolved_fill)), font_size, rect);
}

// ---------------------------------------------------------------------------
// Workspace Settings modal: bound to one workspace by id; first section is
// "Default runtime for new chats" plus a route to global connection
// management. Selection changes elsewhere never retarget the modal.
// ---------------------------------------------------------------------------

const WORKSPACE_SETTINGS_ROW_H_UI: f32 = 46.0;

const WorkspaceSettingsLayout = struct {
    modal: palette.Rect,
    title_y: f32,
    identity_section_y: f32,
    /// Row of the 16 icon cells, then the color circles + Automatic button.
    icon_row: palette.Rect,
    color_row: palette.Rect,
    identity_auto: palette.Rect,
    section_y: f32,
    /// Clip rect of the scrollable option list.
    list: palette.Rect,
    row_h: f32,
    explain_y: f32,
    scroll_section_y: f32,
    scroll_scope_app: palette.Rect,
    scroll_scope_custom: palette.Rect,
    scroll_mode_automatic: palette.Rect,
    scroll_mode_always: palette.Rect,
    scroll_mode_disabled: palette.Rect,
    scroll_threshold_dec: palette.Rect,
    scroll_threshold_inc: palette.Rect,
    show_scroll_mode: bool,
    show_scroll_threshold: bool,
    notice_y: f32,
    manage_button: palette.Rect,
    folders_button: palette.Rect,
    close_button: palette.Rect,
    max_scroll_y: f32,
};

// Fixed vertical bands around a height-clamped option list so the modal fits
// short laptop heights; only the list scrolls.
fn workspaceSettingsLayout(state: *const runtime.AppState, width: f32, height: f32) WorkspaceSettingsLayout {
    const pad = theme.scaledUi(20.0);
    const gap = theme.scaledUi(10.0);
    const title_h = theme.scaledUi(24.0);
    const section_h = theme.scaledUi(20.0);
    const explain_h = theme.scaledUi(17.0) * 3.0;
    const notice_h = theme.scaledUi(18.0);
    const button_h = theme.scaledUi(34.0);
    const control_h = theme.scaledUi(36.0);
    const row_h = theme.scaledUi(WORKSPACE_SETTINGS_ROW_H_UI);
    const override_enabled = state.settings_controller.draft.workspace_scroll_override_enabled;
    const show_scroll_mode = override_enabled;
    const show_scroll_threshold = override_enabled and state.settings_controller.draft.workspace_scroll_mode == .automatic;
    var scroll_block_h = section_h + gap + control_h;
    if (show_scroll_mode) scroll_block_h += gap + section_h + gap + control_h;
    if (show_scroll_threshold) scroll_block_h += gap + control_h;
    const modal_w = @min(theme.scaledUi(560.0), @max(width - theme.scaledUi(64.0), theme.scaledUi(320.0)));
    const rows_h = row_h * @as(f32, @floatFromInt(state.workspaceSettingsOptionCount()));
    const content_w = modal_w - pad * 2.0;
    const icon_cell = @min(content_w / @as(f32, @floatFromInt(workspace_identity.ICON_COUNT)), theme.scaledUi(34.0));
    const color_h = theme.scaledUi(30.0);
    const identity_h = section_h + gap + icon_cell + gap + color_h + gap;
    const fixed_h = pad + title_h + gap + identity_h + section_h + gap + gap + explain_h + gap + scroll_block_h + gap + notice_h + gap + button_h + pad;
    const max_modal_h = @max(height - theme.scaledUi(96.0), theme.scaledUi(300.0));
    const list_h = theme.clampf(rows_h, row_h, @max(max_modal_h - fixed_h, row_h));
    const modal_h = fixed_h + list_h;
    const modal: palette.Rect = .{
        .x = (width - modal_w) * 0.5,
        .y = @max((height - modal_h) * 0.5, theme.scaledUi(24.0)),
        .w = modal_w,
        .h = modal_h,
    };
    const title_y = modal.y + pad;
    const identity_section_y = title_y + title_h + gap;
    const icon_row: palette.Rect = .{ .x = modal.x + pad, .y = identity_section_y + section_h + gap, .w = icon_cell * @as(f32, @floatFromInt(workspace_identity.ICON_COUNT)), .h = icon_cell };
    const auto_w = theme.scaledUi(104.0);
    const color_row: palette.Rect = .{ .x = modal.x + pad, .y = icon_row.y + icon_cell + gap, .w = @min(color_h * @as(f32, @floatFromInt(workspace_identity.COLOR_COUNT)) * 1.25, content_w - auto_w - gap), .h = color_h };
    const identity_auto: palette.Rect = .{ .x = modal.x + modal_w - pad - auto_w, .y = color_row.y, .w = auto_w, .h = color_h };
    const section_y = color_row.y + color_h + gap;
    const list: palette.Rect = .{
        .x = modal.x + pad,
        .y = section_y + section_h + gap,
        .w = modal.w - pad * 2.0,
        .h = list_h,
    };
    const explain_y = list.y + list.h + gap;
    const scroll_section_y = explain_y + explain_h + gap;
    const scope_y = scroll_section_y + section_h + gap;
    const scope_w = list.w * 0.5;
    const scroll_scope_app: palette.Rect = .{ .x = list.x, .y = scope_y, .w = scope_w, .h = control_h };
    const scroll_scope_custom: palette.Rect = .{ .x = scroll_scope_app.x + scope_w, .y = scope_y, .w = scope_w, .h = control_h };
    const mode_label_y = scope_y + control_h + gap;
    const mode_y = mode_label_y + section_h + gap;
    const mode_w = list.w / 3.0;
    const empty: palette.Rect = .{ .x = 0.0, .y = -10000.0, .w = 0.0, .h = 0.0 };
    const scroll_mode_automatic: palette.Rect = if (show_scroll_mode) .{ .x = list.x, .y = mode_y, .w = mode_w, .h = control_h } else empty;
    const scroll_mode_always: palette.Rect = if (show_scroll_mode) .{ .x = scroll_mode_automatic.x + mode_w, .y = mode_y, .w = mode_w, .h = control_h } else empty;
    const scroll_mode_disabled: palette.Rect = if (show_scroll_mode) .{ .x = scroll_mode_always.x + mode_w, .y = mode_y, .w = mode_w, .h = control_h } else empty;
    const threshold_y = if (show_scroll_mode) mode_y + control_h + gap else scope_y + control_h + gap;
    const step_w = theme.scaledUi(32.0);
    const scroll_threshold_inc: palette.Rect = if (show_scroll_threshold)
        .{ .x = list.x + list.w - step_w, .y = threshold_y, .w = step_w, .h = control_h }
    else
        empty;
    const scroll_threshold_dec: palette.Rect = if (show_scroll_threshold)
        .{ .x = scroll_threshold_inc.x - theme.scaledUi(44.0) - step_w, .y = threshold_y, .w = step_w, .h = control_h }
    else
        empty;
    const scroll_bottom = if (show_scroll_threshold)
        threshold_y + control_h
    else if (show_scroll_mode)
        mode_y + control_h
    else
        scope_y + control_h;
    const notice_y = scroll_bottom + gap;
    const button_y = notice_y + notice_h + gap;
    const close_w = (list.w - theme.scaledUi(16.0)) / 3.0;
    const manage_w = close_w;
    const close_button: palette.Rect = .{ .x = modal.x + modal.w - pad - close_w, .y = button_y, .w = close_w, .h = button_h };
    const manage_button: palette.Rect = .{ .x = close_button.x - theme.scaledUi(8.0) - manage_w, .y = button_y, .w = manage_w, .h = button_h };
    return .{
        .modal = modal,
        .title_y = title_y,
        .identity_section_y = identity_section_y,
        .icon_row = icon_row,
        .color_row = color_row,
        .identity_auto = identity_auto,
        .section_y = section_y,
        .list = list,
        .row_h = row_h,
        .explain_y = explain_y,
        .scroll_section_y = scroll_section_y,
        .scroll_scope_app = scroll_scope_app,
        .scroll_scope_custom = scroll_scope_custom,
        .scroll_mode_automatic = scroll_mode_automatic,
        .scroll_mode_always = scroll_mode_always,
        .scroll_mode_disabled = scroll_mode_disabled,
        .scroll_threshold_dec = scroll_threshold_dec,
        .scroll_threshold_inc = scroll_threshold_inc,
        .show_scroll_mode = show_scroll_mode,
        .show_scroll_threshold = show_scroll_threshold,
        .notice_y = notice_y,
        .manage_button = manage_button,
        .folders_button = .{ .x = modal.x + pad, .y = button_y, .w = close_w, .h = button_h },
        .close_button = close_button,
        .max_scroll_y = @max(rows_h - list_h, 0.0),
    };
}

fn workspaceSettingsIconCell(layout: WorkspaceSettingsLayout, index: usize) palette.Rect {
    const cell = layout.icon_row.h;
    return .{ .x = layout.icon_row.x + @as(f32, @floatFromInt(index)) * cell, .y = layout.icon_row.y, .w = cell, .h = cell };
}

fn workspaceSettingsColorCell(layout: WorkspaceSettingsLayout, index: usize) palette.Rect {
    const cell = layout.color_row.w / @as(f32, @floatFromInt(workspace_identity.COLOR_COUNT));
    return .{ .x = layout.color_row.x + @as(f32, @floatFromInt(index)) * cell, .y = layout.color_row.y, .w = cell, .h = layout.color_row.h };
}

fn workspaceSettingsOptionRowRect(layout: WorkspaceSettingsLayout, index: usize, scroll_y: f32) palette.Rect {
    return .{
        .x = layout.list.x,
        .y = layout.list.y + @as(f32, @floatFromInt(index)) * layout.row_h - scroll_y,
        .w = layout.list.w,
        .h = layout.row_h - theme.scaledUi(4.0),
    };
}

fn rectIntersection(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

fn registerWorkspaceSettingsModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.workspaceSettingsOpen()) return;
    if (state.workspaceSettingsProject() == null) return;
    if (state.workspace_folders_view) {
        renderWorkspaceFolders(state, width, height, true);
        return;
    }
    const layout = workspaceSettingsLayout(state, width, height);
    registerModalChromeHits(state, width, height, layout.modal, true);
    const scroll_y = theme.clampf(state.workspace_settings_scroll_y, 0.0, layout.max_scroll_y);
    const count = state.workspaceSettingsOptionCount();
    var index: usize = 0;
    while (index < count) : (index += 1) {
        // Hits are clipped to the visible list band so scrolled-out rows
        // cannot be clicked through the explainer text or buttons.
        const clipped = rectIntersection(workspaceSettingsOptionRowRect(layout, index, scroll_y), layout.list);
        if (clipped.h <= 0.0) continue;
        queueModalHit(state, clipped, .workspace_settings_option, index);
    }
    for (0..workspace_identity.ICON_COUNT) |slot| queueModalHit(state, workspaceSettingsIconCell(layout, slot), .workspace_settings_icon, slot);
    for (0..workspace_identity.COLOR_COUNT) |slot| queueModalHit(state, workspaceSettingsColorCell(layout, slot), .workspace_settings_color, slot);
    queueModalHit(state, layout.identity_auto, .workspace_settings_identity_auto, 0);
    queueModalHit(state, layout.folders_button, .workspace_settings_folders, 0);
    queueModalHit(state, layout.manage_button, .workspace_settings_manage, 0);
    queueModalHit(state, layout.close_button, .workspace_settings_close, 0);
    queueModalHit(state, layout.scroll_scope_app, .workspace_settings_scroll_scope, 0);
    queueModalHit(state, layout.scroll_scope_custom, .workspace_settings_scroll_scope, 1);
    if (layout.show_scroll_mode) {
        queueModalHit(state, layout.scroll_mode_automatic, .workspace_settings_scroll_mode, 0);
        queueModalHit(state, layout.scroll_mode_always, .workspace_settings_scroll_mode, 1);
        queueModalHit(state, layout.scroll_mode_disabled, .workspace_settings_scroll_mode, 2);
    }
    if (layout.show_scroll_threshold) {
        queueModalHit(state, layout.scroll_threshold_dec, .workspace_settings_scroll_threshold_dec, 0);
        queueModalHit(state, layout.scroll_threshold_inc, .workspace_settings_scroll_threshold_inc, 0);
    }
}

/// Scrolls the workspace-settings option list while the pointer is over it.
fn handleWorkspaceSettingsWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (!state.workspaceSettingsOpen()) return false;
    if (state.workspace_folders_view) {
        state.workspace_settings_scroll_y = @max(0, state.workspace_settings_scroll_y - wheel_y * theme.scaledUi(48));
        state.markDirty();
        return true;
    }
    const layout = workspaceSettingsLayout(state, width, height);
    if (!pointInRect(x, y, layout.modal)) return true; // swallow: modal owns the wheel
    if (!pointInRect(x, y, layout.list)) return true;
    state.workspace_settings_scroll_y = theme.clampf(
        state.workspace_settings_scroll_y - wheel_y * theme.scaledUi(48.0),
        0.0,
        layout.max_scroll_y,
    );
    state.markDirty();
    return true;
}

// Workspace Settings modal body: workspace-identifying title, single-choice
// default-runtime list with the current default marked, scope explainer, and
// Machines / Close actions.
fn renderWorkspaceSettingsModal(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.workspaceSettingsOpen()) return;
    const project = state.workspaceSettingsProject() orelse {
        // The bound workspace was closed/archived while the modal was open.
        state.closeWorkspaceSettings();
        return;
    };
    if (state.workspace_folders_view) {
        renderWorkspaceFolders(state, width, height, false);
        return;
    }
    const layout = workspaceSettingsLayout(state, width, height);
    drawModalChromeVisual(state, width, height, layout.modal);
    const pad = theme.scaledUi(20.0);
    const content_w = layout.modal.w - pad * 2.0;

    var title_buffer: [192]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buffer, "Workspace settings — {s}", .{project.label}) catch "Workspace settings";
    queuePaletteText(state, .{ .x = layout.modal.x + pad, .y = layout.title_y, .w = content_w, .h = theme.scaledUi(24.0) }, title, paletteColor(theme.COLOR_WHITE), theme.scaledUi(17.0), layout.modal);
    renderWorkspaceSettingsIdentity(state, layout, project);
    queuePaletteText(state, .{ .x = layout.modal.x + pad, .y = layout.section_y, .w = content_w, .h = theme.scaledUi(20.0) }, "Default runtime for new chats", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(13.5), layout.modal);

    state.workspace_settings_scroll_y = theme.clampf(state.workspace_settings_scroll_y, 0.0, layout.max_scroll_y);
    const mouse_x = state.transcript_controller.palette_mouse_x;
    const mouse_y = state.transcript_controller.palette_mouse_y;
    const count = state.workspaceSettingsOptionCount();
    var index: usize = 0;
    while (index < count) : (index += 1) {
        const option = state.workspaceSettingsOptionAt(index) orelse continue;
        const row = workspaceSettingsOptionRowRect(layout, index, state.workspace_settings_scroll_y);
        if (row.y + row.h < layout.list.y or row.y > layout.list.y + layout.list.h) continue;
        const hovered = pointInRect(mouse_x, mouse_y, row) and pointInRect(mouse_x, mouse_y, layout.list);
        if (option.is_current) {
            queuePaletteRoundedRect(state, rectIntersection(row, layout.list), paletteColor(theme.withAlpha(theme.COLOR_GREEN, 30)), theme.scaledUi(8.0));
        } else if (hovered) {
            queuePaletteRoundedRect(state, rectIntersection(row, layout.list), paletteColor(theme.withAlpha(theme.COLOR_PANEL_ALT, 220)), theme.scaledUi(8.0));
        }
        // Radio affordance: outer ring always, inner dot only on the current
        // default so single-choice semantics read at a glance.
        const radio_size = theme.scaledUi(14.0);
        const radio: palette.Rect = .{
            .x = row.x + theme.scaledUi(12.0),
            .y = row.y + (row.h - radio_size) * 0.5,
            .w = radio_size,
            .h = radio_size,
        };
        // The ring/dot cannot be partially clipped like the rects above (the
        // border primitive has no clip rect), so draw them only when the
        // radio sits fully inside the list band; a half row shows text and
        // background alone rather than a ring bleeding into the explainer.
        const radio_fully_visible = radio.y >= layout.list.y and
            radio.y + radio.h <= layout.list.y + layout.list.h;
        if (radio_fully_visible) {
            queuePaletteBorder(state, radio, paletteColor(if (option.is_current) theme.COLOR_GREEN else theme.COLOR_TEXT_SUBTLE), radio_size * 0.5, theme.scaledUi(1.5));
            if (option.is_current) {
                const dot_inset = theme.scaledUi(4.0);
                queuePaletteRoundedRect(state, .{
                    .x = radio.x + dot_inset,
                    .y = radio.y + dot_inset,
                    .w = radio.w - dot_inset * 2.0,
                    .h = radio.h - dot_inset * 2.0,
                }, paletteColor(theme.COLOR_GREEN), (radio.w - dot_inset * 2.0) * 0.5);
            }
        }
        const badge = if (option.status) |status| runtime.runtimePickerStatusBadge(status) else "Always available";
        const badge_color = if (option.status) |status| runtime.runtimeStatusTone(status).color() else theme.COLOR_TEXT_MUTED;
        const badge_w = theme.scaledUi(170.0);
        const label_x = radio.x + radio_size + theme.scaledUi(10.0);
        queuePaletteText(state, .{
            .x = label_x,
            .y = row.y + (row.h - theme.scaledUi(20.0)) * 0.5,
            .w = @max(row.x + row.w - badge_w - theme.scaledUi(20.0) - label_x, theme.scaledUi(48.0)),
            .h = theme.scaledUi(20.0),
        }, option.label, paletteColor(if (option.is_current or hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), theme.scaledUi(14.5), layout.list);
        queuePaletteText(state, .{
            .x = row.x + row.w - badge_w - theme.scaledUi(12.0),
            .y = row.y + (row.h - theme.scaledUi(17.0)) * 0.5,
            .w = badge_w,
            .h = theme.scaledUi(17.0),
        }, badge, paletteColor(badge_color), theme.scaledUi(12.0), layout.list);
    }

    const explain_lines: [3][]const u8 = .{
        "Applies to new chats in this workspace only.",
        "Chats that already started keep the runtime they were using.",
        "Each chat can still pick its own runtime from the composer.",
    };
    for (explain_lines, 0..) |line, line_index| {
        queuePaletteText(state, .{
            .x = layout.modal.x + pad,
            .y = layout.explain_y + @as(f32, @floatFromInt(line_index)) * theme.scaledUi(17.0),
            .w = content_w,
            .h = theme.scaledUi(17.0),
        }, line, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), layout.modal);
    }
    queuePaletteText(state, .{
        .x = layout.modal.x + pad,
        .y = layout.scroll_section_y,
        .w = content_w,
        .h = theme.scaledUi(20.0),
    }, "Scrolling", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(13.5), layout.modal);
    drawWorkspaceSettingsSegment(
        state,
        layout.scroll_scope_app,
        "App default",
        !state.settings_controller.draft.workspace_scroll_override_enabled,
        pointInRect(mouse_x, mouse_y, layout.scroll_scope_app),
    );
    drawWorkspaceSettingsSegment(
        state,
        layout.scroll_scope_custom,
        "Custom",
        state.settings_controller.draft.workspace_scroll_override_enabled,
        pointInRect(mouse_x, mouse_y, layout.scroll_scope_custom),
    );
    if (layout.show_scroll_mode) {
        queuePaletteText(state, .{
            .x = layout.modal.x + pad,
            .y = layout.scroll_mode_automatic.y - theme.scaledUi(28.0),
            .w = content_w,
            .h = theme.scaledUi(20.0),
        }, "Mode", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(13.5), layout.modal);
        const mode = state.settings_controller.draft.workspace_scroll_mode;
        drawWorkspaceSettingsSegment(state, layout.scroll_mode_automatic, "Auto", mode == .automatic, pointInRect(mouse_x, mouse_y, layout.scroll_mode_automatic));
        drawWorkspaceSettingsSegment(state, layout.scroll_mode_always, "Always", mode == .always, pointInRect(mouse_x, mouse_y, layout.scroll_mode_always));
        drawWorkspaceSettingsSegment(state, layout.scroll_mode_disabled, "Off", mode == .disabled, pointInRect(mouse_x, mouse_y, layout.scroll_mode_disabled));
    }
    if (layout.show_scroll_threshold) {
        var threshold_buf: [24]u8 = undefined;
        const threshold_label = std.fmt.bufPrint(&threshold_buf, "Start after {d} panes", .{state.settings_controller.draft.workspace_scroll_threshold}) catch "Start after";
        queuePaletteText(state, .{
            .x = layout.modal.x + pad,
            .y = layout.scroll_threshold_dec.y + (layout.scroll_threshold_dec.h - theme.scaledUi(18.0)) * 0.5,
            .w = @max(layout.scroll_threshold_dec.x - layout.modal.x - pad - theme.scaledUi(8.0), theme.scaledUi(80.0)),
            .h = theme.scaledUi(18.0),
        }, threshold_label, paletteColor(theme.COLOR_WHITE), theme.scaledUi(13.0), layout.modal);
        drawWorkspaceSettingsSegment(state, layout.scroll_threshold_dec, "−", false, pointInRect(mouse_x, mouse_y, layout.scroll_threshold_dec));
        drawWorkspaceSettingsSegment(state, layout.scroll_threshold_inc, "+", false, pointInRect(mouse_x, mouse_y, layout.scroll_threshold_inc));
    }
    const notice = state.workspaceSettingsNotice();
    if (notice.len > 0) {
        queuePaletteText(state, .{ .x = layout.modal.x + pad, .y = layout.notice_y, .w = content_w, .h = theme.scaledUi(18.0) }, notice, paletteColor(theme.COLOR_GREEN), theme.scaledUi(12.5), layout.modal);
    }
    drawActionButton(state, layout.folders_button, "Folders…", theme.COLOR_PANEL_ALT);
    drawActionButton(state, layout.manage_button, "Machines", theme.COLOR_PANEL_ALT);
    drawActionButton(state, layout.close_button, "Close", theme.accent());
}

/// Icon + color picker band: 16 icon cells tinted in the effective color,
/// 8 theme-derived color circles, and an Automatic reset. Selection rings
/// mark the effective identity; Automatic is active when neither slot is
/// overridden (see docs/workspace-switcher-sidebar.md).
fn renderWorkspaceSettingsIdentity(state: *runtime.AppState, layout: WorkspaceSettingsLayout, project: *const runtime.Project) void {
    const pad = theme.scaledUi(20.0);
    const mouse_x = state.transcript_controller.palette_mouse_x;
    const mouse_y = state.transcript_controller.palette_mouse_y;
    queuePaletteText(state, .{ .x = layout.modal.x + pad, .y = layout.identity_section_y, .w = layout.modal.w - pad * 2.0, .h = theme.scaledUi(20.0) }, "Icon & color", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(13.5), layout.modal);
    const identity = workspace_identity.resolve(project.id, project.icon_index, project.color_index);
    const color = workspace_identity.slotColor(identity.color_index);
    for (0..workspace_identity.ICON_COUNT) |slot| {
        const cell = workspaceSettingsIconCell(layout, slot);
        const inset = theme.scaledUi(2.0);
        const chip: palette.Rect = .{ .x = cell.x + inset, .y = cell.y + inset, .w = cell.w - inset * 2.0, .h = cell.h - inset * 2.0 };
        const selected = slot == identity.icon_index;
        const hovered = pointInRect(mouse_x, mouse_y, cell);
        if (selected or hovered) {
            queuePaletteBorder(state, chip, paletteColor(if (selected) color else theme.withAlpha(theme.COLOR_WHITE, 60)), chip.w * 0.24, theme.scaledUi(1.5));
        }
        sidebar.queueIdentityChip(state, chip, workspace_identity.glyphAt(@intCast(slot)), color, !selected and !hovered, null);
    }
    for (0..workspace_identity.COLOR_COUNT) |slot| {
        const cell = workspaceSettingsColorCell(layout, slot);
        const d = @min(cell.w, cell.h) - theme.scaledUi(8.0);
        const circle: palette.Rect = .{ .x = cell.x + (cell.w - d) * 0.5, .y = cell.y + (cell.h - d) * 0.5, .w = d, .h = d };
        const selected = slot == identity.color_index;
        const hovered = pointInRect(mouse_x, mouse_y, cell);
        const ring_pad = theme.scaledUi(3.0);
        if (selected or hovered) {
            queuePaletteBorder(state, .{ .x = circle.x - ring_pad, .y = circle.y - ring_pad, .w = circle.w + ring_pad * 2.0, .h = circle.h + ring_pad * 2.0 }, paletteColor(if (selected) theme.COLOR_WHITE else theme.withAlpha(theme.COLOR_WHITE, 60)), (circle.w + ring_pad * 2.0) * 0.5, theme.scaledUi(1.5));
        }
        queuePaletteRoundedRect(state, circle, paletteColor(workspace_identity.slotColor(@intCast(slot))), d * 0.5);
    }
    const automatic = project.icon_index == null and project.color_index == null;
    drawWorkspaceSettingsSegment(state, layout.identity_auto, "Automatic", automatic, pointInRect(mouse_x, mouse_y, layout.identity_auto));
}

// Folder management shares the workspace-bound modal and native picker. Rows
// are clipped for both painting and hit testing on short screens.
fn renderWorkspaceFolders(state: *runtime.AppState, width: f32, height: f32, hits: bool) void {
    const project = state.workspaceSettingsProject() orelse return;
    const pad = theme.scaledUi(20);
    const w = @min(theme.scaledUi(700), @max(width - pad * 2, theme.scaledUi(300)));
    const h = @min(theme.scaledUi(510), @max(height - pad * 2, theme.scaledUi(260)));
    const modal: palette.Rect = .{ .x = (width - w) * 0.5, .y = (height - h) * 0.5, .w = w, .h = h };
    const row_h = theme.scaledUi(68);
    const list: palette.Rect = .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(100), .w = w - pad * 2, .h = h - theme.scaledUi(200) };
    // The workspace home is always an accessible root, even with no additions.
    const count = state.workspaceFolderCount() + 1;
    var home_label_buffer: [256]u8 = undefined;
    const home_label = std.fmt.bufPrint(&home_label_buffer, "{s} · Workspace home", .{project.label}) catch "Workspace home";
    const max_scroll = @max(0, @as(f32, @floatFromInt(count)) * row_h - list.h);
    state.workspace_settings_scroll_y = theme.clampf(state.workspace_settings_scroll_y, 0, max_scroll);
    if (hits) registerModalChromeHits(state, width, height, modal, true) else {
        drawModalChromeVisual(state, width, height, modal);
        queuePaletteText(state, .{ .x = list.x, .y = modal.y + pad, .w = list.w, .h = theme.scaledUi(26) }, "Workspace folders", paletteColor(theme.COLOR_WHITE), theme.scaledUi(18), modal);
        queuePaletteText(state, .{ .x = list.x, .y = modal.y + theme.scaledUi(54), .w = list.w, .h = theme.scaledUi(20) }, "Agents can use the workspace home and every folder listed below.", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12), modal);
    }
    for (0..count) |index| {
        const is_home = index == 0;
        const folder = if (is_home) null else state.workspaceFolderAt(index - 1) orelse continue;
        const name = if (folder) |entry| entry.name else home_label;
        const path = if (folder) |entry| entry.path else project.path;
        const row: palette.Rect = .{ .x = list.x, .y = list.y + @as(f32, @floatFromInt(index)) * row_h - state.workspace_settings_scroll_y, .w = list.w, .h = row_h - theme.scaledUi(6) };
        const visible = rectIntersection(row, list);
        if (visible.h <= 0) continue;
        const remove: palette.Rect = .{ .x = row.x + row.w - theme.scaledUi(72), .y = row.y + theme.scaledUi(4), .w = theme.scaledUi(72), .h = theme.scaledUi(27) };
        const make_default: palette.Rect = .{ .x = remove.x - theme.scaledUi(92), .y = remove.y, .w = theme.scaledUi(86), .h = remove.h };
        const is_default = if (state.workspace_folders_config) |config|
            if (folder) |entry| std.mem.eql(u8, entry.name, config.default_folder) else config.default_folder.len == 0
        else
            false;
        if (hits) {
            const remove_hit = rectIntersection(remove, list);
            const default_hit = rectIntersection(make_default, list);
            if (!is_home and remove_hit.h > 0) queueModalHit(state, remove_hit, .workspace_folder_remove, index - 1);
            if (!is_default and default_hit.h > 0) {
                if (is_home) queueModalHit(state, default_hit, .workspace_folder_home_default, 0) else queueModalHit(state, default_hit, .workspace_folder_default, index - 1);
            }
        } else {
            queuePaletteRoundedRect(state, visible, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(6));
            queuePaletteText(state, .{ .x = row.x + theme.scaledUi(8), .y = row.y + theme.scaledUi(7), .w = @max(0, make_default.x - row.x - theme.scaledUi(12)), .h = theme.scaledUi(20) }, name, paletteColor(theme.COLOR_WHITE), theme.scaledUi(14), list);
            queuePaletteText(state, .{ .x = row.x + theme.scaledUi(8), .y = row.y + theme.scaledUi(34), .w = row.w - theme.scaledUi(16), .h = theme.scaledUi(20) }, path, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12), list);
            queuePaletteText(state, make_default, if (is_default) "Default" else "Make default", paletteColor(theme.COLOR_GREEN), theme.scaledUi(11), list);
            queuePaletteText(state, remove, if (is_home) "Included" else "Remove", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(11), list);
        }
    }
    const button_y = modal.y + h - pad - theme.scaledUi(34);
    const button_w = (list.w - theme.scaledUi(16)) / 3;
    const buttons = [_]palette.Rect{
        .{ .x = list.x, .y = button_y, .w = button_w, .h = theme.scaledUi(34) },
        .{ .x = list.x + button_w + theme.scaledUi(8), .y = button_y, .w = button_w, .h = theme.scaledUi(34) },
        .{ .x = list.x + (button_w + theme.scaledUi(8)) * 2, .y = button_y, .w = button_w, .h = theme.scaledUi(34) },
    };
    if (hits) {
        queueModalHit(state, buttons[0], .workspace_folder_add, 0);
        queueModalHit(state, buttons[1], .workspace_folder_config, 0);
        queueModalHit(state, buttons[2], .workspace_settings_folders, 0);
    } else {
        queuePaletteText(state, .{ .x = list.x, .y = button_y - theme.scaledUi(28), .w = list.w, .h = theme.scaledUi(20) }, state.workspaceSettingsNotice(), paletteColor(theme.COLOR_GREEN), theme.scaledUi(11), modal);
        drawActionButton(state, buttons[0], "Add folder…", theme.accent());
        drawActionButton(state, buttons[1], "Edit TOML", theme.COLOR_PANEL_ALT);
        drawActionButton(state, buttons[2], "Back", theme.COLOR_PANEL_ALT);
    }
}

fn drawWorkspaceSettingsSegment(state: *runtime.AppState, rect: palette.Rect, label: []const u8, selected: bool, hovered: bool) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    const fill = if (selected) theme.withAlpha(theme.accent(), 44) else if (hovered) theme.withAlpha(theme.COLOR_PANEL_ALT, 220) else theme.COLOR_PANEL_ALT;
    const border = if (selected) theme.withAlpha(theme.accent(), 140) else theme.withAlpha(theme.COLOR_WHITE, 26);
    queuePaletteRoundedRect(state, rect, paletteColor(fill), theme.scaledUi(7.0));
    queuePaletteBorder(state, rect, paletteColor(border), theme.scaledUi(7.0), theme.scaledUi(1.0));
    queuePaletteText(state, .{
        .x = rect.x + theme.scaledUi(8.0),
        .y = rect.y + (rect.h - theme.scaledUi(16.0)) * 0.5,
        .w = @max(rect.w - theme.scaledUi(16.0), theme.scaledUi(8.0)),
        .h = theme.scaledUi(16.0),
    }, label, paletteColor(if (selected or hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), theme.scaledUi(13.0), rect);
}

fn drawModalChromeVisual(state: *runtime.AppState, width: f32, height: f32, modal: palette.Rect) void {
    const scrim: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = width, .h = height };
    queuePaletteRoundedRect(state, scrim, paletteColor(theme.scrim(theme.ui.SCRIM_ALPHA)), 0.0);
    state.palette_overlay_batch.panel(
        state.allocator,
        theme.ui.snapEdges(modal),
        paletteColor(theme.ui.surfaceChrome()),
        paletteColor(theme.ui.borderSubtle()),
        theme.scaledUi(theme.ui.RADIUS_LG),
        theme.ui.hairlineWidth(),
    ) catch {};
}

fn registerModalChromeHits(state: *runtime.AppState, width: f32, height: f32, modal: palette.Rect, dismissible: bool) void {
    const scrim: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = width, .h = height };
    queueModalHit(state, scrim, if (dismissible) .modal_dismiss else .modal_block, 0);
    queueModalHit(state, modal, .modal_block, 0);
}

fn drawTextField(state: *runtime.AppState, rect: palette.Rect, value: []const u8, hint: []const u8, focused: bool, cursor: usize) void {
    const border = if (focused) theme.ui.borderFocus() else theme.ui.borderSubtle();
    state.palette_overlay_batch.panel(
        state.allocator,
        theme.ui.snapEdges(rect),
        paletteColor(theme.ui.surfaceInput()),
        paletteColor(border),
        theme.scaledUi(theme.ui.RADIUS_SM),
        theme.ui.hairlineWidth(),
    ) catch {};
    const text = if (value.len > 0) value else hint;
    const color = if (value.len > 0) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE;
    const font_size = theme.scaledUi(theme.ui.FONT_BODY);
    const text_x = rect.x + theme.scaledUi(10.0);
    const text_y = rect.y + theme.scaledUi(8.0);
    const text_w = rect.w - theme.scaledUi(20.0);

    if (focused) {
        // Cache the input geometry so the mouse/keyboard handlers can
        // hit-test and convert click-x to text offset without re-running
        // the modal layout.
        state.modal_text_input_rect = rect;
        state.modal_text_input_font_size = font_size;
        if (modalSelectionRange(state, value)) |sel| {
            const x0 = text_x + runtime.paletteUiTextPrefixWidth(value, font_size, sel.start);
            const x1 = text_x + runtime.paletteUiTextPrefixWidth(value, font_size, sel.end);
            const clamped_x0 = @max(x0, text_x);
            const clamped_x1 = @min(x1, text_x + text_w);
            if (clamped_x1 > clamped_x0) {
                state.palette_overlay_batch.rect(
                    state.allocator,
                    .{ .x = clamped_x0, .y = text_y, .w = clamped_x1 - clamped_x0, .h = theme.scaledUi(20.0) },
                    paletteColor(theme.withAlpha(theme.selection(), 200)),
                ) catch {};
            }
        }
    }

    const stable_value = stablePaletteText(state, text) catch return;
    state.palette_overlay_batch.roleText(
        state.allocator,
        .{ .x = text_x, .y = text_y, .w = text_w, .h = theme.scaledUi(20.0) },
        stable_value,
        paletteColor(color),
        font_size,
        .ui,
        null,
        rect,
    ) catch {};
    if (focused) {
        const clamped_cursor = @min(cursor, value.len);
        const prefix_w = runtime.paletteUiTextPrefixWidth(value, font_size, clamped_cursor);
        const cursor_x = text_x + prefix_w;
        state.palette_overlay_batch.rect(state.allocator, .{ .x = cursor_x, .y = text_y, .w = theme.scaledUi(1.0), .h = rect.h - theme.scaledUi(16.0) }, paletteColor(theme.COLOR_WHITE)) catch {};
    }
}

// Renders the bearer field using only a same-length non-secret mask.
fn drawRuntimeCredentialField(state: *runtime.AppState, rect: palette.Rect) void {
    // The bearer itself never enters a Palette batch, frame arena,
    // diagnostic, or other UI-owned allocation.
    var masked: [4096]u8 = undefined;
    const value = maskedRuntimeCredential(&masked, state.runtimeCredentialToken().len);
    drawTextField(
        state,
        rect,
        value,
        "Bearer token",
        state.palette_modal_text_focus == .runtime_credential,
        state.runtime_credential_token_cursor,
    );
}

const ModalSelectionRange = struct { start: usize, end: usize };

fn modalSelectionRange(state: *runtime.AppState, value: []const u8) ?ModalSelectionRange {
    const anchor = state.modal_text_selection_anchor orelse return null;
    const cursor = focusedCursorReadOnly(state);
    const a = @min(anchor, value.len);
    const c = @min(cursor, value.len);
    if (a == c) return null;
    return .{ .start = @min(a, c), .end = @max(a, c) };
}

fn focusedCursorReadOnly(state: *runtime.AppState) usize {
    return switch (state.palette_modal_text_focus) {
        .project_rename => state.project_rename_cursor,
        .bug_report_description => state.bug_report.description_cursor,
        .thread_import => state.thread_import_cursor,
        .cookie_import_search => state.cookie_import.search_cursor,
        .commit_message => if (state.commitSheet()) |sheet| sheet.message_cursor else 0,
        .project_import_name => state.project_import_name_cursor,
        .project_import => state.project_import_cursor,
        .runtime_credential => state.runtime_credential_token_cursor,
        .runtime_wizard_label => state.runtime_connections.label_cursor,
        .runtime_wizard_host => state.runtime_connections.host_cursor,
        .runtime_wizard_user => state.runtime_connections.user_cursor,
        .runtime_wizard_ssh_port => state.runtime_connections.ssh_port_cursor,
        .runtime_wizard_gateway_port => state.runtime_connections.gateway_port_cursor,
        .runtime_wizard_grant_id => state.runtime_connections.grant_id_cursor,
        .runtime_wizard_pairing_code => state.runtime_connections.pairing_code_cursor,
        .runtime_wizard_device_label => state.runtime_connections.device_label_cursor,
        .runtime_wizard_control_plane_url => state.runtime_connections.control_plane_url_cursor,
        .command_palette => state.command_controller.cursor,
        .folder_browser => state.folder_browser.cursor,
        .custom_agent_name => state.custom_agent_form.name_cursor,
        .custom_agent_command => state.custom_agent_form.command_cursor,
        .custom_agent_env => state.custom_agent_form.env_cursor,
        .none => 0,
    };
}

/// Fields whose bytes are secrets: rendered masked, zeroed on delete, and
/// never handed to the frame arena.
fn isSecretModalFocus(state: *const runtime.AppState, focus: runtime.PaletteModalTextFocus) bool {
    return focus == .runtime_credential or focus == .runtime_wizard_pairing_code or
        (focus == .runtime_wizard_control_plane_url and
            state.runtime_connections.wizard_method == .pair and
            state.runtime_connections.wizard_mode == .add);
}

fn clearModalSelection(state: *runtime.AppState) void {
    state.modal_text_selection_anchor = null;
}

fn blurModalTextInput(state: *runtime.AppState) void {
    state.palette_modal_text_focus = .none;
    state.modal_text_selection_anchor = null;
    state.modal_text_drag_active = false;
}

/// Clears modal caret-selection gestures when the native window loses focus.
pub fn blurPaletteModalTextInput(state: *runtime.AppState) void {
    blurModalTextInput(state);
}

fn modalOffsetForClickX(value: []const u8, font_size: f32, rel: f32) usize {
    if (value.len == 0 or rel <= 0.0) return 0;
    const total = runtime.paletteUiTextPrefixWidth(value, font_size, value.len);
    if (rel >= total) return value.len;
    var i: usize = 0;
    while (i < value.len) {
        const step = std.unicode.utf8ByteSequenceLength(value[i]) catch 1;
        const next = @min(i + step, value.len);
        const w_before = runtime.paletteUiTextPrefixWidth(value, font_size, i);
        const w_after = runtime.paletteUiTextPrefixWidth(value, font_size, next);
        if (w_after > rel) {
            return if (rel - w_before <= w_after - rel) i else next;
        }
        i = next;
    }
    return value.len;
}

fn maskedRuntimeCredential(buffer: *[4096]u8, len: usize) []const u8 {
    const masked_len = @min(len, buffer.len);
    @memset(buffer[0..masked_len], '*');
    return buffer[0..masked_len];
}

fn focusedMetricOffsetForClickX(
    state: *runtime.AppState,
    value: []const u8,
    font_size: f32,
    rel: f32,
) usize {
    if (!isSecretModalFocus(state, state.palette_modal_text_focus)) {
        return modalOffsetForClickX(value, font_size, rel);
    }
    var masked: [4096]u8 = undefined;
    return modalOffsetForClickX(maskedRuntimeCredential(&masked, value.len), font_size, rel);
}

fn isModalWordChar(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_' or b == '-' or b == '.';
}

fn modalWordBoundsAt(value: []const u8, offset: usize) ModalSelectionRange {
    if (value.len == 0) return .{ .start = 0, .end = 0 };
    var start = @min(offset, value.len);
    var end = start;
    while (start > 0 and isModalWordChar(value[start - 1])) start -= 1;
    while (end < value.len and isModalWordChar(value[end])) end += 1;
    if (start == end and end < value.len) end += 1;
    return .{ .start = start, .end = end };
}

fn focusedValue(state: *runtime.AppState) []const u8 {
    return switch (state.palette_modal_text_focus) {
        .project_rename => state.renameInput(),
        .bug_report_description => state.bug_report.description(),
        .thread_import => state.threadImportThreadId(),
        .cookie_import_search => state.cookie_import.searchQuery(),
        .commit_message => if (state.commitSheet()) |sheet| sheet.message() else &[_]u8{},
        .project_import_name => state.importProjectNameDraft(),
        .project_import => state.importDirectoryDraft(),
        .runtime_credential => state.runtimeCredentialToken(),
        .runtime_wizard_label => state.runtime_connections.fieldValue(.label),
        .runtime_wizard_host => state.runtime_connections.fieldValue(.host),
        .runtime_wizard_user => state.runtime_connections.fieldValue(.user),
        .runtime_wizard_ssh_port => state.runtime_connections.fieldValue(.ssh_port),
        .runtime_wizard_gateway_port => state.runtime_connections.fieldValue(.gateway_port),
        .runtime_wizard_grant_id => state.runtime_connections.fieldValue(.grant_id),
        .runtime_wizard_pairing_code => state.runtime_connections.fieldValue(.pairing_code),
        .runtime_wizard_device_label => state.runtime_connections.fieldValue(.device_label),
        .runtime_wizard_control_plane_url => state.runtime_connections.fieldValue(.control_plane_url),
        .command_palette => state.commandPaletteQuery(),
        .folder_browser => state.folder_browser.query(),
        .custom_agent_name => state.custom_agent_form.value(.name),
        .custom_agent_command => state.custom_agent_form.value(.command),
        .custom_agent_env => state.custom_agent_form.value(.env),
        .none => &[_]u8{},
    };
}

/// Removes the active selection from the focused modal buffer, returning true
/// if any bytes were deleted. Cursor is left at the selection's start and the
/// anchor is cleared.
fn deleteModalSelection(state: *runtime.AppState) bool {
    const value = focusedValue(state);
    const sel = modalSelectionRange(state, value) orelse {
        clearModalSelection(state);
        return false;
    };
    const buf = focusedBuffer(state) orelse return false;
    const cursor = focusedCursor(state) orelse return false;
    const current_len = std.mem.sliceTo(buf, 0).len;
    const removed = sel.end - sel.start;
    std.mem.copyForwards(u8, buf[sel.start .. current_len - removed], buf[sel.end..current_len]);
    if (isSecretModalFocus(state, state.palette_modal_text_focus)) {
        std.crypto.secureZero(u8, buf[current_len - removed .. current_len]);
    } else {
        buf[current_len - removed] = 0;
    }
    cursor.* = sel.start;
    clearModalSelection(state);
    return true;
}

fn copyModalSelection(state: *runtime.AppState) void {
    const value = focusedValue(state);
    const sel = modalSelectionRange(state, value) orelse return;
    const slice = value[sel.start..sel.end];
    if (slice.len == 0) return;
    const z = state.allocator.dupeSentinel(u8, slice, 0) catch return;
    defer {
        if (isSecretModalFocus(state, state.palette_modal_text_focus)) {
            std.crypto.secureZero(u8, z);
        }
        state.allocator.free(z);
    }
    host.setClipboardText(z) catch |err| {
        runtime.log.warn("failed to copy modal selection: {s}", .{@errorName(err)});
    };
}

fn pasteIntoModal(state: *runtime.AppState) bool {
    if (state.palette_modal_text_focus == .runtime_credential) {
        return pasteIntoRuntimeCredential(state);
    }
    const text = state.readClipboardTextForPaste() orelse return false;
    const secret = isSecretModalFocus(state, state.palette_modal_text_focus);
    defer {
        if (secret) std.crypto.secureZero(u8, text);
        state.allocator.free(text);
    }
    return pasteTextIntoModal(state, text);
}

fn pasteTextIntoModal(state: *runtime.AppState, text: []const u8) bool {
    if (text.len == 0) return false;
    // Wizard fields apply their own per-field filters (hex, digits, URL).
    if (runtime_connections.focusedWizardField(state.palette_modal_text_focus) != null) {
        return handlePaletteTextInput(state, text);
    }
    _ = deleteModalSelection(state);
    // Modal inputs are single-line; strip control chars from pasted text.
    // The commit message is multi-line, so it keeps newlines (tabs become
    // spaces; carriage returns are dropped).
    const multiline = state.palette_modal_text_focus == .commit_message;
    var sanitized: [8192]u8 = undefined;
    var n: usize = 0;
    for (text) |raw| {
        const b: u8 = if (multiline and raw == '\t') ' ' else raw;
        if (b == '\r' or b == '\t') continue;
        if (b == '\n' and !multiline) continue;
        if (n >= sanitized.len) break;
        sanitized[n] = b;
        n += 1;
    }
    if (n == 0) return false;
    const buf = focusedBuffer(state) orelse return false;
    const cursor = focusedCursor(state) orelse return false;
    _ = insertIntoZBuffer(buf, cursor, sanitized[0..n]);
    clearModalSelection(state);
    return true;
}

fn readRuntimeCredentialClipboard(state: *runtime.AppState) ?[]u8 {
    const text = (host.getClipboardText(state.allocator) catch |err| {
        runtime.log.warn("failed to read runtime credential clipboard text: {s}", .{@errorName(err)});
        return null;
    }) orelse return null;
    defer {
        std.crypto.secureZero(u8, text);
        state.allocator.free(text);
    }
    const max_raw_bytes = state.runtimeCredentialTokenBuffer().len - 1;
    return state.allocator.dupe(u8, text[0..@min(text.len, max_raw_bytes)]) catch null;
}

fn insertRuntimeCredentialText(state: *runtime.AppState, text: []const u8) bool {
    var sanitized: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &sanitized);
    var len: usize = 0;
    for (text) |byte| {
        // Runtime bearer tokens are printable ASCII without spaces. Filtering
        // here keeps byte-wise caret and selection boundaries well-defined.
        if (byte < 0x21 or byte > 0x7e) continue;
        if (len >= sanitized.len) break;
        sanitized[len] = byte;
        len += 1;
    }
    if (len == 0) {
        if (modalSelectionRange(state, focusedValue(state)) == null) clearModalSelection(state);
        return true;
    }
    _ = deleteModalSelection(state);
    const inserted = insertIntoZBuffer(
        state.runtimeCredentialTokenBuffer(),
        &state.runtime_credential_token_cursor,
        sanitized[0..len],
    );
    clearModalSelection(state);
    return inserted;
}

fn pasteIntoRuntimeCredential(state: *runtime.AppState) bool {
    const text = readRuntimeCredentialClipboard(state) orelse return false;
    defer {
        std.crypto.secureZero(u8, text);
        state.allocator.free(text);
    }
    return insertRuntimeCredentialText(state, text);
}

fn moveModalCursorWithShift(state: *runtime.AppState, target: usize, shift: bool) bool {
    const cursor = focusedCursor(state) orelse return false;
    if (shift) {
        if (state.modal_text_selection_anchor == null) {
            state.modal_text_selection_anchor = cursor.*;
        }
    } else {
        clearModalSelection(state);
    }
    cursor.* = target;
    return true;
}

fn snapPixelRect(rect: palette.Rect) palette.Rect {
    const left = @round(rect.x);
    const top = @round(rect.y);
    return .{ .x = left, .y = top, .w = @round(rect.x + rect.w) - left, .h = @round(rect.y + rect.h) - top };
}

fn pointInRect(x: f32, y: f32, rect: palette.Rect) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

pub fn handlePaletteMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool, clicks: u8) bool {
    if (!down) {
        if (state.modal_text_drag_active) {
            state.modal_text_drag_active = false;
            if (modalSelectionRange(state, focusedValue(state)) == null) {
                clearModalSelection(state);
            }
        }
        settings_modal.endBrowserScrollSpeedDrag(state);
    }
    if (state.palette_modal_hits.items.len == 0) return false;
    var i = state.palette_modal_hits.items.len;
    while (i > 0) {
        i -= 1;
        const hit = state.palette_modal_hits.items[i];
        if (!pointInRect(x, y, hit.rect)) continue;
        if (hit.action == .project_import_browse) {
            runtime.log.info("workspace import browse hit down={} x={d:.1} y={d:.1}", .{ down, x, y });
            if (!down) state.requestBrowseForProjectDirectory();
            return true;
        }
        if (!down) return true;
        if (state.settings_controller.modal_visible) settings_modal.noteClickedHit(hit.action, hit.index);
        if (state.commitSheetOpen()) commit_sheet.noteClickedHit(hit.action, hit.index);
        if (rewind_sheet.isOpen(state)) rewind_sheet.noteClickedHit(state, hit.action, hit.index);
        if (bug_report_sheet.isOpen(state)) bug_report_sheet.noteClickedHit(state, hit.action, hit.index);
        switch (hit.action) {
            .mcp_onboarding_not_now,
            .mcp_onboarding_enable,
            .folder_access_skip,
            .folder_access_primary,
            .folder_access_row,
            .folder_access_full_disk,
            .provider_onboarding_close,
            .provider_onboarding_recheck,
            .provider_onboarding_open_guide,
            .provider_onboarding_action,
            .provider_onboarding_copy,
            .provider_setup_back,
            => onboarding_modal.clickHit(state, hit.action, hit.index),
            .image_close => state.closeImageModal(),
            .image_zoom_out => state.adjustImageModalZoom(-1),
            .image_zoom_in => state.adjustImageModalZoom(1),
            .image_pan_canvas => state.beginImageModalPan(x, y),
            .project_rename_cancel => state.cancelProjectRename(),
            .project_rename_submit => state.finishProjectRename(),
            .transcript_close => state.closeTranscriptSelectionModal(),
            .thread_import_refresh => state.refreshThreadImportList(),
            .thread_import_cancel => state.cancelThreadImport(),
            .thread_import_submit => state.importSelectedThread(),
            .thread_import_select => state.selectThreadImport(hit.index),
            .cookie_import_source_select => state.selectCookieImportSource(hit.index),
            .cookie_import_domain_toggle => state.toggleCookieImportDomain(hit.index),
            .cookie_import_select_all => state.toggleCookieImportSelectAll(),
            .cookie_import_cancel => state.cancelCookieImport(),
            .cookie_import_submit => state.submitCookieImport(),
            .handoff_cancel => state.cancelHandoff(),
            .handoff_prepare => state.prepareHandoffTarget(),
            .handoff_menu_toggle => handoff_sheet.toggleMenu(state, hit.index),
            .handoff_menu_option => handoff_sheet.applyMenuOption(state, hit.index),
            .handoff_menu_close => state.setHandoffMenu(null),
            .handoff_preview_toggle => state.toggleHandoffPreview(),
            .rewind_earlier => rewind_controller.rewindStepTarget(state, -1),
            .rewind_later => rewind_controller.rewindStepTarget(state, 1),
            .rewind_file_toggle => rewind_controller.toggleRewindFile(state, hit.index),
            .rewind_put_back => rewind_controller.toggleRewindPutBack(state),
            .rewind_conversation_only => rewind_controller.rewindConversationOnly(state),
            .rewind_cancel => state.cancelRewind(),
            .rewind_apply => rewind_controller.applyRewind(state),
            .bug_report_control => {
                blurModalTextInput(state);
                bug_report_sheet.applyControl(state, hit.index);
            },
            .bug_report_describe_input => focusModalInput(state, .bug_report_description, hit.rect, x, clicks),
            .project_import_browse => unreachable,
            .project_import_submit => {
                state.importProjectFromInput() catch |err| {
                    runtime.log.warn("workspace import failed: {s}", .{@errorName(err)});
                    state.setSidebarNotice("Could not add that directory path.");
                };
            },
            .project_import_create_dir => {
                state.createProjectDirectoryFromInput() catch |err| {
                    runtime.log.warn("workspace directory creation failed: {s}", .{@errorName(err)});
                    state.setSidebarNotice("Could not create that directory path.");
                };
            },
            .project_import_cancel => state.cancelProjectImport(),
            .runtime_credential_cancel => state.cancelRuntimeCredentialModal(),
            .runtime_credential_submit => state.submitRuntimeCredential(),
            .runtime_credential_input => focusModalInput(state, .runtime_credential, hit.rect, x, clicks),
            .runtime_trust_cancel => state.cancelRuntimeTrust(),
            .runtime_trust_confirm => state.confirmRuntimeTrust(),
            .runtime_wizard_cancel => state.cancelRuntimeConnectionWizard(),
            .runtime_wizard_back => state.runtimeConnectionWizardBack(),
            .runtime_wizard_submit => state.submitRuntimeConnectionWizard(),
            .runtime_wizard_connect => state.runtimeConnectionWizardConnect(),
            .runtime_wizard_done => state.cancelRuntimeConnectionWizard(),
            .runtime_wizard_method => state.chooseRuntimeWizardMethod(@fromBackingInt(@intCast(@min(hit.index, @typeInfo(runtime_connections.WizardMethod).@"enum".field_names.len - 1)))),
            .runtime_wizard_select => state.selectRuntimeWizardConnectRuntime(hit.index),
            .runtime_wizard_nearby => {
                state.runtime_connections.method_focus_visible = false;
                state.connectNearbyMachine(hit.index);
            },
            .runtime_wizard_rescan => state.rescanNearbyMachines(),
            .pairing_approval_allow => {
                state.pairing_approvals.focus_visible = false;
                state.decidePairingApproval(true);
            },
            .pairing_approval_deny => {
                state.pairing_approvals.focus_visible = false;
                state.decidePairingApproval(false);
            },
            .pairing_approval_preset => {
                state.pairing_approvals.focus = .presets;
                state.pairing_approvals.focus_visible = false;
                state.pairing_approvals.selectPreset(pairing_approvals.PRESETS[@min(hit.index, pairing_approvals.PRESETS.len - 1)]);
                state.markDirty();
            },
            .pairing_approval_remember => {
                state.pairing_approvals.focus = .remember;
                state.pairing_approvals.focus_visible = false;
                state.togglePairingApprovalRemember();
            },
            .runtime_wizard_input => focusModalInput(state, runtimeWizardFocusForIndex(hit.index), hit.rect, x, clicks),
            .settings_runtime_action => settings_modal.applyRuntimeAction(state, hit.index),
            .settings_phone_action => settings_modal.applyPhoneAction(state, hit.index),
            .settings_cancel, .settings_close, .settings_save => state.closeSettingsPanel(),
            .settings_category => settings_modal.applySettingsCategory(state, hit.index),
            .settings_open_option => settings_modal.applyOpenActionOption(state, hit.index),
            .workspace_settings_folders => state.openWorkspaceFolders(),
            .workspace_folder_add => state.addWorkspaceFolder(),
            .workspace_folder_remove => state.changeWorkspaceFolder(hit.index, true),
            .workspace_folder_default => state.changeWorkspaceFolder(hit.index, false),
            .workspace_folder_home_default => state.changeWorkspaceFolder(null, false),
            .workspace_folder_config => state.openWorkspaceFolderConfig(),
            .workspace_settings_close => state.closeWorkspaceSettings(),
            .workspace_settings_option => state.applyWorkspaceSettingsOption(hit.index),
            .workspace_settings_icon => state.applyWorkspaceSettingsIdentity(.{ .icon = @intCast(@min(hit.index, workspace_identity.ICON_COUNT - 1)) }),
            .workspace_settings_color => state.applyWorkspaceSettingsIdentity(.{ .color = @intCast(@min(hit.index, workspace_identity.COLOR_COUNT - 1)) }),
            .workspace_settings_identity_auto => state.applyWorkspaceSettingsIdentity(.reset),
            .workspace_settings_manage => state.openManageConnectionsFromWorkspaceSettings(),
            .workspace_settings_scroll_scope => state.applyWorkspaceSettingsScrollScope(hit.index != 0),
            .workspace_settings_scroll_mode => {
                const mode: app_config.WorkspaceScrollMode = switch (hit.index) {
                    0 => .automatic,
                    1 => .always,
                    else => .disabled,
                };
                state.applyWorkspaceSettingsScrollMode(mode);
            },
            .workspace_settings_scroll_threshold_dec => {
                const current = state.settings_controller.draft.workspace_scroll_threshold;
                if (current > app_config.MIN_WORKSPACE_SCROLL_THRESHOLD) {
                    state.applyWorkspaceSettingsScrollThreshold(current - 1);
                }
            },
            .workspace_settings_scroll_threshold_inc => {
                const current = state.settings_controller.draft.workspace_scroll_threshold;
                if (current < app_config.MAX_WORKSPACE_SCROLL_THRESHOLD) {
                    state.applyWorkspaceSettingsScrollThreshold(current + 1);
                }
            },
            .settings_control => settings_modal.applyControlAt(state, hit.index, hit.rect, x),
            .settings_theme_option => settings_modal.applyThemeOption(state, hit.index),
            .settings_title_provider_option => settings_modal.applyChatTitleProviderOption(state, hit.index),
            .settings_title_model_option => settings_modal.applyChatTitleModelOption(state, hit.index),
            .settings_new_chat_provider_option => settings_modal.applyNewChatProviderOption(state, hit.index),
            .settings_new_chat_model_option => settings_modal.applyNewChatModelOption(state, hit.index),
            .settings_new_chat_reasoning_option => settings_modal.applyNewChatReasoningOption(state, hit.index),
            .settings_commit_option => settings_modal.applyCommitMenuOption(state, hit.index),
            .modal_dismiss => dismissTopModal(state),
            .modal_block => {
                blurModalTextInput(state);
                settings_modal.closeDropdowns(state);
            },
            .project_rename_input => focusModalInput(state, .project_rename, hit.rect, x, clicks),
            .thread_import_input => focusModalInput(state, .thread_import, hit.rect, x, clicks),
            .cookie_import_search_input => focusModalInput(state, .cookie_import_search, hit.rect, x, clicks),
            .commit_sheet_control => {
                blurModalTextInput(state);
                commit_sheet.applyControl(state, hit.index);
            },
            .commit_sheet_file_toggle => state.commitSheetToggleFile(hit.index),
            .commit_sheet_file_expand => state.commitSheetToggleExpanded(hit.index),
            .commit_sheet_hunk_toggle => commit_sheet.applyHunkToggle(state, hit.index),
            .commit_sheet_message_input => commit_sheet.focusMessageAt(state, x, y, clicks),
            .project_import_name_input => focusModalInput(state, .project_import_name, hit.rect, x, clicks),
            .project_import_input => focusModalInput(state, .project_import, hit.rect, x, clicks),
            .command_palette_input => focusModalInput(state, .command_palette, hit.rect, x, clicks),
            .command_palette_row => command_palette.activateRow(state, hit.index, false),
            .command_palette_action_row => command_palette.runActionRow(state, hit.index),
            .command_palette_row_settings => command_palette.openRowWorkspaceSettings(state, hit.index),
            .issue_palette_filter,
            .issue_palette_repo,
            .issue_palette_refresh,
            .issue_palette_retry,
            .issue_palette_settings,
            .issue_palette_row_actions,
            => command_palette.activateIssueControl(state, hit.action, hit.index),
            .folder_browser_input => focusModalInput(state, .folder_browser, hit.rect, x, clicks),
            .custom_agent_input => focusModalInput(state, custom_agent_form_ui.focusForInput(hit.index), hit.rect, x, clicks),
            .custom_agent_block => {},
            .custom_agent_cancel, .custom_agent_save => custom_agent_form_ui.handleClick(state, hit.action),
            .settings_custom_agent_add => custom_agent_form_state.openAdd(state),
            .settings_custom_agent_edit => custom_agent_form_state.openEdit(state, hit.index),
            .settings_custom_agent_remove => custom_agent_form_state.remove(state, hit.index),
            .folder_browser_block,
            .folder_browser_row,
            .folder_browser_place,
            .folder_browser_crumb,
            .folder_browser_up,
            .folder_browser_hidden,
            .folder_browser_cancel,
            .folder_browser_select,
            .folder_browser_managed,
            => folder_browser.handleClick(state, hit.action, hit.index, clicks),
        }
        return true;
    }
    return true;
}

/// Click into a modal text field: place the cursor at the click x, set the
/// selection anchor, and prime a drag. Double-click selects the word under
/// the pointer; triple-click selects all.
/// Text inset that a modal field draws with, so clicks and drags land on the
/// same character as the drawn caret and selection.
fn modalInputTextInset(focus: runtime.PaletteModalTextFocus) f32 {
    return switch (focus) {
        .command_palette => command_palette.searchTextInset(),
        else => theme.scaledUi(10.0),
    };
}

fn focusModalInput(state: *runtime.AppState, focus: runtime.PaletteModalTextFocus, rect: palette.Rect, x: f32, clicks: u8) void {
    if (state.palette_modal_text_focus != focus) {
        state.palette_modal_text_focus = focus;
        clearModalSelection(state);
    }
    const value = focusedValue(state);
    const font_size = theme.scaledUi(14.0);
    const text_x = rect.x + modalInputTextInset(focus);
    const rel = @max(x - text_x, 0.0);
    const offset = focusedMetricOffsetForClickX(state, value, font_size, rel);
    const cursor = focusedCursor(state) orelse return;
    if (clicks >= 3) {
        state.modal_text_selection_anchor = 0;
        cursor.* = value.len;
        state.modal_text_drag_active = false;
    } else if (clicks == 2) {
        const bounds = modalWordBoundsAt(value, offset);
        state.modal_text_selection_anchor = bounds.start;
        cursor.* = bounds.end;
        state.modal_text_drag_active = false;
    } else {
        cursor.* = offset;
        state.modal_text_selection_anchor = offset;
        state.modal_text_drag_active = true;
    }
}

/// Routes modal pointer motion and reports whether the workspace is occluded.
pub fn handlePaletteMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    if (settings_modal.updateBrowserScrollSpeedDrag(state, x)) return true;
    if (state.updateImageModalPan(x, y)) return true;
    if (state.modal_text_drag_active and state.palette_modal_text_focus == .commit_message) {
        commit_sheet.dragMessageTo(state, x, y);
    } else if (state.modal_text_drag_active and state.palette_modal_text_focus != .none) {
        const value = focusedValue(state);
        const rect = state.modal_text_input_rect;
        if (rect.w > 0.0) {
            const text_x = rect.x + modalInputTextInset(state.palette_modal_text_focus);
            const rel = @max(x - text_x, 0.0);
            const offset = focusedMetricOffsetForClickX(state, value, state.modal_text_input_font_size, rel);
            if (focusedCursor(state)) |cursor| cursor.* = offset;
        }
    }
    return state.palette_modal_hits.items.len > 0;
}

/// True while any Palette modal owns pointer input for the window.
pub fn hasPaletteModal(state: *const runtime.AppState) bool {
    return state.palette_modal_hits.items.len > 0;
}

pub fn handlePaletteTextInput(state: *runtime.AppState, text: []const u8) bool {
    // A pairing request appears by itself and leaves the focus in the field
    // below it.
    if (pairingApprovalOpen(state)) return true;
    if (onboarding_modal.handleTextInput(state, text)) return true;
    if (state.palette_modal_text_focus == .none) {
        // The trust modal intentionally has no editable field, and clicking
        // credential-modal chrome blurs its field. Both still own text input:
        // an SDL text_input paired with an already-consumed key-down must not
        // fall through into the obscured composer, browser, or terminal.
        // The same goes for every other layer that owns the keys (the
        // Companion composer behind the settings scrim may still hold focus).
        return paletteModalOpen(state);
    }
    if (state.palette_modal_text_focus == .runtime_credential) {
        return insertRuntimeCredentialText(state, text);
    }
    _ = deleteModalSelection(state);
    return switch (state.palette_modal_text_focus) {
        .project_rename => insertIntoZBuffer(state.renameBuffer(), &state.project_rename_cursor, text),
        .thread_import => insertIntoZBuffer(state.threadImportThreadIdBuffer(), &state.thread_import_cursor, text),
        .cookie_import_search => insertIntoZBuffer(state.cookie_import.searchBuffer(), &state.cookie_import.search_cursor, text),
        .commit_message => if (state.commitSheet()) |sheet| (sheet.locked() or insertIntoZBuffer(sheet.messageBuffer(), &sheet.message_cursor, text)) else false,
        .project_import_name => insertIntoZBuffer(state.importProjectNameBuffer(), &state.project_import_name_cursor, text),
        .project_import => insertIntoZBuffer(state.importPathBuffer(), &state.project_import_cursor, text),
        .bug_report_description => blk: {
            // Single-line field: a pasted line break becomes a space.
            var sanitized: [600]u8 = undefined;
            var len: usize = 0;
            for (text) |byte| {
                if (len >= sanitized.len) break;
                sanitized[len] = if (byte < 0x20 or byte == 0x7f) ' ' else byte;
                len += 1;
            }
            break :blk insertIntoZBuffer(state.bug_report.descriptionBuffer(), &state.bug_report.description_cursor, sanitized[0..len]);
        },
        .runtime_credential => unreachable,
        .runtime_wizard_label, .runtime_wizard_host, .runtime_wizard_user, .runtime_wizard_device_label, .runtime_wizard_control_plane_url => blk: {
            // Single-line fields: strip control characters so a pasted
            // "host\n" cannot smuggle a line break into a profile.
            var sanitized: [runtime_connections.URL_CAPACITY]u8 = undefined;
            var len: usize = 0;
            for (text) |byte| {
                if (byte < 0x20 or byte == 0x7f) continue;
                if (len >= sanitized.len) break;
                sanitized[len] = byte;
                len += 1;
            }
            const field: runtime_connections.WizardField = switch (state.palette_modal_text_focus) {
                .runtime_wizard_label => .label,
                .runtime_wizard_host => .host,
                .runtime_wizard_device_label => .device_label,
                .runtime_wizard_control_plane_url => .control_plane_url,
                else => .user,
            };
            break :blk insertIntoZBuffer(state.runtime_connections.fieldBuffer(field), state.runtime_connections.fieldCursor(field), sanitized[0..len]);
        },
        .runtime_wizard_grant_id, .runtime_wizard_pairing_code => blk: {
            // Both values are canonical lowercase hex; fold case and drop
            // everything else so a copied "Grant: AB12…" pastes cleanly. The
            // scratch copy is zeroed because it may hold the pairing code.
            var hex: [runtime_connections.PAIRING_CODE_CAPACITY]u8 = undefined;
            defer std.crypto.secureZero(u8, &hex);
            var len: usize = 0;
            for (text) |byte| {
                const lower = std.ascii.toLower(byte);
                if (!std.ascii.isHex(lower)) continue;
                if (len >= hex.len) break;
                hex[len] = lower;
                len += 1;
            }
            const field: runtime_connections.WizardField = if (state.palette_modal_text_focus == .runtime_wizard_grant_id) .grant_id else .pairing_code;
            break :blk insertIntoZBuffer(state.runtime_connections.fieldBuffer(field), state.runtime_connections.fieldCursor(field), hex[0..len]);
        },
        .runtime_wizard_ssh_port, .runtime_wizard_gateway_port => blk: {
            var digits: [runtime_connections.PORT_CAPACITY]u8 = undefined;
            const filtered = runtime_connections.filterPortText(text, &digits);
            const field: runtime_connections.WizardField = if (state.palette_modal_text_focus == .runtime_wizard_ssh_port) .ssh_port else .gateway_port;
            break :blk insertIntoZBuffer(state.runtime_connections.fieldBuffer(field), state.runtime_connections.fieldCursor(field), filtered);
        },
        .command_palette => blk: {
            const inserted = insertIntoZBuffer(state.commandPaletteQueryBuffer(), &state.command_controller.cursor, text);
            state.markDirty();
            break :blk inserted;
        },
        .folder_browser => blk: {
            // Single-line path/filter: drop control characters from pastes.
            var sanitized: [256]u8 = undefined;
            var len: usize = 0;
            for (text) |byte| {
                if (byte < 0x20 or byte == 0x7f) continue;
                if (len == sanitized.len) break;
                sanitized[len] = byte;
                len += 1;
            }
            const inserted = insertIntoZBuffer(state.folder_browser.queryBuffer(), &state.folder_browser.cursor, sanitized[0..len]);
            state.markDirty();
            break :blk inserted;
        },
        .custom_agent_name, .custom_agent_command, .custom_agent_env => blk: {
            // Single-line fields: pasted newlines become spaces (env pairs
            // and command words are whitespace-separated).
            const field = custom_agent_form_state.focusedField(state.palette_modal_text_focus).?;
            var sanitized: [1024]u8 = undefined;
            var len: usize = 0;
            for (text) |byte| {
                if (len == sanitized.len) break;
                if (byte == '\n' or byte == '\r' or byte == '\t') {
                    sanitized[len] = ' ';
                } else if (byte < 0x20 or byte == 0x7f) {
                    continue;
                } else {
                    sanitized[len] = byte;
                }
                len += 1;
            }
            const form = &state.custom_agent_form;
            form.notice = "";
            const inserted = insertIntoZBuffer(form.buffer(field), form.cursor(field), sanitized[0..len]);
            state.markDirty();
            break :blk inserted;
        },
        .none => false,
    };
}

pub fn handlePaletteKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    const has_modal_open = paletteModalOpen(state);
    if (!has_modal_open) return false;
    if (handlePairingApprovalKeyDown(state, event)) return true;
    // Runtime Trust keyboard focus: Tab/Left/Right focuses Cancel vs Trust with
    // a visible ring; Enter/Space runs only the focused button (never auto-trusts).
    if (state.runtimeTrustProposal() != null) {
        switch (event.key) {
            .escape => {
                runtime_trust_focus = .none;
                state.cancelRuntimeTrust();
            },
            .tab, .left, .right => {
                runtime_trust_focus = switch (runtime_trust_focus) {
                    .none => if (event.key == .left or (event.key == .tab and event.mod.shift)) .confirm else .cancel,
                    .cancel => .confirm,
                    .confirm => .cancel,
                };
            },
            .@"return", .kp_enter, .space => switch (runtime_trust_focus) {
                .cancel => {
                    runtime_trust_focus = .none;
                    state.cancelRuntimeTrust();
                },
                .confirm => {
                    runtime_trust_focus = .none;
                    state.confirmRuntimeTrust();
                },
                .none => {},
            },
            else => {},
        }
        state.markDirty();
        return true;
    }
    runtime_trust_focus = .none;
    // The custom agent form sits above the settings modal that opened it.
    if (state.custom_agent_form.open) {
        if (custom_agent_form_ui.handleKeyDown(state, event)) return true;
    }
    // The folder browser sits above the modal that opened it.
    if (state.folder_browser.open and
        !state.runtimeCredentialModalOpen() and
        state.runtimeTrustProposal() == null)
    {
        if (folder_browser.handleKeyDown(state, event)) return true;
    }
    if (runtimeWizardOwnsKeys(state)) {
        if (state.runtime_connections.wizard_step == .pair_confirm) {
            switch (event.key) {
                .escape => {
                    pair_confirm_focus = .none;
                    state.cancelRuntimeConnectionWizard();
                    return true;
                },
                .tab, .left, .right => {
                    const backwards = event.key == .left or (event.key == .tab and event.mod.shift);
                    pair_confirm_focus = switch (pair_confirm_focus) {
                        .none => if (backwards) .confirm else .cancel,
                        .cancel => if (backwards) .confirm else .reject,
                        .reject => if (backwards) .cancel else .confirm,
                        .confirm => if (backwards) .reject else .cancel,
                    };
                    state.markDirty();
                    return true;
                },
                .@"return", .kp_enter, .space => {
                    switch (pair_confirm_focus) {
                        .cancel => {
                            pair_confirm_focus = .none;
                            state.cancelRuntimeConnectionWizard();
                        },
                        .reject => {
                            pair_confirm_focus = .none;
                            state.runtimeConnectionWizardConnect();
                        },
                        .confirm => {
                            pair_confirm_focus = .none;
                            state.submitRuntimeConnectionWizard();
                        },
                        .none => {},
                    }
                    state.markDirty();
                    return true;
                },
                else => {},
            }
        } else {
            pair_confirm_focus = .none;
        }
        if (state.runtime_connections.wizard_step == .method) switch (event.key) {
            .tab, .down, .up => {
                state.cycleRuntimeWizardMethodFocus(event.key == .up or (event.key == .tab and event.mod.shift));
                return true;
            },
            .@"return", .kp_enter, .space => {
                state.activateRuntimeWizardMethodFocus();
                return true;
            },
            else => {},
        };
        switch (event.key) {
            .tab => {
                state.cycleRuntimeWizardField(event.mod.shift);
                state.markDirty();
                return true;
            },
            .@"return", .kp_enter => {
                switch (state.runtime_connections.wizard_step) {
                    .form, .pair_grant, .connect_setup => state.submitRuntimeConnectionWizard(),
                    // Enter obeys the same gate as the drawn middle button:
                    // with no recovery action it activates the visible Done
                    // control and never a hidden connect/pair path.
                    .testing => if (wizardTestingActionable(state))
                        state.runtimeConnectionWizardConnect()
                    else
                        state.cancelRuntimeConnectionWizard(),
                    .approval_wait => if (runtime_connections.nearbyApprovalRetryable(&state.runtime_connections)) state.submitRuntimeConnectionWizard(),
                    // Identity confirmation and method choice need a click:
                    // a stray Enter must not adopt a runtime identity.
                    .method, .pair_confirm => {},
                }
                return true;
            },
            else => {},
        }
    }
    // Palette-owned navigation/activation keys; editing keys fall through to
    // the shared modal text path below.
    if (state.command_controller.open and command_palette.handleKeyDown(state, event)) return true;
    if (state.handoff_controller.sheet_open and handoff_sheet.handleKeyDown(state, event)) return true;
    if (rewind_sheet.isOpen(state) and !state.settings_controller.modal_visible and !state.command_controller.open and rewind_sheet.handleKeyDown(state, event)) return true;
    if (state.settings_controller.modal_visible and
        !state.runtimeCredentialModalOpen() and
        state.runtimeTrustProposal() == null and
        !state.workspaceSettingsOpen() and
        !state.runtime_connections.wizard_open and
        !state.command_controller.open and
        !state.folder_browser.open and
        !state.custom_agent_form.open and
        settings_modal.handleKeyDown(state, event)) return true;
    if (commitSheetOwnsKeys(state) and handleCommitSheetKeyDown(state, event)) return true;
    if (bug_report_sheet.ownsInput(state) and bug_report_sheet.handleKeyDown(state, event)) return true;
    // Workspace Settings keyboard ownership: it has no editable field, so
    // with no higher-priority modal above it Escape closes through the shared
    // dismiss path and every other key is consumed — Enter, Backspace, and
    // shortcuts must not fall through to the obscured composer, browser, or
    // terminal, and rows stay mouse-activated only.
    if (state.workspaceSettingsOpen() and
        !state.runtimeCredentialModalOpen() and
        state.runtimeTrustProposal() == null and
        !state.runtime_connections.wizard_open and
        !state.command_controller.open)
    {
        if (event.key == .escape) dismissTopModal(state);
        return true;
    }
    // Onboarding dialogs: Tab focus, selection copy, and their setup
    // terminal; they consume every key while on top (never while Settings or a
    // higher modal is open above them).
    if (!state.settings_controller.modal_visible and
        !state.workspaceSettingsOpen() and
        !state.runtime_connections.wizard_open and
        !state.command_controller.open and
        !state.folder_browser.open and
        !state.custom_agent_form.open and
        !state.runtimeCredentialModalOpen() and
        state.runtimeTrustProposal() == null and
        onboarding_modal.handleKeyDown(state, event)) return true;
    const primary = event.mod.primary();
    const shift = event.mod.shift;
    switch (event.key) {
        .escape => {
            dismissTopModal(state);
            return true;
        },
        .@"return", .kp_enter => {
            if (state.runtimeCredentialModalOpen()) {
                state.submitRuntimeCredential();
                return true;
            }
            if (state.runtimeTrustProposal() != null) {
                // Trust appears asynchronously after a handshake. Do not let
                // an Enter intended for the obscured composer approve a new
                // identity; confirmation requires the explicit modal button.
                return true;
            }
            if (state.settings_controller.provider_onboarding_visible) {
                state.recheckProviderReadiness();
                return true;
            }
            if (state.settings_controller.mcp_onboarding_visible) {
                state.completeMcpOnboarding(true);
                return true;
            }
            if (state.settings_controller.folder_access_onboarding_visible) {
                onboarding_modal.activatePrimary(state);
                return true;
            }
            if (state.palette_modal_text_focus == .project_rename) {
                state.finishProjectRename();
                return true;
            }
            if (state.palette_modal_text_focus == .thread_import) {
                state.importSelectedThread();
                return true;
            }
            if (state.cookie_import.open) {
                state.submitCookieImport();
                return true;
            }
            if (state.palette_modal_text_focus == .project_import or state.palette_modal_text_focus == .project_import_name) {
                state.importProjectFromInput() catch |err| {
                    runtime.log.warn("workspace import failed: {s}", .{@errorName(err)});
                    state.setSidebarNotice("Could not add that directory path.");
                };
                return true;
            }
            if (state.handoff_controller.sheet_open) {
                // Enter always prepares with the current (default) choices,
                // even from inside an open select menu.
                state.setHandoffMenu(null);
                state.prepareHandoffTarget();
                return true;
            }
            return false;
        },
        .left => {
            if (state.palette_modal_text_focus == .none) return true;
            const cursor = focusedCursor(state) orelse return true;
            return moveModalCursorWithShift(state, cursor.* -| 1, shift);
        },
        .right => {
            if (state.palette_modal_text_focus == .none) return true;
            const cursor = focusedCursor(state) orelse return true;
            return moveModalCursorWithShift(state, @min(cursor.* + 1, focusedTextLen(state)), shift);
        },
        .home => {
            if (state.palette_modal_text_focus == .none) return true;
            return moveModalCursorWithShift(state, 0, shift);
        },
        .end => {
            if (state.palette_modal_text_focus == .none) return true;
            return moveModalCursorWithShift(state, focusedTextLen(state), shift);
        },
        .backspace => {
            if (state.palette_modal_text_focus == .none) return true;
            if (deleteModalSelection(state)) return true;
            return deleteModalText(state, true);
        },
        .delete => {
            if (state.palette_modal_text_focus == .none) return true;
            if (deleteModalSelection(state)) return true;
            return deleteModalText(state, false);
        },
        .a => {
            if (primary and state.palette_modal_text_focus != .none) {
                const cursor = focusedCursor(state) orelse return true;
                state.modal_text_selection_anchor = 0;
                cursor.* = focusedTextLen(state);
                return true;
            }
            return true;
        },
        .c => {
            if (primary and state.palette_modal_text_focus != .none) {
                copyModalSelection(state);
                return true;
            }
            if (state.transcriptSelectionBuffer()) |text| {
                if (primary) {
                    const clipboard_text = state.allocator.dupeSentinel(u8, text, 0) catch return true;
                    defer state.allocator.free(clipboard_text);
                    host.setClipboardText(clipboard_text) catch |err| {
                        runtime.log.warn("failed to set transcript selection clipboard text: {s}", .{@errorName(err)});
                    };
                    return true;
                }
            }
            return true;
        },
        .x => {
            if (primary and state.palette_modal_text_focus != .none) {
                copyModalSelection(state);
                _ = deleteModalSelection(state);
                return true;
            }
            return true;
        },
        .v => {
            if (primary and state.palette_modal_text_focus != .none) {
                _ = pasteIntoModal(state);
                return true;
            }
            return true;
        },
        else => return true,
    }
}

/// True while Settings' Back/Forward shortcut recorder waits for input.
pub fn settingsShortcutCaptureActive(state: *const runtime.AppState) bool {
    return settings_modal.shortcutCaptureActive(state);
}

/// Hands an extra mouse button to Settings' shortcut recorder.
pub fn captureSettingsShortcutMouseButton(state: *runtime.AppState, button: u8) void {
    settings_modal.captureShortcutMouseButton(state, button);
}

/// True while any Palette modal or sheet is stacked over the workspace.
pub fn paletteModalOpen(state: *const runtime.AppState) bool {
    return pairingApprovalOpen(state) or
        state.runtimeCredentialModalOpen() or
        state.runtimeTrustProposal() != null or
        state.modal_image_path != null or
        state.settings_controller.mcp_onboarding_visible or
        state.settings_controller.folder_access_onboarding_visible or
        state.settings_controller.provider_onboarding_visible or
        state.rename_project_index != null or
        state.transcriptSelectionBuffer() != null or
        state.thread_import_provider != null or
        state.cookie_import.open or
        state.handoff_controller.sheet_open or
        state.rewind_controller.phase != .closed or
        state.bug_report.open() or
        state.commitSheetOpen() or
        state.project_controller.show_creator or
        state.settings_controller.modal_visible or
        state.workspaceSettingsOpen() or
        state.runtime_connections.wizard_open or
        state.command_controller.open or
        state.folder_browser.open or
        state.custom_agent_form.open;
}

/// Closes the visually topmost modal (exact reverse of `renderRoot` z-order).
fn dismissTopModal(state: *runtime.AppState) void {
    if (pairingApprovalOpen(state)) {
        state.decidePairingApproval(false);
        return;
    }
    if (state.runtimeTrustProposal() != null) {
        runtime_trust_focus = .none;
        state.cancelRuntimeTrust();
        return;
    }
    if (state.runtimeCredentialModalOpen()) {
        state.cancelRuntimeCredentialModal();
        return;
    }
    if (state.custom_agent_form.open) {
        custom_agent_form_state.close(state);
        return;
    }
    if (state.folder_browser.open) {
        state.finishFolderBrowser(null);
        return;
    }
    if (state.command_controller.open) {
        state.closeCommandPalette();
        return;
    }
    if (state.runtime_connections.wizard_open) {
        state.cancelRuntimeConnectionWizard();
        return;
    }
    if (state.workspaceSettingsOpen()) {
        state.closeWorkspaceSettings();
        blurModalTextInput(state);
        return;
    }
    if (state.settings_controller.modal_visible) {
        state.cancelSettingsModal();
        blurModalTextInput(state);
        return;
    }
    if (state.settings_controller.provider_onboarding_visible) {
        state.dismissProviderOnboarding();
        blurModalTextInput(state);
        return;
    }
    if (state.settings_controller.mcp_onboarding_visible) {
        state.completeMcpOnboarding(false);
        blurModalTextInput(state);
        return;
    }
    if (state.settings_controller.folder_access_onboarding_visible) {
        state.completeFolderAccessOnboarding();
        blurModalTextInput(state);
        return;
    }
    if (state.bug_report.open()) {
        // A submission in flight keeps the sheet up (closeBugReport refuses).
        state.closeBugReport();
        if (!state.bug_report.open()) blurModalTextInput(state);
        return;
    }
    if (state.commitSheetOpen()) {
        // A commit or PR create in flight keeps the sheet up so its result
        // stays visible. (Without a sheet this dismisses the default-branch
        // confirmation.)
        if (state.commitSheet()) |sheet| {
            if (sheet.running()) return;
            // The pull request merge step is a layer of its own: back out.
            if (sheet.kind == .pull_request and sheet.pr.merge_step) {
                state.prSheetCancelMerge();
                return;
            }
        }
        state.closeCommitSheet();
        blurModalTextInput(state);
        return;
    }
    if (state.cookie_import.open) {
        state.cancelCookieImport();
    } else if (state.thread_import_provider != null) {
        state.cancelThreadImport();
    } else if (state.rename_project_index != null) {
        state.cancelProjectRename();
    } else if (state.project_controller.show_creator) {
        state.cancelProjectImport();
    } else if (state.transcriptSelectionBuffer() != null) {
        state.closeTranscriptSelectionModal();
    } else if (state.modal_image_path != null) {
        state.closeImageModal();
    } else if (state.handoff_controller.sheet_open) {
        if (state.handoff_controller.menu != null) {
            state.setHandoffMenu(null);
        } else {
            state.cancelHandoff();
        }
    } else if (state.rewind_controller.phase != .closed) {
        state.cancelRewind();
    }
    blurModalTextInput(state);
}

/// The commit sheet takes keys only when no modal drawn above it is open.
fn commitSheetOwnsKeys(state: *runtime.AppState) bool {
    return state.commitSheetOpen() and
        !state.command_controller.open and
        !state.settings_controller.modal_visible and
        !state.runtimeCredentialModalOpen() and
        state.runtimeTrustProposal() == null and
        !state.runtime_connections.wizard_open;
}

/// Commit-dialog keys: Tab/arrows/Enter/Space move and activate keyboard
/// focus (see commit_sheet.handleKeyDown); Ctrl+Enter runs the primary
/// action, Enter adds a newline in the message, and Up/Down/Home/End follow
/// wrapped lines.
/// Everything else falls through to the shared modal text editing path. In
/// the default-branch confirmation Enter creates a branch and continues.
fn handleCommitSheetKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    // Tab focus, arrows, and Enter/Space on the focused control.
    if (commit_sheet.handleKeyDown(state, event)) return true;
    const sheet = state.commitSheet() orelse {
        if (state.gitQuickConfirm() == null) return false;
        switch (event.key) {
            .@"return", .kp_enter => {
                state.gitQuickContinue(true);
                return true;
            },
            .escape => return false,
            // The confirmation is modal: other keys go nowhere.
            else => return true,
        }
    };
    const primary = event.mod.primary();
    const shift = event.mod.shift;
    const editing = state.palette_modal_text_focus == .commit_message;
    switch (event.key) {
        .@"return", .kp_enter => {
            if (primary) {
                if (sheet.phase == .ready and !sheet.locked()) state.commitSheetCommit(false);
                return true;
            }
            if (editing and !sheet.locked()) {
                _ = deleteModalSelection(state);
                _ = insertIntoZBuffer(sheet.messageBuffer(), &sheet.message_cursor, "\n");
                clearModalSelection(state);
                state.markDirty();
            }
            return true;
        },
        .up, .down => {
            if (!editing) return true;
            return moveModalCursorWithShift(state, commit_sheet.verticalTarget(state, event.key == .down), shift);
        },
        .home, .end => {
            if (!editing) return true;
            if (primary) return moveModalCursorWithShift(state, if (event.key == .home) 0 else sheet.message().len, shift);
            return moveModalCursorWithShift(state, commit_sheet.lineEdgeTarget(state, event.key == .home), shift);
        },
        else => return false,
    }
}

pub fn updateCommitSheetHover(state: *runtime.AppState, x: f32, y: f32) void {
    commit_sheet.updateHover(state, x, y);
}

pub fn handleCommitSheetWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (!state.commitSheetOpen() or state.settings_controller.modal_visible or state.command_controller.open) return false;
    return commit_sheet.handleWheel(state, width, height, x, y, wheel_y);
}

fn insertIntoZBuffer(buf: [:0]u8, cursor: *usize, text: []const u8) bool {
    const current = std.mem.sliceTo(buf, 0);
    if (text.len == 0 or current.len + text.len >= buf.len) return true;
    const at = @min(cursor.*, current.len);
    std.mem.copyBackwards(u8, buf[at + text.len .. current.len + text.len], buf[at..current.len]);
    @memcpy(buf[at .. at + text.len], text);
    buf[current.len + text.len] = 0;
    cursor.* = at + text.len;
    return true;
}

fn moveModalCursor(state: *runtime.AppState, delta: isize) bool {
    const cursor = focusedCursor(state) orelse return false;
    const len = focusedTextLen(state);
    if (delta < 0) {
        cursor.* -|= 1;
    } else {
        cursor.* = @min(cursor.* + 1, len);
    }
    return true;
}

fn moveModalCursorToEdge(state: *runtime.AppState, start: bool) bool {
    const cursor = focusedCursor(state) orelse return false;
    cursor.* = if (start) 0 else focusedTextLen(state);
    return true;
}

fn deleteModalText(state: *runtime.AppState, backwards: bool) bool {
    const cursor = focusedCursor(state) orelse return false;
    // A read-only or locked field still owns the key.
    const buf = focusedBuffer(state) orelse return true;
    const len = std.mem.sliceTo(buf, 0).len;
    if (backwards) {
        if (cursor.* == 0 or len == 0) {
            clearModalSelection(state);
            return true;
        }
        const at = cursor.* - 1;
        std.mem.copyForwards(u8, buf[at .. len - 1], buf[at + 1 .. len]);
        if (isSecretModalFocus(state, state.palette_modal_text_focus)) {
            std.crypto.secureZero(u8, buf[len - 1 .. len]);
        } else {
            buf[len - 1] = 0;
        }
        cursor.* = at;
    } else {
        if (cursor.* >= len) {
            clearModalSelection(state);
            return true;
        }
        std.mem.copyForwards(u8, buf[cursor.* .. len - 1], buf[cursor.* + 1 .. len]);
        if (isSecretModalFocus(state, state.palette_modal_text_focus)) {
            std.crypto.secureZero(u8, buf[len - 1 .. len]);
        } else {
            buf[len - 1] = 0;
        }
    }
    clearModalSelection(state);
    return true;
}

fn focusedCursor(state: *runtime.AppState) ?*usize {
    return switch (state.palette_modal_text_focus) {
        .project_rename => &state.project_rename_cursor,
        .bug_report_description => &state.bug_report.description_cursor,
        .thread_import => &state.thread_import_cursor,
        .cookie_import_search => &state.cookie_import.search_cursor,
        .commit_message => if (state.commitSheet()) |sheet| &sheet.message_cursor else null,
        .project_import_name => &state.project_import_name_cursor,
        .project_import => &state.project_import_cursor,
        .runtime_credential => &state.runtime_credential_token_cursor,
        .runtime_wizard_label => &state.runtime_connections.label_cursor,
        .runtime_wizard_host => &state.runtime_connections.host_cursor,
        .runtime_wizard_user => &state.runtime_connections.user_cursor,
        .runtime_wizard_ssh_port => &state.runtime_connections.ssh_port_cursor,
        .runtime_wizard_gateway_port => &state.runtime_connections.gateway_port_cursor,
        .runtime_wizard_grant_id => &state.runtime_connections.grant_id_cursor,
        .runtime_wizard_pairing_code => &state.runtime_connections.pairing_code_cursor,
        .runtime_wizard_device_label => &state.runtime_connections.device_label_cursor,
        .runtime_wizard_control_plane_url => &state.runtime_connections.control_plane_url_cursor,
        .command_palette => &state.command_controller.cursor,
        .folder_browser => &state.folder_browser.cursor,
        .custom_agent_name => &state.custom_agent_form.name_cursor,
        .custom_agent_command => &state.custom_agent_form.command_cursor,
        .custom_agent_env => &state.custom_agent_form.env_cursor,
        .none => null,
    };
}

fn focusedBuffer(state: *runtime.AppState) ?[:0]u8 {
    return switch (state.palette_modal_text_focus) {
        .project_rename => state.renameBuffer(),
        .bug_report_description => state.bug_report.descriptionBuffer(),
        .thread_import => state.threadImportThreadIdBuffer(),
        .cookie_import_search => state.cookie_import.searchBuffer(),
        // Locked (a commit or PR in flight) or read-only (the PR URL): select
        // and copy only, so paste, cut and deletes never reach the text.
        .commit_message => if (state.commitSheet()) |sheet| (if (sheet.locked()) null else sheet.messageBuffer()) else null,
        .project_import_name => state.importProjectNameBuffer(),
        .project_import => state.importPathBuffer(),
        .runtime_credential => state.runtimeCredentialTokenBuffer(),
        .runtime_wizard_label => state.runtime_connections.fieldBuffer(.label),
        .runtime_wizard_host => state.runtime_connections.fieldBuffer(.host),
        .runtime_wizard_user => state.runtime_connections.fieldBuffer(.user),
        .runtime_wizard_ssh_port => state.runtime_connections.fieldBuffer(.ssh_port),
        .runtime_wizard_gateway_port => state.runtime_connections.fieldBuffer(.gateway_port),
        .runtime_wizard_grant_id => state.runtime_connections.fieldBuffer(.grant_id),
        .runtime_wizard_pairing_code => state.runtime_connections.fieldBuffer(.pairing_code),
        .runtime_wizard_device_label => state.runtime_connections.fieldBuffer(.device_label),
        .runtime_wizard_control_plane_url => state.runtime_connections.fieldBuffer(.control_plane_url),
        .command_palette => state.commandPaletteQueryBuffer(),
        .folder_browser => state.folder_browser.queryBuffer(),
        .custom_agent_name => state.custom_agent_form.buffer(.name),
        .custom_agent_command => state.custom_agent_form.buffer(.command),
        .custom_agent_env => state.custom_agent_form.buffer(.env),
        .none => null,
    };
}

fn focusedTextLen(state: *runtime.AppState) usize {
    return switch (state.palette_modal_text_focus) {
        .project_rename => state.renameInput().len,
        .bug_report_description => state.bug_report.description().len,
        .thread_import => state.threadImportThreadId().len,
        .cookie_import_search => state.cookie_import.searchQuery().len,
        .commit_message => if (state.commitSheet()) |sheet| sheet.message().len else 0,
        .project_import_name => state.importProjectNameDraft().len,
        .project_import => state.importDirectoryDraft().len,
        .runtime_credential => state.runtimeCredentialToken().len,
        .runtime_wizard_label => state.runtime_connections.fieldValue(.label).len,
        .runtime_wizard_host => state.runtime_connections.fieldValue(.host).len,
        .runtime_wizard_user => state.runtime_connections.fieldValue(.user).len,
        .runtime_wizard_ssh_port => state.runtime_connections.fieldValue(.ssh_port).len,
        .runtime_wizard_gateway_port => state.runtime_connections.fieldValue(.gateway_port).len,
        .runtime_wizard_grant_id => state.runtime_connections.fieldValue(.grant_id).len,
        .runtime_wizard_pairing_code => state.runtime_connections.fieldValue(.pairing_code).len,
        .runtime_wizard_device_label => state.runtime_connections.fieldValue(.device_label).len,
        .runtime_wizard_control_plane_url => state.runtime_connections.fieldValue(.control_plane_url).len,
        .command_palette => state.commandPaletteQuery().len,
        .folder_browser => state.folder_browser.query().len,
        .custom_agent_name => state.custom_agent_form.value(.name).len,
        .custom_agent_command => state.custom_agent_form.value(.command).len,
        .custom_agent_env => state.custom_agent_form.value(.env).len,
        .none => 0,
    };
}

// ---------------------------------------------------------------------------
// Runtime connection wizard (SSH) — layered above the settings modal
// ---------------------------------------------------------------------------

const WizardField = runtime_connections.WizardField;

fn runtimeWizardFocusForIndex(index: usize) runtime.PaletteModalTextFocus {
    const field: WizardField = @fromBackingInt(@intCast(@min(index, @typeInfo(WizardField).@"enum".field_names.len - 1)));
    return switch (field) {
        .label => .runtime_wizard_label,
        .host => .runtime_wizard_host,
        .user => .runtime_wizard_user,
        .ssh_port => .runtime_wizard_ssh_port,
        .gateway_port => .runtime_wizard_gateway_port,
        .grant_id => .runtime_wizard_grant_id,
        .pairing_code => .runtime_wizard_pairing_code,
        .device_label => .runtime_wizard_device_label,
        .control_plane_url => .runtime_wizard_control_plane_url,
    };
}

/// Credential and trust modals stack above the wizard and keep their keys.
fn runtimeWizardOwnsKeys(state: *const runtime.AppState) bool {
    return state.runtime_connections.wizard_open and
        !state.runtimeCredentialModalOpen() and
        state.runtimeTrustProposal() == null and
        !state.command_controller.open;
}

/// Method cards on the chooser step.
const WIZARD_METHOD_COUNT: usize = @typeInfo(runtime_connections.WizardMethod).@"enum".field_names.len;
/// Inventory rows shown on the Connect step before the list is clipped;
/// a count of hidden rows is rendered instead of a scroll surface.
const WIZARD_INVENTORY_VISIBLE_ROWS: usize = 5;
/// Nearby machine rows shown on the method step before clipping.
const WIZARD_NEARBY_VISIBLE_ROWS: usize = 4;

const WizardLayout = struct {
    modal: palette.Rect,
    pad: f32,
    content_w: f32,
    /// Indexed by `WizardField` ordinal; only the current step's fields are
    /// positioned meaningfully.
    fields: [@typeInfo(WizardField).@"enum".field_names.len]palette.Rect,
    methods: [WIZARD_METHOD_COUNT]palette.Rect,
    inventory: [WIZARD_INVENTORY_VISIBLE_ROWS]palette.Rect,
    inventory_y: f32,
    /// Method step: "NEARBY MACHINES" heading, its rows (or status line),
    /// the Refresh link, and the "ADVANCED" heading above SSH.
    nearby_label_y: f32,
    nearby: [WIZARD_NEARBY_VISIBLE_ROWS]palette.Rect,
    nearby_connect: [WIZARD_NEARBY_VISIBLE_ROWS]palette.Rect,
    nearby_status_y: f32,
    rescan: palette.Rect,
    advanced_label_y: f32,
    /// Identity boxes on the pairing confirmation step.
    identity: [2]palette.Rect,
    notice_y: f32,
    buttons: [3]palette.Rect,
    status_y: f32,
};

fn runtimeWizardLayout(state: *const runtime.AppState, width: f32, height: f32) WizardLayout {
    const pad = theme.scaledUi(20.0);
    const modal_w = @min(theme.clampf(width * 0.44, theme.scaledUi(460.0), theme.scaledUi(640.0)), @max(width - pad * 2.0, theme.scaledUi(320.0)));
    const label_h = theme.scaledUi(18.0);
    const input_h = theme.scaledUi(36.0);
    const gap = theme.scaledUi(8.0);
    const row_gap = theme.scaledUi(12.0);
    const button_h = theme.scaledUi(36.0);
    const heading_h = theme.scaledUi(24.0);
    const sub_h = theme.scaledUi(20.0);
    // 56px cards give the title plus a one-line description room to breathe.
    const method_card_h = theme.scaledUi(56.0);
    const inventory_row_h = theme.scaledUi(44.0);
    const identity_box_h = theme.scaledUi(38.0);
    const rc = &state.runtime_connections;
    const step = rc.wizard_step;
    const field_row_h = label_h + input_h + row_gap;
    const status_block_h = theme.scaledUi(60.0);
    const inventory_rows = @min(rc.connect_runtimes.items.len, WIZARD_INVENTORY_VISIBLE_ROWS);
    const hidden_inventory = (rc.connect_runtimes.items.len - inventory_rows) + rc.connect_runtimes_truncated;
    const nearby_rows = @min(runtime_connections.nearbyMachines(rc).len, WIZARD_NEARBY_VISIBLE_ROWS);
    const nearby_row_h = theme.scaledUi(48.0);
    const nearby_h: f32 = if (nearby_rows > 0) @as(f32, @floatFromInt(nearby_rows)) * (nearby_row_h + gap) else sub_h + gap;
    const body_h: f32 = switch (step) {
        .method => label_h + gap + nearby_h + row_gap + @as(f32, @floatFromInt(WIZARD_METHOD_COUNT)) * (method_card_h + row_gap) + label_h + gap,
        .approval_wait => theme.scaledUi(132.0),
        .form => if (rc.wizard_method == .pair)
            (if (rc.wizard_mode == .add) 3.0 * field_row_h else 2.0 * field_row_h)
        else
            4.0 * field_row_h,
        .pair_grant => 3.0 * field_row_h,
        .pair_confirm => 2.0 * (label_h + identity_box_h + row_gap),
        .connect_setup => 2.0 * field_row_h + status_block_h + @as(f32, @floatFromInt(inventory_rows)) * (inventory_row_h + gap) + (if (hidden_inventory > 0) sub_h else 0.0),
        .testing => status_block_h,
    };
    const modal_h = @min(pad + heading_h + gap + sub_h + row_gap + body_h + sub_h + row_gap + button_h + pad, height - pad * 2.0);
    const modal: palette.Rect = .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
    const content_w = modal.w - pad * 2.0;
    var layout: WizardLayout = undefined;
    layout.modal = modal;
    layout.pad = pad;
    layout.content_w = content_w;
    var y = modal.y + pad + heading_h + gap + sub_h + row_gap;
    layout.status_y = y;
    const x = modal.x + pad;
    for (&layout.fields) |*rect| rect.* = .{ .x = x, .y = y, .w = content_w, .h = input_h };
    for (&layout.methods, 0..) |*rect, index| {
        rect.* = .{ .x = x, .y = y + @as(f32, @floatFromInt(index)) * (method_card_h + row_gap), .w = content_w, .h = method_card_h };
    }
    layout.nearby_label_y = y;
    layout.nearby_status_y = y;
    layout.advanced_label_y = y;
    layout.rescan = .{ .x = x, .y = y, .w = 0, .h = 0 };
    for (&layout.nearby, &layout.nearby_connect) |*rect, *connect| {
        rect.* = .{ .x = x, .y = y, .w = content_w, .h = nearby_row_h };
        connect.* = rect.*;
    }
    switch (step) {
        .form => {
            if (rc.wizard_method == .pair) {
                for (rc.visibleFields()) |field| {
                    layout.fields[@backingInt(field)] = .{ .x = x, .y = y + label_h, .w = content_w, .h = input_h };
                    y += field_row_h;
                }
            } else {
                for ([_]WizardField{ .label, .host, .user }) |field| {
                    layout.fields[@backingInt(field)] = .{ .x = x, .y = y + label_h, .w = content_w, .h = input_h };
                    y += field_row_h;
                }
                const half_w = (content_w - theme.scaledUi(10.0)) * 0.5;
                layout.fields[@backingInt(WizardField.ssh_port)] = .{ .x = x, .y = y + label_h, .w = half_w, .h = input_h };
                layout.fields[@backingInt(WizardField.gateway_port)] = .{ .x = x + half_w + theme.scaledUi(10.0), .y = y + label_h, .w = half_w, .h = input_h };
                y += field_row_h;
            }
        },
        .pair_grant => {
            const fields = [_]WizardField{ .grant_id, .pairing_code, .device_label };
            for (fields) |field| {
                layout.fields[@backingInt(field)] = .{ .x = x, .y = y + label_h, .w = content_w, .h = input_h };
                y += field_row_h;
            }
        },
        .pair_confirm => {
            for (&layout.identity) |*rect| {
                rect.* = .{ .x = x, .y = y + label_h, .w = content_w, .h = identity_box_h };
                y += label_h + identity_box_h + row_gap;
            }
        },
        .connect_setup => {
            const fields = [_]WizardField{ .label, .control_plane_url };
            for (fields) |field| {
                layout.fields[@backingInt(field)] = .{ .x = x, .y = y + label_h, .w = content_w, .h = input_h };
                y += field_row_h;
            }
            layout.status_y = y;
            y += status_block_h;
            layout.inventory_y = y;
            // Advance only past drawn rows: the modal height counts visible
            // rows, so reserving every slot pushed the notice (including the
            // empty-inventory explanation) below the modal's clip.
            for (&layout.inventory, 0..) |*rect, index| {
                rect.* = .{ .x = x, .y = y, .w = content_w, .h = inventory_row_h };
                if (index < inventory_rows) y += inventory_row_h + gap;
            }
            if (hidden_inventory > 0) y += sub_h;
        },
        .method => {
            // Nearby machines first, then Verde Cloud and Pairing link, then
            // SSH under "Advanced". Card rects stay indexed by method ordinal.
            layout.nearby_label_y = y;
            const rescan_w = theme.scaledUi(72.0);
            layout.rescan = .{ .x = x + content_w - rescan_w, .y = y - theme.scaledUi(2.0), .w = rescan_w, .h = label_h + theme.scaledUi(4.0) };
            y += label_h + gap;
            layout.nearby_status_y = y;
            const connect_w = theme.scaledUi(92.0);
            for (&layout.nearby, &layout.nearby_connect, 0..) |*rect, *connect, index| {
                rect.* = .{ .x = x, .y = y, .w = content_w, .h = nearby_row_h };
                connect.* = .{ .x = x + content_w - connect_w - theme.scaledUi(8.0), .y = y + theme.scaledUi(8.0), .w = connect_w, .h = nearby_row_h - theme.scaledUi(16.0) };
                if (index < nearby_rows) y += nearby_row_h + gap;
            }
            if (nearby_rows == 0) y += sub_h + gap;
            y += row_gap;
            for (runtime_connections.METHOD_DISPLAY_ORDER) |method| {
                if (method.advanced()) {
                    layout.advanced_label_y = y;
                    y += label_h + gap;
                }
                layout.methods[@backingInt(method)] = .{ .x = x, .y = y, .w = content_w, .h = method_card_h };
                y += method_card_h + row_gap;
            }
        },
        .approval_wait => y += body_h,
        .testing => y += status_block_h,
    }
    layout.notice_y = y;
    const button_y = modal.y + modal.h - pad - button_h;
    const button_gap = theme.scaledUi(10.0);
    const button_w = (content_w - button_gap * 2.0) / 3.0;
    for (0..3) |index| {
        layout.buttons[index] = .{ .x = x + @as(f32, @floatFromInt(index)) * (button_w + button_gap), .y = button_y, .w = button_w, .h = button_h };
    }
    return layout;
}

fn registerRuntimeWizardModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    const rc = &state.runtime_connections;
    if (!rc.wizard_open) return;
    const layout = runtimeWizardLayout(state, width, height);
    // Not dismissible from the scrim: a stray click must not lose the draft.
    registerModalChromeHits(state, width, height, layout.modal, false);
    for (rc.visibleFields()) |field| {
        queueModalHit(state, layout.fields[@backingInt(field)], .runtime_wizard_input, @backingInt(field));
    }
    switch (rc.wizard_step) {
        .method => {
            for (layout.methods, 0..) |rect, index| queueModalHit(state, rect, .runtime_wizard_method, index);
            const nearby = runtime_connections.nearbyMachines(rc);
            for (layout.nearby[0..@min(nearby.len, WIZARD_NEARBY_VISIBLE_ROWS)], 0..) |rect, index| queueModalHit(state, rect, .runtime_wizard_nearby, index);
            if (rc.nearby.phase != .scanning) queueModalHit(state, layout.rescan, .runtime_wizard_rescan, 0);
            queueModalHit(state, layout.buttons[0], .runtime_wizard_cancel, 0);
        },
        .approval_wait => {
            queueModalHit(state, layout.buttons[0], .runtime_wizard_cancel, 0);
            queueModalHit(state, layout.buttons[1], .runtime_wizard_back, 0);
            if (runtime_connections.nearbyApprovalRetryable(rc)) queueModalHit(state, layout.buttons[2], .runtime_wizard_submit, 0);
        },
        .form => {
            queueModalHit(state, layout.buttons[0], .runtime_wizard_cancel, 0);
            if (rc.wizard_mode == .add and rc.wizard_profile_id == null) queueModalHit(state, layout.buttons[1], .runtime_wizard_back, 0);
            queueModalHit(state, layout.buttons[2], .runtime_wizard_submit, 0);
        },
        .pair_grant => {
            queueModalHit(state, layout.buttons[0], .runtime_wizard_cancel, 0);
            queueModalHit(state, layout.buttons[1], .runtime_wizard_back, 0);
            if (!rc.pairing_exchange_started) queueModalHit(state, layout.buttons[2], .runtime_wizard_submit, 0);
        },
        .pair_confirm => {
            queueModalHit(state, layout.buttons[0], .runtime_wizard_cancel, 0);
            queueModalHit(state, layout.buttons[1], .runtime_wizard_connect, 0);
            queueModalHit(state, layout.buttons[2], .runtime_wizard_submit, 0);
        },
        .connect_setup => {
            const visible = @min(rc.connect_runtimes.items.len, WIZARD_INVENTORY_VISIBLE_ROWS);
            for (layout.inventory[0..visible], 0..) |rect, index| queueModalHit(state, rect, .runtime_wizard_select, index);
            queueModalHit(state, layout.buttons[0], .runtime_wizard_cancel, 0);
            if (rc.wizard_mode == .add and rc.wizard_profile_id == null) {
                queueModalHit(state, layout.buttons[1], .runtime_wizard_back, 0);
            } else if (connectSignedIn(rc.connect_phase)) {
                queueModalHit(state, layout.buttons[1], .runtime_wizard_connect, 0);
            }
            if (connectPrimaryEnabled(rc)) queueModalHit(state, layout.buttons[2], .runtime_wizard_submit, 0);
        },
        .testing => {
            queueModalHit(state, layout.buttons[0], .runtime_wizard_back, 0);
            // Same gate as the render path: no hit for a button that is not drawn.
            if (wizardTestingActionable(state)) queueModalHit(state, layout.buttons[1], .runtime_wizard_connect, 0);
            queueModalHit(state, layout.buttons[2], .runtime_wizard_done, 0);
        },
    }
}

/// Label of the testing-step middle button, or empty when the shared
/// recovery mapping has no action for the status. Trust review keeps its
/// wizard wording; everything else uses the mapping's own label so the
/// button never promises an action `recoverRuntimeProfile` will not run.
/// Single actionability gate for the testing step's middle control, shared by
/// render, pointer hit registration, and keyboard Enter.
fn wizardTestingActionable(state: *const runtime.AppState) bool {
    const profile_id = state.runtime_connections.wizard_profile_id orelse return false;
    return wizardTestingActionLabel(state.runtimeProfileStatus(profile_id)).len > 0;
}

fn wizardTestingActionLabel(status: runtime.RuntimePickerStatus) []const u8 {
    const recovery = runtime.runtimeStatusRecovery(status);
    return switch (recovery) {
        .none => "",
        .review_trust => "Verify…",
        else => runtime.runtimeRecoveryLabel(recovery, status),
    };
}

fn connectSignedIn(phase: runtime_connections.ConnectPhase) bool {
    return phase == .signed_in or phase == .loading_inventory or phase == .inventory_loaded;
}

fn connectPrimaryEnabled(rc: *const runtime_connections.State) bool {
    return switch (rc.connect_phase) {
        .idle, .failed, .discovered => true,
        // An empty inventory offers Refresh rather than a dead button.
        .inventory_loaded => rc.connect_runtimes.items.len == 0 or rc.connect_selected != null,
        .signed_in => true,
        .discovering, .signing_in, .loading_inventory, .bootstrapping, .bootstrap_ready => false,
    };
}

fn connectPrimaryLabel(rc: *const runtime_connections.State) []const u8 {
    return switch (rc.connect_phase) {
        .idle => if (runtime_connections.wizardTargetsExistingAccount(rc)) "Open account" else if (rc.wizard_profile_id == null) "Save & check" else "Check",
        .failed => "Retry",
        .discovering => "Checking…",
        .discovered => "Sign in",
        .signing_in => "Waiting for browser…",
        .signed_in => if (rc.connect_failure != null) "Retry" else "Load runtimes",
        .loading_inventory => "Loading…",
        .inventory_loaded => if (rc.connect_runtimes.items.len == 0) "Refresh" else "Connect machine",
        .bootstrapping => "Creating device…",
        .bootstrap_ready => "Finishing…",
    };
}

fn drawWizardField(state: *runtime.AppState, layout: WizardLayout, field: WizardField, label: []const u8, hint: []const u8) void {
    const rect = layout.fields[@backingInt(field)];
    queuePaletteText(state, .{ .x = rect.x, .y = rect.y - theme.scaledUi(18.0), .w = rect.w, .h = theme.scaledUi(16.0) }, label, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), layout.modal);
    const focus = runtimeWizardFocusForIndex(@backingInt(field));
    const value = state.runtime_connections.fieldValue(field);
    if (isSecretModalFocus(state, focus)) {
        // Same-length mask: pairing codes and an unimported one-paste Pair
        // link never enter a Palette batch or frame arena.
        var masked: [4096]u8 = undefined;
        drawTextField(state, rect, maskedRuntimeCredential(&masked, value.len), hint, state.palette_modal_text_focus == focus, state.runtime_connections.fieldCursor(field).*);
        return;
    }
    drawTextField(state, rect, value, hint, state.palette_modal_text_focus == focus, state.runtime_connections.fieldCursor(field).*);
}

/// Labelled read-only identity box (runtime id / instance id / SPKI).
fn drawWizardIdentityBox(state: *runtime.AppState, modal: palette.Rect, rect: palette.Rect, label: []const u8, value: []const u8) void {
    queuePaletteText(state, .{ .x = rect.x, .y = rect.y - theme.scaledUi(18.0), .w = rect.w, .h = theme.scaledUi(16.0) }, label, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), modal);
    queuePaletteRoundedRect(state, rect, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(6.0));
    queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(10.0), .y = rect.y + theme.scaledUi(9.0), .w = rect.w - theme.scaledUi(20.0), .h = theme.scaledUi(20.0) }, value, paletteColor(theme.COLOR_WHITE), theme.scaledUi(14.0), modal);
}

// Renders the add/edit runtime connection wizard: SSH form, then a connect
// step that shows the live verification state of the saved profile.
fn renderRuntimeWizardModal(state: *runtime.AppState, width: f32, height: f32) void {
    const rc = &state.runtime_connections;
    if (!rc.wizard_open) return;
    const layout = runtimeWizardLayout(state, width, height);
    const modal = layout.modal;
    drawModalChromeVisual(state, width, height, modal);
    const pad = layout.pad;
    const heading = switch (rc.wizard_step) {
        .method => "Add connection",
        .pair_grant => "Pair this device",
        .pair_confirm => "Confirm the runtime identity",
        .approval_wait => "Connect to another computer",
        else => switch (rc.wizard_mode) {
            .add => "Add runtime connection",
            .edit => "Edit runtime connection",
        },
    };
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + pad, .w = layout.content_w, .h = theme.scaledUi(24.0) }, heading, paletteColor(theme.COLOR_WHITE), theme.scaledUi(18.0), modal);
    const subtitle = switch (rc.wizard_step) {
        .method => "Run chats on another computer of yours, or on Verde Cloud.",
        .form => if (rc.wizard_method == .pair)
            "Paste the pair link. Both names are filled in for you; change them if you like."
        else
            "Reach a self-hosted Verde daemon over SSH. Host keys are verified by OpenSSH; no secrets are stored here.",
        .pair_grant => if (rc.pairing_exchange_started)
            "Pairing with the other machine…"
        else
            "Advanced manual fallback: review or enter the grant ID and masked one-time code, then exchange.",
        .pair_confirm => "The other machine answered. Trust it to finish pairing.",
        .connect_setup => "Sign in to Verde Cloud, or enter your own Verde Connect URL. Sign-in opens your browser.",
        .approval_wait => "Approve this computer on the other machine. No code to type.",
        .testing => switch (rc.wizard_method) {
            .ssh => "Connect to verify the daemon identity. You will be asked for the gateway token and to confirm the runtime on first contact.",
            .pair => "Connect uses the paired device credential; no token prompt is needed.",
            .connect => "Connect uses the runtime-local device credential; OIDC is needed only to select or re-bootstrap.",
        },
    };
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + pad + theme.scaledUi(32.0), .w = layout.content_w, .h = theme.scaledUi(20.0) }, subtitle, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.5), modal);

    switch (rc.wizard_step) {
        .method => {
            renderWizardNearbySection(state, layout);
            queuePaletteText(state, .{ .x = modal.x + pad, .y = layout.advanced_label_y, .w = layout.content_w, .h = theme.scaledUi(16.0) }, "ADVANCED", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), modal);
            for (layout.methods, 0..) |rect, index| {
                const method: runtime_connections.WizardMethod = @fromBackingInt(@intCast(index));
                if (rc.method_focus_visible) if (rc.method_focus) |focus| if (runtime_connections.methodFocusEql(focus, .{ .method = method })) drawWizardFocusRing(state, rect);
                const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
                queuePaletteRoundedRect(state, rect, paletteColor(if (hovered) theme.raise(theme.COLOR_PANEL_ALT, 0.055) else theme.COLOR_PANEL_ALT), theme.scaledUi(7.0));
                queuePaletteBorder(state, rect, paletteColor(if (hovered) theme.accent() else theme.COLOR_PANEL_MUTED), theme.scaledUi(7.0), theme.scaledUi(1.0));
                queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = rect.y + theme.scaledUi(8.0), .w = rect.w - theme.scaledUi(24.0), .h = theme.scaledUi(20.0) }, method.title(), paletteColor(theme.COLOR_WHITE), theme.scaledUi(14.0), rect);
                queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = rect.y + theme.scaledUi(30.0), .w = rect.w - theme.scaledUi(24.0), .h = theme.scaledUi(18.0) }, method.description(), paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.0), rect);
            }
            drawActionButton(state, layout.buttons[0], "Cancel", theme.COLOR_PANEL_ALT);
        },
        .form => {
            if (rc.wizard_method == .pair and rc.wizard_mode == .add) {
                drawWizardField(state, layout, .control_plane_url, "PAIR LINK (MASKED)", "verde://pair?host=…&grant_id=…#code=…");
                // Until the user types a name, show the one the link implies.
                var default_label_buffer: [runtime_connections.URL_CAPACITY]u8 = undefined;
                const default_label = runtime_connections.pairLinkDefaultLabel(rc.fieldValue(.control_plane_url), &default_label_buffer) orelse "Taken from the link";
                drawWizardField(state, layout, .label, "NAME OF THE OTHER MACHINE", default_label);
                drawWizardField(state, layout, .device_label, "NAME OF THIS COMPUTER (SHOWN ON THE OTHER MACHINE)", "e.g. work laptop");
            } else if (rc.wizard_method == .pair) {
                drawWizardField(state, layout, .label, "NAME", "Build VM");
                drawWizardField(state, layout, .control_plane_url, "DIRECT HTTPS / TAILSCALE SERVE URL", "https://runtime.example");
            } else {
                drawWizardField(state, layout, .label, "NAME", "Build VM");
                drawWizardField(state, layout, .host, "SSH HOST OR CONFIG ALIAS", "runtime.example or my-vm");
                drawWizardField(state, layout, .user, "SSH USER (OPTIONAL)", "leave empty to use ~/.ssh/config");
                drawWizardField(state, layout, .ssh_port, "SSH PORT", "22");
                drawWizardField(state, layout, .gateway_port, "GATEWAY PORT ON HOST", "7420");
            }
            drawActionButton(state, layout.buttons[0], "Cancel", theme.COLOR_PANEL_ALT);
            if (rc.wizard_mode == .add and rc.wizard_profile_id == null) drawActionButton(state, layout.buttons[1], "Back", theme.COLOR_PANEL_ALT);
            drawActionButton(state, layout.buttons[2], if (rc.wizard_mode == .add) "Save & continue" else "Save", theme.accent());
        },
        .pair_grant => {
            drawWizardField(state, layout, .grant_id, "GRANT ID", "32 hex characters");
            drawWizardField(state, layout, .pairing_code, "ONE-TIME PAIRING CODE", "64 hex characters, masked");
            drawWizardField(state, layout, .device_label, "NAME OF THIS COMPUTER (SHOWN ON THE RUNTIME)", "e.g. work laptop");
            drawActionButton(state, layout.buttons[0], "Cancel", theme.COLOR_PANEL_ALT);
            drawActionButton(state, layout.buttons[1], "Back", theme.COLOR_PANEL_ALT);
            drawActionButton(state, layout.buttons[2], if (rc.pairing_exchange_started) "Exchanging…" else "Exchange grant", theme.accent());
        },
        .pair_confirm => {
            var runtime_id: []const u8 = "";
            var instance_id: []const u8 = "";
            if (state.runtime_service) |service| if (rc.wizard_profile_id) |profile_id| if (service.pairingResult(profile_id)) |result| {
                runtime_id = result.runtime_id;
                instance_id = result.instance_id;
            };
            drawWizardIdentityBox(state, modal, layout.identity[0], "RUNTIME ID", runtime_id);
            drawWizardIdentityBox(state, modal, layout.identity[1], "INSTANCE ID", instance_id);
            drawActionButton(state, layout.buttons[0], "Cancel", theme.COLOR_PANEL_ALT);
            drawActionButton(state, layout.buttons[1], "Not this runtime", theme.COLOR_PANEL_ALT);
            drawActionButton(state, layout.buttons[2], "Trust and pair", theme.accent());
            switch (pair_confirm_focus) {
                .cancel => drawWizardFocusRing(state, layout.buttons[0]),
                .reject => drawWizardFocusRing(state, layout.buttons[1]),
                .confirm => drawWizardFocusRing(state, layout.buttons[2]),
                .none => {},
            }
        },
        .connect_setup => {
            drawWizardField(state, layout, .label, "NAME", "Team control plane");
            drawWizardField(state, layout, .control_plane_url, "CONTROL PLANE URL", "https://connect.example");
            const status: []const u8 = if (rc.connect_failure) |failure| failure.message() else switch (rc.connect_phase) {
                .idle => "Not checked yet.",
                .discovering => "Checking the sign-in service…",
                .discovered => "Ready to sign in.",
                .signing_in => if (rc.connect_login_open) "Browser opened. Finish sign-in there; this window waits for the loopback redirect." else "Starting sign-in…",
                .signed_in, .loading_inventory => "Signed in. Loading authorized runtimes…",
                .inventory_loaded => if (rc.connect_runtimes.items.len == 0)
                    "Signed in. No ready runtimes are assigned to this account."
                else
                    "Signed in. Select a runtime below.",
                .bootstrapping => "Creating the runtime-local device credential…",
                .bootstrap_ready => "Runtime bootstrap complete.",
                .failed => "Failed.",
            };
            const empty_inventory = rc.connect_phase == .inventory_loaded and rc.connect_runtimes.items.len == 0;
            const status_color = if (rc.connect_failure != null) theme.danger() else if (empty_inventory) theme.COLOR_YELLOW else if (connectSignedIn(rc.connect_phase)) theme.success() else theme.COLOR_TEXT_MUTED;
            queuePaletteText(state, .{ .x = modal.x + pad, .y = layout.status_y, .w = layout.content_w, .h = theme.scaledUi(20.0) }, status, paletteColor(status_color), theme.scaledUi(13.0), modal);
            const visible = @min(rc.connect_runtimes.items.len, WIZARD_INVENTORY_VISIBLE_ROWS);
            for (rc.connect_runtimes.items[0..visible], 0..) |row, index| {
                const rect = layout.inventory[index];
                const selected = rc.connect_selected == index;
                queuePaletteRoundedRect(state, rect, paletteColor(if (selected) theme.raise(theme.COLOR_PANEL_ALT, 0.08) else theme.COLOR_PANEL_ALT), theme.scaledUi(7.0));
                queuePaletteBorder(state, rect, paletteColor(if (selected) theme.accent() else theme.COLOR_PANEL_MUTED), theme.scaledUi(7.0), theme.scaledUi(if (selected) 1.5 else 1.0));
                queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = rect.y + theme.scaledUi(6.0), .w = rect.w - theme.scaledUi(24.0), .h = theme.scaledUi(18.0) }, row.name(), paletteColor(theme.COLOR_WHITE), theme.scaledUi(13.0), rect);
                queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = rect.y + theme.scaledUi(24.0), .w = rect.w - theme.scaledUi(24.0), .h = theme.scaledUi(16.0) }, if (selected) "Selected" else "Ready", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), rect);
            }
            const hidden = rc.connect_runtimes.items.len - visible + rc.connect_runtimes_truncated;
            if (hidden > 0) {
                var more_buf: [64]u8 = undefined;
                const more = std.fmt.bufPrint(&more_buf, "{d} more machine(s) not shown", .{hidden}) catch "";
                queuePaletteText(state, .{ .x = modal.x + pad, .y = layout.inventory_y + @as(f32, @floatFromInt(visible)) * (theme.scaledUi(44.0) + theme.scaledUi(8.0)), .w = layout.content_w, .h = theme.scaledUi(18.0) }, more, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), modal);
            }
            drawActionButton(state, layout.buttons[0], "Cancel", theme.COLOR_PANEL_ALT);
            if (rc.wizard_mode == .add and rc.wizard_profile_id == null) {
                drawActionButton(state, layout.buttons[1], "Back", theme.COLOR_PANEL_ALT);
            } else if (connectSignedIn(rc.connect_phase)) {
                drawActionButton(state, layout.buttons[1], "Sign out", theme.COLOR_PANEL_ALT);
            }
            drawActionButton(state, layout.buttons[2], connectPrimaryLabel(rc), if (connectPrimaryEnabled(rc)) theme.accent() else theme.COLOR_PANEL_MUTED);
        },
        .approval_wait => renderWizardApprovalWait(state, layout),
        .testing => {
            var badge: []const u8 = "Saved";
            var description: []const u8 = "";
            var badge_color = theme.COLOR_TEXT_MUTED;
            // The middle button mirrors `recoverRuntimeProfile`: label and
            // action come from one mapping, and no button is drawn when the
            // mapping has nothing to do (connected/connecting) so a no-op
            // accent control never appears.
            var connect_label: []const u8 = "";
            if (rc.wizard_profile_id) |profile_id| {
                const status = state.runtimeProfileStatus(profile_id);
                badge = runtime.runtimePickerStatusBadge(status);
                description = runtime.runtimePickerStatusDescription(status);
                badge_color = runtime.runtimeStatusTone(status).color();
                connect_label = wizardTestingActionLabel(status);
            }
            queuePaletteText(state, .{ .x = modal.x + pad, .y = layout.status_y, .w = layout.content_w, .h = theme.scaledUi(22.0) }, badge, paletteColor(badge_color), theme.scaledUi(15.0), modal);
            queuePaletteText(state, .{ .x = modal.x + pad, .y = layout.status_y + theme.scaledUi(26.0), .w = layout.content_w, .h = theme.scaledUi(20.0) }, description, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.5), modal);
            drawActionButton(state, layout.buttons[0], "Edit", theme.COLOR_PANEL_ALT);
            if (connect_label.len > 0) drawActionButton(state, layout.buttons[1], connect_label, theme.accent());
            drawActionButton(state, layout.buttons[2], "Done", theme.COLOR_PANEL_ALT);
            if (rc.wizard_profile_id) |profile_id| {
                const live = switch (state.runtimeProfileStatus(profile_id)) {
                    .ready, .connecting, .handshaking => true,
                    else => false,
                };
                if (runtime_connections.bootstrapNoticeIsStale(rc.wizardNotice(), live)) return;
            }
        },
    }
    const notice = rc.wizardNotice();
    if (notice.len > 0) {
        queuePaletteText(state, .{ .x = modal.x + pad, .y = layout.notice_y, .w = layout.content_w, .h = theme.scaledUi(20.0) }, notice, paletteColor(theme.COLOR_YELLOW), theme.scaledUi(12.5), modal);
    }
}

// Keyboard focus ring for wizard choice controls (crisp, outside the rect).
fn drawWizardFocusRing(state: *runtime.AppState, rect: palette.Rect) void {
    const ring_w = @max(1.0, @round(theme.scaledUi(2.0)));
    const ring: palette.Rect = .{
        .x = @round(rect.x - ring_w * 2.0),
        .y = @round(rect.y - ring_w * 2.0),
        .w = @round(rect.w + ring_w * 4.0),
        .h = @round(rect.h + ring_w * 4.0),
    };
    queuePaletteBorder(state, ring, paletteColor(theme.accent()), theme.scaledUi(7.0) + ring_w * 2.0, ring_w);
}

// Method step, top section: Verde machines on this computer's tailnet, each
// with its OS and a Connect action, or one status line while none are listed.
fn renderWizardNearbySection(state: *runtime.AppState, layout: WizardLayout) void {
    const rc = &state.runtime_connections;
    const modal = layout.modal;
    const x = modal.x + layout.pad;
    queuePaletteText(state, .{ .x = x, .y = layout.nearby_label_y, .w = layout.content_w, .h = theme.scaledUi(16.0) }, "NEARBY MACHINES", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), modal);
    if (rc.nearby.phase != .scanning) {
        const rescan_hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, layout.rescan);
        queuePaletteText(state, .{ .x = layout.rescan.x, .y = layout.nearby_label_y, .w = layout.rescan.w, .h = theme.scaledUi(16.0) }, "Refresh", paletteColor(if (rescan_hovered) theme.COLOR_WHITE else theme.accent()), theme.scaledUi(12.0), modal);
        if (rc.method_focus_visible) if (rc.method_focus) |focus| if (focus == .rescan) drawWizardFocusRing(state, layout.rescan);
    }
    const machines = runtime_connections.nearbyMachines(rc);
    const visible = @min(machines.len, WIZARD_NEARBY_VISIBLE_ROWS);
    for (machines[0..visible], 0..) |*machine, index| {
        const rect = layout.nearby[index];
        const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
        queuePaletteRoundedRect(state, rect, paletteColor(if (hovered) theme.raise(theme.COLOR_PANEL_ALT, 0.055) else theme.COLOR_PANEL_ALT), theme.scaledUi(7.0));
        queuePaletteBorder(state, rect, paletteColor(if (hovered) theme.accent() else theme.COLOR_PANEL_MUTED), theme.scaledUi(7.0), theme.scaledUi(1.0));
        if (rc.method_focus_visible) if (rc.method_focus) |focus| if (runtime_connections.methodFocusEql(focus, .{ .nearby = index })) drawWizardFocusRing(state, rect);
        const text_w = rect.w - layout.nearby_connect[index].w - theme.scaledUi(32.0);
        queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = rect.y + theme.scaledUi(7.0), .w = text_w, .h = theme.scaledUi(20.0) }, machine.name.slice(), paletteColor(theme.COLOR_WHITE), theme.scaledUi(14.0), rect);
        var detail_buf: [96]u8 = undefined;
        const detail = if (machine.supports_approval)
            machine.osLabel()
        else
            std.fmt.bufPrint(&detail_buf, "{s} · older Verde, pair with a link", .{machine.osLabel()}) catch machine.osLabel();
        queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = rect.y + theme.scaledUi(27.0), .w = text_w, .h = theme.scaledUi(16.0) }, detail, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.0), rect);
        drawActionButton(state, layout.nearby_connect[index], "Connect", theme.accent());
    }
    if (visible == 0) {
        const status: []const u8 = switch (rc.nearby.phase) {
            .idle, .scanning => "Looking for Verde on your tailnet…",
            .done => "No other Verde machines on your tailnet. Turn on Remote connection on the other computer.",
            .no_tailscale => "Tailscale isn't running here. Use Verde Cloud or a pairing link below.",
            .tailscale_stopped => "Tailscale is signed out or stopped. Open Tailscale, or use Verde Cloud below.",
            .failed => "Couldn't list your tailnet machines. Use Verde Cloud or a pairing link below.",
        };
        queuePaletteText(state, .{ .x = x, .y = layout.nearby_status_y, .w = layout.content_w, .h = theme.scaledUi(20.0) }, status, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.5), modal);
    }
}

// Waiting step: "Waiting for richetech to approve…" with the match code the
// other machine shows, then Cancel / Back / Try again.
fn renderWizardApprovalWait(state: *runtime.AppState, layout: WizardLayout) void {
    const rc = &state.runtime_connections;
    const modal = layout.modal;
    const x = modal.x + layout.pad;
    const machine = runtime_connections.nearbyApprovalMachine(rc);
    const view = runtime_connections.nearbyApprovalView(rc);
    const phase: runtime_connections.ApprovalPhase = if (view) |value| value.phase else .failed;
    var line_buf: [192]u8 = undefined;
    const line: []const u8 = switch (phase) {
        .sending => std.fmt.bufPrint(&line_buf, "Asking {s}…", .{machine.name.slice()}) catch "",
        .waiting, .approved => std.fmt.bufPrint(&line_buf, "Waiting for {s} to approve…", .{machine.name.slice()}) catch "",
        else => std.fmt.bufPrint(&line_buf, "Not connected to {s}.", .{machine.name.slice()}) catch "",
    };
    queuePaletteText(state, .{ .x = x, .y = layout.status_y, .w = layout.content_w, .h = theme.scaledUi(22.0) }, line, paletteColor(theme.COLOR_WHITE), theme.scaledUi(15.0), modal);
    if (view) |value| if (value.match_code) |code| if (phase == .waiting or phase == .approved) {
        queuePaletteText(state, .{ .x = x, .y = layout.status_y + theme.scaledUi(30.0), .w = layout.content_w, .h = theme.scaledUi(18.0) }, "Check that the other machine shows the same code:", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.5), modal);
        const box: palette.Rect = .{ .x = x, .y = layout.status_y + theme.scaledUi(54.0), .w = theme.scaledUi(132.0), .h = theme.scaledUi(52.0) };
        queuePaletteRoundedRect(state, box, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(8.0));
        queuePaletteBorder(state, box, paletteColor(theme.accent()), theme.scaledUi(8.0), theme.scaledUi(1.0));
        queuePaletteText(state, .{ .x = box.x + theme.scaledUi(18.0), .y = box.y + theme.scaledUi(10.0), .w = box.w - theme.scaledUi(24.0), .h = theme.scaledUi(32.0) }, &code, paletteColor(theme.COLOR_WHITE), theme.scaledUi(26.0), modal);
        queuePaletteText(state, .{ .x = box.x + box.w + theme.scaledUi(16.0), .y = box.y + theme.scaledUi(17.0), .w = layout.content_w - box.w - theme.scaledUi(16.0), .h = theme.scaledUi(18.0) }, "Requests expire after 2 minutes.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), modal);
    };
    drawActionButton(state, layout.buttons[0], "Cancel", theme.COLOR_PANEL_ALT);
    drawActionButton(state, layout.buttons[1], "Back", theme.COLOR_PANEL_ALT);
    const retryable = runtime_connections.nearbyApprovalRetryable(rc);
    drawActionButton(state, layout.buttons[2], if (retryable) "Try again" else "Waiting…", if (retryable) theme.accent() else theme.COLOR_PANEL_MUTED);
}

// ---------------------------------------------------------------------------
// Pairing approval prompt (this machine is being reached): "lightning
// (j.riche64@) wants to connect · Allow / Deny", the permission preset, and
// the match code the requesting computer shows. Topmost modal. A browser that
// signs in (docs/web-sign-in.md) asks here too, with one line more on who asks
// and one on how long it stays signed in.
// ---------------------------------------------------------------------------

const PairingApprovalLayout = struct {
    modal: palette.Rect,
    pad: f32,
    content_w: f32,
    /// How much lower everything under the introduction is.
    shift: f32,
    presets: [pairing_approvals.PRESETS.len]palette.Rect,
    /// The line on how long a browser stays; a switch when it asked to be kept.
    lasts: ?palette.Rect,
    deny: palette.Rect,
    allow: palette.Rect,
};

fn pairingApprovalLayout(width: f32, height: f32, kind: pairing_approvals.Kind) PairingApprovalLayout {
    const pad = theme.scaledUi(20.0);
    const modal_w = @min(theme.clampf(width * 0.40, theme.scaledUi(440.0), theme.scaledUi(560.0)), @max(width - pad * 2.0, theme.scaledUi(320.0)));
    const shift = theme.scaledUi(if (kind == .browser) 22.0 else 0.0);
    const lasts_h = theme.scaledUi(if (kind == .browser) 36.0 else 0.0);
    const modal_h = @min(theme.scaledUi(332.0) + shift + lasts_h, height - pad * 2.0);
    const modal: palette.Rect = .{ .x = @round((width - modal_w) * 0.5), .y = @round((height - modal_h) * 0.5), .w = @round(modal_w), .h = @round(modal_h) };
    const content_w = modal.w - pad * 2.0;
    var layout: PairingApprovalLayout = undefined;
    layout.modal = modal;
    layout.pad = pad;
    layout.content_w = content_w;
    layout.shift = shift;
    layout.lasts = if (kind == .browser) .{ .x = modal.x + pad, .y = modal.y + shift + theme.scaledUi(242.0), .w = content_w, .h = theme.scaledUi(28.0) } else null;
    const chip_gap = theme.scaledUi(8.0);
    const chip_w = (content_w - chip_gap * @as(f32, @floatFromInt(pairing_approvals.PRESETS.len - 1))) / @as(f32, @floatFromInt(pairing_approvals.PRESETS.len));
    for (&layout.presets, 0..) |*rect, index| {
        rect.* = .{ .x = modal.x + pad + @as(f32, @floatFromInt(index)) * (chip_w + chip_gap), .y = modal.y + shift + theme.scaledUi(178.0), .w = chip_w, .h = theme.scaledUi(32.0) };
    }
    const button_h = theme.scaledUi(36.0);
    const gap = theme.scaledUi(10.0);
    const button_w = (content_w - gap) * 0.5;
    const button_y = modal.y + modal.h - pad - button_h;
    layout.deny = .{ .x = modal.x + pad, .y = button_y, .w = button_w, .h = button_h };
    layout.allow = .{ .x = modal.x + pad + button_w + gap, .y = button_y, .w = button_w, .h = button_h };
    return layout;
}

fn pairingApprovalOpen(state: *const runtime.AppState) bool {
    return state.pairing_approvals.open();
}

fn registerPairingApprovalHits(state: *runtime.AppState, width: f32, height: f32) void {
    const request = state.pairing_approvals.current(platform_runtime.unixTimestampMs()) orelse return;
    const layout = pairingApprovalLayout(width, height, request.kind);
    // Not dismissible from the scrim: a stray click must not answer it.
    registerModalChromeHits(state, width, height, layout.modal, false);
    for (layout.presets, 0..) |rect, index| queueModalHit(state, rect, .pairing_approval_preset, index);
    if (request.remember) if (layout.lasts) |rect| queueModalHit(state, rect, .pairing_approval_remember, 0);
    queueModalHit(state, layout.deny, .pairing_approval_deny, 0);
    queueModalHit(state, layout.allow, .pairing_approval_allow, 0);
}

fn renderPairingApprovalModal(state: *runtime.AppState, width: f32, height: f32) void {
    const now_ms = platform_runtime.unixTimestampMs();
    const request = state.pairing_approvals.current(now_ms) orelse return;
    const approvals = &state.pairing_approvals;
    const layout = pairingApprovalLayout(width, height, request.kind);
    const modal = layout.modal;
    const browser = request.kind == .browser;
    const pad = layout.pad;
    const x = modal.x + pad;
    drawModalChromeVisual(state, width, height, modal);
    var heading_buf: [256]u8 = undefined;
    queuePaletteText(state, .{ .x = x, .y = modal.y + pad, .w = layout.content_w, .h = theme.scaledUi(24.0) }, request.headline(&heading_buf), paletteColor(theme.COLOR_WHITE), theme.scaledUi(18.0), modal);
    var sub_buf: [pairing_approvals.MAX_IDENTITY_BYTES + 96]u8 = undefined;
    const sub = if (browser)
        std.fmt.bufPrint(&sub_buf, "{s} at {s}, says Tailscale.", .{ request.requester_login.slice(), request.address.slice() }) catch ""
    else
        std.fmt.bufPrint(&sub_buf, "Signed in to Tailscale as {s}. Allow it to run chats on this computer?", .{request.requester_login.slice()}) catch "Allow it to run chats on this computer?";
    queuePaletteText(state, .{ .x = x, .y = modal.y + pad + theme.scaledUi(32.0), .w = layout.content_w, .h = theme.scaledUi(20.0) }, sub, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.5), modal);
    if (browser) {
        const ask = std.fmt.bufPrint(&sub_buf, "Allow it to use Verde on this computer ({s})?", .{approvals.host.slice()}) catch "Allow it to use Verde on this computer?";
        queuePaletteText(state, .{ .x = x, .y = modal.y + pad + theme.scaledUi(54.0), .w = layout.content_w, .h = theme.scaledUi(20.0) }, ask, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.5), modal);
    }

    const y = modal.y + layout.shift;
    queuePaletteText(state, .{ .x = x, .y = y + theme.scaledUi(86.0), .w = layout.content_w, .h = theme.scaledUi(16.0) }, if (browser) "MATCH CODE IN THE BROWSER" else "MATCH CODE ON THE OTHER COMPUTER", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), modal);
    const box: palette.Rect = .{ .x = x, .y = y + theme.scaledUi(106.0), .w = theme.scaledUi(132.0), .h = theme.scaledUi(46.0) };
    queuePaletteRoundedRect(state, box, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(8.0));
    queuePaletteBorder(state, box, paletteColor(theme.accent()), theme.scaledUi(8.0), theme.scaledUi(1.0));
    queuePaletteText(state, .{ .x = box.x + theme.scaledUi(18.0), .y = box.y + theme.scaledUi(8.0), .w = box.w - theme.scaledUi(24.0), .h = theme.scaledUi(30.0) }, &request.match_code, paletteColor(theme.COLOR_WHITE), theme.scaledUi(24.0), modal);
    const seconds_left = @max(@divFloor(request.expires_at_ms - now_ms, 1000), 0);
    var expiry_buf: [96]u8 = undefined;
    const pending = approvals.pendingCount(now_ms);
    const expiry = if (pending > 1)
        std.fmt.bufPrint(&expiry_buf, "Expires in {d}s · {d} more waiting", .{ seconds_left, pending - 1 }) catch ""
    else
        std.fmt.bufPrint(&expiry_buf, "Expires in {d}s", .{seconds_left}) catch "";
    queuePaletteText(state, .{ .x = box.x + box.w + theme.scaledUi(16.0), .y = box.y + theme.scaledUi(14.0), .w = layout.content_w - box.w - theme.scaledUi(16.0), .h = theme.scaledUi(18.0) }, expiry, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), modal);

    queuePaletteText(state, .{ .x = x, .y = y + theme.scaledUi(158.0), .w = layout.content_w, .h = theme.scaledUi(16.0) }, "PERMISSIONS", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), modal);
    for (layout.presets, pairing_approvals.PRESETS) |rect, preset| {
        const selected = approvals.preset == preset;
        const hovered = pointInRect(state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, rect);
        queuePaletteRoundedRect(state, rect, paletteColor(if (selected) theme.raise(theme.COLOR_PANEL_ALT, 0.08) else if (hovered) theme.raise(theme.COLOR_PANEL_ALT, 0.04) else theme.COLOR_PANEL_ALT), theme.scaledUi(7.0));
        queuePaletteBorder(state, rect, paletteColor(if (selected) theme.accent() else theme.COLOR_PANEL_MUTED), theme.scaledUi(7.0), theme.scaledUi(if (selected) 1.5 else 1.0));
        queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(12.0), .y = rect.y + theme.scaledUi(7.0), .w = rect.w - theme.scaledUi(24.0), .h = theme.scaledUi(18.0) }, pairing_approvals.presetLabel(preset), paletteColor(theme.COLOR_WHITE), theme.scaledUi(13.0), rect);
        if (selected and approvals.focus_visible and approvals.focus == .presets) drawWizardFocusRing(state, rect);
    }
    queuePaletteText(state, .{ .x = x, .y = y + theme.scaledUi(218.0), .w = layout.content_w, .h = theme.scaledUi(18.0) }, pairing_approvals.presetDescription(approvals.preset), paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.0), modal);
    if (layout.lasts) |rect| {
        const text_y = @round(rect.y + (rect.h - theme.scaledUi(18.0)) * 0.5);
        if (request.remember) {
            const side = @round(theme.scaledUi(16.0));
            const check: palette.Rect = .{ .x = rect.x, .y = @round(rect.y + (rect.h - side) * 0.5), .w = side, .h = side };
            queuePaletteRoundedRect(state, check, paletteColor(if (approvals.remember) theme.accent() else theme.COLOR_PANEL_ALT), theme.scaledUi(4.0));
            queuePaletteBorder(state, check, paletteColor(if (approvals.remember) theme.accent() else theme.COLOR_TEXT_SUBTLE), theme.scaledUi(4.0), theme.scaledUi(1.0));
            if (approvals.remember) queuePaletteText(state, .{ .x = check.x + theme.scaledUi(3.0), .y = check.y, .w = side, .h = side }, "\u{2713}", paletteColor(theme.COLOR_PANEL), theme.scaledUi(12.0), modal);
            const left = side + theme.scaledUi(10.0);
            queuePaletteText(state, .{ .x = rect.x + left, .y = text_y, .w = rect.w - left, .h = theme.scaledUi(18.0) }, "Keep it signed in for 30 days, not 8 hours", paletteColor(theme.COLOR_WHITE), theme.scaledUi(12.5), modal);
            if (approvals.focus_visible and approvals.focus == .remember) drawWizardFocusRing(state, rect);
        } else queuePaletteText(state, .{ .x = rect.x, .y = text_y, .w = rect.w, .h = theme.scaledUi(18.0) }, "It stays signed in for 8 hours.", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(12.0), modal);
    }
    if (approvals.notice.len > 0) {
        queuePaletteText(state, .{ .x = x, .y = if (layout.lasts) |rect| rect.y + rect.h else y + theme.scaledUi(242.0), .w = layout.content_w, .h = theme.scaledUi(18.0) }, approvals.notice, paletteColor(theme.COLOR_YELLOW), theme.scaledUi(12.0), modal);
    }
    drawActionButton(state, layout.deny, "Deny", theme.COLOR_PANEL_ALT);
    drawActionButton(state, layout.allow, "Allow", theme.accent());
    if (approvals.focus_visible) switch (approvals.focus) {
        .deny => drawWizardFocusRing(state, layout.deny),
        .allow => drawWizardFocusRing(state, layout.allow),
        else => {},
    };
}

/// Keys go to the prompt while it is up. Enter/Space answer only the
/// control focused from the keyboard: a stray Enter never allows a device.
fn handlePairingApprovalKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!pairingApprovalOpen(state)) return false;
    const approvals = &state.pairing_approvals;
    switch (event.key) {
        .tab => approvals.cycleFocus(event.mod.shift),
        .left, .up => if (approvals.focus == .presets) approvals.stepPreset(false),
        .right, .down => if (approvals.focus == .presets) approvals.stepPreset(true),
        .@"return", .kp_enter, .space => switch (approvals.focus) {
            .allow => state.decidePairingApproval(true),
            .deny => state.decidePairingApproval(false),
            .remember => state.togglePairingApprovalRemember(),
            .presets, .none => {},
        },
        // Closing the prompt fails the request on the requesting side.
        .escape => state.decidePairingApproval(false),
        else => {},
    }
    state.markDirty();
    return true;
}

fn runtimeCredentialModalRect(width: f32, height: f32) palette.Rect {
    const modal_w = theme.clampf(width * 0.40, theme.scaledUi(420.0), theme.scaledUi(560.0));
    const modal_h = theme.scaledUi(284.0);
    return .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
}

fn runtimeTrustModalRect(width: f32, height: f32) palette.Rect {
    const modal_w = theme.clampf(width * 0.48, theme.scaledUi(520.0), theme.scaledUi(680.0));
    const modal_h = theme.scaledUi(366.0);
    return .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
}

fn registerRuntimeCredentialModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.runtimeCredentialModalOpen()) return;
    const modal = runtimeCredentialModalRect(width, height);
    registerModalChromeHits(state, width, height, modal, false);
    const pad = theme.scaledUi(20.0);
    const input_rect: palette.Rect = .{
        .x = modal.x + pad,
        .y = modal.y + theme.scaledUi(132.0),
        .w = modal.w - pad * 2.0,
        .h = theme.scaledUi(36.0),
    };
    const gap = theme.scaledUi(10.0);
    const button_h = theme.scaledUi(36.0);
    const button_w = (input_rect.w - gap) * 0.5;
    const button_y = modal.y + modal.h - pad - button_h;
    queueModalHit(state, input_rect, .runtime_credential_input, 0);
    queueModalHit(state, .{ .x = input_rect.x, .y = button_y, .w = button_w, .h = button_h }, .runtime_credential_cancel, 0);
    queueModalHit(state, .{ .x = input_rect.x + button_w + gap, .y = button_y, .w = button_w, .h = button_h }, .runtime_credential_submit, 0);
}

fn registerRuntimeTrustModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (state.runtimeTrustProposal() == null) return;
    const modal = runtimeTrustModalRect(width, height);
    registerModalChromeHits(state, width, height, modal, false);
    const pad = theme.scaledUi(20.0);
    const gap = theme.scaledUi(10.0);
    const button_h = theme.scaledUi(36.0);
    const content_w = modal.w - pad * 2.0;
    const button_w = (content_w - gap) * 0.5;
    const button_y = modal.y + modal.h - pad - button_h;
    queueModalHit(state, .{ .x = modal.x + pad, .y = button_y, .w = button_w, .h = button_h }, .runtime_trust_cancel, 0);
    queueModalHit(state, .{ .x = modal.x + pad + button_w + gap, .y = button_y, .w = button_w, .h = button_h }, .runtime_trust_confirm, 0);
}

// Renders the masked, process-memory-only runtime bearer entry modal.
fn renderRuntimeCredentialModal(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.runtimeCredentialModalOpen()) return;
    const modal = runtimeCredentialModalRect(width, height);
    drawModalChromeVisual(state, width, height, modal);
    const pad = theme.scaledUi(20.0);
    const content_w = modal.w - pad * 2.0;
    var heading_buf: [192]u8 = undefined;
    const heading = std.fmt.bufPrint(
        &heading_buf,
        "Connect to {s}",
        .{state.runtimeCredentialProfileLabel()},
    ) catch "Connect to remote runtime";
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + pad, .w = content_w, .h = theme.scaledUi(24.0) }, heading, paletteColor(theme.COLOR_WHITE), theme.scaledUi(18.0), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(54.0), .w = content_w, .h = theme.scaledUi(20.0) }, "Enter the gateway bearer token for this daemon.", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(13.0), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(76.0), .w = content_w, .h = theme.scaledUi(20.0) }, "Memory-only: never saved, logged, or put in SSH argv/environment.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.5), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(104.0), .w = content_w, .h = theme.scaledUi(18.0) }, "BEARER TOKEN", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), modal);
    const input_rect: palette.Rect = .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(132.0), .w = content_w, .h = theme.scaledUi(36.0) };
    drawRuntimeCredentialField(state, input_rect);
    const notice = state.runtimeCredentialNotice();
    if (notice.len > 0) {
        queuePaletteText(state, .{ .x = modal.x + pad, .y = input_rect.y + theme.scaledUi(44.0), .w = content_w, .h = theme.scaledUi(20.0) }, notice, paletteColor(theme.COLOR_YELLOW), theme.scaledUi(12.5), modal);
    }
    const gap = theme.scaledUi(10.0);
    const button_h = theme.scaledUi(36.0);
    const button_w = (content_w - gap) * 0.5;
    const button_y = modal.y + modal.h - pad - button_h;
    drawActionButton(state, .{ .x = modal.x + pad, .y = button_y, .w = button_w, .h = button_h }, "Cancel", theme.COLOR_PANEL_ALT);
    drawActionButton(state, .{ .x = modal.x + pad + button_w + gap, .y = button_y, .w = button_w, .h = button_h }, "Connect", theme.accent());
}

const RuntimeTrustFocus = enum { none, cancel, confirm };
var runtime_trust_focus: RuntimeTrustFocus = .none;
const PairConfirmFocus = enum { none, cancel, reject, confirm };
var pair_confirm_focus: PairConfirmFocus = .none;

// Renders the explicit first-contact daemon identity confirmation modal.
fn renderRuntimeTrustModal(state: *runtime.AppState, width: f32, height: f32) void {
    const proposal = state.runtimeTrustProposal() orelse return;
    const modal = runtimeTrustModalRect(width, height);
    drawModalChromeVisual(state, width, height, modal);
    const pad = theme.scaledUi(20.0);
    const content_w = modal.w - pad * 2.0;
    var heading_buf: [192]u8 = undefined;
    const heading = std.fmt.bufPrint(
        &heading_buf,
        "Trust {s}?",
        .{state.runtimeTrustProfileLabel()},
    ) catch "Trust remote runtime?";
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + pad, .w = content_w, .h = theme.scaledUi(24.0) }, heading, paletteColor(theme.COLOR_WHITE), theme.scaledUi(18.0), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(54.0), .w = content_w, .h = theme.scaledUi(20.0) }, "First contact is blocked until you verify both complete IDs.", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(13.0), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(76.0), .w = content_w, .h = theme.scaledUi(20.0) }, "Compare them with the daemon output on the remote machine.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.5), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(112.0), .w = content_w, .h = theme.scaledUi(18.0) }, "RUNTIME ID", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), modal);
    queuePaletteRoundedRect(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(134.0), .w = content_w, .h = theme.scaledUi(38.0) }, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(6.0));
    queuePaletteText(state, .{ .x = modal.x + pad + theme.scaledUi(10.0), .y = modal.y + theme.scaledUi(143.0), .w = content_w - theme.scaledUi(20.0), .h = theme.scaledUi(20.0) }, proposal.runtime_id, paletteColor(theme.COLOR_WHITE), theme.scaledUi(14.0), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(188.0), .w = content_w, .h = theme.scaledUi(18.0) }, "INSTANCE ID", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(11.0), modal);
    queuePaletteRoundedRect(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(210.0), .w = content_w, .h = theme.scaledUi(38.0) }, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(6.0));
    queuePaletteText(state, .{ .x = modal.x + pad + theme.scaledUi(10.0), .y = modal.y + theme.scaledUi(219.0), .w = content_w - theme.scaledUi(20.0), .h = theme.scaledUi(20.0) }, proposal.instance_id, paletteColor(theme.COLOR_WHITE), theme.scaledUi(14.0), modal);
    const notice = state.runtimeTrustNotice();
    if (notice.len > 0) {
        queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(258.0), .w = content_w, .h = theme.scaledUi(20.0) }, notice, paletteColor(theme.COLOR_YELLOW), theme.scaledUi(12.5), modal);
    }
    const gap = theme.scaledUi(10.0);
    const button_h = theme.scaledUi(36.0);
    const button_w = (content_w - gap) * 0.5;
    const button_y = modal.y + modal.h - pad - button_h;
    const cancel_rect: palette.Rect = .{ .x = modal.x + pad, .y = button_y, .w = button_w, .h = button_h };
    const confirm_rect: palette.Rect = .{ .x = modal.x + pad + button_w + gap, .y = button_y, .w = button_w, .h = button_h };
    drawActionButton(state, cancel_rect, "Cancel and disconnect", theme.COLOR_PANEL_ALT);
    drawActionButton(state, confirm_rect, "Trust this daemon", theme.accent());
    if (runtime_trust_focus != .none) {
        const target = if (runtime_trust_focus == .cancel) cancel_rect else confirm_rect;
        const ring_w = @max(@round(theme.scaledUi(2.0)), 1.0);
        const outset = @max(@round(theme.scaledUi(3.0)), ring_w);
        state.palette_overlay_batch.rectBorder(state.allocator, .{
            .x = @round(target.x - outset),
            .y = @round(target.y - outset),
            .w = @round(target.w + outset * 2.0),
            .h = @round(target.h + outset * 2.0),
        }, paletteColor(theme.accent()), theme.scaledUi(8.0) + outset, ring_w) catch {};
    }
}

fn registerImageModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (state.modal_image_path == null) return;
    const modal_padding_x: f32 = 22.0;
    const modal_padding_y: f32 = 20.0;
    const modal_width = @min(width * 0.78, 980.0);
    const modal_height = @min(height * 0.82, 760.0);
    const modal: palette.Rect = .{ .x = (width - modal_width) * 0.5, .y = (height - modal_height) * 0.5, .w = modal_width, .h = modal_height };
    registerModalChromeHits(state, width, height, modal, true);
    const content: palette.Rect = .{ .x = modal.x + modal_padding_x, .y = modal.y + modal_padding_y, .w = modal.w - modal_padding_x * 2.0, .h = modal.h - modal_padding_y * 2.0 };
    const close_size: f32 = 28.0;
    const close_rect: palette.Rect = .{ .x = content.x + content.w - close_size, .y = content.y, .w = close_size, .h = close_size };
    queueModalHit(state, close_rect, .image_close, 0);
    const zoom_gap = theme.scaledUi(6.0);
    const zoom_label_w = theme.scaledUi(54.0);
    const zoom_out_rect: palette.Rect = .{
        .x = close_rect.x - 12.0 - close_size * 2.0 - zoom_label_w - zoom_gap * 2.0,
        .y = content.y,
        .w = close_size,
        .h = close_size,
    };
    const zoom_in_rect: palette.Rect = .{
        .x = zoom_out_rect.x + close_size + zoom_gap + zoom_label_w + zoom_gap,
        .y = content.y,
        .w = close_size,
        .h = close_size,
    };
    queueModalHit(state, zoom_out_rect, .image_zoom_out, 0);
    queueModalHit(state, zoom_in_rect, .image_zoom_in, 0);
    if (state.modal_image_zoom > 1.0) {
        queueModalHit(state, imageModalCanvasRect(width, height), .image_pan_canvas, 0);
    }
}

fn imageModalCanvasRect(width: f32, height: f32) palette.Rect {
    const modal_padding_x: f32 = 22.0;
    const modal_padding_y: f32 = 20.0;
    const modal_width = @min(width * 0.78, 980.0);
    const modal_height = @min(height * 0.82, 760.0);
    const modal: palette.Rect = .{ .x = (width - modal_width) * 0.5, .y = (height - modal_height) * 0.5, .w = modal_width, .h = modal_height };
    const content: palette.Rect = .{ .x = modal.x + modal_padding_x, .y = modal.y + modal_padding_y, .w = modal.w - modal_padding_x * 2.0, .h = modal.h - modal_padding_y * 2.0 };
    return .{ .x = content.x, .y = content.y + theme.scaledUi(62.0), .w = content.w, .h = content.h - theme.scaledUi(62.0) };
}

fn registerTranscriptSelectionModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (state.transcriptSelectionBuffer() == null) return;
    const modal: palette.Rect = .{ .x = (width - @min(width * 0.76, theme.scaledUi(980.0))) * 0.5, .y = (height - @min(height * 0.8, theme.scaledUi(760.0))) * 0.5, .w = @min(width * 0.76, theme.scaledUi(980.0)), .h = @min(height * 0.8, theme.scaledUi(760.0)) };
    registerModalChromeHits(state, width, height, modal, true);
    const pad = theme.scaledUi(18.0);
    const close_rect: palette.Rect = .{ .x = modal.x + pad, .y = modal.y + modal.h - pad - theme.scaledUi(34.0), .w = theme.scaledUi(112.0), .h = theme.scaledUi(34.0) };
    queueModalHit(state, close_rect, .transcript_close, 0);
}

/// Scrolls the provider checklist, or its setup terminal's scrollback; the
/// dialog swallows the wheel everywhere.
pub fn handleProviderOnboardingWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    return onboarding_modal.handleWheel(state, width, height, x, y, wheel_y);
}

/// Onboarding dialog pointer buttons (text selection, its menu, the setup
/// terminal) ahead of the shared modal hits.
pub fn handleOnboardingMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    // Settings sits above onboarding when open; its selectable status text
    // shares this early routing slot.
    if (settings_modal.handleTextMouseButton(state, x, y, button, down, clicks)) return true;
    // The issue picker's selectable error line shares this early slot.
    if (command_palette.handleTextMouseButton(state, x, y, button, down, clicks)) return true;
    // The rewind sheet's file paths and summary are selectable text.
    if (rewind_sheet.handleTextMouseButton(state, x, y, button, down, clicks)) return true;
    // The bug report sheet's notes, draft, errors and link are selectable.
    if (bug_report_sheet.handleTextMouseButton(state, x, y, button, down, clicks)) return true;
    return onboarding_modal.handleMouseButton(state, x, y, button, down, clicks);
}

pub fn handleOnboardingMouseMotion(state: *runtime.AppState, x: f32, y: f32, buttons: palette.event.ButtonState) bool {
    if (settings_modal.handleTextMouseMotion(state, x, y)) return true;
    if (command_palette.handleTextMouseMotion(state, x, y)) return true;
    if (rewind_sheet.handleTextMouseMotion(state, x, y)) return true;
    if (bug_report_sheet.handleTextMouseMotion(state, x, y)) return true;
    return onboarding_modal.handleMouseMotion(state, x, y, buttons);
}

/// OS cursor over a topmost onboarding dialog (or Settings text); null otherwise.
pub fn onboardingSystemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (settings_modal.textSystemCursorAt(state, x, y)) |cursor| return cursor;
    if (command_palette.textSystemCursorAt(state, x, y)) |cursor| return cursor;
    if (rewind_sheet.textSystemCursorAt(state, x, y)) |cursor| return cursor;
    if (bug_report_sheet.systemCursorAt(state, x, y)) |cursor| return cursor;
    return onboarding_modal.systemCursorAt(state, x, y);
}

fn registerWorkspaceAddModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.project_controller.show_creator) return;
    const modal_w = theme.clampf(width * 0.34, theme.scaledUi(360.0), theme.scaledUi(500.0));
    const notice_h: f32 = if (state.projectImportNotice().len > 0) theme.scaledUi(24.0) else 0.0;
    const modal_h = theme.scaledUi(320.0) + notice_h;
    const modal: palette.Rect = .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
    registerModalChromeHits(state, width, height, modal, false);
    const pad = theme.scaledUi(18.0);
    var y = modal.y + pad;
    y += theme.scaledUi(30.0);
    y += theme.scaledUi(72.0);
    const name_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(34.0) };
    queueModalHit(state, name_rect, .project_import_name_input, 0);
    y += theme.scaledUi(44.0);
    const button_gap = theme.scaledUi(10.0);
    const browse_w = (modal.w - pad * 2.0 - button_gap) * 0.5;
    const browse_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = browse_w, .h = theme.scaledUi(36.0) };
    const create_rect: palette.Rect = .{ .x = browse_rect.x + browse_rect.w + button_gap, .y = y, .w = browse_w, .h = browse_rect.h };
    queueModalHit(state, browse_rect, .project_import_browse, 0);
    queueModalHit(state, create_rect, .project_import_create_dir, 0);
    y += theme.scaledUi(44.0);
    const add_w = theme.scaledUi(92.0);
    const row_gap = theme.scaledUi(10.0);
    const input_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0 - add_w - row_gap, .h = theme.scaledUi(34.0) };
    const add_rect: palette.Rect = .{ .x = input_rect.x + input_rect.w + row_gap, .y = y, .w = add_w, .h = theme.scaledUi(34.0) };
    queueModalHit(state, input_rect, .project_import_input, 0);
    queueModalHit(state, add_rect, .project_import_submit, 0);
    y += theme.scaledUi(46.0);
    const cancel_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = theme.scaledUi(120.0), .h = theme.scaledUi(34.0) };
    queueModalHit(state, cancel_rect, .project_import_cancel, 0);
}

fn registerWorkspaceRenameModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    const rename_index = state.rename_project_index orelse return;
    if (rename_index >= state.project_controller.projects.items.len) return;
    const modal_w = theme.clampf(width * 0.28, theme.scaledUi(320.0), theme.scaledUi(420.0));
    const modal_h = theme.scaledUi(188.0);
    const modal: palette.Rect = .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
    registerModalChromeHits(state, width, height, modal, true);
    const pad = theme.scaledUi(18.0);
    const input_rect: palette.Rect = .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(76.0), .w = modal.w - pad * 2.0, .h = theme.scaledUi(34.0) };
    const gap = theme.scaledUi(10.0);
    const button_w = (input_rect.w - gap) * 0.5;
    const cancel_rect: palette.Rect = .{ .x = input_rect.x, .y = modal.y + modal.h - pad - theme.scaledUi(34.0), .w = button_w, .h = theme.scaledUi(34.0) };
    const submit_rect: palette.Rect = .{ .x = cancel_rect.x + cancel_rect.w + gap, .y = cancel_rect.y, .w = button_w, .h = cancel_rect.h };
    queueModalHit(state, input_rect, .project_rename_input, 0);
    queueModalHit(state, cancel_rect, .project_rename_cancel, 0);
    queueModalHit(state, submit_rect, .project_rename_submit, 0);
}

fn registerThreadImportModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (state.thread_import_provider == null) return;
    const project_index = state.thread_import_project_index orelse return;
    if (project_index >= state.project_controller.projects.items.len) return;
    const modal_w = theme.clampf(width * 0.42, theme.scaledUi(460.0), theme.scaledUi(640.0));
    const modal_h = theme.clampf(height * 0.66, theme.scaledUi(420.0), theme.scaledUi(620.0));
    const modal: palette.Rect = .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
    registerModalChromeHits(state, width, height, modal, true);
    const pad = theme.scaledUi(18.0);
    var y = modal.y + pad;
    y += theme.scaledUi(26.0);
    y += theme.scaledUi(20.0);
    y += theme.scaledUi(24.0);
    y += theme.scaledUi(48.0);
    const input_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(34.0) };
    queueModalHit(state, input_rect, .thread_import_input, 0);
    y += theme.scaledUi(44.0);
    const refresh_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = @max(theme.scaledUi(112.0), input_rect.w * 0.28), .h = theme.scaledUi(32.0) };
    queueModalHit(state, refresh_rect, .thread_import_refresh, 0);
    y += theme.scaledUi(42.0);
    const notice_h = if (state.threadImportNotice().len > 0) theme.scaledUi(24.0) else 0.0;
    const button_h = theme.scaledUi(34.0);
    const list_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = input_rect.w, .h = modal.y + modal.h - pad - button_h - notice_h - theme.scaledUi(16.0) - y };
    if (state.thread_import_threads.items.len != 0) {
        const row_h = theme.scaledUi(42.0);
        for (state.thread_import_threads.items, 0..) |_, index| {
            const row: palette.Rect = .{ .x = list_rect.x + theme.scaledUi(6.0), .y = list_rect.y + theme.scaledUi(6.0) + @as(f32, @floatFromInt(index)) * row_h, .w = list_rect.w - theme.scaledUi(12.0), .h = row_h - theme.scaledUi(2.0) };
            if (row.y + row.h > list_rect.y + list_rect.h) break;
            queueModalHit(state, row, .thread_import_select, index);
        }
    }
    const button_y = modal.y + modal.h - pad - button_h;
    const gap = theme.scaledUi(10.0);
    const button_w = (input_rect.w - gap) * 0.5;
    const cancel_rect: palette.Rect = .{ .x = modal.x + pad, .y = button_y, .w = button_w, .h = button_h };
    const submit_rect: palette.Rect = .{ .x = cancel_rect.x + button_w + gap, .y = button_y, .w = button_w, .h = button_h };
    queueModalHit(state, cancel_rect, .thread_import_cancel, 0);
    queueModalHit(state, submit_rect, .thread_import_submit, 0);
}

// Renders the full-size image preview modal over the workspace.
fn renderImageModal(state: *runtime.AppState, width: f32, height: f32) void {
    const modal_path = state.modal_image_path orelse return;
    const modal_padding_x: f32 = 22.0;
    const modal_padding_y: f32 = 20.0;
    const modal_width = @min(width * 0.78, 980.0);
    const modal_height = @min(height * 0.82, 760.0);
    const modal: palette.Rect = .{ .x = (width - modal_width) * 0.5, .y = (height - modal_height) * 0.5, .w = modal_width, .h = modal_height };
    drawModalChromeVisual(state, width, height, modal);

    const texture = state.ensureImageTexture(modal_path);
    const close_size: f32 = 28.0;
    const header_gap: f32 = 12.0;
    const content: palette.Rect = .{ .x = modal.x + modal_padding_x, .y = modal.y + modal_padding_y, .w = modal.w - modal_padding_x * 2.0, .h = modal.h - modal_padding_y * 2.0 };
    const close_rect: palette.Rect = .{ .x = content.x + content.w - close_size, .y = content.y, .w = close_size, .h = close_size };
    const zoom_gap = theme.scaledUi(6.0);
    const zoom_label_w = theme.scaledUi(54.0);
    const zoom_out_rect: palette.Rect = .{
        .x = close_rect.x - header_gap - close_size * 2.0 - zoom_label_w - zoom_gap * 2.0,
        .y = content.y,
        .w = close_size,
        .h = close_size,
    };
    const zoom_label_rect: palette.Rect = .{
        .x = zoom_out_rect.x + close_size + zoom_gap,
        .y = content.y,
        .w = zoom_label_w,
        .h = close_size,
    };
    const zoom_in_rect: palette.Rect = .{
        .x = zoom_label_rect.x + zoom_label_w + zoom_gap,
        .y = content.y,
        .w = close_size,
        .h = close_size,
    };
    const header_text_width = @max(zoom_out_rect.x - content.x - header_gap, 160.0);
    drawActionButton(state, close_rect, "x", theme.withAlpha(theme.COLOR_PANEL_MUTED, 220));
    drawActionButton(state, zoom_out_rect, "-", theme.withAlpha(theme.COLOR_PANEL_MUTED, 220));
    drawActionButton(state, zoom_in_rect, "+", theme.withAlpha(theme.COLOR_PANEL_MUTED, 220));
    var zoom_label_buf: [16]u8 = undefined;
    const zoom_percent: i32 = @intFromFloat(state.modal_image_zoom * 100.0);
    const zoom_label = std.fmt.bufPrint(&zoom_label_buf, "{d}%", .{zoom_percent}) catch "100%";
    const zoom_font_size = theme.scaledUi(13.0);
    const zoom_label_text_w = @as(f32, @floatFromInt(zoom_label.len)) * zoom_font_size * 0.52;
    queuePaletteText(state, .{
        .x = zoom_label_rect.x + @max((zoom_label_rect.w - zoom_label_text_w) * 0.5, 0.0),
        .y = zoom_label_rect.y + (zoom_label_rect.h - zoom_font_size * 1.25) * 0.5,
        .w = @min(zoom_label_text_w, zoom_label_rect.w),
        .h = zoom_font_size * 1.25,
    }, zoom_label, paletteColor(theme.COLOR_TEXT_MUTED), zoom_font_size, modal);
    queuePaletteText(state, .{ .x = content.x, .y = content.y, .w = header_text_width, .h = theme.scaledUi(22.0) }, chat_panel.attachmentDisplayName(std.fs.path.basename(modal_path)), paletteColor(theme.COLOR_WHITE), theme.scaledUi(16.0), modal);
    queuePaletteText(state, .{ .x = content.x, .y = content.y + theme.scaledUi(24.0), .w = header_text_width, .h = theme.scaledUi(20.0) }, if (chat_panel.attachmentDisplayName(modal_path).ptr == modal_path.ptr) modal_path else "Sent from another device", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(13.0), modal);

    const canvas = imageModalCanvasRect(width, height);
    queuePaletteRoundedRect(state, canvas, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(10.0));
    queuePaletteBorder(state, canvas, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(10.0), theme.scaledUi(1.0));
    const image_max_w = @max(canvas.w - theme.scaledUi(32.0), 80.0);
    const image_max_h = @max(canvas.h - theme.scaledUi(32.0), 80.0);

    if (texture) |cached| {
        const dims = runtime.scaledImageSize(cached.width, cached.height, image_max_w, image_max_h);
        const zoomed_w = dims[0] * state.modal_image_zoom;
        const zoomed_h = dims[1] * state.modal_image_zoom;
        const max_pan_x = @max((zoomed_w - canvas.w) * 0.5, 0.0);
        const max_pan_y = @max((zoomed_h - canvas.h) * 0.5, 0.0);
        state.clampImageModalPan(max_pan_x, max_pan_y);
        state.palette_overlay_batch.image(
            state.allocator,
            .{
                .x = canvas.x + (canvas.w - zoomed_w) * 0.5 + state.modal_image_pan_x,
                .y = canvas.y + (canvas.h - zoomed_h) * 0.5 + state.modal_image_pan_y,
                .w = zoomed_w,
                .h = zoomed_h,
            },
            palette.TextureId.init(cached.texture_id),
            .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 },
            // Untinted: the theme text colour would darken the image on light themes.
            palette.Color.white,
            canvas,
        ) catch {};
    } else {
        const unavailable_rect: palette.Rect = .{ .x = canvas.x + theme.scaledUi(16.0), .y = canvas.y + theme.scaledUi(16.0), .w = image_max_w, .h = @min(image_max_h, 240.0) };
        queuePaletteRoundedRect(state, unavailable_rect, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(10.0));
        queuePaletteBorder(state, unavailable_rect, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(10.0), theme.scaledUi(1.0));
        queuePaletteText(state, .{
            .x = unavailable_rect.x + theme.scaledUi(16.0),
            .y = unavailable_rect.y + (unavailable_rect.h - theme.scaledUi(18.0)) * 0.5,
            .w = unavailable_rect.w - theme.scaledUi(32.0),
            .h = theme.scaledUi(22.0),
        }, "Preview unavailable", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(16.0), unavailable_rect);
    }
}

/// "Report a bug" sheet, with its description field drawn by the shared
/// modal text field so editing, selection and clipboard behave like every
/// other modal input.
fn renderBugReportSheet(state: *runtime.AppState, width: f32, height: f32) void {
    bug_report_sheet.render(state, width, height);
    const field = bug_report_sheet.describeField(state, width, height) orelse return;
    drawTextField(state, field, state.bug_report.description(), bug_report_sheet.DESCRIBE_HINT, state.palette_modal_text_focus == .bug_report_description, state.bug_report.description_cursor);
}

/// Shows the modal used to rename the active workspace or chat.
fn renderWorkspaceRenameModal(state: *runtime.AppState, width: f32, height: f32) void {
    const rename_index = state.rename_project_index orelse return;
    if (rename_index >= state.project_controller.projects.items.len) {
        state.rename_project_index = null;
        return;
    }
    const modal_w = theme.clampf(width * 0.28, theme.scaledUi(320.0), theme.scaledUi(420.0));
    const modal_h = theme.scaledUi(188.0);
    const modal: palette.Rect = .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
    drawModalChromeVisual(state, width, height, modal);
    const pad = theme.scaledUi(18.0);
    const renaming_thread = state.rename_thread_index != null;
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + pad, .w = modal.w - pad * 2.0, .h = theme.scaledUi(24.0) }, if (renaming_thread) "Rename chat" else "Rename workspace", paletteColor(theme.COLOR_WHITE), theme.scaledUi(theme.ui.FONT_TITLE), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(44.0), .w = modal.w - pad * 2.0, .h = theme.scaledUi(20.0) }, state.project_controller.projects.items[rename_index].path, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(theme.ui.FONT_BODY), modal);
    const input_rect: palette.Rect = .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(76.0), .w = modal.w - pad * 2.0, .h = theme.scaledUi(34.0) };
    drawTextField(state, input_rect, state.renameInput(), if (renaming_thread) "Chat title" else "Workspace label", state.palette_modal_text_focus == .project_rename, state.project_rename_cursor);
    const gap = theme.scaledUi(10.0);
    const button_w = (input_rect.w - gap) * 0.5;
    const cancel_rect: palette.Rect = .{ .x = input_rect.x, .y = modal.y + modal.h - pad - theme.scaledUi(34.0), .w = button_w, .h = theme.scaledUi(34.0) };
    const submit_rect: palette.Rect = .{ .x = cancel_rect.x + cancel_rect.w + gap, .y = cancel_rect.y, .w = button_w, .h = cancel_rect.h };
    drawActionButton(state, cancel_rect, "Cancel", theme.COLOR_PANEL_ALT);
    drawActionButton(state, submit_rect, "Rename", theme.accent());
}

// Add-workspace modal for optional folder selection and creation.
fn renderWorkspaceAddModal(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.project_controller.show_creator) return;
    const modal_w = theme.clampf(width * 0.34, theme.scaledUi(360.0), theme.scaledUi(500.0));
    const notice = state.projectImportNotice();
    const notice_h: f32 = if (notice.len > 0) theme.scaledUi(24.0) else 0.0;
    const modal_h = theme.scaledUi(320.0) + notice_h;
    const modal: palette.Rect = .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
    drawModalChromeVisual(state, width, height, modal);
    const pad = theme.scaledUi(18.0);
    var y = modal.y + pad;
    queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(24.0) }, "New workspace", paletteColor(theme.COLOR_WHITE), theme.scaledUi(theme.ui.FONT_TITLE), modal);
    y += theme.scaledUi(30.0);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(18.0) }, "Blank folder creates a numbered workspace.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(theme.ui.FONT_BODY), modal);
    y += theme.scaledUi(18.0);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(18.0) }, "Verde manages its working directory.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(theme.ui.FONT_BODY), modal);
    y += theme.scaledUi(18.0);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(18.0) }, "Blank name uses the shown default.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(theme.ui.FONT_BODY), modal);
    y += theme.scaledUi(24.0);
    var default_name_buf: [64]u8 = undefined;
    const default_name = state.defaultProjectImportName(&default_name_buf);
    var name_placeholder_buf: [96]u8 = undefined;
    const name_placeholder = std.fmt.bufPrint(&name_placeholder_buf, "{s} (default name)", .{default_name}) catch default_name;
    const name_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(34.0) };
    drawTextField(state, name_rect, state.importProjectNameDraft(), name_placeholder, state.palette_modal_text_focus == .project_import_name, state.project_import_name_cursor);
    y += theme.scaledUi(44.0);
    const button_gap = theme.scaledUi(10.0);
    const browse_w = (modal.w - pad * 2.0 - button_gap) * 0.5;
    const browse_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = browse_w, .h = theme.scaledUi(36.0) };
    const create_rect: palette.Rect = .{ .x = browse_rect.x + browse_rect.w + button_gap, .y = y, .w = browse_w, .h = browse_rect.h };
    drawActionButton(state, browse_rect, "Open existing folder", theme.COLOR_PANEL_ALT);
    drawActionButton(state, create_rect, "New folder...", theme.COLOR_GREEN);
    y += theme.scaledUi(44.0);
    const add_w = theme.scaledUi(92.0);
    const row_gap = theme.scaledUi(10.0);
    const input_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0 - add_w - row_gap, .h = theme.scaledUi(34.0) };
    const add_rect: palette.Rect = .{ .x = input_rect.x + input_rect.w + row_gap, .y = y, .w = add_w, .h = theme.scaledUi(34.0) };
    drawTextField(state, input_rect, state.importDirectoryDraft(), "Folder path (optional)", state.palette_modal_text_focus == .project_import, state.project_import_cursor);
    drawActionButton(state, add_rect, "Create", theme.accent());
    y += theme.scaledUi(46.0);
    const cancel_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = theme.scaledUi(120.0), .h = theme.scaledUi(34.0) };
    drawActionButton(state, cancel_rect, "Cancel", theme.COLOR_PANEL_ALT);
    if (notice.len > 0) {
        y += theme.scaledUi(42.0);
        queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(20.0) }, notice, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(12.0), modal);
    }
}

fn renderTranscriptSelectionModal(state: *runtime.AppState, width: f32, height: f32) void {
    const transcript_text = state.transcriptSelectionBuffer() orelse return;
    _ = state.consumeTranscriptSelectionModalRequest();
    const modal: palette.Rect = .{ .x = (width - @min(width * 0.76, theme.scaledUi(980.0))) * 0.5, .y = (height - @min(height * 0.8, theme.scaledUi(760.0))) * 0.5, .w = @min(width * 0.76, theme.scaledUi(980.0)), .h = @min(height * 0.8, theme.scaledUi(760.0)) };
    drawModalChromeVisual(state, width, height, modal);
    const pad = theme.scaledUi(18.0);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + pad, .w = modal.w - pad * 2.0, .h = theme.scaledUi(24.0) }, "Thread text", paletteColor(theme.COLOR_WHITE), theme.scaledUi(17.0), modal);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(44.0), .w = modal.w - pad * 2.0, .h = theme.scaledUi(20.0) }, "Ctrl+C copies the modal text.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), modal);
    const close_rect: palette.Rect = .{ .x = modal.x + pad, .y = modal.y + modal.h - pad - theme.scaledUi(34.0), .w = theme.scaledUi(112.0), .h = theme.scaledUi(34.0) };
    const text_rect: palette.Rect = .{ .x = modal.x + pad, .y = modal.y + theme.scaledUi(74.0), .w = modal.w - pad * 2.0, .h = close_rect.y - modal.y - theme.scaledUi(86.0) };
    queuePaletteRoundedRect(state, text_rect, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(8.0));
    queuePaletteBorder(state, text_rect, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(8.0), theme.scaledUi(1.0));
    queuePaletteText(state, .{ .x = text_rect.x + theme.scaledUi(12.0), .y = text_rect.y + theme.scaledUi(10.0), .w = text_rect.w - theme.scaledUi(24.0), .h = text_rect.h - theme.scaledUi(20.0) }, transcript_text, paletteColor(theme.COLOR_WHITE), theme.scaledUi(13.0), text_rect);
    drawActionButton(state, close_rect, "Close", theme.COLOR_PANEL_ALT);
}

fn renderThreadImportModal(state: *runtime.AppState, width: f32, height: f32) void {
    const provider = state.thread_import_provider orelse return;
    const project_index = state.thread_import_project_index orelse return;
    if (project_index >= state.project_controller.projects.items.len) {
        state.cancelThreadImport();
        return;
    }
    const modal_w = theme.clampf(width * 0.42, theme.scaledUi(460.0), theme.scaledUi(640.0));
    const modal_h = theme.clampf(height * 0.66, theme.scaledUi(420.0), theme.scaledUi(620.0));
    const modal: palette.Rect = .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
    drawModalChromeVisual(state, width, height, modal);
    const pad = theme.scaledUi(18.0);
    var y = modal.y + pad;
    const project = &state.project_controller.projects.items[project_index];
    queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(24.0) }, threadImportHeading(provider), paletteColor(theme.COLOR_WHITE), theme.scaledUi(17.0), modal);
    y += theme.scaledUi(26.0);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(18.0) }, project.label, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), modal);
    y += theme.scaledUi(20.0);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(18.0) }, project.path, paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), modal);
    y += theme.scaledUi(24.0);
    queuePaletteText(state, .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(40.0) }, threadImportDescription(provider), paletteColor(theme.COLOR_WHITE), theme.scaledUi(13.0), modal);
    y += theme.scaledUi(48.0);
    const input_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = modal.w - pad * 2.0, .h = theme.scaledUi(34.0) };
    drawTextField(state, input_rect, state.threadImportThreadId(), threadImportHint(provider), state.palette_modal_text_focus == .thread_import, state.thread_import_cursor);
    y += theme.scaledUi(44.0);
    const refresh_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = @max(theme.scaledUi(112.0), input_rect.w * 0.28), .h = theme.scaledUi(32.0) };
    drawActionButton(state, refresh_rect, "Refresh list", theme.COLOR_PANEL_MUTED);
    y += theme.scaledUi(42.0);
    const notice_h = if (state.threadImportNotice().len > 0) theme.scaledUi(24.0) else 0.0;
    const button_h = theme.scaledUi(34.0);
    const list_rect: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = input_rect.w, .h = modal.y + modal.h - pad - button_h - notice_h - theme.scaledUi(16.0) - y };
    queuePaletteRoundedRect(state, list_rect, paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.03)), theme.scaledUi(8.0));
    queuePaletteBorder(state, list_rect, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(8.0), theme.scaledUi(1.0));
    if (state.thread_import_threads.items.len == 0) {
        queuePaletteText(state, .{ .x = list_rect.x + theme.scaledUi(12.0), .y = list_rect.y + theme.scaledUi(12.0), .w = list_rect.w - theme.scaledUi(24.0), .h = theme.scaledUi(20.0) }, emptyThreadImportListNotice(provider), paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), list_rect);
    } else {
        const row_h = theme.scaledUi(42.0);
        for (state.thread_import_threads.items, 0..) |thread, index| {
            const row: palette.Rect = .{ .x = list_rect.x + theme.scaledUi(6.0), .y = list_rect.y + theme.scaledUi(6.0) + @as(f32, @floatFromInt(index)) * row_h, .w = list_rect.w - theme.scaledUi(12.0), .h = row_h - theme.scaledUi(2.0) };
            if (row.y + row.h > list_rect.y + list_rect.h) break;
            const selected = state.thread_import_selected_index != null and state.thread_import_selected_index.? == index;
            const row_hovered = state.thread_import_hover_index != null and state.thread_import_hover_index.? == index;
            if (selected) {
                const sel_bg = if (row_hovered)
                    paletteColor(theme.raise(theme.COLOR_PANEL_MUTED, 0.10))
                else
                    paletteColor(theme.COLOR_PANEL_MUTED);
                queuePaletteRoundedRect(state, row, sel_bg, theme.scaledUi(6.0));
            } else if (row_hovered) {
                queuePaletteRoundedRect(state, row, paletteColor(theme.raise(theme.COLOR_PANEL_MUTED, 0.06)), theme.scaledUi(6.0));
                queuePaletteBorder(state, row, paletteColor(theme.raise(theme.borderMuted(), 0.02)), theme.scaledUi(6.0), theme.scaledUi(1.0));
            }
            const title_col = paletteColor(theme.COLOR_WHITE);
            const id_col = paletteColor(if (row_hovered) theme.COLOR_TEXT_MUTED else theme.COLOR_TEXT_SUBTLE);
            const text_w = row.w - theme.scaledUi(16.0);
            const title_font = theme.scaledUi(13.0);
            const id_font = theme.scaledUi(12.0);
            const title = truncateThreadImportLabel(state, threadImportSingleLineLabel(thread.title), text_w, title_font);
            const id = truncateThreadImportLabel(state, threadImportSingleLineLabel(thread.id), text_w, id_font);
            queuePaletteText(state, .{ .x = row.x + theme.scaledUi(8.0), .y = row.y + theme.scaledUi(4.0), .w = text_w, .h = theme.scaledUi(18.0) }, title, title_col, title_font, row);
            queuePaletteText(state, .{ .x = row.x + theme.scaledUi(8.0), .y = row.y + theme.scaledUi(22.0), .w = text_w, .h = theme.scaledUi(16.0) }, id, id_col, id_font, row);
        }
    }

    const button_y = modal.y + modal.h - pad - button_h;
    if (state.threadImportNotice().len > 0) {
        queuePaletteText(state, .{ .x = modal.x + pad, .y = button_y - theme.scaledUi(26.0), .w = input_rect.w, .h = theme.scaledUi(20.0) }, state.threadImportNotice(), paletteColor(theme.COLOR_YELLOW), theme.scaledUi(13.0), modal);
    }
    const gap = theme.scaledUi(10.0);
    const button_w = (input_rect.w - gap) * 0.5;
    const cancel_rect: palette.Rect = .{ .x = modal.x + pad, .y = button_y, .w = button_w, .h = button_h };
    const submit_rect: palette.Rect = .{ .x = cancel_rect.x + button_w + gap, .y = button_y, .w = button_w, .h = button_h };
    drawActionButton(state, cancel_rect, "Cancel", theme.COLOR_PANEL_MUTED);
    drawActionButton(state, submit_rect, "Import", theme.COLOR_GREEN);
}

fn threadImportHeading(provider: runtime.Provider) []const u8 {
    return switch (provider) {
        .codex => "Import Codex thread",
        .opencode => "Import OpenCode thread",
        .claude => "Import Claude thread",
        .cursor => "Import Cursor thread",
        .pi => "Import Pi thread",
        .fx => "Import FX thread",
        .antigravity => "Import Antigravity conversation",
        .grok => "Import Grok thread",
        .muse => "Import Muse thread",
        .custom_acp => "Import agent thread",
    };
}

fn threadImportDescription(provider: runtime.Provider) []const u8 {
    return switch (provider) {
        .codex => "Import loads the existing Codex transcript into this workspace and binds future turns to the same thread.",
        .opencode => "Import loads the existing OpenCode transcript into this workspace and binds future turns to the same thread.",
        .claude => "Import loads the existing Claude transcript into this workspace and binds future turns to the same thread.",
        .cursor => "Import loads the existing Cursor transcript into this workspace and binds future turns to the same thread.",
        .pi => "Import loads the existing Pi transcript into this workspace and binds future turns to the same thread.",
        .fx => "Import loads the existing FX transcript into this workspace and binds future turns to the same thread.",
        .antigravity => "Import loads the existing Antigravity conversation into this workspace and binds future turns to the same thread.",
        .grok => "Import loads the existing Grok transcript into this workspace and binds future turns to the same thread.",
        .muse => "Import loads the existing Muse transcript into this workspace and binds future turns to the same session.",
        .custom_acp => "Custom ACP agents do not support thread import.",
    };
}

fn threadImportHint(provider: runtime.Provider) [:0]const u8 {
    return switch (provider) {
        .codex => "Paste a Codex thread ID",
        .opencode => "Paste an OpenCode thread ID",
        .claude => "Paste a Claude thread ID",
        .cursor => "Paste a Cursor thread ID",
        .pi => "Paste a Pi session ID",
        .fx => "Paste an FX session ID",
        .antigravity => "Paste an Antigravity conversation ID",
        .grok => "Paste a Grok session ID",
        .muse => "Paste a Muse session ID",
        .custom_acp => "Paste an agent session ID",
    };
}

fn emptyThreadImportListNotice(provider: runtime.Provider) []const u8 {
    return switch (provider) {
        .codex => "No cached Codex threads to show.",
        .opencode => "No cached OpenCode threads to show.",
        .claude => "No cached Claude threads to show.",
        .cursor => "No cached Cursor threads to show.",
        .pi => "No cached Pi threads to show.",
        .fx => "No cached FX threads to show.",
        .antigravity => "No cached Antigravity conversations to show.",
        .grok => "No cached Grok threads to show.",
        .muse => "No cached Muse sessions to show.",
        .custom_acp => "No cached agent sessions to show.",
    };
}

fn threadImportSingleLineLabel(value: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    const line_end = std.mem.findAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return std.mem.trimEnd(u8, trimmed[0..line_end], " \t");
}

// Import summaries come from external providers, so measure and bound their
// labels before handing them to Palette's fixed-height rows.
fn truncateThreadImportLabel(state: *runtime.AppState, value: []const u8, max_width: f32, font_size: f32) []const u8 {
    if (value.len == 0 or text_measure.textWidth(.ui, font_size, value) <= max_width) return value;
    const ellipsis = "…";
    const ellipsis_width = text_measure.textWidth(.ui, font_size, ellipsis);
    var low: usize = 0;
    var high: usize = value.len - 1;
    var best: usize = 0;
    while (low <= high) {
        const mid = low + (high - low) / 2;
        var prefix_end = mid;
        while (prefix_end > 0 and (value[prefix_end] & 0xC0) == 0x80) prefix_end -= 1;
        if (text_measure.textWidth(.ui, font_size, value[0..prefix_end]) + ellipsis_width <= max_width) {
            best = @max(best, prefix_end);
            low = mid + 1;
        } else {
            if (mid == 0) break;
            high = mid - 1;
        }
    }
    if (best == 0) return ellipsis;
    return std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s}{s}", .{ value[0..best], ellipsis }) catch value;
}

test "thread import labels use only the first non-empty line" {
    try std.testing.expectEqualStrings("First title", threadImportSingleLineLabel(" \nFirst title  \r\nSecond line"));
    try std.testing.expectEqualStrings("One line", threadImportSingleLineLabel("\tOne line\t"));
}

test "runtime credential input filters edits and wipes removed bytes" {
    var state: runtime.AppState = undefined;
    // Fields read by modal key/text routing and new-chat defaults.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.pairing_approvals = .{};
    // Zero the sentinel too: `[0..]` on a sentinel-terminated array stops
    // before the terminator, and the buffer accessor checks it.
    state.runtime_credential_token_storage = std.mem.zeroes(@TypeOf(state.runtime_credential_token_storage));
    state.runtime_credential_token_cursor = 0;
    state.palette_modal_text_focus = .runtime_credential;
    state.modal_text_selection_anchor = null;
    state.modal_text_drag_active = false;
    state.runtime_credential_profile_id = null;
    state.runtime_pin_proposal = null;

    try std.testing.expect(handlePaletteTextInput(&state, "abc \nDEF\t$"));
    try std.testing.expectEqualStrings("abcDEF$", state.runtimeCredentialToken());

    // Insertion replaces the active selection first and applies the same
    // printable, no-space contract used by the secret store.
    state.modal_text_selection_anchor = 3;
    state.runtime_credential_token_cursor = 6;
    try std.testing.expect(handlePaletteTextInput(&state, "pq\n r"));
    try std.testing.expectEqualStrings("abcpqr$", state.runtimeCredentialToken());
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);

    state.runtime_credential_token_cursor = state.runtimeCredentialToken().len;
    const before_backspace = state.runtimeCredentialToken().len;
    try std.testing.expect(deleteModalText(&state, true));
    try std.testing.expectEqualStrings("abcpqr", state.runtimeCredentialToken());
    try std.testing.expectEqual(@as(u8, 0), state.runtime_credential_token_storage[before_backspace - 1]);
    state.runtime_credential_token_cursor = 3;
    const before_delete = state.runtimeCredentialToken().len;
    try std.testing.expect(deleteModalText(&state, false));
    try std.testing.expectEqualStrings("abcqr", state.runtimeCredentialToken());
    try std.testing.expectEqual(@as(u8, 0), state.runtime_credential_token_storage[before_delete - 1]);

    const previous_len = state.runtimeCredentialToken().len;
    state.modal_text_selection_anchor = 0;
    state.runtime_credential_token_cursor = previous_len;
    try std.testing.expect(deleteModalSelection(&state));
    try std.testing.expectEqualStrings("", state.runtimeCredentialToken());
    for (state.runtime_credential_token_storage[0..previous_len]) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
}

test "runtime credential input honors selection navigation pointer and blur contract" {
    var state: runtime.AppState = undefined;
    // Fields read by modal key/text routing and new-chat defaults.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.pairing_approvals = .{};
    // Zero the sentinel too: `[0..]` on a sentinel-terminated array stops
    // before the terminator, and the buffer accessor checks it.
    state.runtime_credential_token_storage = std.mem.zeroes(@TypeOf(state.runtime_credential_token_storage));
    @memcpy(state.runtime_credential_token_storage[0..7], "abc/def");
    state.runtime_credential_token_cursor = 3;
    state.palette_modal_text_focus = .runtime_credential;
    state.modal_text_selection_anchor = null;
    state.modal_text_drag_active = false;
    state.runtime_credential_profile_id = null;
    state.runtime_pin_proposal = null;

    try std.testing.expect(moveModalCursorWithShift(&state, 0, true));
    try std.testing.expectEqual(@as(?usize, 3), state.modal_text_selection_anchor);
    try std.testing.expectEqual(@as(usize, 0), state.runtime_credential_token_cursor);
    try std.testing.expect(moveModalCursorWithShift(&state, 7, false));
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);

    const word = modalWordBoundsAt(state.runtimeCredentialToken(), 5);
    try std.testing.expectEqual(@as(usize, 4), word.start);
    try std.testing.expectEqual(@as(usize, 7), word.end);

    const input_rect: palette.Rect = .{ .x = 20.0, .y = 20.0, .w = 300.0, .h = 36.0 };
    focusModalInput(&state, .runtime_credential, input_rect, input_rect.x, 3);
    try std.testing.expectEqual(@as(?usize, 0), state.modal_text_selection_anchor);
    try std.testing.expectEqual(@as(usize, 7), state.runtime_credential_token_cursor);
    try std.testing.expect(!state.modal_text_drag_active);

    focusModalInput(&state, .runtime_credential, input_rect, input_rect.x + input_rect.w, 1);
    try std.testing.expectEqual(@as(?usize, 7), state.modal_text_selection_anchor);
    try std.testing.expectEqual(@as(usize, 7), state.runtime_credential_token_cursor);
    try std.testing.expect(state.modal_text_drag_active);

    blurPaletteModalTextInput(&state);
    try std.testing.expectEqual(runtime.PaletteModalTextFocus.none, state.palette_modal_text_focus);
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);
    try std.testing.expect(!state.modal_text_drag_active);

    // Blurred runtime modals still consume SDL text_input so a paired event
    // cannot reach an obscured composer or terminal.
    state.runtime_credential_profile_id = @constCast("profile-remote");
    try std.testing.expect(handlePaletteTextInput(&state, "must-not-leak"));
    try std.testing.expectEqualStrings("abc/def", state.runtimeCredentialToken());
}

test "runtime credential renderer receives only a same-length mask" {
    var mask_storage: [4096]u8 = undefined;
    const masked = maskedRuntimeCredential(&mask_storage, "not-a-renderable-secret".len);
    try std.testing.expectEqual(@as(usize, "not-a-renderable-secret".len), masked.len);
    for (masked) |byte| try std.testing.expectEqual(@as(u8, '*'), byte);
    try std.testing.expect(!std.mem.eql(u8, masked, "not-a-renderable-secret"));
}

test "Pair wizard form stacks link, runtime name, and device name on separate rows" {
    var state: runtime.AppState = undefined;
    // Fields read by modal key/text routing and new-chat defaults.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.runtime_connections = .{};
    state.runtime_connections.wizard_step = .form;
    state.runtime_connections.wizard_method = .pair;

    const pair_layout = runtimeWizardLayout(&state, 1200.0, 900.0);
    const pair_link = pair_layout.fields[@backingInt(WizardField.control_plane_url)];
    const label = pair_layout.fields[@backingInt(WizardField.label)];
    const device_label = pair_layout.fields[@backingInt(WizardField.device_label)];
    try std.testing.expect(label.y >= pair_link.y + pair_link.h);
    try std.testing.expect(device_label.y >= label.y + label.h);
    try std.testing.expectEqual(label.x, pair_link.x);
    try std.testing.expectEqual(label.w, pair_link.w);
    try std.testing.expectEqualSlices(
        WizardField,
        &.{ .control_plane_url, .label, .device_label },
        state.runtime_connections.visibleFields(),
    );

    // Editing a saved direct profile has no grant to exchange: two fields.
    state.runtime_connections.wizard_mode = .edit;
    try std.testing.expectEqualSlices(
        WizardField,
        &.{ .label, .control_plane_url },
        state.runtime_connections.visibleFields(),
    );
    state.runtime_connections.wizard_mode = .add;

    state.runtime_connections.wizard_method = .ssh;
    const ssh_layout = runtimeWizardLayout(&state, 1200.0, 900.0);
    try std.testing.expect(pair_layout.modal.h < ssh_layout.modal.h);
}

test "Connect wizard keeps the empty-inventory notice inside the modal and offers Refresh" {
    var state: runtime.AppState = undefined;
    // Fields read by modal key/text routing and new-chat defaults.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.runtime_connections = .{};
    const rc = &state.runtime_connections;
    rc.wizard_step = .connect_setup;
    rc.wizard_mode = .edit;
    rc.connect_phase = .inventory_loaded;

    const layout = runtimeWizardLayout(&state, 1200.0, 900.0);
    // The notice line must clear the inventory area and sit above the buttons.
    try std.testing.expect(layout.notice_y + theme.scaledUi(20.0) <= layout.buttons[2].y);
    try std.testing.expect(layout.notice_y >= layout.inventory_y);
    try std.testing.expect(connectPrimaryEnabled(rc));
    try std.testing.expectEqualStrings("Refresh", connectPrimaryLabel(rc));

    rc.connect_phase = .signed_in;
    rc.connect_failure = .not_reachable;
    try std.testing.expectEqualStrings("Retry", connectPrimaryLabel(rc));
    rc.connect_phase = .loading_inventory;
    rc.connect_failure = null;
    try std.testing.expect(!connectPrimaryEnabled(rc));
}

test "notice pill avoids overlapping top-right git toast without moving when separated" {
    const git_card: palette.Rect = .{ .x = 800.0, .y = 68.0, .w = 340.0, .h = 70.0 };
    // Bottom-anchored notice pill far below the top-right git card stays put.
    const bottom_slot: palette.Rect = .{ .x = 760.0, .y = 780.0, .w = 240.0, .h = 32.0 };
    const kept = avoidGitToastCard(bottom_slot, git_card, 8.0);
    try std.testing.expectEqual(bottom_slot.y, kept.y);

    // Overlapping notice pill in a short pane shifts below the top-right git card.
    const overlapping: palette.Rect = .{ .x = 760.0, .y = 110.0, .w = 240.0, .h = 32.0 };
    const shifted = avoidGitToastCard(overlapping, git_card, 8.0);
    try std.testing.expectApproxEqAbs(git_card.y + git_card.h + 8.0, shifted.y, 0.01);
}

test "prefixWhichKeyGrid handles short windows without negative float casts" {
    theme.applyTheme(1.0);
    const tiny = prefixWhichKeyGrid(.{ .x = 0.0, .y = 0.0, .w = 120.0, .h = 40.0 }, 160.0, 22.0, 14.0, 12.0, 22.0);
    try std.testing.expectEqual(@as(usize, 1), tiny.columns);
    try std.testing.expectEqual(@as(usize, 1), tiny.max_rows);

    const zero_h = prefixWhichKeyGrid(.{ .x = 0.0, .y = 0.0, .w = 800.0, .h = 0.0 }, 160.0, 22.0, 14.0, 12.0, 22.0);
    try std.testing.expect(zero_h.columns >= 1);
    try std.testing.expectEqual(@as(usize, 1), zero_h.max_rows);
}

test "handlePaletteKeyDown consumes backspace, delete, and c when a modal has no focused field" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    state.settings_controller.provider_onboarding_visible = false;
    state.settings_controller.mcp_onboarding_visible = false;
    state.settings_controller.folder_access_onboarding_visible = false;
    state.palette_modal_text_focus = .none;
    state.openImageModal("preview.png");
    try std.testing.expect(paletteModalOpen(&state));

    var event: palette.event.KeyEvent = .{ .key = .unknown, .down = true };
    for ([_]palette.event.Keycode{ .backspace, .delete, .c }) |key| {
        event.key = key;
        event.mod = .{};
        try std.testing.expect(handlePaletteKeyDown(&state, &event));
    }
    event.key = .c;
    event.mod = .{ .ctrl = true };
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
}

test "runtimeWizardLayout reserves space for overflow notice when 6 to 32 runtimes are listed" {
    theme.applyTheme(1.0);
    var state: runtime.AppState = undefined;
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.runtime_connections = .{};
    const rc = &state.runtime_connections;
    rc.wizard_step = .connect_setup;
    rc.wizard_mode = .edit;
    rc.connect_phase = .inventory_loaded;
    rc.connect_runtimes_truncated = 0;

    var rows: [6]runtime_connections.ConnectRuntimeRow = undefined;
    rc.connect_runtimes = .initBuffer(&rows);
    rc.connect_runtimes.items.len = 5;
    const five_layout = runtimeWizardLayout(&state, 1200.0, 900.0);

    rc.connect_runtimes.items.len = 6;
    const six_layout = runtimeWizardLayout(&state, 1200.0, 900.0);

    const overflow_line_y = six_layout.inventory_y + @as(f32, @floatFromInt(WIZARD_INVENTORY_VISIBLE_ROWS)) * (theme.scaledUi(44.0) + theme.scaledUi(8.0));
    try std.testing.expect(six_layout.notice_y >= overflow_line_y + theme.scaledUi(20.0) - 0.01);
    try std.testing.expect(six_layout.modal.h > five_layout.modal.h);
}

test "modal text fields clear collapsed selection anchor on mouse-up and edits" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    state.settings_controller.provider_onboarding_visible = false;
    state.settings_controller.mcp_onboarding_visible = false;
    state.settings_controller.folder_access_onboarding_visible = false;

    // 1. Single click followed by mouse-up clears collapsed anchor, while drag selection survives.
    state.palette_modal_text_focus = .project_rename;
    const rename_buf = state.renameBuffer();
    @memcpy(rename_buf[0..5], "hello");
    rename_buf[5] = 0;
    state.project_rename_cursor = 2;
    state.modal_text_selection_anchor = 2;
    state.modal_text_drag_active = true;
    _ = handlePaletteMouseButton(&state, 0.0, 0.0, false, 1);
    try std.testing.expect(!state.modal_text_drag_active);
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);

    state.project_rename_cursor = 4;
    state.modal_text_selection_anchor = 1;
    state.modal_text_drag_active = true;
    _ = handlePaletteMouseButton(&state, 0.0, 0.0, false, 1);
    try std.testing.expectEqual(@as(?usize, 1), state.modal_text_selection_anchor);

    // 2. Typing after a stale collapsed anchor clears it so the next key does not replace typed text.
    state.project_rename_cursor = 2;
    state.modal_text_selection_anchor = 2;
    try std.testing.expect(handlePaletteTextInput(&state, "X"));
    try std.testing.expectEqualStrings("heXllo", state.renameInput());
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);
    try std.testing.expect(handlePaletteTextInput(&state, "Y"));
    try std.testing.expectEqualStrings("heXYllo", state.renameInput());

    // 3. Pasting clears a collapsed anchor so subsequent Shift+arrow starts at the new cursor.
    state.project_rename_cursor = 2;
    state.modal_text_selection_anchor = 2;
    try std.testing.expect(pasteTextIntoModal(&state, "ZZ"));
    try std.testing.expectEqualStrings("heZZXYllo", state.renameInput());
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);

    // 4. Backspace/Delete via deleteModalText clears a collapsed anchor (even at cursor 0 / end).
    state.project_rename_cursor = 0;
    state.modal_text_selection_anchor = 0;
    try std.testing.expect(deleteModalText(&state, true));
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);

    state.project_rename_cursor = 2;
    state.modal_text_selection_anchor = 2;
    try std.testing.expect(deleteModalText(&state, true));
    try std.testing.expectEqualStrings("hZZXYllo", state.renameInput());
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);

    // 5. Enter in the commit message field clears a collapsed anchor.
    var sheet: git_changes.Sheet = .{ .phase = .ready };
    state.git_changes.sheet = &sheet;
    defer state.git_changes.sheet = null;
    @memcpy(sheet.messageBuffer()[0..4], "subj");
    sheet.messageBuffer()[4] = 0;
    sheet.message_cursor = 4;
    state.palette_modal_text_focus = .commit_message;
    state.modal_text_selection_anchor = 4;
    const enter: palette.event.KeyEvent = .{ .key = .@"return", .down = true };
    try std.testing.expect(handleCommitSheetKeyDown(&state, &enter));
    try std.testing.expectEqualStrings("subj\n", sheet.message());
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);
}

test "workspace settings modal owns keyboard and text input while open" {
    const allocator = std.testing.allocator;
    var state: runtime.AppState = undefined;
    // Fields read by modal key/text routing and new-chat defaults.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.allocator = allocator;
    state.lifecycle = .{};
    state.palette_modal_text_focus = .none;
    state.modal_text_selection_anchor = null;
    state.modal_text_drag_active = false;
    state.runtime_credential_profile_id = null;
    state.runtime_pin_proposal = null;
    state.modal_image_path = null;
    state.settings_controller.mcp_onboarding_visible = false;
    state.settings_controller.folder_access_onboarding_visible = false;
    state.settings_controller.provider_onboarding_visible = false;
    state.settings_controller.modal_visible = false;
    state.rename_project_index = null;
    state.transcript_controller.selection_text = null;
    state.thread_import_provider = null;
    state.handoff_controller.sheet_open = false;
    state.rewind_controller = .{};
    state.bug_report = .{};
    state.project_controller.show_creator = false;
    state.runtime_connections = .{};
    state.command_controller.open = false;
    state.workspace_settings_project_id = null;
    state.workspace_folders_config = null;
    state.git_changes = .{};
    state.cookie_import = .{};
    // Key routing first checks for a pending pairing-approval prompt.
    state.pairing_approvals = .{};
    state.workspace_settings_notice_storage = @splat(0);
    defer state.closeWorkspaceSettings();

    // With no focused field, an SDL text_input must be swallowed while the
    // modal is open so printable characters cannot reach the obscured
    // composer, browser, or terminal.
    try std.testing.expect(!handlePaletteTextInput(&state, "x"));
    state.workspace_settings_project_id = try allocator.dupe(u8, "workspace-a");
    try std.testing.expect(handlePaletteTextInput(&state, "x"));

    // Every key-down is consumed while the modal owns the keyboard; Escape
    // additionally closes it through the shared dismiss path.
    var event: palette.event.KeyEvent = .{ .key = .unknown, .down = true };
    const consumed_keys: [4]palette.event.Keycode = .{ .@"return", .c, .backspace, .q };
    for (consumed_keys) |key| {
        event.key = key;
        try std.testing.expect(handlePaletteKeyDown(&state, &event));
        try std.testing.expect(state.workspaceSettingsOpen());
    }
    // Ctrl+C (copy chord) is likewise consumed, not forwarded.
    event.key = .c;
    event.mod = .{ .ctrl = true };
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
    try std.testing.expect(state.workspaceSettingsOpen());
    event.mod = .{};
    event.key = .escape;
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
    try std.testing.expect(!state.workspaceSettingsOpen());
    // Once closed, the same keys fall back to normal (unconsumed) routing.
    event.key = .q;
    try std.testing.expect(!handlePaletteKeyDown(&state, &event));
    try std.testing.expect(!handlePaletteTextInput(&state, "x"));
}

test "typed text stays in the topmost layer" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    state.settings_controller.provider_onboarding_visible = false;
    state.settings_controller.mcp_onboarding_visible = false;
    state.settings_controller.folder_access_onboarding_visible = false;
    state.palette_modal_text_focus = .none;
    // With nothing open the text goes on to the composer, browser or terminal.
    try std.testing.expect(!paletteModalOpen(&state));
    try std.testing.expect(!handlePaletteTextInput(&state, "x"));

    // Layers without a focused field keep the text to themselves.
    const Layer = enum { image, rename, thread_import, cookie_import, handoff, rewind, creator, wizard, palette, folders, custom_agent };
    var leaking: usize = 0;
    for (std.enums.values(Layer)) |layer| {
        for ([_]bool{ true, false }) |open| {
            switch (layer) {
                .image => state.modal_image_path = if (open) "image.png" else null,
                .rename => state.rename_project_index = if (open) 0 else null,
                .thread_import => state.thread_import_provider = if (open) .codex else null,
                .cookie_import => state.cookie_import.open = open,
                .handoff => state.handoff_controller.sheet_open = open,
                .rewind => state.rewind_controller.phase = if (open) .ready else .closed,
                .creator => state.project_controller.show_creator = open,
                .wizard => state.runtime_connections.wizard_open = open,
                .palette => state.command_controller.open = open,
                .folders => state.folder_browser.open = open,
                .custom_agent => state.custom_agent_form.open = open,
            }
            if (open and !handlePaletteTextInput(&state, "x")) {
                std.debug.print("text goes past: {s}\n", .{@tagName(layer)});
                leaking += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), leaking);
    try std.testing.expect(!paletteModalOpen(&state));

    // A commit that runs freezes its message; the text still goes nowhere else.
    var sheet: git_changes.Sheet = .{};
    state.git_changes.sheet = &sheet;
    state.palette_modal_text_focus = .commit_message;
    try std.testing.expect(handlePaletteTextInput(&state, "a"));
    sheet.busy = .commit;
    const kept = handlePaletteTextInput(&state, "b");
    state.git_changes.sheet = null;
    try std.testing.expect(kept);
    try std.testing.expectEqualStrings("a", sheet.message());

    // A pairing request appears by itself, above the field being typed in.
    state.command_controller.open = true;
    defer state.command_controller.open = false;
    state.palette_modal_text_focus = .command_palette;
    try std.testing.expect(handlePaletteTextInput(&state, "a"));
    state.pairing_approvals.requests[0] = .{ .request_id = @splat('0'), .match_code = @splat('0'), .expires_at_ms = std.math.maxInt(i64) };
    state.pairing_approvals.count = 1;
    defer state.pairing_approvals.count = 0;
    try std.testing.expect(handlePaletteTextInput(&state, "b"));
    try std.testing.expectEqualStrings("a", std.mem.sliceTo(state.commandPaletteQueryBuffer(), 0));
}

test "bug report sheet owns input, edits its description and keeps a submission in flight open" {
    const allocator = std.testing.allocator;
    var state: runtime.AppState = undefined;
    // Fields read by modal key/text/pointer routing.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.allocator = allocator;
    state.lifecycle = .{};
    state.palette_modal_text_focus = .none;
    state.modal_text_selection_anchor = null;
    state.modal_text_drag_active = false;
    state.runtime_credential_profile_id = null;
    state.runtime_pin_proposal = null;
    state.modal_image_path = null;
    state.settings_controller.mcp_onboarding_visible = false;
    state.settings_controller.folder_access_onboarding_visible = false;
    state.settings_controller.provider_onboarding_visible = false;
    state.settings_controller.modal_visible = false;
    state.rename_project_index = null;
    state.transcript_controller.selection_text = null;
    state.thread_import_provider = null;
    state.handoff_controller.sheet_open = false;
    state.rewind_controller = .{};
    state.bug_report = .{};
    state.project_controller.show_creator = false;
    state.runtime_connections = .{};
    state.command_controller.open = false;
    state.workspace_settings_project_id = null;
    state.workspace_folders_config = null;
    state.git_changes = .{};
    state.cookie_import = .{};
    state.pairing_approvals = .{};
    state.palette_modal_hits = .empty;
    defer state.palette_modal_hits.deinit(allocator);

    try std.testing.expect(!paletteModalOpen(&state));
    state.openBugReport();
    try std.testing.expect(paletteModalOpen(&state));
    try std.testing.expect(bug_report_sheet.ownsInput(&state));
    try std.testing.expectEqual(runtime.PaletteModalTextFocus.bug_report_description, state.palette_modal_text_focus);

    // Typing and the shared editing keys reach the description field.
    try std.testing.expect(handlePaletteTextInput(&state, "it froze"));
    var event: palette.event.KeyEvent = .{ .key = .backspace, .down = true };
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
    try std.testing.expectEqualStrings("it froz", state.bug_report.description());

    // Tab leaves the field for the first button; keys then go nowhere else.
    event.key = .tab;
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
    try std.testing.expectEqual(runtime.PaletteModalTextFocus.none, state.palette_modal_text_focus);
    try std.testing.expect(state.bug_report.focus == .cancel and state.bug_report.keyboard_focus);
    event.key = .q;
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
    try std.testing.expectEqualStrings("it froz", state.bug_report.description());

    // Every control that can be clicked is a hit, and Submit is not among
    // them before a draft exists.
    bug_report_sheet.registerHits(&state, 1280.0, 800.0);
    var cancel_rect: ?palette.Rect = null;
    for (state.palette_modal_hits.items) |hit| {
        if (hit.action != .bug_report_control) continue;
        try std.testing.expect(hit.index != @backingInt(bug_report_controller.Control.submit));
        if (hit.index == @backingInt(bug_report_controller.Control.cancel)) cancel_rect = hit.rect;
    }
    const cancel = cancel_rect.?;
    try std.testing.expect(handlePaletteMouseButton(&state, cancel.x + cancel.w * 0.5, cancel.y + cancel.h * 0.5, true, 1));
    try std.testing.expect(!state.bug_report.open());
    // An unsent description survives for the next attempt.
    try std.testing.expectEqualStrings("it froz", state.bug_report.description());

    // Escape closes a reviewed draft but never a submission in flight.
    state.bug_report.phase = .review;
    event.key = .escape;
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
    try std.testing.expect(!state.bug_report.open());
    state.bug_report.phase = .submitting;
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
    try std.testing.expectEqual(bug_report_controller.Phase.submitting, state.bug_report.phase);
    // Nothing on the keyboard reaches Submit while it is disabled.
    state.bug_report.focus = .submit;
    event.key = .@"return";
    try std.testing.expect(handlePaletteKeyDown(&state, &event));
    try std.testing.expectEqual(bug_report_controller.Phase.submitting, state.bug_report.phase);
    try std.testing.expectEqual(@as(usize, 0), state.bug_report.jobs.items.len);
    state.bug_report.phase = .closed;
}

test "workspace settings layout clamps the option list at short heights" {
    defer theme.applyTheme(1.0);
    theme.applyTheme(1.0);
    const allocator = std.testing.allocator;

    var state: runtime.AppState = undefined;

    // Fields read by modal key/text routing and new-chat defaults.

    state.folder_browser = .{};

    state.custom_agent_form = .{};

    state.settings_controller.provider_setup = .{};

    state.provider_controller = .{};
    state.runtime_picker_profiles = .empty;
    state.settings_controller = .{};
    defer {
        for (state.runtime_picker_profiles.items) |*profile| {
            allocator.free(profile.profile_id);
        }
        state.runtime_picker_profiles.deinit(allocator);
    }
    var index: usize = 0;
    while (index < 12) : (index += 1) {
        try state.runtime_picker_profiles.append(allocator, .{
            .profile_id = try allocator.dupe(u8, "profile-0123456789abcdef0123456789abcdef"),
            .status = .offline,
        });
    }

    const tall = workspaceSettingsLayout(&state, 1200.0, 1000.0);
    const short = workspaceSettingsLayout(&state, 1200.0, 520.0);
    // The whole modal stays on screen at short heights; only the list shrinks
    // and becomes scrollable.
    try std.testing.expect(short.modal.y >= 0.0);
    try std.testing.expect(short.modal.y + short.modal.h <= 520.0 + theme.scaledUi(1.0));
    try std.testing.expect(short.list.h < tall.list.h);
    try std.testing.expect(short.max_scroll_y > 0.0);
    // Buttons stay inside the modal below the notice band.
    try std.testing.expect(short.close_button.y + short.close_button.h <= short.modal.y + short.modal.h);
    try std.testing.expect(short.manage_button.x + short.manage_button.w < short.close_button.x);
    // A row scrolled past the clip registers no hit area.
    const scrolled = workspaceSettingsOptionRowRect(short, 11, short.max_scroll_y);
    try std.testing.expect(scrolled.y + scrolled.h <= short.list.y + short.list.h + short.row_h);
    const hidden = rectIntersection(workspaceSettingsOptionRowRect(short, 0, short.max_scroll_y), short.list);
    try std.testing.expect(hidden.h <= 0.0 or short.max_scroll_y < short.row_h);

    // A half-scrolled top row centers its radio above the list band, so the
    // renderer must gate the unclippable ring/dot on full containment.
    const partial = workspaceSettingsOptionRowRect(short, 0, short.row_h * 0.5);
    const radio_size = theme.scaledUi(14.0);
    const partial_radio_y = partial.y + (partial.h - radio_size) * 0.5;
    try std.testing.expect(partial_radio_y < short.list.y);
    const source = @embedFile("layout.zig");
    const render_start = std.mem.indexOf(u8, source, "fn renderWorkspaceSettingsModal").?;
    const render_end = std.mem.indexOfPos(u8, source, render_start, "fn drawModalChromeVisual").?;
    const render_path = source[render_start..render_end];
    const guard = std.mem.indexOf(u8, render_path, "const radio_fully_visible = radio.y >= layout.list.y and").?;
    const ring = std.mem.indexOf(u8, render_path, "queuePaletteBorder(state, radio").?;
    try std.testing.expect(guard < ring);
}

test "runtime trust requires the explicit confirmation button" {
    const source = @embedFile("layout.zig");
    const keys_start = std.mem.indexOf(u8, source, "pub fn handlePaletteKeyDown").?;
    const keys_end = std.mem.indexOfPos(u8, source, keys_start, "fn dismissTopModal").?;
    const key_path = source[keys_start..keys_end];
    try std.testing.expect(std.mem.indexOf(u8, key_path, "state.runtimeTrustProposal() != null") != null);
    // The keyboard may confirm only by activating the confirm button after
    // explicitly focusing it (Tab), never with a bare Enter.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, key_path, "confirmRuntimeTrust"));
    const focused_confirm =
        \\                .confirm => {
        \\                    runtime_trust_focus = .none;
        \\                    state.confirmRuntimeTrust();
    ;
    try std.testing.expect(std.mem.indexOf(u8, key_path, focused_confirm) != null);

    const pointer_start = std.mem.indexOf(u8, source, "pub fn handlePaletteMouseButton").?;
    const pointer_end = std.mem.indexOfPos(u8, source, pointer_start, "fn focusModalInput").?;
    const pointer_path = source[pointer_start..pointer_end];
    try std.testing.expect(std.mem.indexOf(u8, pointer_path, ".runtime_trust_confirm => state.confirmRuntimeTrust()") != null);
}

test "runtime wizard fields honor the modal text-input contract and port filtering" {
    var state: runtime.AppState = undefined;
    // Fields read by modal key/text routing and new-chat defaults.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.pairing_approvals = .{};
    state.runtime_connections = .{};
    state.runtime_connections.wizard_open = true;
    state.palette_modal_text_focus = .runtime_wizard_host;
    state.modal_text_selection_anchor = null;
    state.modal_text_drag_active = false;
    state.runtime_credential_profile_id = null;
    state.runtime_pin_proposal = null;

    try std.testing.expect(handlePaletteTextInput(&state, "dev.\nexample"));
    try std.testing.expectEqualStrings("dev.example", state.runtime_connections.fieldValue(.host));

    // Insertion replaces the active selection first; Shift navigation and
    // pointer focus follow the same anchor/cursor contract as other modals.
    state.modal_text_selection_anchor = 3;
    state.runtime_connections.host_cursor = 4;
    try std.testing.expect(handlePaletteTextInput(&state, "-"));
    try std.testing.expectEqualStrings("dev-example", state.runtime_connections.fieldValue(.host));
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);
    try std.testing.expect(moveModalCursorWithShift(&state, 0, true));
    try std.testing.expectEqual(@as(?usize, 4), state.modal_text_selection_anchor);
    try std.testing.expectEqual(@as(usize, 0), state.runtime_connections.host_cursor);
    try std.testing.expect(deleteModalSelection(&state));
    try std.testing.expectEqualStrings("example", state.runtime_connections.fieldValue(.host));

    const input_rect: palette.Rect = .{ .x = 20.0, .y = 20.0, .w = 300.0, .h = 36.0 };
    focusModalInput(&state, .runtime_wizard_host, input_rect, input_rect.x, 3);
    try std.testing.expectEqual(@as(?usize, 0), state.modal_text_selection_anchor);
    try std.testing.expectEqual(@as(usize, 7), state.runtime_connections.host_cursor);
    blurPaletteModalTextInput(&state);
    try std.testing.expectEqual(runtime.PaletteModalTextFocus.none, state.palette_modal_text_focus);
    try std.testing.expectEqual(@as(?usize, null), state.modal_text_selection_anchor);
    try std.testing.expect(!state.modal_text_drag_active);

    // Port fields accept digits only, so a pasted "host:port" cannot smuggle
    // text into a numeric field.
    state.palette_modal_text_focus = .runtime_wizard_gateway_port;
    try std.testing.expect(handlePaletteTextInput(&state, "6a7-8 3"));
    try std.testing.expectEqualStrings("6783", state.runtime_connections.fieldValue(.gateway_port));
    state.runtime_connections.gateway_port_cursor = 4;
    try std.testing.expect(deleteModalText(&state, true));
    try std.testing.expectEqualStrings("678", state.runtime_connections.fieldValue(.gateway_port));
}

// ---------------------------------------------------------------------------
// Browser "Import cookies…" modal (per-site, agent-safety gated)
// ---------------------------------------------------------------------------

const CookieImportGeometry = struct {
    modal: palette.Rect,
    warning: palette.Rect,
    source_list: palette.Rect,
    search: palette.Rect,
    select_all: palette.Rect,
    domain_list: palette.Rect,
    cancel: palette.Rect,
    submit: palette.Rect,
    row_h: f32,
    source_row_h: f32,
};

fn cookieImportGeometry(width: f32, height: f32) CookieImportGeometry {
    const modal_w = theme.clampf(width * 0.44, theme.scaledUi(480.0), theme.scaledUi(660.0));
    const modal_h = theme.clampf(height * 0.72, theme.scaledUi(460.0), theme.scaledUi(660.0));
    const modal: palette.Rect = .{ .x = (width - modal_w) * 0.5, .y = (height - modal_h) * 0.5, .w = modal_w, .h = modal_h };
    const pad = theme.scaledUi(18.0);
    const inner_w = modal.w - pad * 2.0;
    var y = modal.y + pad + theme.scaledUi(26.0); // heading
    const warning: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = inner_w, .h = theme.scaledUi(36.0) };
    y += theme.scaledUi(42.0);
    const source_list: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = inner_w, .h = theme.scaledUi(96.0) };
    y += source_list.h + theme.scaledUi(10.0);
    const select_all_w = theme.scaledUi(112.0);
    const search: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = inner_w - select_all_w - theme.scaledUi(8.0), .h = theme.scaledUi(32.0) };
    const select_all: palette.Rect = .{ .x = search.x + search.w + theme.scaledUi(8.0), .y = y, .w = select_all_w, .h = search.h };
    y += search.h + theme.scaledUi(10.0);
    const button_h = theme.scaledUi(34.0);
    const button_y = modal.y + modal.h - pad - button_h;
    const domain_list: palette.Rect = .{ .x = modal.x + pad, .y = y, .w = inner_w, .h = button_y - theme.scaledUi(12.0) - y };
    const gap = theme.scaledUi(10.0);
    const button_w = (inner_w - gap) * 0.5;
    const cancel: palette.Rect = .{ .x = modal.x + pad, .y = button_y, .w = button_w, .h = button_h };
    const submit: palette.Rect = .{ .x = cancel.x + button_w + gap, .y = button_y, .w = button_w, .h = button_h };
    return .{
        .modal = modal,
        .warning = warning,
        .source_list = source_list,
        .search = search,
        .select_all = select_all,
        .domain_list = domain_list,
        .cancel = cancel,
        .submit = submit,
        .row_h = theme.scaledUi(28.0),
        .source_row_h = theme.scaledUi(28.0),
    };
}

/// Inner area of the domain list that rows may occupy (inside the border).
fn cookieImportListInner(geo: CookieImportGeometry) palette.Rect {
    const inset = theme.scaledUi(4.0);
    return .{ .x = geo.domain_list.x + inset, .y = geo.domain_list.y + inset, .w = geo.domain_list.w - inset * 2.0, .h = geo.domain_list.h - inset * 2.0 };
}

/// Row rect at `row_y` intersected with the list's inner area; null when the
/// row is scrolled fully out of view.
fn clipCookieImportRow(geo: CookieImportGeometry, row_y: f32) ?palette.Rect {
    const inner = cookieImportListInner(geo);
    const top = @max(row_y, inner.y);
    const bottom = @min(row_y + geo.row_h - theme.scaledUi(2.0), inner.y + inner.h);
    if (bottom <= top) return null;
    return .{ .x = inner.x, .y = top, .w = inner.w, .h = bottom - top };
}

fn registerCookieImportModalHits(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.cookie_import.open) return;
    const geo = cookieImportGeometry(width, height);
    registerModalChromeHits(state, width, height, geo.modal, true);

    // Source rows.
    for (state.cookie_import.sources.items, 0..) |_, index| {
        const row: palette.Rect = .{ .x = geo.source_list.x + theme.scaledUi(4.0), .y = geo.source_list.y + theme.scaledUi(4.0) + @as(f32, @floatFromInt(index)) * geo.source_row_h, .w = geo.source_list.w - theme.scaledUi(8.0), .h = geo.source_row_h - theme.scaledUi(2.0) };
        if (row.y + row.h > geo.source_list.y + geo.source_list.h) break;
        queueModalHit(state, row, .cookie_import_source_select, index);
    }

    // Search field (only actionable once a source is chosen, but always hit-registered).
    queueModalHit(state, geo.search, .cookie_import_search_input, 0);
    queueModalHit(state, geo.select_all, .cookie_import_select_all, 0);

    // Domain rows (filtered). Rows are clipped to the list box so a partially
    // scrolled row cannot register a hit under the buttons below.
    var visible: usize = 0;
    for (state.cookie_import.domains.items, 0..) |domain, index| {
        const query = state.cookie_import.searchQuery();
        if (query.len != 0 and std.mem.indexOf(u8, domain.domain, query) == null) continue;
        const row_y = geo.domain_list.y + theme.scaledUi(4.0) + @as(f32, @floatFromInt(visible)) * geo.row_h - state.cookie_import.domain_scroll;
        visible += 1;
        const row = clipCookieImportRow(geo, row_y) orelse continue;
        queueModalHit(state, row, .cookie_import_domain_toggle, index);
    }

    queueModalHit(state, geo.cancel, .cookie_import_cancel, 0);
    queueModalHit(state, geo.submit, .cookie_import_submit, 0);
}

pub fn updateCookieImportModalHover(state: *runtime.AppState, x: f32, y: f32) void {
    if (!state.cookie_import.open) {
        if (state.cookie_import.hover_index != null or state.cookie_import.source_hover_index != null) {
            state.cookie_import.hover_index = null;
            state.cookie_import.source_hover_index = null;
            state.markDirty();
        }
        return;
    }
    var new_domain: ?usize = null;
    var new_source: ?usize = null;
    var i = state.palette_modal_hits.items.len;
    while (i > 0) {
        i -= 1;
        const hit = state.palette_modal_hits.items[i];
        if (!rectContainsModalPoint(hit.rect, x, y)) continue;
        if (hit.action == .cookie_import_domain_toggle) {
            new_domain = hit.index;
            break;
        } else if (hit.action == .cookie_import_source_select) {
            new_source = hit.index;
            break;
        }
    }
    if (state.cookie_import.hover_index != new_domain or state.cookie_import.source_hover_index != new_source) {
        state.cookie_import.hover_index = new_domain;
        state.cookie_import.source_hover_index = new_source;
        state.markDirty();
    }
}

pub fn handleCookieImportWheel(state: *runtime.AppState, width: f32, height: f32, x: f32, y: f32, wheel_y: f32) bool {
    if (!state.cookie_import.open) return false;
    const geo = cookieImportGeometry(width, height);
    if (!(x >= geo.domain_list.x and x <= geo.domain_list.x + geo.domain_list.w and y >= geo.domain_list.y and y <= geo.domain_list.y + geo.domain_list.h)) return false;
    const step = theme.scaledUi(48.0);
    var visible: usize = 0;
    for (state.cookie_import.domains.items) |domain| {
        const query = state.cookie_import.searchQuery();
        if (query.len != 0 and std.mem.indexOf(u8, domain.domain, query) == null) continue;
        visible += 1;
    }
    const content_h = @as(f32, @floatFromInt(visible)) * geo.row_h + theme.scaledUi(8.0);
    const max_scroll = @max(0.0, content_h - geo.domain_list.h);
    state.cookie_import.domain_scroll = std.math.clamp(state.cookie_import.domain_scroll - wheel_y * step, 0.0, max_scroll);
    state.markDirty();
    return true;
}

fn renderCookieImportModal(state: *runtime.AppState, width: f32, height: f32) void {
    if (!state.cookie_import.open) return;
    const geo = cookieImportGeometry(width, height);
    drawModalChromeVisual(state, width, height, geo.modal);
    const pad = theme.scaledUi(18.0);
    const modal = geo.modal;

    queuePaletteText(state, .{ .x = modal.x + pad, .y = modal.y + pad, .w = modal.w - pad * 2.0, .h = theme.scaledUi(24.0) }, "Import cookies from another browser", paletteColor(theme.COLOR_WHITE), theme.scaledUi(17.0), modal);
    queuePaletteText(state, geo.warning, cookie_import_controller.AGENT_WARNING, paletteColor(theme.COLOR_YELLOW), theme.scaledUi(12.5), modal);

    // Source list.
    queuePaletteRoundedRect(state, geo.source_list, paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.03)), theme.scaledUi(8.0));
    queuePaletteBorder(state, geo.source_list, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(8.0), theme.scaledUi(1.0));
    if (state.cookie_import.sources.items.len == 0) {
        queuePaletteText(state, .{ .x = geo.source_list.x + theme.scaledUi(10.0), .y = geo.source_list.y + theme.scaledUi(10.0), .w = geo.source_list.w - theme.scaledUi(20.0), .h = theme.scaledUi(20.0) }, "Searching for installed browsers…", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), geo.source_list);
    } else {
        for (state.cookie_import.sources.items, 0..) |source, index| {
            const row: palette.Rect = .{ .x = geo.source_list.x + theme.scaledUi(4.0), .y = geo.source_list.y + theme.scaledUi(4.0) + @as(f32, @floatFromInt(index)) * geo.source_row_h, .w = geo.source_list.w - theme.scaledUi(8.0), .h = geo.source_row_h - theme.scaledUi(2.0) };
            if (row.y + row.h > geo.source_list.y + geo.source_list.h) break;
            const selected = state.cookie_import.selected_source_index != null and state.cookie_import.selected_source_index.? == index;
            const hovered = state.cookie_import.source_hover_index != null and state.cookie_import.source_hover_index.? == index;
            if (selected) {
                queuePaletteRoundedRect(state, row, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(6.0));
            } else if (hovered) {
                queuePaletteRoundedRect(state, row, paletteColor(theme.raise(theme.COLOR_PANEL_MUTED, 0.06)), theme.scaledUi(6.0));
            }
            const mark = if (selected) "\xE2\x97\x89 " else "";
            var label_buf: [192]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buf, "{s}{s}", .{ mark, source.label }) catch source.label;
            queuePaletteText(state, .{ .x = row.x + theme.scaledUi(8.0), .y = row.y + theme.scaledUi(5.0), .w = row.w - theme.scaledUi(16.0), .h = theme.scaledUi(18.0) }, label, paletteColor(theme.COLOR_WHITE), theme.scaledUi(13.0), row);
        }
    }

    // Search field.
    drawTextField(state, geo.search, state.cookie_import.searchQuery(), "Filter sites…", state.palette_modal_text_focus == .cookie_import_search, state.cookie_import.search_cursor);
    const select_all_label: []const u8 = if (state.cookieImportAllFilteredSelected()) "Clear all" else "Select all";
    drawActionButton(state, geo.select_all, select_all_label, theme.COLOR_PANEL_MUTED);

    // Domain list.
    queuePaletteRoundedRect(state, geo.domain_list, paletteColor(theme.sink(theme.COLOR_PANEL_ALT, 0.03)), theme.scaledUi(8.0));
    queuePaletteBorder(state, geo.domain_list, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(8.0), theme.scaledUi(1.0));
    if (state.cookie_import.selected_source_index == null) {
        queuePaletteText(state, .{ .x = geo.domain_list.x + theme.scaledUi(12.0), .y = geo.domain_list.y + theme.scaledUi(12.0), .w = geo.domain_list.w - theme.scaledUi(24.0), .h = theme.scaledUi(20.0) }, "Pick a browser above to see its sites.", paletteColor(theme.COLOR_TEXT_SUBTLE), theme.scaledUi(13.0), geo.domain_list);
    } else {
        var visible: usize = 0;
        for (state.cookie_import.domains.items, 0..) |domain, index| {
            const query = state.cookie_import.searchQuery();
            if (query.len != 0 and std.mem.indexOf(u8, domain.domain, query) == null) continue;
            const row_y = geo.domain_list.y + theme.scaledUi(4.0) + @as(f32, @floatFromInt(visible)) * geo.row_h - state.cookie_import.domain_scroll;
            visible += 1;
            // Only the portion inside the list box is painted; text is clipped
            // to the same area so a half-scrolled row never spills over the
            // buttons below.
            const visible_row = clipCookieImportRow(geo, row_y) orelse continue;
            const row: palette.Rect = .{ .x = visible_row.x, .y = row_y, .w = visible_row.w, .h = geo.row_h - theme.scaledUi(2.0) };
            const hovered = state.cookie_import.hover_index != null and state.cookie_import.hover_index.? == index;
            if (hovered) queuePaletteRoundedRect(state, visible_row, paletteColor(theme.raise(theme.COLOR_PANEL_MUTED, 0.06)), theme.scaledUi(6.0));
            const check = if (domain.selected) "\xE2\x9C\x93 " else "  ";
            var line_buf: [256]u8 = undefined;
            const line = std.fmt.bufPrint(&line_buf, "{s}{s}  ({d})", .{ check, domain.domain, domain.count }) catch domain.domain;
            const col = if (domain.selected) theme.COLOR_GREEN else theme.COLOR_WHITE;
            queuePaletteText(state, .{ .x = row.x + theme.scaledUi(8.0), .y = row.y + theme.scaledUi(5.0), .w = row.w - theme.scaledUi(16.0), .h = theme.scaledUi(18.0) }, line, paletteColor(col), theme.scaledUi(13.0), visible_row);
        }
    }

    drawActionButton(state, geo.cancel, "Cancel", theme.COLOR_PANEL_MUTED);
    drawActionButton(state, geo.submit, "Import selected", theme.COLOR_GREEN);
}

test "new-question card: Answer opens the list at the question, Dismiss only hides the card" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try @import("../state/storage.zig").Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = false }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        needs_you_view.close(&state);
        question_cue = .{};
        state.lifecycle.clearDirty();
        state.deinit();
    }
    const card: @import("../state/questions.zig").Card = .{ .id = "q", .thread_id = "t", .workspace_id = "w", .turn_id = "u", .title = "Map size", .status = .open, .companion_name = "Moss", .questions = &.{} };
    try state.questions.installTestCards("t", &.{card});
    const cue = &state.questions.cue;
    const Draw = struct {
        fn cards(app: *runtime.AppState, max_w: f32) void {
            var stack: ToastStack = .{ .right = 1000, .top = 60, .bottom = 600, .max_w = max_w };
            renderQuestionCue(app, &stack);
        }
    };
    // What was already waiting makes no card.
    cue.observe(allocator, "", &.{card});
    Draw.cards(&state, 900);
    try std.testing.expect(question_cue.card == null);
    var second = card;
    second.id = "q2";
    state.composer_controller.focused = true;
    for ([_]f32{ 220, 900 }) |max_w| {
        cue.observe(allocator, "", &.{ card, second });
        Draw.cards(&state, max_w);
        const shown = question_cue.card orelse return error.TestExpectedEqual;
        try std.testing.expect(shown.x >= 1000 - max_w and question_cue.dismiss.x + question_cue.dismiss.w <= shown.x + shown.w);
        // It takes no focus.
        try std.testing.expect(state.composer_controller.focused);
        try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), questionCueSystemCursorAt(question_cue.answer.x + 2, question_cue.answer.y + 2));
        try std.testing.expectEqual(@as(?palette.platform.CursorShape, .default), questionCueSystemCursorAt(shown.x + 2, shown.y + 2));
        try std.testing.expect(!handleQuestionCueMouseButton(&state, shown.x - 5, shown.y, true));
        if (max_w == 900) break;
        try std.testing.expect(handleQuestionCueMouseButton(&state, question_cue.dismiss.x + 2, question_cue.dismiss.y + 2, true));
        try std.testing.expect(cue.items().len == 0 and !needs_you_view.isOpen());
        try std.testing.expectEqual(@as(usize, 1), needs_you_view.humanCount(&state, null));
        // Dismissed is dismissed: the same question doesn't come back.
        cue.observe(allocator, "", &.{ card, second });
        try std.testing.expect(cue.items().len == 0);
        second.id = "q3";
    }
    try std.testing.expect(handleQuestionCueMouseButton(&state, question_cue.answer.x + 2, question_cue.answer.y + 2, true));
    try std.testing.expect(needs_you_view.isOpen() and state.questions.sending == null and cue.items().len == 0);
}
