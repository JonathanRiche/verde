//! Workspace pane composition.
//!
//! This starts as a compatibility wrapper around the existing chat workspace.
//! The pane model lives in state so later slices can add terminal leaves without
//! changing the root UI entry point again.

const std = @import("std");

const palette = @import("palette");
const host = @import("host.zig");

const app_config = @import("../app/config.zig");
const keybinds = @import("../app/keybinds.zig");
const storage_mod = @import("../state/storage.zig");
const workspace_layout = @import("../state/workspace_layout.zig");
const runtime = @import("runtime.zig");
const browser_panel = @import("browser.zig");
const chat_panel = @import("chat_panel.zig");
const colors = @import("colors.zig");
const context_menu = @import("context_menu.zig");
const tooltip = @import("tooltip.zig");
const handoff_sheet = @import("handoff_sheet.zig");
const rewind_sheet = @import("rewind_sheet.zig");
const file_viewer = @import("file_viewer.zig");
const profiler = @import("../runtime/profiler.zig");
const terminal_panel = @import("terminal_panel.zig");
const layout_ui = @import("layout.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const sidebar_ui = @import("sidebar.zig");
const side_panel = @import("side_panel.zig");
const companion = @import("companion.zig");
const workspace_suggestions = @import("../state/workspace_suggestions.zig");
const workspace_strip = @import("workspace_strip.zig");
const utils = @import("../utils.zig");

const THREAD_DROP_PREVIEW_Z: i32 = 140;
const PANE_ZOOM_CONTROL_Z: i32 = 150;
const PANE_CONTEXT_MENU_Z: i32 = 180;
const INACTIVE_PANE_FADE_ALPHA: u8 = 72;
const PANE_DRAG_THRESHOLD_CSS: f32 = 8.0;
const PANE_CHROME_CONTROL_SIZE_CSS: f32 = 30.0;
const PANE_CHROME_CONTROL_GAP_CSS: f32 = 6.0;
const PANE_CHROME_RIGHT_MARGIN_CSS: f32 = 10.0;
const CHAT_PANE_HEADER_RIGHT_RESERVE_CSS: f32 = PANE_CHROME_CONTROL_SIZE_CSS * 2.0 +
    PANE_CHROME_CONTROL_GAP_CSS + PANE_CHROME_RIGHT_MARGIN_CSS;
const BROWSER_TOOLBAR_RIGHT_RESERVE_CSS: f32 = PANE_CHROME_CONTROL_SIZE_CSS + PANE_CHROME_CONTROL_GAP_CSS;
const ZOOM_ICON_SIZE_CSS: f32 = 17.0;
const INACTIVE_BORDER_WIDTH_CSS: f32 = 1.0;
const FOCUS_BORDER_WIDTH_CSS: f32 = 2.0;
/// A lone pane has no siblings to tell apart, so its focus/status frame is a
/// thin line instead of the tiled focus ring.
const LONE_PANE_BORDER_WIDTH_CSS: f32 = 1.0;
const ZOOM_BORDER_WIDTH_CSS: f32 = 3.0;
const LIGHT_PALETTE_FOCUS_BORDER_ALPHA: f32 = 0.55;
const STATUS_BORDER_WIDTH_CSS: f32 = 3.0;
const STATUS_ZOOM_BORDER_WIDTH_CSS: f32 = 4.0;
const ZOOM_ICON_FOREGROUND_MIX: f32 = 0.30;
const ZOOM_BORDER_FOREGROUND_MIX: f32 = 0.60;
const DONE_PULSE_PERIOD_MS: i64 = 2800;
const WORKING_PULSE_PERIOD_MS: i64 = 2200;
const QUICK_PANE_MIN_W_CSS: f32 = 320.0;
const QUICK_PANE_MIN_H_CSS: f32 = 220.0;
const QUICK_PANE_MARGIN_CSS: f32 = 12.0;
const QUICK_PANE_DRAG_H_CSS: f32 = 28.0;
const QUICK_PANE_RESIZE_GRIP_CSS: f32 = 18.0;
// Smooth SDL deltas are small; this keeps a laptop swipe close to the
// compositor-style distance shown by one workspace gesture.
const SCROLLING_WHEEL_STEP_CSS: f32 = 120.0;
const SCROLLING_SNAP_IDLE_MS: i64 = 80;
const SCROLLING_ANIMATION_DURATION_MS: i64 = 150;
const SCROLLING_ANIMATION_MAX_STEP_MS: i64 = 50;
const SCROLLING_ANIMATION_EPSILON: f32 = 0.5;
const SCROLLING_EDGE_BUTTON_THICKNESS_CSS: f32 = 32.0;
const SCROLLING_EDGE_BUTTON_LENGTH_CSS: f32 = 64.0;
const SCROLLING_EDGE_BUTTON_INSET_CSS: f32 = 6.0;
const SCROLLING_EDGE_HOVER_PAD_CSS: f32 = 14.0;
const SCROLLING_EDGE_CONTROL_Z: i32 = 170;

// Nerd Font glyphs bundled in SymbolsNerdFontMono and rendered with Palette's icon role.
// Zoom control: Material Design arrow_expand / arrow_collapse (two diagonal arrows out / in).
const NF_MD_ARROW_EXPAND = "\u{F0616}";
const NF_MD_ARROW_COLLAPSE = "\u{F0615}";
const NF_COD_CHEVRON_DOWN = "\u{EAB4}";
const NF_COD_CHEVRON_LEFT = "\u{EAB5}";
const NF_COD_CHEVRON_RIGHT = "\u{EAB6}";
const NF_COD_CHEVRON_UP = "\u{EAB7}";
const NF_COD_EDIT = "\u{EA73}";
const NF_COD_HISTORY = "\u{EA82}";
const NF_COD_TERMINAL = "\u{EA85}";
const NF_COD_ADD = "\u{EA60}";
const NF_COD_GEAR = "\u{EB51}";
const NF_COD_FOLDER_OPENED = "\u{EAF7}";

fn nowMs() i64 {
    return @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms));
}

fn markCurrentWorkspaceDirty(state: *runtime.AppState) void {
    if (state.project_controller.projects.items.len == 0) return;
    state.markWorkspaceDirty(state.project_controller.selected_index);
}

const MAX_WORKSPACE_PANE_HITS = 64;
const WorkspacePaneAction = enum {
    focus,
    maximize,
    toggle_split_menu,
    copy_selection,
    paste_into_prompt,
    new_chat_thread,
    open_chat_history,
    open_terminal,
    add_workspace,
    open_suggested_workspace,
    open_provider_setup,
    open_settings,
    refresh_chat_thread,
    split_chat_left,
    split_chat_right,
    split_chat_up,
    split_chat_down,
    split_terminal_left,
    split_terminal_right,
    split_terminal_up,
    split_terminal_down,
    close,
    open_link_verde_viewer,
    open_link_nvim_pane,
    open_link_editor,
    open_link_cursor,
    open_link_vscode,
    open_link_zed,
    open_link_system,
    open_link_reveal,
    open_link_verde_browser,
    open_link_system_browser,
    copy_link,
    resize_split,
    resize_scrolling_column,
    scrolling_previous,
    scrolling_next,
    move_quick_pane,
    resize_quick_pane,
    attach_browser_to_tab,
    toggle_side_panel,
};

const ScrollingEdgeDirection = enum { previous, next };

const WorkspacePaneHit = struct {
    pane_id: runtime.WorkspacePaneId = 0,
    sibling_pane_id: runtime.WorkspacePaneId = 0,
    action: WorkspacePaneAction = .focus,
    axis: runtime.WorkspaceSplitAxis = .horizontal,
    rect: palette.Rect = .{},
    split_rect: palette.Rect = .{},
    pane_index: usize = 0,
    scroll_offset: f32 = 0.0,
    /// Content-space origin of the pane at drag start. Trailing-edge drags
    /// keep this edge fixed; leading-edge drags keep the opposite edge fixed.
    drag_origin: f32 = 0.0,
    drag_extent: f32 = 0.0,
    leading_edge: bool = false,
};

const WorkspacePaneHitCache = struct {
    count: usize = 0,
    hits: [MAX_WORKSPACE_PANE_HITS]WorkspacePaneHit = @as([MAX_WORKSPACE_PANE_HITS]WorkspacePaneHit, @splat(.{})),
};

var hit_cache: WorkspacePaneHitCache = .{};
var resize_drag: ?WorkspacePaneHit = null;
const EMPTY_WORKSPACE_ACTION_COUNT: usize = 3;
var empty_workspace_selected_action: usize = 0;
var no_workspaces_selected_action: usize = 0;
/// Selection rings appear only after arrow-key navigation, not on first paint.
var no_workspaces_keyboard_active = false;
var no_workspaces_suggestions: [workspace_suggestions.MAX_SUGGESTIONS]workspace_suggestions.Suggestion = undefined;
var no_workspaces_suggestion_count: usize = 0;
const QuickPaneDragKind = enum { move, resize };
const QuickPaneDrag = struct {
    kind: QuickPaneDragKind,
    start_x: f32,
    start_y: f32,
    start: runtime.FloatingPaneGeometry,
    workspace: palette.Rect,
};
var quick_pane_drag: ?QuickPaneDrag = null;
const MenuKeyboardRow = struct { hit: WorkspacePaneHit, submenu: bool };
var menu_keyboard_rows: [32]MenuKeyboardRow = undefined;
var menu_keyboard_count: usize = 0;
var menu_focus_action: ?WorkspacePaneAction = null;
var menu_keyboard_submenu: bool = false;
var rendering_submenu: bool = false;
const HeaderFocus = struct { pane_id: runtime.WorkspacePaneId, action: WorkspacePaneAction };
var terminal_header_focus: ?HeaderFocus = null;

pub fn menuOpen() bool {
    return split_menu_open_for != null;
}

pub fn closeMenu() void {
    split_menu_open_for = null;
    menu_focus_action = null;
    menu_keyboard_submenu = false;
}

/// An open pane menu owns keys before the terminal or chat underneath it.
pub fn handleMenuKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!menuOpen()) return false;
    defer state.markDirty();
    if (!event.down) return true;
    switch (event.key) {
        .escape, .tab => closeMenu(),
        .left => {
            menu_keyboard_submenu = false;
            menu_focus_action = .toggle_split_menu;
        },
        .right => {
            if (menu_focus_action == .toggle_split_menu) {
                menu_keyboard_submenu = true;
                menu_focus_action = .split_chat_left;
            }
        },
        .up, .down, .home, .end => {
            var candidates: [32]WorkspacePaneAction = undefined;
            var count: usize = 0;
            var current: ?usize = null;
            for (menu_keyboard_rows[0..menu_keyboard_count]) |row| {
                if (row.submenu != menu_keyboard_submenu) continue;
                if (menu_focus_action == row.hit.action) current = count;
                candidates[count] = row.hit.action;
                count += 1;
            }
            if (count > 0) {
                const index = switch (event.key) {
                    .home => 0,
                    .end => count - 1,
                    .up => if (current) |i| (i + count - 1) % count else count - 1,
                    else => if (current) |i| (i + 1) % count else 0,
                };
                menu_focus_action = candidates[index];
            }
        },
        .@"return", .space => {
            const action = menu_focus_action orelse return true;
            if (action == .toggle_split_menu) {
                menu_keyboard_submenu = true;
                menu_focus_action = .split_chat_left;
            } else {
                for (menu_keyboard_rows[0..menu_keyboard_count]) |row| {
                    if (row.hit.action != action) continue;
                    _ = handlePaletteMouseButton(state, row.hit.rect.x + row.hit.rect.w * 0.5, row.hit.rect.y + row.hit.rect.h * 0.5, 1, true, false, false);
                    break;
                }
            }
        },
        else => {},
    }
    return true;
}

fn recordMenuRow(hit: WorkspacePaneHit) void {
    if (menu_keyboard_count == menu_keyboard_rows.len) return;
    menu_keyboard_rows[menu_keyboard_count] = .{ .hit = hit, .submenu = rendering_submenu };
    menu_keyboard_count += 1;
}

var split_menu_open_for: ?runtime.WorkspacePaneId = null;
var split_menu_rect: palette.Rect = .{};
var split_submenu_rect: palette.Rect = .{};
var split_menu_anchor: palette.Rect = .{};
var split_menu_show_paste: bool = false;
const SplitMenuKind = enum { split_button, chat_context };
var split_menu_kind: SplitMenuKind = .split_button;
/// Markdown link the chat context menu was opened on, copied out of message
/// memory because the transcript may change while the menu stays open.
const MAX_CONTEXT_LINK_LEN: usize = 2048;
var split_menu_link_buf: [MAX_CONTEXT_LINK_LEN]u8 = undefined;
var split_menu_link_len: usize = 0;
var split_menu_link_kind: chat_panel.TranscriptLinkKind = .other;
/// Editor availability (configured, Cursor, VS Code, Zed) resolved once when
/// the menu opens; launcher lookups touch PATH and must not run per frame.
var split_menu_link_editors: [4]bool = .{ false, false, false, false };
var split_menu_link_nvim_pane: bool = false;
var split_menu_link_editor_label_buf: [64]u8 = undefined;
var split_menu_link_editor_label_len: usize = 0;

const MAX_WORKSPACE_PANE_RECTS = 16;
const WorkspacePaneRect = struct {
    pane_id: runtime.WorkspacePaneId,
    rect: palette.Rect,
};

const ThreadDropTarget = struct {
    pane_id: runtime.WorkspacePaneId,
    axis: runtime.WorkspaceSplitAxis,
    new_after: bool,
    preview: palette.Rect,
};

const PaneDragState = struct {
    pending: bool = false,
    active: bool = false,
    split_placement: bool = false,
    pane_id: runtime.WorkspacePaneId = 0,
    start_x: f32 = 0.0,
    start_y: f32 = 0.0,
    x: f32 = 0.0,
    y: f32 = 0.0,
    /// Captured at drag start: with the scrolling layout off, only panes
    /// fully inside the visible workspace may be grabbed or dropped onto.
    offscreen_allowed: bool = false,
};

var last_thread_drop_target: ?ThreadDropTarget = null;
var pane_drag: PaneDragState = .{};
var last_pane_drop_target: ?ThreadDropTarget = null;

var pane_rect_count: usize = 0;
var pane_rects: [MAX_WORKSPACE_PANE_RECTS]WorkspacePaneRect = undefined;
var last_workspace_rect: palette.Rect = .{};
/// This frame's workspace before the side panel split: its left edge meets the
/// sidebar divider (or the window), and its bottom/right meet the window edge.
var frame_workspace_rect: palette.Rect = .{};
var browser_pane_rendered: bool = false;
var scrolling_layout_rendered: bool = false;
/// This frame's strip shows one tab per view (no viewport margins), so a tab
/// holding a single pane fills its slot edge-to-edge.
var scrolling_single_view: bool = false;
var scrolling_max_offset: f32 = 0.0;
var scrolling_animating: bool = false;
var scrolling_previous_proximity: ?palette.Rect = null;
var scrolling_next_proximity: ?palette.Rect = null;
var scrolling_edge_pressed: ?ScrollingEdgeDirection = null;

var focus_prev_id: ?runtime.WorkspacePaneId = null;
var focus_curr_id: ?runtime.WorkspacePaneId = null;
var focus_anim_start_ms: i64 = std.math.minInt(i64) >> 2;
var focus_anim_duration_ms: i64 = theme.MOTION_BASE_MS;

pub fn isFocusAnimating() bool {
    return (nowMs() - focus_anim_start_ms) < focus_anim_duration_ms;
}

// Item 6 (pane half): tiled and zoomed pane rects ease toward their layout
// target instead of snapping when a pane opens, closes, splits, or zooms.
// One slot per pane id remembers the last drawn rect. New panes appear at
// their target (the neighbours make room); panes that left the layout are
// pruned so a later reopen starts fresh. The scrolling strip is not eased
// here because it already animates its own offset, and browser panes snap
// so the native webview is never re-bounded every frame. Frames are only
// requested while a rect is still more than 0.5 px from its target.
const PaneRectSlot = struct {
    pane_id: runtime.WorkspacePaneId,
    rect: palette.Rect,
    seen: bool,
};
const PANE_MOTION_SETTLE_PX: f32 = 0.5;
var pane_rect_slots: [MAX_WORKSPACE_PANE_RECTS]PaneRectSlot = undefined;
var pane_rect_slot_count: usize = 0;
var pane_motion_last_ms: i64 = 0;
var pane_motion_t: f32 = 1.0;
var pane_motion_animating: bool = false;

pub fn isPaneMotionAnimating() bool {
    return pane_motion_animating;
}

/// Per-frame easing step in 0..1 from the time since the previous workspace
/// pass. Snaps (1.0) on the first pass, while the workspace rect itself is
/// moving, and while a split gutter is being dragged so the drag never
/// feels rubbery. Reduced motion always snaps.
fn tickPaneMotion(state: *const runtime.AppState, workspace_rect: palette.Rect) void {
    pane_motion_animating = false;
    const now_ms = nowMs();
    const first = pane_motion_last_ms == 0;
    const dt_ms = @max(now_ms - pane_motion_last_ms, 0);
    pane_motion_last_ms = now_ms;
    // A moving container (sidebar rail tween, window resize) already drives
    // every pane rect per frame; easing on top would make panes trail it.
    const container_moving = !rectsEqual(workspace_rect, last_workspace_rect);
    if (first or resize_drag != null or container_moving or state.app_config.reduced_motion.pane_layout) {
        pane_motion_t = 1.0;
        return;
    }
    const duration_ms: i64 = theme.MOTION_BASE_MS;
    pane_motion_t = if (duration_ms <= 0)
        1.0
    else
        theme.easeOutCubic(theme.clampf(@as(f32, @floatFromInt(dt_ms)) / @as(f32, @floatFromInt(duration_ms)), 0.0, 1.0));
}

fn approachSettled(current: f32, target: f32, t: f32) f32 {
    const next = current + (target - current) * t;
    return if (@abs(next - target) <= PANE_MOTION_SETTLE_PX) target else next;
}

fn rectsEqual(a: palette.Rect, b: palette.Rect) bool {
    return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
}

/// Shown rect for a tiled/zoomed pane: eases from the last drawn rect toward
/// `target`, or appears at `target` when the pane has no slot yet.
fn easedPaneRect(pane_id: runtime.WorkspacePaneId, target: palette.Rect, t: f32) palette.Rect {
    for (pane_rect_slots[0..pane_rect_slot_count]) |*slot| {
        if (slot.pane_id != pane_id) continue;
        slot.seen = true;
        slot.rect = .{
            .x = approachSettled(slot.rect.x, target.x, t),
            .y = approachSettled(slot.rect.y, target.y, t),
            .w = approachSettled(slot.rect.w, target.w, t),
            .h = approachSettled(slot.rect.h, target.h, t),
        };
        if (!rectsEqual(slot.rect, target)) pane_motion_animating = true;
        return slot.rect;
    }
    if (pane_rect_slot_count < pane_rect_slots.len) {
        pane_rect_slots[pane_rect_slot_count] = .{ .pane_id = pane_id, .rect = target, .seen = true };
        pane_rect_slot_count += 1;
    }
    return target;
}

/// Pane whose eased rect differed from its target in the current leaf pass.
var moving_pane_id: ?runtime.WorkspacePaneId = null;

fn easedLeafRect(state: *const runtime.AppState, pane_id: runtime.WorkspacePaneId, target: palette.Rect) palette.Rect {
    moving_pane_id = null;
    if (state.workspacePaneKindById(pane_id) == .browser) return target;
    const was_animating = pane_motion_animating;
    pane_motion_animating = false;
    const shown = easedPaneRect(pane_id, target, pane_motion_t);
    if (pane_motion_animating) moving_pane_id = pane_id;
    pane_motion_animating = pane_motion_animating or was_animating;
    return shown;
}

fn prunePaneRectSlots() void {
    var keep: usize = 0;
    for (pane_rect_slots[0..pane_rect_slot_count]) |slot| {
        if (!slot.seen) continue;
        pane_rect_slots[keep] = .{ .pane_id = slot.pane_id, .rect = slot.rect, .seen = false };
        keep += 1;
    }
    pane_rect_slot_count = keep;
}

pub fn isScrollAnimating() bool {
    return scrolling_animating;
}

const PaneAgentVisualStatus = enum {
    idle,
    working,
    waiting,
    done,
    @"error",
};

var pane_status_animating = false;

pub fn isPaneStatusAnimating() bool {
    return pane_status_animating;
}

/// Handles navigation only while the selected workspace has no open panes.
pub fn handleEmptyWorkspaceKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (state.project_controller.projects.items.len == 0) return handleNoWorkspacesKeyDown(state, event);
    if (!emptyWorkspaceAcceptsKeyboard(state)) {
        empty_workspace_selected_action = 0;
        return false;
    }
    const modifiers = event.mod;
    if (modifiers.ctrl or modifiers.super or modifiers.alt or modifiers.shift) return false;
    if (keyWasForReplacedChat(state, event)) return true;
    switch (event.key) {
        .up, .left => {
            empty_workspace_selected_action = emptyWorkspaceSelectionAfterMove(empty_workspace_selected_action, -1);
            return true;
        },
        .down, .right => {
            empty_workspace_selected_action = emptyWorkspaceSelectionAfterMove(empty_workspace_selected_action, 1);
            return true;
        },
        .@"return", .kp_enter => {
            const action: WorkspacePaneAction = switch (empty_workspace_selected_action) {
                0 => .new_chat_thread,
                1 => .open_chat_history,
                else => .open_terminal,
            };
            activateEmptyWorkspaceAction(state, action);
            empty_workspace_selected_action = 0;
            return true;
        },
        else => return false,
    }
}

/// The last tab was closed elsewhere while someone typed in it: their Enter
/// must not choose something on the screen that took its place.
fn keyWasForReplacedChat(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    return switch (event.key) {
        .up, .left, .down, .right, .@"return", .kp_enter => state.typingWasForReplacedChat(),
        else => false,
    };
}

// Arrow/Enter navigation for the first-run screen shown before any workspace exists.
fn handleNoWorkspacesKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (state.project_controller.show_creator or
        state.settings_controller.modal_visible or
        state.settings_controller.provider_onboarding_visible or
        state.settings_controller.mcp_onboarding_visible or
        state.settings_controller.folder_access_onboarding_visible) return false;
    const modifiers = event.mod;
    if (modifiers.ctrl or modifiers.super or modifiers.alt or modifiers.shift) return false;
    if (keyWasForReplacedChat(state, event)) return true;
    switch (event.key) {
        .up, .left => {
            no_workspaces_keyboard_active = true;
            no_workspaces_selected_action = if (no_workspaces_selected_action == 0) noWorkspacesActionCount() - 1 else no_workspaces_selected_action - 1;
            return true;
        },
        .down, .right => {
            no_workspaces_keyboard_active = true;
            no_workspaces_selected_action = (no_workspaces_selected_action + 1) % noWorkspacesActionCount();
            return true;
        },
        .@"return", .kp_enter => {
            const selected = no_workspaces_selected_action;
            if (selected == 0) {
                activateNoWorkspacesAction(state, .add_workspace, 0);
            } else if (selected <= no_workspaces_suggestion_count) {
                activateNoWorkspacesAction(state, .open_suggested_workspace, selected - 1);
            } else if (selected == no_workspaces_suggestion_count + 1) {
                activateNoWorkspacesAction(state, .open_provider_setup, 0);
            } else {
                activateNoWorkspacesAction(state, .open_settings, 0);
            }
            return true;
        },
        else => return false,
    }
}

fn noWorkspacesSelected(index: usize) bool {
    return no_workspaces_keyboard_active and no_workspaces_selected_action == index;
}

// Add, each suggestion, the provider panel, and Settings.
fn noWorkspacesActionCount() usize {
    return no_workspaces_suggestion_count + 3;
}

fn activateNoWorkspacesAction(state: *runtime.AppState, action: WorkspacePaneAction, index: usize) void {
    switch (action) {
        .add_workspace => state.openAddWorkspace(true),
        .open_suggested_workspace => {
            if (index >= no_workspaces_suggestion_count) return;
            const path = no_workspaces_suggestions[index].path();
            _ = state.createProjectFromPath(path) catch |err| {
                state.setSidebarNotice(switch (err) {
                    error.FileNotFound => "That directory no longer exists.",
                    error.ProjectAlreadyExists => "That directory is already a workspace.",
                    else => "Could not add that directory as a workspace.",
                });
                state.markDirty();
                return;
            };
            no_workspaces_selected_action = 0;
        },
        .open_provider_setup => state.recheckProviderReadiness(),
        .open_settings => state.openSettingsModal(),
        else => {},
    }
}

fn emptyWorkspaceAcceptsKeyboard(state: *const runtime.AppState) bool {
    if (state.project_controller.projects.items.len == 0) return false;
    if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return false;
    if (state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout.visiblePaneCount() != 0) return false;
    if (state.currentProjectQuickPane()) |quick| if (quick.visible) return false;
    return true;
}

fn emptyWorkspaceSelectionAfterMove(current: usize, delta: i8) usize {
    if (delta < 0) return if (current == 0) EMPTY_WORKSPACE_ACTION_COUNT - 1 else current - 1;
    return (current + 1) % EMPTY_WORKSPACE_ACTION_COUNT;
}

fn activateEmptyWorkspaceAction(state: *runtime.AppState, action: WorkspacePaneAction) void {
    if (state.project_controller.projects.items.len == 0) return;
    switch (action) {
        .new_chat_thread => state.createThreadForProject(state.project_controller.selected_index),
        .open_chat_history => state.openCommandPalette(state.project_controller.selected_index),
        .open_terminal => _ = state.openTerminalPaneForProjectIndex(state.project_controller.selected_index),
        else => {},
    }
}

pub fn hasActivePaneDrag() bool {
    return pane_drag.pending or pane_drag.active;
}

pub fn handlePaletteWheel(state: *runtime.AppState, x: f32, y: f32, wheel_x: f32, wheel_y: f32, ctrl_held: bool) bool {
    // File tab content scrolls before the strip; Ctrl+wheel stays with the
    // strip, and horizontal wheel too when the strip scrolls sideways.
    if (!ctrl_held) if (paneIdAt(x, y)) |pane_id| if (state.workspacePaneKindById(pane_id) == .file) {
        const allow_horizontal = state.app_config.workspace_scroll_direction != .horizontal;
        if (file_viewer.handleWheel(state, pane_id, x, y, if (allow_horizontal) wheel_x else 0.0, wheel_y)) return true;
    };
    if (!scrolling_layout_rendered) return false;
    if (!rectContains(last_workspace_rect, x, y)) return false;
    if (state.project_controller.projects.items.len == 0) return false;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    if (!scrollingLayoutActive(state, layout)) return false;
    // Below "Start after" the strip switches tabs in place; the wheel stays
    // with the pane content.
    if (!state.workspaceScrollingStripScrolls(layout)) return false;

    const delta = scrollingWheelDelta(state.app_config.workspace_scroll_direction, wheel_x, wheel_y, ctrl_held) orelse return false;
    const target: *f32 = switch (state.app_config.workspace_scroll_direction) {
        .horizontal => &layout.scroll_target_x,
        .vertical => &layout.scroll_target_y,
    };
    const offset: *f32 = switch (state.app_config.workspace_scroll_direction) {
        .horizontal => &layout.scroll_offset_x,
        .vertical => &layout.scroll_offset_y,
    };
    const next_target = freeScrollTarget(
        target.*,
        delta,
        theme.scaledUi(SCROLLING_WHEEL_STEP_CSS),
        scrolling_max_offset,
    );
    if (@abs(next_target - target.*) > 0.001) {
        const timestamp = nowMs();
        applyDirectWheelTarget(offset, target, next_target);
        layout.scroll_animation_last_ms = 0;
        layout.scroll_snap_deadline_ms = timestamp + SCROLLING_SNAP_IDLE_MS;
        layout.clearScrollSkipSlide();
        markCurrentWorkspaceDirty(state);
    }
    layout.scroll_revealed_pane_id = layout.focused_pane_id;
    layout.scroll_reveal_from_pane_id = null;
    layout.scroll_skip_pending_direction = 0;
    return true;
}

fn scrollingWheelDelta(direction: app_config.WorkspaceScrollDirection, wheel_x: f32, wheel_y: f32, ctrl_held: bool) ?f32 {
    return switch (direction) {
        .horizontal => if (@abs(wheel_x) >= 0.01 and @abs(wheel_x) >= @abs(wheel_y)) wheel_x else null,
        .vertical => if (ctrl_held and @abs(wheel_y) >= 0.01 and @abs(wheel_y) >= @abs(wheel_x)) -wheel_y else null,
    };
}

fn freeScrollTarget(current: f32, delta: f32, step: f32, max_offset: f32) f32 {
    return std.math.clamp(current + delta * step, 0.0, max_offset);
}

fn applyDirectWheelTarget(offset: *f32, target: *f32, next_target: f32) void {
    offset.* = next_target;
    target.* = next_target;
}

// Placement for a hotkey-opened pane while auto-building the 2x2 grid.
pub const GridPlacement = struct {
    pane_id: runtime.WorkspacePaneId,
    axis: runtime.WorkspaceSplitAxis,
    new_after: bool,
};

// Chooses where a new hotkey-opened pane should land so the first four panes
// form a 2x2 grid (TL -> TR -> BL -> BR) and a closed quadrant gets refilled.
// Returns null when the grid is full (>= 4 panes), when maximized, or when no
// geometry is available — callers then fall back to splitting the focused pane.
//
// The axis is driven by the build step, not aspect ratio: the first new pane
// splits side-by-side (a `.vertical` divider, i.e. left|right). The 2nd and 3rd
// then split the remaining full-height column into rows (`.horizontal`,
// top/bottom), which yields a square 2x2 on any display and naturally refills a
// collapsed column. (Aspect ratio fails on wide displays, where a half-width
// pane is still landscape and keeps spawning columns.)
pub fn gridNewPanePlacement(state: *runtime.AppState) ?GridPlacement {
    const placement = state.currentProjectGridNewPanePlacement() orelse return null;
    return .{ .pane_id = placement.pane_id, .axis = placement.axis, .new_after = placement.new_after };
}

pub const FocusDirection = enum { left, right, up, down };

fn scrollingPaneDirection(scroll_direction: app_config.WorkspaceScrollDirection, focus_direction: FocusDirection) ?runtime.WorkspacePaneDirection {
    return switch (scroll_direction) {
        .horizontal => switch (focus_direction) {
            .left => .left,
            .right => .right,
            .up, .down => null,
        },
        .vertical => switch (focus_direction) {
            .up => .up,
            .down => .down,
            .left, .right => null,
        },
    };
}

fn workspacePaneDirection(focus_direction: FocusDirection) runtime.WorkspacePaneDirection {
    return switch (focus_direction) {
        .left => .left,
        .right => .right,
        .up => .up,
        .down => .down,
    };
}

pub fn focusPaneInDirection(state: *runtime.AppState, dir: FocusDirection) bool {
    if (pane_rect_count == 0) return false;
    if (state.project_controller.projects.items.len == 0) return false;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    const current_id = layout.focused_pane_id orelse return false;
    // The strip navigates by tree adjacency whether or not a pane is zoomed:
    // a zoomed tab hands its zoom to the sibling stepped onto, and stepping
    // to another tab leaves it zoomed (focusPaneNavigationTarget).
    if (scrollingLayoutActive(state, layout)) {
        const direction = workspacePaneDirection(dir);
        if (layout.neighborPaneIdInScrollGroup(current_id, direction)) |inner_target| {
            return focusPaneNavigationTarget(state, inner_target);
        }
        // Under All Workspaces, stepping off a tab follows the sidebar's
        // displayed order (right/down = next row, left/up = previous),
        // crossing workspaces, rather than this workspace's strip order.
        if (sidebar_ui.allWorkspacesOrderActive(state)) {
            return sidebar_ui.focusAdjacentOpenRow(state, dir == .right or dir == .down, false);
        }
        const strip_direction = scrollingPaneDirection(state.app_config.workspace_scroll_direction, dir) orelse return false;
        const target = layout.adjacentScrollGroupPaneId(current_id, strip_direction) orelse return false;
        return focusPaneNavigationTarget(state, target);
    }

    if (state.currentProjectWorkspaceMaximizedPaneId() != null) {
        // A tiled zoom hides the other panes, so navigate the geometry the
        // unzoomed tree would have instead of the single rendered rect.
        if (state.currentProjectWorkspaceRoot()) |root| {
            var expanded_rects: [MAX_WORKSPACE_PANE_RECTS]WorkspacePaneRect = undefined;
            var expanded_count: usize = 0;
            collectNodePaneRects(root, pane_rects[0].rect, &expanded_rects, &expanded_count);
            if (focusPaneInDirectionFromRects(state, current_id, dir, expanded_rects[0..expanded_count])) return true;
        }
        return if (state.app_config.unzoom_on_pane_navigation)
            state.clearCurrentProjectWorkspacePaneMaximized()
        else
            false;
    }

    return focusPaneInDirectionFromRects(state, current_id, dir, pane_rects[0..pane_rect_count]);
}

pub fn openInspectorPaneMenu(state: *runtime.AppState, anchor: palette.Rect) void {
    const pane_id = state.sidePanelChatPaneId() orelse return;
    menu_focus_action = null;
    menu_keyboard_submenu = false;
    split_menu_kind = .split_button;
    split_menu_open_for = pane_id;
    split_menu_anchor = anchor;
    state.markDirty();
}

pub fn openFocusedChatPaneContextMenu(state: *runtime.AppState) bool {
    if (state.project_controller.projects.items.len == 0) return false;
    const pane_id = state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout.focused_pane_id orelse return false;
    if (state.workspacePaneKindById(pane_id) != .chat) return false;
    var rect: ?palette.Rect = null;
    var i: usize = 0;
    while (i < pane_rect_count) : (i += 1) {
        if (pane_rects[i].pane_id == pane_id) {
            rect = pane_rects[i].rect;
            break;
        }
    }
    const pane_rect = rect orelse return false;
    menu_focus_action = null;
    menu_keyboard_submenu = false;
    split_menu_link_len = 0;
    split_menu_show_paste = false;
    split_menu_kind = .chat_context;
    split_menu_open_for = pane_id;
    split_menu_anchor = .{
        .x = pane_rect.x + @min(pane_rect.w * 0.5, theme.scaledUi(360.0)),
        .y = pane_rect.y + @min(pane_rect.h * 0.5, theme.scaledUi(320.0)),
        .w = 0.0,
        .h = 0.0,
    };
    return true;
}

fn focusPaneInDirectionFromRects(
    state: *runtime.AppState,
    current_id: runtime.WorkspacePaneId,
    dir: FocusDirection,
    rects: []const WorkspacePaneRect,
) bool {
    var current_rect: ?palette.Rect = null;
    var i: usize = 0;
    while (i < rects.len) : (i += 1) {
        if (rects[i].pane_id == current_id) {
            current_rect = rects[i].rect;
            break;
        }
    }
    const cur = current_rect orelse return false;
    const cx = cur.x + cur.w * 0.5;
    const cy = cur.y + cur.h * 0.5;

    var best_id: ?runtime.WorkspacePaneId = null;
    var best_score: f32 = std.math.inf(f32);

    i = 0;
    while (i < rects.len) : (i += 1) {
        const entry = rects[i];
        if (entry.pane_id == current_id) continue;
        const ex = entry.rect.x + entry.rect.w * 0.5;
        const ey = entry.rect.y + entry.rect.h * 0.5;
        const dx = ex - cx;
        const dy = ey - cy;
        const passes = switch (dir) {
            .left => dx < -1.0 and rangesOverlap(cur.y, cur.y + cur.h, entry.rect.y, entry.rect.y + entry.rect.h),
            .right => dx > 1.0 and rangesOverlap(cur.y, cur.y + cur.h, entry.rect.y, entry.rect.y + entry.rect.h),
            .up => dy < -1.0 and rangesOverlap(cur.x, cur.x + cur.w, entry.rect.x, entry.rect.x + entry.rect.w),
            .down => dy > 1.0 and rangesOverlap(cur.x, cur.x + cur.w, entry.rect.x, entry.rect.x + entry.rect.w),
        };
        if (!passes) continue;
        const primary = switch (dir) {
            .left, .right => @abs(dx),
            .up, .down => @abs(dy),
        };
        // Tie-break by perpendicular distance so a side-by-side candidate beats
        // a diagonal one that happens to share a single-pixel overlap.
        const perpendicular = switch (dir) {
            .left, .right => @abs(dy),
            .up, .down => @abs(dx),
        };
        const score = primary + perpendicular * 0.1;
        if (score < best_score) {
            best_score = score;
            best_id = entry.pane_id;
        }
    }

    const target = best_id orelse return false;
    return focusPaneNavigationTarget(state, target);
}

fn focusPaneNavigationTarget(state: *runtime.AppState, target: runtime.WorkspacePaneId) bool {
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    if (layout.maximized_pane_id != null) {
        if (state.app_config.unzoom_on_pane_navigation) {
            _ = state.clearCurrentProjectWorkspacePaneMaximized();
        } else {
            // Zoom follows focus inside its tab (or across the whole tiled
            // workspace) but never jumps to another tab of the strip.
            layout.maximized_pane_id = layout.zoomAfterFocus(target, scrollingLayoutActive(state, layout));
        }
    }
    _ = state.focusCurrentProjectWorkspacePane(target);
    markCurrentWorkspaceDirty(state);
    return true;
}

fn collectNodePaneRects(
    node: *const runtime.WorkspaceNode,
    rect: palette.Rect,
    out: *[MAX_WORKSPACE_PANE_RECTS]WorkspacePaneRect,
    count: *usize,
) void {
    if (count.* >= out.len) return;
    switch (node.*) {
        .leaf => |pane_id| {
            out[count.*] = .{ .pane_id = pane_id, .rect = rect };
            count.* += 1;
        },
        .split => |split| {
            const gap = theme.scaledUi(1.0);
            if (split.axis == .vertical) {
                const first_w = @max(theme.scaledUi(180.0), rect.w * split.ratio - gap * 0.5);
                const second_w = @max(theme.scaledUi(180.0), rect.w - first_w - gap);
                const clamped_first_w = @max(theme.scaledUi(120.0), rect.w - second_w - gap);
                const first_rect = palette.Rect{ .x = rect.x, .y = rect.y, .w = clamped_first_w, .h = rect.h };
                const second_rect = palette.Rect{ .x = rect.x + clamped_first_w + gap, .y = rect.y, .w = @max(rect.w - clamped_first_w - gap, theme.scaledUi(120.0)), .h = rect.h };
                collectNodePaneRects(split.first, first_rect, out, count);
                collectNodePaneRects(split.second, second_rect, out, count);
            } else {
                const first_h = @max(theme.scaledUi(160.0), rect.h * split.ratio - gap * 0.5);
                const second_h = @max(theme.scaledUi(120.0), rect.h - first_h - gap);
                const clamped_first_h = @max(theme.scaledUi(120.0), rect.h - second_h - gap);
                const first_rect = palette.Rect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = clamped_first_h };
                const second_rect = palette.Rect{ .x = rect.x, .y = rect.y + clamped_first_h + gap, .w = rect.w, .h = @max(rect.h - clamped_first_h - gap, theme.scaledUi(120.0)) };
                collectNodePaneRects(split.first, first_rect, out, count);
                collectNodePaneRects(split.second, second_rect, out, count);
            }
        },
    }
}

fn rangesOverlap(a0: f32, a1: f32, b0: f32, b1: f32) bool {
    return a0 < b1 and b0 < a1;
}

const GROW_RATIO_STEP: f32 = 0.05;
/// Keyboard nudge for one scrolling pane. Large enough to feel like a drag
/// step, small enough that a few taps stay inside a typical laptop viewport.
const GROW_SCROLL_PANE_STEP_CSS: f32 = 96.0;

fn oppositeDirection(dir: FocusDirection) FocusDirection {
    return switch (dir) {
        .left => .right,
        .right => .left,
        .up => .down,
        .down => .up,
    };
}

fn findNeighborId(current_id: runtime.WorkspacePaneId, cur: palette.Rect, dir: FocusDirection) ?runtime.WorkspacePaneId {
    const cx = cur.x + cur.w * 0.5;
    const cy = cur.y + cur.h * 0.5;
    var best_id: ?runtime.WorkspacePaneId = null;
    var best_score: f32 = std.math.inf(f32);
    var i: usize = 0;
    while (i < pane_rect_count) : (i += 1) {
        const entry = pane_rects[i];
        if (entry.pane_id == current_id) continue;
        const ex = entry.rect.x + entry.rect.w * 0.5;
        const ey = entry.rect.y + entry.rect.h * 0.5;
        const dx = ex - cx;
        const dy = ey - cy;
        const passes = switch (dir) {
            .left => dx < -1.0 and rangesOverlap(cur.y, cur.y + cur.h, entry.rect.y, entry.rect.y + entry.rect.h),
            .right => dx > 1.0 and rangesOverlap(cur.y, cur.y + cur.h, entry.rect.y, entry.rect.y + entry.rect.h),
            .up => dy < -1.0 and rangesOverlap(cur.x, cur.x + cur.w, entry.rect.x, entry.rect.x + entry.rect.w),
            .down => dy > 1.0 and rangesOverlap(cur.x, cur.x + cur.w, entry.rect.x, entry.rect.x + entry.rect.w),
        };
        if (!passes) continue;
        const primary = switch (dir) {
            .left, .right => @abs(dx),
            .up, .down => @abs(dy),
        };
        const perpendicular = switch (dir) {
            .left, .right => @abs(dy),
            .up, .down => @abs(dx),
        };
        const score = primary + perpendicular * 0.1;
        if (score < best_score) {
            best_score = score;
            best_id = entry.pane_id;
        }
    }
    return best_id;
}

pub fn growPaneInDirection(state: *runtime.AppState, dir: FocusDirection) bool {
    if (state.project_controller.projects.items.len == 0) return false;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    if (scrollingLayoutActive(state, layout)) {
        const current_id = layout.focused_pane_id orelse return false;
        const neighbor = layout.neighborPaneId(current_id, workspacePaneDirection(dir));
        if (neighbor == null or !layout.panesShareScrollGroup(current_id, neighbor.?)) {
            return growScrollingPaneInDirection(state, layout, dir);
        }
    }
    if (pane_rect_count == 0) return false;
    const current_id = layout.focused_pane_id orelse return false;

    var current_rect: ?palette.Rect = null;
    var i: usize = 0;
    while (i < pane_rect_count) : (i += 1) {
        if (pane_rects[i].pane_id == current_id) {
            current_rect = pane_rects[i].rect;
            break;
        }
    }
    const cur = current_rect orelse return false;

    // Prefer the neighbor on the same side as the key direction so the user's
    // grow-toward-edge intent maps onto the boundary they expect. When there
    // is no neighbor on that side, fall back to the opposite neighbor so the
    // key still moves the nearest boundary (e.g. Alt+Shift+Left in the left
    // pane shrinks it by pulling its right edge in).
    var neighbor_side = dir;
    var neighbor_id = findNeighborId(current_id, cur, neighbor_side);
    if (neighbor_id == null) {
        neighbor_side = oppositeDirection(dir);
        neighbor_id = findNeighborId(current_id, cur, neighbor_side);
    }
    const target = neighbor_id orelse return false;

    const axis: runtime.WorkspaceSplitAxis = switch (dir) {
        .left, .right => .vertical,
        .up, .down => .horizontal,
    };
    // If the neighbor sits on the negative side of the axis (left/up), it is
    // the split's `first` child; otherwise it is `second`.
    const neighbor_is_first = (neighbor_side == .left) or (neighbor_side == .up);
    const first_id = if (neighbor_is_first) target else current_id;
    const second_id = if (neighbor_is_first) current_id else target;
    // Boundary direction: right/down = positive (ratio grows); left/up = negative.
    const positive = (dir == .right) or (dir == .down);
    const delta: f32 = if (positive) GROW_RATIO_STEP else -GROW_RATIO_STEP;
    return state.nudgeCurrentProjectWorkspaceSplit(first_id, second_id, axis, delta);
}

fn growScrollingPaneInDirection(
    state: *runtime.AppState,
    layout: *runtime.WorkspaceLayout,
    dir: FocusDirection,
) bool {
    // Column widths are a scrolling-layout feature; tabs always fill the view.
    if (!state.workspaceScrollingStripScrolls(layout)) return false;
    const delta_css = scrollingGrowDeltaCss(state.app_config.workspace_scroll_direction, dir) orelse return false;
    const focused_pane_id = layout.focused_pane_id orelse return false;
    if (!layout.rootContainsPane(focused_pane_id)) return false;
    const group_id = layout.scrollGroupIdForPane(focused_pane_id) orelse return false;
    if (layout.scrollGroupPaneCount(group_id) > 1) return false;
    var extent_pane_id = focused_pane_id;
    var pane = layout.paneById(focused_pane_id) orelse return false;
    var chose_default = false;
    for (layout.panes.items) |*candidate| {
        if (layout.scrollGroupIdForPane(candidate.id) != group_id) continue;
        if (!chose_default) {
            extent_pane_id = candidate.id;
            pane = candidate;
            chose_default = true;
        }
        if (candidate.scroll_extent_css != null or candidate.scroll_extent_ratio != null) {
            extent_pane_id = candidate.id;
            pane = candidate;
            break;
        }
    }

    const vertical = state.app_config.workspace_scroll_direction == .vertical;
    const gap = theme.scaledUi(state.app_config.workspace_pane_gap);
    const group_count = layout.visibleTabCount();
    const raw_viewport_extent = if (vertical) last_workspace_rect.h else last_workspace_rect.w;
    const viewport_extent = scrollingViewportExtent(raw_viewport_extent, gap, group_count, state.app_config.workspace_panes_per_view);
    const ui_scale = theme.uiScaleFactor();
    const default_extent = responsiveScrollingPaneExtent(
        @max(viewport_extent, 1.0),
        gap,
        state.app_config.workspace_panes_per_view,
        layout.scroll_pane_extent_override,
        layout.scroll_pane_extent_ratio_override,
        ui_scale,
    );
    const current_css = scrollingGroupResolvedExtent(
        layout,
        group_id,
        pane,
        default_extent,
        @max(viewport_extent, 1.0),
        gap,
        ui_scale,
    ) / @max(ui_scale, 0.001);
    const max_css = scrollingPaneExtentMaximum(@max(viewport_extent, 1.0), ui_scale) / @max(ui_scale, 0.001);
    const next_css = scrollingPaneExtentAfterGrow(current_css, delta_css, max_css);
    if (@abs(next_css - current_css) <= 0.001) return false;

    const extent_ratio = if (viewport_extent > 1.0)
        scrollingPaneExtentRatio(next_css * ui_scale, viewport_extent, gap)
    else
        0.0;
    if (!layout.setPaneScrollExtent(extent_pane_id, next_css, extent_ratio)) return false;
    // Re-reveal on the next frame so a wider pane is not left clipped.
    layout.scroll_revealed_pane_id = null;
    markCurrentWorkspaceDirty(state);
    return true;
}

fn scrollingGrowDeltaCss(scroll_direction: app_config.WorkspaceScrollDirection, dir: FocusDirection) ?f32 {
    return switch (scroll_direction) {
        .horizontal => switch (dir) {
            .right => GROW_SCROLL_PANE_STEP_CSS,
            .left => -GROW_SCROLL_PANE_STEP_CSS,
            .up, .down => null,
        },
        .vertical => switch (dir) {
            .down => GROW_SCROLL_PANE_STEP_CSS,
            .up => -GROW_SCROLL_PANE_STEP_CSS,
            .left, .right => null,
        },
    };
}

fn scrollingPaneExtentAfterGrow(current_css: f32, delta_css: f32, max_css: f32) f32 {
    return theme.clampf(
        current_css + delta_css,
        workspace_layout.MIN_SCROLL_PANE_EXTENT_CSS,
        @max(max_css, workspace_layout.MIN_SCROLL_PANE_EXTENT_CSS),
    );
}

pub fn movePaneInDirection(state: *runtime.AppState, dir: FocusDirection) bool {
    if (pane_rect_count == 0) return false;
    if (state.project_controller.projects.items.len == 0) return false;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    const current_id = layout.focused_pane_id orelse return false;

    if (scrollingLayoutActive(state, layout)) {
        const direction = scrollingPaneDirection(state.app_config.workspace_scroll_direction, dir) orelse return false;
        const target = layout.adjacentTiledPaneIdInSidebarOrder(current_id, direction) orelse return false;
        if (!state.swapCurrentProjectWorkspacePanes(current_id, target)) return false;
        return state.focusCurrentProjectWorkspacePane(target);
    }

    var current_rect: ?palette.Rect = null;
    var i: usize = 0;
    while (i < pane_rect_count) : (i += 1) {
        if (pane_rects[i].pane_id == current_id) {
            current_rect = pane_rects[i].rect;
            break;
        }
    }
    const cur = current_rect orelse return false;
    const target = findNeighborId(current_id, cur, dir) orelse return false;
    if (!state.swapCurrentProjectWorkspacePanes(current_id, target)) return false;
    _ = state.focusCurrentProjectWorkspacePane(target);
    markCurrentWorkspaceDirty(state);
    return true;
}

fn tickFocusAnimation(state: *runtime.AppState) void {
    if (state.project_controller.projects.items.len == 0) return;
    const focused = state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout.focused_pane_id;
    const same = (focus_curr_id == null and focused == null) or
        (focus_curr_id != null and focused != null and focus_curr_id.? == focused.?);
    if (same) return;
    focus_prev_id = focus_curr_id;
    focus_curr_id = focused;
    focus_anim_start_ms = nowMs();
}

fn paneAgentVisualStatus(state: *const runtime.AppState, pane_id: runtime.WorkspacePaneId) PaneAgentVisualStatus {
    if (state.project_controller.projects.items.len == 0 or state.project_controller.selected_index >= state.project_controller.projects.items.len) return .idle;
    const project = &state.project_controller.projects.items[state.project_controller.selected_index];
    const pane = project.workspace_layout.paneById(pane_id) orelse return .idle;
    return switch (pane.ref) {
        .chat => |ref| blk: {
            if (ref.thread_index >= project.threads.items.len) break :blk .idle;
            const thread = &project.threads.items[ref.thread_index];
            break :blk switch (thread.activityStatusForUi()) {
                .idle => .idle,
                .working, .background => .working,
                .waiting => .waiting,
                .done => .done,
                .@"error" => .@"error",
            };
        },
        .terminal => |ref| blk: {
            const surface = state.projectTerminalSurface(state.project_controller.selected_index, ref.dock_id) orelse break :blk .idle;
            break :blk switch (state.terminalSurfaceDisplayStatus(surface)) {
                .done => .done,
                .working => .working,
                .waiting => .waiting,
                .@"error" => .@"error",
                .idle => .idle,
            };
        },
        .browser, .file => .idle,
    };
}

fn paneStatusPulse(status: PaneAgentVisualStatus, timestamp_ms: i64) f32 {
    const period_ms = switch (status) {
        .done => DONE_PULSE_PERIOD_MS,
        .working, .waiting, .@"error" => WORKING_PULSE_PERIOD_MS,
        .idle => return 0.0,
    };
    const elapsed: f32 = @floatFromInt(@mod(timestamp_ms, period_ms));
    const phase = elapsed / @as(f32, @floatFromInt(period_ms));
    return 0.5 + 0.5 * @sin(phase * std.math.tau);
}

fn paneStatusPulseForMotion(status: PaneAgentVisualStatus, timestamp_ms: i64, reduced_motion: bool) f32 {
    return if (reduced_motion) 1.0 else paneStatusPulse(status, timestamp_ms);
}

fn focusBorderAlpha(pane_id: runtime.WorkspacePaneId) f32 {
    const elapsed = nowMs() - focus_anim_start_ms;
    const t = if (elapsed >= focus_anim_duration_ms)
        @as(f32, 1.0)
    else if (elapsed <= 0)
        @as(f32, 0.0)
    else
        @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(focus_anim_duration_ms));
    const ease = theme.easeOutCubic(t);
    if (focus_curr_id) |id| if (id == pane_id) return ease;
    if (focus_prev_id) |id| if (id == pane_id) return 1.0 - ease;
    return 0.0;
}

// Unzoomed tiled panes keep the muted tile frame; a lone pane already fills
// the workspace edge-to-edge and draws only its thin focus line instead.
fn paneUsesRestingBorder(is_root_pane: bool, maximized: bool, lone: bool) bool {
    return is_root_pane and !maximized and !lone;
}

/// The workspace's only pane: the layout tree is a single leaf. It renders
/// edge-to-edge like zoom, with a thin frame instead of the tile ring.
fn lonePaneId(layout: *const runtime.WorkspaceLayout) ?runtime.WorkspacePaneId {
    const root = layout.root orelse return null;
    return switch (root.*) {
        .leaf => |pane_id| pane_id,
        else => null,
    };
}

/// A pane alone in its view: the workspace's only pane, or the only pane of
/// its tab when the strip shows one tab per view.
fn paneIsLone(layout: *const runtime.WorkspaceLayout, pane_id: runtime.WorkspacePaneId) bool {
    if (lonePaneId(layout) == pane_id) return true;
    if (!scrolling_single_view) return false;
    const group_id = layout.scrollGroupIdForPane(pane_id) orelse return false;
    return layout.scrollGroupPaneCount(group_id) == 1;
}

/// Renders workspace panes while transcripts use their destination sidebar width.
pub fn renderAtWithTranscriptLayoutWidth(state: *runtime.AppState, workspace_rect: palette.Rect, workspace_target_width: f32) void {
    // Reserve from the full pane area, never last frame's reduced rect:
    // [panes][Companion][right panel] must have stable geometry each frame.
    side_panel.resetHitCache();
    const panel_split = side_panel.split(state, workspace_rect);
    frame_workspace_rect = workspace_rect;
    const companion_reserve = companion.paneReserve(state, panel_split.content);
    var rect = panel_split.content;
    rect.w = @max(rect.w - companion_reserve, 0.0);
    // The companion main view's header band sits above its chat pane.
    const companion_top = companion.paneTopReserve(state, panel_split.content);
    rect.y += companion_top;
    rect.h = @max(rect.h - companion_top, 0.0);
    const target_workspace_width = @max((if (panel_split.panel) |panel| workspace_target_width - panel.w else workspace_target_width) - companion_reserve, 0.0);
    tickPaneMotion(state, rect);
    last_workspace_rect = rect;
    focus_anim_duration_ms = theme.motionDurationMs(state.app_config.reduced_motion.pane_layout, theme.MOTION_BASE_MS);
    state.terminal_controller.debug_workspace_visible_pane_count = state.currentProjectWorkspaceVisiblePaneCount();
    tickFocusAnimation(state);
    pane_status_animating = false;
    scrolling_layout_rendered = false;
    scrolling_single_view = false;
    scrolling_max_offset = 0.0;
    scrolling_animating = false;
    state.transcript_controller.motion_suppressed = false;
    scrolling_previous_proximity = null;
    scrolling_next_proximity = null;
    hit_cache.count = 0;
    pane_rect_count = 0;
    file_viewer.beginFrame();
    browser_pane_rendered = false;
    state.beginBrowserPresentationFrame();
    chat_panel.resetWorkspaceHeaderHitCache();
    chat_panel.resetTranscriptHitCache();
    terminal_panel.resetHitCache();
    browser_panel.resetPaletteHitCache();

    if (state.project_controller.projects.items.len == 0 or state.currentProjectWorkspaceRoot() != null) {
        empty_workspace_selected_action = 0;
    }

    // In the strip a zoomed pane only takes over its own tab's slot (see
    // renderScrollingGroup); the full-workspace zoom is the tiled layout's.
    if (state.currentProjectWorkspaceFullZoomPaneId()) |pane_id| {
        renderLeafWithTranscriptLayoutWidth(state, pane_id, easedLeafRect(state, pane_id, rect), target_workspace_width);
    } else if (state.currentProjectWorkspaceRoot()) |root| {
        const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
        if (scrollingLayoutActive(state, layout)) {
            renderScrollingStrip(state, layout, rect, target_workspace_width);
        } else {
            // Tiles sit inside the workspace margin; a lone pane fills it
            // edge-to-edge like zoom.
            const gap = theme.scaledUi(state.app_config.workspace_pane_gap);
            const inset = lonePaneId(layout) == null;
            renderNode(
                state,
                root,
                tiledContentRect(rect, gap, inset),
                tiledContentExtent(target_workspace_width, gap, inset),
            );
        }
    } else if (state.project_controller.projects.items.len > 0) {
        renderEmptyWorkspace(state, rect);
    } else if (state.project_controller.projects.items.len == 0) {
        renderNoWorkspaces(state, rect);
    } else {
        empty_workspace_selected_action = 0;
        chat_panel.renderWorkspaceAtWithTranscriptLayoutWidth(state, rect, target_workspace_width);
    }

    if (panel_split.panel) |panel| {
        if (side_panel.render(state, workspace_rect, panel)) browser_pane_rendered = true;
    }
    renderQuickPane(state, rect, target_workspace_width);
    renderSplitMenuOverlay(state, rect);
    state.finishBrowserPresentationFrame();
    if (!browser_pane_rendered) state.noteBrowserPaneNotRendered();
    prunePaneRectSlots();
}

// Empty workspace invitation shown after the final pane closes.
fn renderEmptyWorkspace(state: *runtime.AppState, rect: palette.Rect) void {
    queueRect(state, rect, paletteColor(theme.background()));

    const content_w = @max(1.0, @min(rect.w - theme.scaledUi(32.0), theme.scaledUi(380.0)));
    const title_size = theme.scaledUi(28.0);
    const body_size = theme.scaledUi(14.0);
    const button_w = @min(content_w, theme.scaledUi(280.0));
    const button_h = theme.scaledUi(38.0);
    const content_h = theme.scaledUi(232.0);
    const x = rect.x + (rect.w - content_w) * 0.5;
    var y = rect.y + @max(0.0, (rect.h - content_h) * 0.5);

    const title = "No open panes";
    const title_w = runtime.paletteUiTextPrefixWidth(title, title_size, title.len);
    queueText(state, .{ .x = x + @max(0.0, (content_w - title_w) * 0.5), .y = y, .w = @min(content_w, title_w), .h = title_size * 1.3 }, title, paletteColor(theme.COLOR_WHITE), title_size, rect);
    y += theme.scaledUi(42.0);
    const body = "Start a chat or open a terminal from this workspace.";
    const body_w = runtime.paletteUiTextPrefixWidth(body, body_size, body.len);
    queueText(state, .{ .x = x + @max(0.0, (content_w - body_w) * 0.5), .y = y, .w = @min(content_w, body_w), .h = body_size * 1.4 }, body, paletteColor(theme.COLOR_TEXT_MUTED), body_size, rect);
    y += theme.scaledUi(34.0);

    var new_chat_hint_buf: [32]u8 = undefined;
    var history_hint_buf: [32]u8 = undefined;
    var terminal_hint_buf: [32]u8 = undefined;
    const config = state.command_controller.keyboard_config;
    const new_chat_hint = if (config) |loaded| firstKeybindHint(&new_chat_hint_buf, loaded.new_thread) else "Ctrl+T";
    const history_hint = if (config) |loaded| firstKeybindHint(&history_hint_buf, loaded.command_palette) else "Ctrl+Shift+P";
    const terminal_hint = if (config) |loaded| firstKeybindHint(&terminal_hint_buf, loaded.workspace_split_terminal_horizontal) else "Ctrl+Shift+T";
    const button_x = rect.x + (rect.w - button_w) * 0.5;
    renderEmptyWorkspaceAction(state, .{ .x = button_x, .y = y, .w = button_w, .h = button_h }, NF_COD_EDIT, "New chat", new_chat_hint, .new_chat_thread, true, empty_workspace_selected_action == 0);
    y += button_h + theme.scaledUi(8.0);
    renderEmptyWorkspaceAction(state, .{ .x = button_x, .y = y, .w = button_w, .h = button_h }, NF_COD_HISTORY, "Open previous chat", history_hint, .open_chat_history, false, empty_workspace_selected_action == 1);
    y += button_h + theme.scaledUi(8.0);
    renderEmptyWorkspaceAction(state, .{ .x = button_x, .y = y, .w = button_w, .h = button_h }, NF_COD_TERMINAL, "Open terminal pane", terminal_hint, .open_terminal, false, empty_workspace_selected_action == 2);
}

// First-run welcome shown until the user adds a workspace folder: the add
// action, folders the user already works in, provider status, and settings.
fn renderNoWorkspaces(state: *runtime.AppState, rect: palette.Rect) void {
    queueRect(state, rect, paletteColor(theme.background()));
    workspace_suggestions.ensureStarted();
    no_workspaces_suggestion_count = workspace_suggestions.snapshot(&no_workspaces_suggestions);
    if (no_workspaces_selected_action >= noWorkspacesActionCount()) no_workspaces_selected_action = 0;

    const providers = installedWelcomeProviders(state);
    const content_w = @max(1.0, @min(rect.w - theme.scaledUi(32.0), theme.scaledUi(460.0)));
    const title_size = theme.scaledUi(28.0);
    const body_size = theme.scaledUi(14.0);
    const button_h = theme.scaledUi(38.0);
    const section_gap = theme.scaledUi(26.0);
    const header_h = theme.scaledUi(24.0);
    const suggestion_h = theme.scaledUi(WELCOME_SUGGESTION_ROW_H);
    const provider_rows: usize = @max(1, (providers.count + 1) / 2);
    const provider_panel_h = theme.scaledUi(WELCOME_PROVIDER_CELL_H) * @as(f32, @floatFromInt(provider_rows)) + theme.scaledUi(16.0);

    const body_lines = [_][]const u8{
        "A workspace is a project directory your agents work in.",
        "Its chats, terminals, and browser panes stay together,",
        "so you can pick up right where you left off.",
    };
    var content_h = theme.scaledUi(42.0) + body_size * 1.5 * @as(f32, @floatFromInt(body_lines.len)) + theme.scaledUi(22.0) + button_h;
    if (no_workspaces_suggestion_count > 0) {
        content_h += section_gap + header_h + (suggestion_h + theme.scaledUi(6.0)) * @as(f32, @floatFromInt(no_workspaces_suggestion_count));
    }
    content_h += section_gap + header_h + provider_panel_h + theme.scaledUi(16.0) + button_h;

    const x = rect.x + (rect.w - content_w) * 0.5;
    var y = rect.y + @max(theme.scaledUi(24.0), (rect.h - content_h) * 0.5);

    const title = "Welcome to Verde";
    const title_w = runtime.paletteUiTextPrefixWidth(title, title_size, title.len);
    queueText(state, .{ .x = x + @max(0.0, (content_w - title_w) * 0.5), .y = y, .w = @min(content_w, title_w), .h = title_size * 1.3 }, title, paletteColor(theme.COLOR_WHITE), title_size, rect);
    y += theme.scaledUi(42.0);
    for (body_lines) |line| {
        const line_w = runtime.paletteUiTextPrefixWidth(line, body_size, line.len);
        queueText(state, .{ .x = x + @max(0.0, (content_w - line_w) * 0.5), .y = y, .w = @min(content_w, line_w), .h = body_size * 1.4 }, line, paletteColor(theme.COLOR_TEXT_MUTED), body_size, rect);
        y += body_size * 1.5;
    }
    y += theme.scaledUi(22.0);

    renderEmptyWorkspaceAction(state, .{ .x = x, .y = y, .w = content_w, .h = button_h }, NF_COD_ADD, "Create your first workspace", "", .add_workspace, true, noWorkspacesSelected(0));
    y += button_h;

    if (no_workspaces_suggestion_count > 0) {
        y += section_gap;
        renderWelcomeSectionHeader(state, .{ .x = x, .y = y, .w = content_w, .h = header_h }, "SUGGESTED DIRECTORIES", null);
        y += header_h;
        for (no_workspaces_suggestions[0..no_workspaces_suggestion_count], 0..) |*suggestion, index| {
            renderWelcomeSuggestion(state, .{ .x = x, .y = y, .w = content_w, .h = suggestion_h }, suggestion, index, noWorkspacesSelected(index + 1));
            y += suggestion_h + theme.scaledUi(6.0);
        }
        y -= theme.scaledUi(6.0);
    }

    y += section_gap;
    renderWelcomeSectionHeader(state, .{ .x = x, .y = y, .w = content_w, .h = header_h }, "AI PROVIDERS", "Manage");
    y += header_h;
    renderWelcomeProviders(state, .{ .x = x, .y = y, .w = content_w, .h = provider_panel_h }, providers, noWorkspacesSelected(no_workspaces_suggestion_count + 1));
    y += provider_panel_h + theme.scaledUi(16.0);

    var settings_hint_buf: [32]u8 = undefined;
    const settings_hint = if (state.command_controller.keyboard_config) |loaded| firstKeybindHint(&settings_hint_buf, loaded.settings) else "";
    renderEmptyWorkspaceAction(state, .{ .x = x, .y = y, .w = content_w, .h = button_h }, NF_COD_GEAR, "Settings", settings_hint, .open_settings, false, noWorkspacesSelected(no_workspaces_suggestion_count + 2));
}

const WELCOME_SUGGESTION_ROW_H: f32 = 48.0;
const WELCOME_PROVIDER_CELL_H: f32 = 28.0;
const WELCOME_PROVIDERS = [_]runtime.Provider{ .claude, .codex, .opencode, .cursor, .pi, .fx, .grok, .antigravity, .muse };

const WelcomeProviders = struct {
    items: [WELCOME_PROVIDERS.len]runtime.Provider = undefined,
    readiness: [WELCOME_PROVIDERS.len]runtime.ProviderReadiness = undefined,
    /// Installed CLI that cannot run yet (Claude without Node.js).
    needs_runtime: [WELCOME_PROVIDERS.len]bool = undefined,
    count: usize = 0,
    checking: bool = false,
};

// Providers worth listing: anything installed, or still being probed.
fn installedWelcomeProviders(state: *runtime.AppState) WelcomeProviders {
    const snapshot = state.providerReadinessSnapshot();
    var result: WelcomeProviders = .{};
    for (WELCOME_PROVIDERS) |provider| {
        const readiness = snapshot.forProvider(provider);
        const needs_runtime = snapshot.requirementForProvider(provider) != null;
        if (readiness == .checking) result.checking = true;
        if ((readiness == .missing and !needs_runtime) or readiness == .checking) continue;
        result.items[result.count] = provider;
        result.readiness[result.count] = readiness;
        result.needs_runtime[result.count] = needs_runtime;
        result.count += 1;
    }
    return result;
}

fn welcomeProviderName(provider: runtime.Provider) []const u8 {
    return switch (provider) {
        .codex => "Codex",
        .opencode => "OpenCode",
        .claude => "Claude Code",
        .cursor => "Cursor",
        .pi => "Pi",
        .fx => "FX",
        .antigravity => "Antigravity",
        .grok => "Grok",
        .muse => "Muse",
        .custom_acp => "Custom ACP agent",
    };
}

// Small caps section label with an optional right-aligned link to the provider dialog.
fn renderWelcomeSectionHeader(state: *runtime.AppState, rect: palette.Rect, label: []const u8, link: ?[]const u8) void {
    const size = theme.scaledUi(11.0);
    const text_y = rect.y + rect.h - size * 1.25 - theme.scaledUi(6.0);
    const label_w = runtime.paletteUiTextPrefixWidth(label, size, label.len);
    queueText(state, .{ .x = rect.x + theme.scaledUi(2.0), .y = text_y, .w = label_w, .h = size * 1.25 }, label, paletteColor(theme.COLOR_TEXT_SUBTLE), size, rect);
    const text = link orelse return;
    const link_size = theme.scaledUi(12.0);
    const link_w = runtime.paletteUiTextPrefixWidth(text, link_size, text.len);
    const link_rect: palette.Rect = .{ .x = rect.x + rect.w - link_w - theme.scaledUi(2.0), .y = rect.y + rect.h - link_size * 1.25 - theme.scaledUi(6.0), .w = link_w, .h = link_size * 1.25 };
    const hovered = state.transcript_controller.palette_mouse_in_workspace and
        rectContains(link_rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    queueText(state, link_rect, text, paletteColor(if (hovered) theme.raise(theme.accent(), 0.12) else theme.accent()), link_size, rect);
    appendHit(.{ .action = .open_provider_setup, .rect = link_rect });
}

// One suggested folder: name, home-abbreviated parent path, and where it was found.
fn renderWelcomeSuggestion(state: *runtime.AppState, rect: palette.Rect, suggestion: *const workspace_suggestions.Suggestion, index: usize, selected: bool) void {
    const hovered = state.transcript_controller.palette_mouse_in_workspace and
        rectContains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    const fill = if (hovered or selected) theme.raise(theme.COLOR_PANEL_ALT, 0.08) else theme.COLOR_PANEL_ALT;
    queuePanel(state, rect, fill, if (selected) theme.accent() else theme.borderMuted(), theme.scaledUi(7.0), selected);

    const icon_size = theme.scaledUi(15.0);
    const left = rect.x + theme.scaledUi(13.0);
    queueIcon(state, .{ .x = left, .y = rect.y + (rect.h - icon_size) * 0.5, .w = icon_size, .h = icon_size }, NF_COD_FOLDER_OPENED, paletteColor(theme.accent()), icon_size, rect);

    const source = suggestion.source.label();
    const source_size = theme.scaledUi(11.0);
    const source_w = runtime.paletteUiTextPrefixWidth(source, source_size, source.len);
    const source_x = rect.x + rect.w - theme.scaledUi(13.0) - source_w;
    queueText(state, .{ .x = source_x, .y = rect.y + (rect.h - source_size * 1.25) * 0.5, .w = source_w, .h = source_size * 1.25 }, source, paletteColor(theme.COLOR_TEXT_SUBTLE), source_size, rect);

    const text_x = left + theme.scaledUi(26.0);
    const text_clip: palette.Rect = .{ .x = text_x, .y = rect.y, .w = @max(0.0, source_x - theme.scaledUi(12.0) - text_x), .h = rect.h };
    const name_size = theme.scaledUi(14.0);
    const path_size = theme.scaledUi(11.5);
    const name = suggestion.name();
    queueText(state, .{ .x = text_x, .y = rect.y + theme.scaledUi(6.0), .w = text_clip.w, .h = name_size * 1.25 }, name, paletteColor(theme.COLOR_WHITE), name_size, text_clip);
    var path_buf: [256]u8 = undefined;
    const parent = suggestion.displayParent(&path_buf);
    queueText(state, .{ .x = text_x, .y = rect.y + theme.scaledUi(6.0) + name_size * 1.3, .w = text_clip.w, .h = path_size * 1.25 }, parent, paletteColor(theme.COLOR_TEXT_MUTED), path_size, text_clip);
    appendHit(.{ .action = .open_suggested_workspace, .rect = rect, .pane_index = index });
}

// Two-column provider status grid; the whole panel opens the provider dialog.
fn renderWelcomeProviders(state: *runtime.AppState, rect: palette.Rect, providers: WelcomeProviders, selected: bool) void {
    const hovered = state.transcript_controller.palette_mouse_in_workspace and
        rectContains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    const fill = if (hovered or selected) theme.raise(theme.COLOR_PANEL_ALT, 0.05) else theme.COLOR_PANEL_ALT;
    queuePanel(state, rect, fill, if (selected) theme.accent() else theme.borderMuted(), theme.scaledUi(7.0), selected);
    appendHit(.{ .action = .open_provider_setup, .rect = rect });

    const pad = theme.scaledUi(8.0);
    const cell_h = theme.scaledUi(WELCOME_PROVIDER_CELL_H);
    const font_size = theme.scaledUi(13.0);
    const status_size = theme.scaledUi(11.5);
    if (providers.count == 0) {
        const message = if (providers.checking) "Checking installed coding agents..." else "No coding agents found. Install one, then check again.";
        const message_w = runtime.paletteUiTextPrefixWidth(message, font_size, message.len);
        queueText(state, .{ .x = rect.x + theme.scaledUi(14.0), .y = rect.y + (rect.h - font_size * 1.25) * 0.5, .w = @min(message_w, rect.w - theme.scaledUi(28.0)), .h = font_size * 1.25 }, message, paletteColor(theme.COLOR_TEXT_MUTED), font_size, rect);
        return;
    }
    const cell_w = (rect.w - pad * 2.0) * 0.5;
    for (0..providers.count) |index| {
        const column: f32 = @floatFromInt(index % 2);
        const row: f32 = @floatFromInt(index / 2);
        const cell: palette.Rect = .{ .x = rect.x + pad + column * cell_w, .y = rect.y + pad + row * cell_h, .w = cell_w, .h = cell_h };
        const readiness = providers.readiness[index];
        const needs_runtime = providers.needs_runtime[index];
        const status_color = if (needs_runtime) theme.COLOR_YELLOW else switch (readiness) {
            .ready => theme.success(),
            .signed_out, .unavailable => theme.COLOR_YELLOW,
            .missing => theme.COLOR_DIFF_REMOVE,
            .checking => theme.COLOR_TEXT_MUTED,
        };
        // Same words as the provider dialog this panel opens.
        const status: []const u8 = if (needs_runtime) runtime.provider_setup.NEEDS_NODE_STATUS else switch (readiness) {
            .ready => "Ready",
            // An unconfirmed login has the same next step as a missing one.
            .signed_out, .unavailable => "Sign-in needed",
            .missing => "CLI not found",
            .checking => "Checking...",
        };
        const dot = theme.scaledUi(7.0);
        queueRounded(state, .{ .x = cell.x + theme.scaledUi(8.0), .y = cell.y + (cell.h - dot) * 0.5, .w = dot, .h = dot }, paletteColor(status_color), dot * 0.5);
        const status_w = runtime.paletteUiTextPrefixWidth(status, status_size, status.len);
        const status_x = cell.x + cell.w - theme.scaledUi(10.0) - status_w;
        queueText(state, .{ .x = status_x, .y = cell.y + (cell.h - status_size * 1.25) * 0.5, .w = status_w, .h = status_size * 1.25 }, status, paletteColor(status_color), status_size, rect);
        const name = welcomeProviderName(providers.items[index]);
        const name_x = cell.x + theme.scaledUi(22.0);
        queueText(state, .{ .x = name_x, .y = cell.y + (cell.h - font_size * 1.25) * 0.5, .w = @max(0.0, status_x - theme.scaledUi(8.0) - name_x), .h = font_size * 1.25 }, name, paletteColor(theme.COLOR_WHITE), font_size, rect);
    }
}

fn firstKeybindHint(buf: []u8, bindings: []const keybinds.Keybind) []const u8 {
    if (bindings.len == 0) return "";
    return keybinds.formatKeybind(buf, bindings[0]);
}

// One empty-workspace action row with its configured shortcut.
fn renderEmptyWorkspaceAction(
    state: *runtime.AppState,
    rect: palette.Rect,
    icon: []const u8,
    label: []const u8,
    shortcut: []const u8,
    action: WorkspacePaneAction,
    primary: bool,
    selected: bool,
) void {
    const hovered = state.transcript_controller.palette_mouse_in_workspace and
        rectContains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    const base_color = if (primary) theme.accent() else theme.COLOR_PANEL_ALT;
    const button_color = if (hovered or selected) theme.raise(base_color, 0.08) else base_color;
    // A primary button's resting edge is its own fill, so it reads borderless.
    const border_color = if (selected and primary)
        theme.foregroundOn(button_color)
    else if (selected)
        theme.accent()
    else if (primary)
        button_color
    else
        theme.borderMuted();
    queuePanel(state, rect, button_color, border_color, theme.scaledUi(7.0), selected);

    // The accent fill can be light; pick whichever theme pole reads on it.
    const foreground = if (primary) theme.foregroundOn(button_color) else theme.COLOR_WHITE;
    const font_size = theme.scaledUi(14.0);
    const icon_size = theme.scaledUi(15.0);
    const left = rect.x + theme.scaledUi(13.0);
    queueIcon(state, .{ .x = left, .y = rect.y + (rect.h - icon_size) * 0.5, .w = icon_size, .h = icon_size }, icon, paletteColor(foreground), icon_size, rect);
    const label_w = runtime.paletteUiTextPrefixWidth(label, font_size, label.len);
    queueText(state, .{ .x = left + theme.scaledUi(24.0), .y = rect.y + (rect.h - font_size * 1.25) * 0.5, .w = @min(label_w, rect.w * 0.58), .h = font_size * 1.25 }, label, paletteColor(foreground), font_size, rect);
    if (shortcut.len > 0) {
        const hint_size = theme.scaledUi(11.0);
        const hint_w = runtime.paletteUiTextPrefixWidth(shortcut, hint_size, shortcut.len);
        queueText(state, .{ .x = rect.x + rect.w - theme.scaledUi(13.0) - hint_w, .y = rect.y + (rect.h - hint_size * 1.25) * 0.5, .w = hint_w, .h = hint_size * 1.25 }, shortcut, paletteColor(if (primary) theme.withAlpha(foreground, 190) else theme.COLOR_TEXT_SUBTLE), hint_size, rect);
    }
    appendHit(.{ .action = action, .rect = rect });
}

// Floating quick-pane overlay above the unchanged tiled workspace.
fn renderQuickPane(state: *runtime.AppState, workspace_rect: palette.Rect, target_workspace_width: f32) void {
    const quick = state.currentProjectQuickPane() orelse return;
    if (!quick.visible) return;
    if (!quick.pinned) {
        queueRect(state, workspace_rect, paletteColor(theme.withAlpha(theme.COLOR_PANEL, 92)));
    }
    const rect = quickPaneRect(quick, workspace_rect);
    var target_workspace_rect = workspace_rect;
    target_workspace_rect.w = target_workspace_width;
    const target_rect = quickPaneRect(quick, target_workspace_rect);
    queueRect(state, .{
        .x = rect.x - theme.scaledUi(2.0),
        .y = rect.y - theme.scaledUi(2.0),
        .w = rect.w + theme.scaledUi(4.0),
        .h = rect.h + theme.scaledUi(4.0),
    }, paletteColor(theme.withAlpha(theme.COLOR_PANEL, 210)));
    renderLeafWithTranscriptLayoutWidth(state, quick.pane_id, rect, target_rect.w);

    const drag_h = theme.scaledUi(QUICK_PANE_DRAG_H_CSS);
    appendHit(.{
        .pane_id = quick.pane_id,
        .action = .move_quick_pane,
        .rect = .{ .x = rect.x, .y = rect.y, .w = @max(0.0, rect.w - theme.scaledUi(112.0)), .h = drag_h },
    });
    if (!quick.maximized) {
        const grip = theme.scaledUi(QUICK_PANE_RESIZE_GRIP_CSS);
        appendHit(.{
            .pane_id = quick.pane_id,
            .action = .resize_quick_pane,
            .rect = .{ .x = rect.x + rect.w - grip, .y = rect.y + rect.h - grip, .w = grip, .h = grip },
        });
        queueBorder(state, rect, paletteColor(theme.accent()), theme.scaledUi(6.0), theme.scaledUi(2.0));
    }
}

fn quickPaneRect(quick: runtime.FloatingQuickPane, workspace: palette.Rect) palette.Rect {
    const margin = theme.scaledUi(QUICK_PANE_MARGIN_CSS);
    if (quick.maximized) {
        return .{
            .x = workspace.x + margin,
            .y = workspace.y + margin,
            .w = @max(1.0, workspace.w - margin * 2.0),
            .h = @max(1.0, workspace.h - margin * 2.0),
        };
    }
    const min_w = @min(theme.scaledUi(QUICK_PANE_MIN_W_CSS), @max(1.0, workspace.w - margin * 2.0));
    const min_h = @min(theme.scaledUi(QUICK_PANE_MIN_H_CSS), @max(1.0, workspace.h - margin * 2.0));
    const w = std.math.clamp(workspace.w * quick.geometry.w, min_w, @max(min_w, workspace.w - margin * 2.0));
    const h = std.math.clamp(workspace.h * quick.geometry.h, min_h, @max(min_h, workspace.h - margin * 2.0));
    const x = std.math.clamp(workspace.x + workspace.w * quick.geometry.x, workspace.x + margin, workspace.x + workspace.w - w - margin);
    const y = std.math.clamp(workspace.y + workspace.h * quick.geometry.y, workspace.y + margin, workspace.y + workspace.h - h - margin);
    return .{ .x = x, .y = y, .w = w, .h = h };
}

pub fn handlePaletteMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, ctrl_down: bool, shift_down: bool) bool {
    if (down) terminal_header_focus = null;
    if (menuOpen() and button == 1 and down) {
        for (menu_keyboard_rows[0..menu_keyboard_count]) |row| {
            if (row.hit.action == .toggle_split_menu and rectContains(row.hit.rect, x, y)) {
                menu_keyboard_submenu = true;
                menu_focus_action = null;
                state.noteInteraction();
                return true;
            }
        }
    }
    if (button == 3 and down) {
        // Right-click on a pane opens the pane context menu anchored at the cursor.
        var ri: usize = hit_cache.count;
        while (ri > 0) {
            ri -= 1;
            const hit = hit_cache.hits[ri];
            if (hit.action != .focus) continue;
            if (!rectContains(hit.rect, x, y)) continue;
            _ = state.focusCurrentProjectWorkspacePane(hit.pane_id);
            menu_focus_action = null;
            menu_keyboard_submenu = false;
            captureContextLink(state, x, y);
            split_menu_show_paste = false;
            split_menu_kind = .chat_context;
            if (state.composer_controller.composer.textRect().contains(.{ .x = x, .y = y })) {
                if (state.readClipboardTextForPaste()) |text| {
                    split_menu_show_paste = text.len > 0;
                    state.allocator.free(text);
                }
            }
            split_menu_open_for = hit.pane_id;
            split_menu_anchor = .{ .x = x, .y = y, .w = 0.0, .h = 0.0 };
            return true;
        }
        ri = pane_rect_count;
        while (ri > 0) {
            ri -= 1;
            const pane_rect = pane_rects[ri];
            if (!rectContains(pane_rect.rect, x, y)) continue;
            _ = state.focusCurrentProjectWorkspacePane(pane_rect.pane_id);
            menu_focus_action = null;
            menu_keyboard_submenu = false;
            captureContextLink(state, x, y);
            split_menu_show_paste = false;
            split_menu_kind = .chat_context;
            if (state.composer_controller.composer.textRect().contains(.{ .x = x, .y = y })) {
                if (state.readClipboardTextForPaste()) |text| {
                    split_menu_show_paste = text.len > 0;
                    state.allocator.free(text);
                }
            }
            split_menu_open_for = pane_rect.pane_id;
            split_menu_anchor = .{ .x = x, .y = y, .w = 0.0, .h = 0.0 };
            return true;
        }
        return false;
    }
    if (button != 1) return false;
    if (!down and file_viewer.handleMouseUp(state)) return true;
    if (!down) {
        if (quick_pane_drag != null) {
            quick_pane_drag = null;
            return true;
        }
        if (pane_drag.pending or pane_drag.active) return finishPaneDrag(state, x, y);
        if (resize_drag != null) {
            resize_drag = null;
            return true;
        }
        return false;
    }
    if (ctrl_down and beginPaneDrag(state, x, y, shift_down)) return true;
    var i: usize = hit_cache.count;
    while (i > 0) {
        i -= 1;
        const hit = hit_cache.hits[i];
        if (!rectContains(hit.rect, x, y)) continue;
        switch (hit.action) {
            .focus => {
                _ = state.focusCurrentProjectWorkspacePane(hit.pane_id);
                if (split_menu_open_for) |id| {
                    if (id != hit.pane_id) split_menu_open_for = null;
                }
            },
            .maximize => {
                _ = state.toggleCurrentProjectWorkspacePaneMaximized(hit.pane_id);
                split_menu_open_for = null;
            },
            .toggle_side_panel => {
                state.toggleSidePanel();
                split_menu_open_for = null;
            },
            .toggle_split_menu => toggleSplitMenu(state, hit),
            .copy_selection => {
                copyTranscriptSelectionToClipboard(state);
                split_menu_open_for = null;
            },
            .paste_into_prompt => {
                _ = state.pasteClipboardTextIntoPaletteComposer();
                split_menu_open_for = null;
            },
            .new_chat_thread => {
                activateEmptyWorkspaceAction(state, hit.action);
                split_menu_open_for = null;
            },
            .open_chat_history => {
                activateEmptyWorkspaceAction(state, hit.action);
                split_menu_open_for = null;
            },
            .open_terminal => {
                activateEmptyWorkspaceAction(state, hit.action);
                split_menu_open_for = null;
            },
            .add_workspace, .open_suggested_workspace, .open_provider_setup, .open_settings => {
                activateNoWorkspacesAction(state, hit.action, hit.pane_index);
                split_menu_open_for = null;
            },
            .refresh_chat_thread => {
                if (state.project_controller.projects.items.len > 0) {
                    const thread_index = state.currentProject().selected_thread_index;
                    state.syncThreadFromProvider(state.project_controller.selected_index, thread_index);
                }
                split_menu_open_for = null;
            },
            .split_chat_left => {
                _ = state.splitCurrentProjectWorkspacePaneTiledWithChatPlacement(hit.pane_id, .vertical, false);
                split_menu_open_for = null;
            },
            .split_chat_right => {
                _ = state.splitCurrentProjectWorkspacePaneTiledWithChatPlacement(hit.pane_id, .vertical, true);
                split_menu_open_for = null;
            },
            .split_chat_up => {
                _ = state.splitCurrentProjectWorkspacePaneTiledWithChatPlacement(hit.pane_id, .horizontal, false);
                split_menu_open_for = null;
            },
            .split_chat_down => {
                _ = state.splitCurrentProjectWorkspacePaneTiledWithChatPlacement(hit.pane_id, .horizontal, true);
                split_menu_open_for = null;
            },
            .split_terminal_left => {
                _ = state.splitCurrentProjectWorkspacePaneTiledWithTerminalPlacement(hit.pane_id, .vertical, false);
                split_menu_open_for = null;
            },
            .split_terminal_right => {
                _ = state.splitCurrentProjectWorkspacePaneTiledWithTerminalPlacement(hit.pane_id, .vertical, true);
                split_menu_open_for = null;
            },
            .split_terminal_up => {
                _ = state.splitCurrentProjectWorkspacePaneTiledWithTerminalPlacement(hit.pane_id, .horizontal, false);
                split_menu_open_for = null;
            },
            .split_terminal_down => {
                _ = state.splitCurrentProjectWorkspacePaneTiledWithTerminalPlacement(hit.pane_id, .horizontal, true);
                split_menu_open_for = null;
            },
            .close => {
                _ = state.closeCurrentProjectWorkspacePane(hit.pane_id);
                split_menu_open_for = null;
            },
            .attach_browser_to_tab => {
                state.attachBrowserToTab(hit.pane_id);
                split_menu_open_for = null;
            },
            .open_link_verde_viewer => {
                state.openTranscriptFileReferenceWith(contextLink(), .verde_viewer);
                split_menu_open_for = null;
            },
            .open_link_nvim_pane => {
                state.openTranscriptFileReferenceWith(contextLink(), .neovim_pane);
                split_menu_open_for = null;
            },
            .open_link_editor => {
                state.openTranscriptFileReferenceWith(contextLink(), .configured_editor);
                split_menu_open_for = null;
            },
            .open_link_cursor => {
                state.openTranscriptFileReferenceWith(contextLink(), .cursor);
                split_menu_open_for = null;
            },
            .open_link_vscode => {
                state.openTranscriptFileReferenceWith(contextLink(), .vscode);
                split_menu_open_for = null;
            },
            .open_link_zed => {
                state.openTranscriptFileReferenceWith(contextLink(), .zed);
                split_menu_open_for = null;
            },
            .open_link_system => {
                state.openTranscriptFileReferenceWith(contextLink(), .system_handler);
                split_menu_open_for = null;
            },
            .open_link_reveal => {
                state.openTranscriptFileReferenceWith(contextLink(), .reveal);
                split_menu_open_for = null;
            },
            .open_link_verde_browser => {
                state.openWebLinkWithTarget(contextLink(), .verde_browser);
                split_menu_open_for = null;
            },
            .open_link_system_browser => {
                state.openWebLinkWithTarget(contextLink(), .system_browser);
                split_menu_open_for = null;
            },
            .copy_link => {
                state.copyTranscriptLinkToClipboard(contextLink());
                split_menu_open_for = null;
            },
            .resize_split, .resize_scrolling_column => {
                resize_drag = hit;
                updateResizeDrag(state, hit, x, y);
            },
            .scrolling_previous => focusScrollingEdgePane(state, .previous),
            .scrolling_next => focusScrollingEdgePane(state, .next),
            .move_quick_pane, .resize_quick_pane => {
                const quick = state.currentProjectQuickPane() orelse return false;
                quick_pane_drag = .{
                    .kind = if (hit.action == .move_quick_pane) .move else .resize,
                    .start_x = x,
                    .start_y = y,
                    .start = quick.geometry,
                    .workspace = last_workspace_rect,
                };
                _ = state.focusCurrentProjectWorkspacePane(hit.pane_id);
            },
        }
        return true;
    }
    // No hit matched. If the split menu is open, dismiss on outside click;
    // absorb clicks that landed inside the menu panel but missed a cell so it stays open.
    if (split_menu_open_for != null) {
        if (rectContains(split_menu_rect, x, y) or rectContains(split_submenu_rect, x, y)) return true;
        split_menu_open_for = null;
        return true;
    }
    i = pane_rect_count;
    while (i > 0) {
        i -= 1;
        const pane_rect = pane_rects[i];
        if (!rectContains(pane_rect.rect, x, y)) continue;
        _ = state.focusCurrentProjectWorkspacePane(pane_rect.pane_id);
        // File tabs own presses in their body (line selection, header actions).
        if (state.workspacePaneKindById(pane_rect.pane_id) == .file) {
            return file_viewer.handleMouseDown(state, pane_rect.pane_id, x, y, shift_down);
        }
        return false;
    }
    return false;
}

/// Handles pane chrome before browser and terminal content can consume its click.
pub fn handlePaneChromeMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool) bool {
    if (down) terminal_header_focus = null;
    // An open pane menu floats above native browser content, which would
    // otherwise consume the press first; the menu must own it so rows
    // activate and outside presses dismiss it.
    if (down and split_menu_open_for != null and (button == 1 or button == 3)) {
        return handlePaletteMouseButton(state, x, y, button, down, false, false);
    }
    if (button != 1) return false;
    if (!down and scrolling_edge_pressed != null) {
        scrolling_edge_pressed = null;
        return true;
    }
    if (down) scrolling_edge_pressed = null;
    if (!down and quick_pane_drag != null) {
        quick_pane_drag = null;
        return true;
    }
    var i: usize = hit_cache.count;
    while (i > 0) {
        i -= 1;
        const hit = hit_cache.hits[i];
        if (!rectContains(hit.rect, x, y)) continue;
        switch (hit.action) {
            .close => {
                if (down) _ = state.closeCurrentProjectWorkspacePane(hit.pane_id);
            },
            .maximize => {
                if (down) _ = state.toggleCurrentProjectWorkspacePaneMaximized(hit.pane_id);
            },
            .toggle_side_panel => {
                if (down) state.toggleSidePanel();
            },
            .toggle_split_menu => {
                if (down) toggleSplitMenu(state, hit);
            },
            .scrolling_previous, .scrolling_next => {
                if (down) {
                    const direction: ScrollingEdgeDirection = if (hit.action == .scrolling_previous) .previous else .next;
                    scrolling_edge_pressed = direction;
                    focusScrollingEdgePane(state, direction);
                }
            },
            .move_quick_pane, .resize_quick_pane => {
                if (down) {
                    const quick = state.currentProjectQuickPane() orelse return false;
                    quick_pane_drag = .{
                        .kind = if (hit.action == .move_quick_pane) .move else .resize,
                        .start_x = x,
                        .start_y = y,
                        .start = quick.geometry,
                        .workspace = last_workspace_rect,
                    };
                    _ = state.focusCurrentProjectWorkspacePane(hit.pane_id);
                }
            },
            else => continue,
        }
        return true;
    }
    return false;
}

/// Records the Markdown link under a right-click (if any) so the chat context
/// menu can offer alternative open targets for it.
fn captureContextLink(state: *runtime.AppState, x: f32, y: f32) void {
    split_menu_link_len = 0;
    split_menu_link_kind = .other;
    const href = chat_panel.transcriptMarkdownLinkHrefAt(state, x, y) orelse return;
    const trimmed = std.mem.trim(u8, href, &std.ascii.whitespace);
    if (trimmed.len == 0 or trimmed.len > split_menu_link_buf.len) return;
    @memcpy(split_menu_link_buf[0..trimmed.len], trimmed);
    split_menu_link_len = trimmed.len;
    split_menu_link_kind = chat_panel.transcriptLinkKind(trimmed);
    if (split_menu_link_kind != .file) return;

    split_menu_link_nvim_pane = utils.neovimAvailable();
    split_menu_link_editors = .{
        utils.editorTargetAvailable(.configured),
        utils.editorTargetAvailable(.cursor),
        utils.editorTargetAvailable(.vscode),
        utils.editorTargetAvailable(.zed),
    };
    split_menu_link_editor_label_len = 0;
    if (utils.configuredEditorDisplayName()) |name| {
        if (std.fmt.bufPrint(&split_menu_link_editor_label_buf, "Open in {s}", .{name})) |label| {
            split_menu_link_editor_label_len = label.len;
        } else |_| {}
    }
}

fn contextLink() []const u8 {
    return split_menu_link_buf[0..split_menu_link_len];
}

fn contextLinkEditorLabel() []const u8 {
    if (split_menu_link_editor_label_len == 0) return "Open in editor";
    return split_menu_link_editor_label_buf[0..split_menu_link_editor_label_len];
}

const ContextLinkRow = struct {
    action: WorkspacePaneAction,
    label: []const u8,
};

/// "Open in ..." rows for the captured link. File links list every editor
/// that can launch plus the system handler and file manager; web links choose
/// between the Verde and system browsers. Anything else can only be copied.
fn contextLinkRows(rows: *[9]ContextLinkRow) usize {
    if (split_menu_link_len == 0) return 0;
    var count: usize = 0;
    switch (split_menu_link_kind) {
        .file => {
            rows[count] = .{ .action = .open_link_verde_viewer, .label = "Open in Verde" };
            count += 1;
            if (split_menu_link_nvim_pane) {
                rows[count] = .{ .action = .open_link_nvim_pane, .label = "Open in Neovim (Verde terminal)" };
                count += 1;
            }
            if (split_menu_link_editors[0]) {
                rows[count] = .{ .action = .open_link_editor, .label = contextLinkEditorLabel() };
                count += 1;
            }
            if (split_menu_link_editors[1]) {
                rows[count] = .{ .action = .open_link_cursor, .label = "Open in Cursor" };
                count += 1;
            }
            if (split_menu_link_editors[2]) {
                rows[count] = .{ .action = .open_link_vscode, .label = "Open in VS Code" };
                count += 1;
            }
            if (split_menu_link_editors[3]) {
                rows[count] = .{ .action = .open_link_zed, .label = "Open in Zed" };
                count += 1;
            }
            rows[count] = .{ .action = .open_link_system, .label = "Open with system default" };
            count += 1;
            rows[count] = .{ .action = .open_link_reveal, .label = "Reveal in file manager" };
            count += 1;
            rows[count] = .{ .action = .copy_link, .label = "Copy path" };
            count += 1;
        },
        .web => {
            rows[count] = .{ .action = .open_link_verde_browser, .label = "Open in Verde browser" };
            count += 1;
            rows[count] = .{ .action = .open_link_system_browser, .label = "Open in system browser" };
            count += 1;
            rows[count] = .{ .action = .copy_link, .label = "Copy link" };
            count += 1;
        },
        .mention, .other => {
            rows[count] = .{ .action = .copy_link, .label = "Copy link" };
            count += 1;
        },
    }
    return count;
}

fn toggleSplitMenu(state: *runtime.AppState, hit: WorkspacePaneHit) void {
    _ = state.focusCurrentProjectWorkspacePane(hit.pane_id);
    state.blurPaletteComposer();
    menu_focus_action = null;
    menu_keyboard_submenu = false;
    split_menu_show_paste = false;
    split_menu_kind = .split_button;
    split_menu_anchor = hit.rect;
    if (split_menu_open_for) |id| {
        split_menu_open_for = if (id == hit.pane_id) null else hit.pane_id;
    } else {
        split_menu_open_for = hit.pane_id;
    }
}

/// Returns the system cursor for interactive workspace pane chrome.
pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    if (menuOpen()) {
        for (menu_keyboard_rows[0..menu_keyboard_count]) |row| {
            if (rectContains(row.hit.rect, x, y)) return .pointer;
        }
        if (rectContains(split_menu_rect, x, y) or rectContains(split_submenu_rect, x, y)) return .default;
    }
    if (resize_drag) |hit| return resizeSystemCursor(hit.axis);
    if (file_viewer.systemCursorAt(x, y)) |cursor| return cursor;
    var i: usize = hit_cache.count;
    while (i > 0) {
        i -= 1;
        const hit = hit_cache.hits[i];
        if (!rectContains(hit.rect, x, y)) continue;
        return switch (hit.action) {
            .focus => null,
            .resize_split, .resize_scrolling_column => resizeSystemCursor(hit.axis),
            else => .pointer,
        };
    }
    return null;
}

/// Topmost pane drawn under a point this frame (later rects draw on top).
fn paneIdAt(x: f32, y: f32) ?runtime.WorkspacePaneId {
    var i = pane_rect_count;
    while (i > 0) {
        i -= 1;
        if (rectContains(pane_rects[i].rect, x, y)) return pane_rects[i].pane_id;
    }
    return null;
}

fn resizeSystemCursor(axis: runtime.WorkspaceSplitAxis) palette.platform.CursorShape {
    return if (axis == .vertical) .ew_resize else .ns_resize;
}

pub fn handlePaletteMouseMotion(state: *runtime.AppState, x: f32, y: f32, motion_dx: f32, motion_dy: f32, ctrl_down: bool) bool {
    if (motion_dx != 0 or motion_dy != 0) {
        menu_focus_action = null;
        menu_keyboard_submenu = false;
    }
    if (file_viewer.handleMouseMotion(state, x, y)) return true;
    if (quick_pane_drag) |drag| {
        const dx = (x - drag.start_x) / @max(drag.workspace.w, 1.0);
        const dy = (y - drag.start_y) / @max(drag.workspace.h, 1.0);
        var geometry = drag.start;
        switch (drag.kind) {
            .move => {
                geometry.x += dx;
                geometry.y += dy;
            },
            .resize => {
                geometry.w += dx;
                geometry.h += dy;
            },
        }
        state.setCurrentProjectQuickPaneGeometry(geometry);
        return true;
    }
    if (pane_drag.pending or pane_drag.active) {
        if (!ctrl_down) {
            cancelPaneDrag();
            return true;
        }
        updatePaneDrag(x, y);
        return true;
    }
    if (resize_drag) |hit| {
        updateResizeDrag(state, hit, x, y);
        return true;
    }
    // The edge affordance owns hover intent so a partially visible pane below
    // it cannot focus first and make the subsequent click skip two panes.
    if (scrollingEdgeProximityContains(x, y)) return false;
    // Focus follows pointer entry, not motion within a pane that moved under
    // the cursor or was left behind by keyboard navigation. Skip while a split
    // menu is open and the cursor is inside that menu so the open pane stays put.
    if (split_menu_open_for != null and (rectContains(split_menu_rect, x, y) or rectContains(split_submenu_rect, x, y))) return false;
    var i: usize = pane_rect_count;
    while (i > 0) {
        i -= 1;
        const entry = pane_rects[i];
        if (!rectContains(entry.rect, x, y)) continue;
        if (rectContains(entry.rect, x - motion_dx, y - motion_dy)) return false;
        if (state.isCurrentProjectWorkspacePaneFocused(entry.pane_id)) return false;
        _ = state.focusCurrentProjectWorkspacePane(entry.pane_id);
        if (split_menu_open_for) |id| {
            if (id != entry.pane_id) split_menu_open_for = null;
        }
        return false;
    }
    return false;
}

/// Renders the theme-accent drop overlay while Ctrl-dragging a workspace pane.
pub fn renderPaneDragPreview(state: *runtime.AppState) void {
    if (!pane_drag.active) return;
    const maybe_target = paneDragTargetAt(pane_drag.pane_id, pane_drag.x, pane_drag.y, pane_drag.split_placement);
    last_pane_drop_target = maybe_target;
    const target = maybe_target orelse return;
    const previous_z = state.palette_overlay_batch.setZIndex(THREAD_DROP_PREVIEW_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);
    renderPlacementPreview(state, target.preview);
}

pub fn renderThreadDropPreview(state: *runtime.AppState, x: f32, y: f32) void {
    const maybe_target = threadDropTargetAt(x, y);
    last_thread_drop_target = maybe_target;
    const target = maybe_target orelse return;
    const previous_z = state.palette_overlay_batch.setZIndex(THREAD_DROP_PREVIEW_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);
    renderPlacementPreview(state, target.preview);
}

pub fn clearThreadDropTarget() void {
    last_thread_drop_target = null;
}

pub fn dropThreadAt(state: *runtime.AppState, thread_index: usize, x: f32, y: f32) bool {
    const target = threadDropTargetAt(x, y) orelse last_thread_drop_target orelse return false;
    last_thread_drop_target = null;
    return state.splitCurrentProjectWorkspacePaneWithThread(target.pane_id, thread_index, target.axis, target.new_after);
}

fn threadDropTargetAt(x: f32, y: f32) ?ThreadDropTarget {
    var i: usize = pane_rect_count;
    while (i > 0) {
        i -= 1;
        const entry = pane_rects[i];
        if (!rectContains(entry.rect, x, y)) continue;
        return threadDropTargetForPane(entry.pane_id, entry.rect, x, y);
    }
    return null;
}

fn paneDragTargetAt(source_pane_id: runtime.WorkspacePaneId, x: f32, y: f32, split_placement: bool) ?ThreadDropTarget {
    var i: usize = pane_rect_count;
    while (i > 0) {
        i -= 1;
        const entry = pane_rects[i];
        if (entry.pane_id == source_pane_id) continue;
        if (!rectContains(entry.rect, x, y)) continue;
        if (!paneDragRectAllowed(entry.rect, pane_drag.offscreen_allowed)) continue;
        if (split_placement) return threadDropTargetForPane(entry.pane_id, entry.rect, x, y);
        return .{ .pane_id = entry.pane_id, .axis = .vertical, .new_after = true, .preview = entry.rect };
    }
    return null;
}

/// Niri-style moves of panes outside the visible workspace are opt-in:
/// they need the scrolling layout setting, which is off by default.
fn paneDragOffscreenAllowed(state: *const runtime.AppState) bool {
    if (state.project_controller.projects.items.len == 0) return false;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    return layout.effectiveScrollMode(state.app_config.workspace_scroll_mode) != .disabled;
}

/// Whether a pane at `rect` may take part in a Ctrl-drag. Pane rects are
/// recorded unclipped, so a pane peeking past the workspace edge is offscreen.
fn paneDragRectAllowed(rect: palette.Rect, offscreen_allowed: bool) bool {
    if (offscreen_allowed) return true;
    const tolerance: f32 = 1.0;
    const bounds = last_workspace_rect;
    return rect.x >= bounds.x - tolerance and
        rect.y >= bounds.y - tolerance and
        rect.x + rect.w <= bounds.x + bounds.w + tolerance and
        rect.y + rect.h <= bounds.y + bounds.h + tolerance;
}

fn beginPaneDrag(state: *runtime.AppState, x: f32, y: f32, split_placement: bool) bool {
    if (state.currentProjectWorkspaceVisiblePaneCount() <= 1) return false;
    const offscreen_allowed = paneDragOffscreenAllowed(state);
    var i: usize = pane_rect_count;
    while (i > 0) {
        i -= 1;
        const entry = pane_rects[i];
        if (!rectContains(entry.rect, x, y)) continue;
        if (!paneDragRectAllowed(entry.rect, offscreen_allowed)) return false;
        pane_drag = .{
            .pending = true,
            .split_placement = split_placement,
            .pane_id = entry.pane_id,
            .start_x = x,
            .start_y = y,
            .x = x,
            .y = y,
            .offscreen_allowed = offscreen_allowed,
        };
        last_pane_drop_target = null;
        split_menu_open_for = null;
        resize_drag = null;
        _ = state.focusCurrentProjectWorkspacePane(entry.pane_id);
        return true;
    }
    return false;
}

fn updatePaneDrag(x: f32, y: f32) void {
    pane_drag.x = x;
    pane_drag.y = y;
    if (pane_drag.pending) {
        const dx = x - pane_drag.start_x;
        const dy = y - pane_drag.start_y;
        const threshold = theme.scaledUi(PANE_DRAG_THRESHOLD_CSS);
        if (dx * dx + dy * dy >= threshold * threshold) {
            pane_drag.pending = false;
            pane_drag.active = true;
        }
    }
    if (pane_drag.active) last_pane_drop_target = paneDragTargetAt(pane_drag.pane_id, x, y, pane_drag.split_placement);
}

fn finishPaneDrag(state: *runtime.AppState, x: f32, y: f32) bool {
    const drag = pane_drag;
    pane_drag = .{};
    defer last_pane_drop_target = null;
    if (!drag.active) return true;
    const target = paneDragTargetAt(drag.pane_id, x, y, drag.split_placement) orelse last_pane_drop_target orelse return true;
    if (drag.split_placement) {
        _ = state.moveCurrentProjectWorkspacePaneToPlacement(drag.pane_id, target.pane_id, target.axis, target.new_after);
    } else if (state.swapCurrentProjectWorkspacePanes(drag.pane_id, target.pane_id)) {
        _ = state.focusCurrentProjectWorkspacePane(target.pane_id);
    }
    return true;
}

fn cancelPaneDrag() void {
    pane_drag = .{};
    last_pane_drop_target = null;
}

fn renderPlacementPreview(state: *runtime.AppState, rect: palette.Rect) void {
    const accent = theme.current_colors.accent;
    queueRounded(state, rect, paletteColor(theme.withAlpha(accent, 54)), theme.scaledUi(6.0));
    queueBorder(state, rect, paletteColor(theme.withAlpha(accent, 210)), theme.scaledUi(6.0), theme.scaledUi(2.0));
}

fn threadDropTargetForPane(pane_id: runtime.WorkspacePaneId, rect: palette.Rect, x: f32, y: f32) ThreadDropTarget {
    const left_d = @max(x - rect.x, 0.0);
    const right_d = @max(rect.x + rect.w - x, 0.0);
    const top_d = @max(y - rect.y, 0.0);
    const bottom_d = @max(rect.y + rect.h - y, 0.0);
    const min_x = @min(left_d, right_d);
    const min_y = @min(top_d, bottom_d);
    if (min_x <= min_y) {
        const after = right_d < left_d;
        const w = @max(rect.w * 0.5, theme.scaledUi(80.0));
        const preview = if (after)
            palette.Rect{ .x = rect.x + rect.w - w, .y = rect.y, .w = w, .h = rect.h }
        else
            palette.Rect{ .x = rect.x, .y = rect.y, .w = w, .h = rect.h };
        return .{ .pane_id = pane_id, .axis = .vertical, .new_after = after, .preview = preview };
    }
    const after = bottom_d < top_d;
    const h = @max(rect.h * 0.5, theme.scaledUi(80.0));
    const preview = if (after)
        palette.Rect{ .x = rect.x, .y = rect.y + rect.h - h, .w = rect.w, .h = h }
    else
        palette.Rect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = h };
    return .{ .pane_id = pane_id, .axis = .horizontal, .new_after = after, .preview = preview };
}

fn scrollingLayoutActive(state: *const runtime.AppState, layout: *const runtime.WorkspaceLayout) bool {
    return state.workspaceScrollingStripActive(layout);
}

// Zoom never disables the strip; a zoomed pane fills its tab's slot.
const scrollingLayoutEnabled = workspace_layout.WorkspaceLayout.scrollingStripEnabledFor;
const scrollingStripScrolls = workspace_layout.WorkspaceLayout.scrollingStripScrollsFor;

// Configurable-axis workspace strip with focus-aware reveal and clipping.
fn renderScrollingStrip(
    state: *runtime.AppState,
    layout: *runtime.WorkspaceLayout,
    workspace: palette.Rect,
    target_workspace_width: f32,
) void {
    const direction = state.app_config.workspace_scroll_direction;
    const vertical = direction == .vertical;
    if (layout.scroll_axis_vertical != vertical) {
        layout.scroll_axis_vertical = vertical;
        layout.scroll_viewport_extent = null;
        layout.scroll_revealed_pane_id = null;
        layout.scroll_reveal_from_pane_id = null;
        layout.clearScrollSkipSlide();
        layout.scroll_animation_last_ms = 0;
        layout.scroll_snap_deadline_ms = 0;
    }

    const gap = theme.scaledUi(state.app_config.workspace_pane_gap);
    // Below "Start after" every tab still owns a slot, but the strip jumps
    // between tabs instead of scrolling: no wheel, slide, easing, or idle snap.
    const strip_scrolls = state.workspaceScrollingStripScrolls(layout);
    if (!strip_scrolls) {
        layout.scroll_snap_deadline_ms = 0;
        layout.clearScrollSkipSlide();
    }
    // Geometry covers the entire strip; the visible-pane hit cache is not
    // a limit on how many tabs a workspace can contain.
    const allocator = state.palette_frame_text_arena.allocator();
    const capacity = layout.panes.items.len;
    const group_ids = allocator.alloc(runtime.WorkspacePaneId, capacity) catch return;
    const representative_pane_ids = allocator.alloc(runtime.WorkspacePaneId, capacity) catch return;
    const pane_count = collectScrollingGroups(layout, group_ids, representative_pane_ids);
    const viewport = scrollingViewportRect(workspace, gap, pane_count, state.app_config.workspace_panes_per_view);
    const target_viewport_width = scrollingViewportExtent(target_workspace_width, gap, pane_count, state.app_config.workspace_panes_per_view);
    const viewport_has_margins = scrollingViewportUsesMargins(pane_count, state.app_config.workspace_panes_per_view);
    scrolling_single_view = !viewport_has_margins;
    const viewport_extent = if (vertical) viewport.h else viewport.w;
    // Saved column widths only apply while the strip scrolls; in tab mode a
    // width left over from scrolling would shrink the tab and peek at its
    // neighbours.
    const extent_override_css = if (strip_scrolls) layout.scroll_pane_extent_override else null;
    const extent_override_ratio = if (strip_scrolls) layout.scroll_pane_extent_ratio_override else null;
    const default_extent = responsiveScrollingPaneExtent(
        viewport_extent,
        gap,
        state.app_config.workspace_panes_per_view,
        extent_override_css,
        extent_override_ratio,
        theme.uiScaleFactor(),
    );
    const extents = allocator.alloc(f32, pane_count) catch return;
    resolveScrollingGroupExtents(
        layout,
        group_ids[0..pane_count],
        representative_pane_ids[0..pane_count],
        default_extent,
        viewport_extent,
        gap,
        theme.uiScaleFactor(),
        strip_scrolls,
        extents[0..pane_count],
    );
    const target_viewport_extent = if (vertical) viewport.h else target_viewport_width;
    const target_default_extent = responsiveScrollingPaneExtent(
        target_viewport_extent,
        gap,
        state.app_config.workspace_panes_per_view,
        extent_override_css,
        extent_override_ratio,
        theme.uiScaleFactor(),
    );
    const target_extents = allocator.alloc(f32, pane_count) catch return;
    resolveScrollingGroupExtents(
        layout,
        group_ids[0..pane_count],
        representative_pane_ids[0..pane_count],
        target_default_extent,
        target_viewport_extent,
        gap,
        theme.uiScaleFactor(),
        strip_scrolls,
        target_extents[0..pane_count],
    );
    const max_offset = scrollingStripMaxOffset(viewport_extent, extents[0..pane_count], gap);
    const offset: *f32 = if (vertical) &layout.scroll_offset_y else &layout.scroll_offset_x;
    const target: *f32 = if (vertical) &layout.scroll_target_y else &layout.scroll_target_x;
    clampScrollingOffsets(offset, target, max_offset);

    const previous_viewport = layout.scroll_viewport_extent;
    layout.scroll_viewport_extent = viewport_extent;
    const viewport_changed = previous_viewport == null or @abs(previous_viewport.? - viewport_extent) > 0.001;
    // Restore and resize against pane identity, not pixels from the old window.
    // Explicit navigation still owns its usual minimal-reveal behavior.
    if (viewport_changed and resize_drag == null and
        (previous_viewport == null or layout.scroll_revealed_pane_id == layout.focused_pane_id))
    {
        if (layout.focused_pane_id) |focused_id| {
            if (scrollGroupIndexForPane(layout, focused_id)) |index| {
                const aligned = leadingScrollTargetForPane(extents[0..pane_count], gap, index, max_offset);
                if (target.* != aligned) markCurrentWorkspaceDirty(state);
                offset.* = aligned;
                target.* = aligned;
                layout.scroll_animation_last_ms = 0;
                layout.scroll_snap_deadline_ms = 0;
                layout.clearScrollSkipSlide();
            }
        }
    }

    // A live edge drag owns scroll; don't let focus-reveal fight the pointer.
    if (resize_drag != null) {
        layout.scroll_snap_deadline_ms = 0;
        layout.clearScrollSkipSlide();
    } else {
        if (layout.focused_pane_id) |focused_id| {
            if (layout.rootContainsPane(focused_id) and layout.scroll_revealed_pane_id != focused_id) {
                layout.scroll_snap_deadline_ms = 0;
                if (scrollGroupIndexForPane(layout, focused_id)) |focused_index| {
                    const revealed_target = revealedScrollTargetForPane(
                        target.*,
                        viewport_extent,
                        extents[0..pane_count],
                        gap,
                        focused_index,
                        max_offset,
                    );
                    const actually_offscreen = @abs(revealed_target - target.*) > 0.001;
                    const next_target = if (layout.scroll_leading_pane_id == focused_id and actually_offscreen)
                        leadingScrollTargetForPane(extents[0..pane_count], gap, focused_index, max_offset)
                    else
                        revealed_target;
                    const from_pane_id = layout.scroll_revealed_pane_id orelse layout.scroll_reveal_from_pane_id;
                    const from_index = if (from_pane_id) |pane_id| scrollGroupIndexForPane(layout, pane_id) else null;
                    const pending_direction = layout.scroll_skip_pending_direction;
                    layout.scroll_skip_pending_direction = 0;
                    if (!strip_scrolls) {
                        // Tab switch, not a scroll: land on the focused tab
                        // this frame with no slide or easing.
                        layout.clearScrollSkipSlide();
                        if (@abs(next_target - offset.*) > 0.001 or @abs(next_target - target.*) > 0.001) {
                            offset.* = next_target;
                            target.* = next_target;
                            markCurrentWorkspaceDirty(state);
                        }
                    } else if (!state.app_config.reduced_motion.pane_scroll and shouldSkipSlide(from_index, focused_index, pending_direction)) {
                        const inferred: i8 = if (from_index) |from|
                            if (focused_index >= from) 1 else -1
                        else if (next_target >= offset.*)
                            1
                        else
                            -1;
                        const skip_direction: i8 = if (pending_direction != 0) pending_direction else inferred;
                        const from_group_id = if (from_index) |index| group_ids[index] else null;
                        beginSkipSlide(layout, from_group_id, group_ids[focused_index], skip_direction, nowMs());
                        offset.* = next_target;
                        target.* = next_target;
                        layout.scroll_animation_last_ms = nowMs();
                        markCurrentWorkspaceDirty(state);
                    } else {
                        layout.clearScrollSkipSlide();
                        setScrollingTarget(state, target, &layout.scroll_animation_last_ms, next_target);
                    }
                }
                layout.scroll_leading_pane_id = null;
                layout.scroll_reveal_from_pane_id = null;
                layout.scroll_revealed_pane_id = focused_id;
            }
        }
        if (scrollSnapTargetAfterIdle(
            layout.scroll_snap_deadline_ms,
            nowMs(),
            target.*,
            extents[0..pane_count],
            gap,
            max_offset,
        )) |snap_target| {
            layout.scroll_snap_deadline_ms = 0;
            setScrollingTarget(state, target, &layout.scroll_animation_last_ms, snap_target);
        }
    }

    if (strip_scrolls and !state.app_config.reduced_motion.pane_scroll) {
        tickScrollingAnimation(offset, target.*, &layout.scroll_animation_last_ms);
    } else {
        // Tab mode, or reduced motion: land on the target with no easing.
        offset.* = target.*;
        layout.scroll_animation_last_ms = 0;
    }
    // Keep frame pacing active until the idle deadline can settle even a
    // sub-pixel wheel gesture that finished easing early.
    if (layout.scroll_snap_deadline_ms != 0) scrolling_animating = true;
    const skip_progress = skipSlideProgress(layout, nowMs(), state.app_config.reduced_motion.pane_scroll);
    if (skip_progress != null and skip_progress.? < 1.0) scrolling_animating = true;
    if (skip_progress != null and skip_progress.? >= 1.0) layout.clearScrollSkipSlide();
    // The strip owns pane-region motion until it reaches its target. A chat
    // pane rendered below consumes this flag by presenting resident transcript
    // content directly, avoiding a compounded slide-plus-fade.
    state.transcript_controller.motion_suppressed = scrolling_animating;
    scrolling_layout_rendered = true;
    scrolling_max_offset = max_offset;

    const command_start = state.palette_overlay_batch.commands.items.len;
    const text_run_start = state.palette_overlay_batch.text_runs.items.len;
    const root = layout.root orelse return;
    if (skip_progress) |progress| {
        if (progress < 1.0) {
            renderSkipSlideStrip(
                state,
                layout,
                root,
                group_ids[0..pane_count],
                representative_pane_ids[0..pane_count],
                extents[0..pane_count],
                target_extents[0..pane_count],
                viewport,
                direction,
                gap,
                viewport_has_margins,
                target_viewport_width,
                vertical,
                progress,
            );
            clipWorkspaceBatch(state, command_start, text_run_start, viewport);
            clipWorkspaceHitCaches(viewport);
            renderScrollingEdgeNavigation(state, layout, viewport, direction, pane_count);
            return;
        }
    }
    var origin: f32 = 0.0;
    for (group_ids[0..pane_count], 0..) |group_id, pane_index| {
        const pane_extent = extents[pane_index];
        const target_pane_width = if (vertical)
            target_viewport_width
        else
            target_extents[pane_index];
        renderScrollingGroup(
            state,
            layout,
            root,
            group_id,
            representative_pane_ids[pane_index],
            viewport,
            direction,
            origin,
            pane_extent,
            target_pane_width,
            gap,
            offset.*,
            pane_index,
            viewport_has_margins,
            strip_scrolls,
        );
        origin += pane_extent + gap;
    }
    clipWorkspaceBatch(state, command_start, text_run_start, viewport);
    clipWorkspaceHitCaches(viewport);
    if (strip_scrolls) renderScrollingEdgeNavigation(state, layout, viewport, direction, pane_count);
}

const ScrollingEdgeAvailability = struct {
    previous: bool,
    next: bool,
};

const ScrollingEdgeRects = struct {
    button: palette.Rect,
    proximity: palette.Rect,
};

fn scrollingEdgeAvailability(focused_index: ?usize, pane_count: usize) ScrollingEdgeAvailability {
    const index = focused_index orelse return .{ .previous = false, .next = false };
    if (index >= pane_count) return .{ .previous = false, .next = false };
    return .{
        .previous = index > 0,
        .next = index + 1 < pane_count,
    };
}

fn scrollingEdgeRects(
    workspace: palette.Rect,
    direction: app_config.WorkspaceScrollDirection,
    edge: ScrollingEdgeDirection,
    thickness: f32,
    length: f32,
    inset: f32,
    hover_pad: f32,
) ScrollingEdgeRects {
    const previous = edge == .previous;
    const axis_extent = if (direction == .horizontal) workspace.w else workspace.h;
    const safe_inset = @min(inset, @max((axis_extent - thickness) * 0.5, 0.0));
    const button: palette.Rect = switch (direction) {
        .horizontal => .{
            .x = if (previous) workspace.x + safe_inset else workspace.x + workspace.w - thickness - safe_inset,
            .y = workspace.y + (workspace.h - length) * 0.5,
            .w = thickness,
            .h = length,
        },
        .vertical => .{
            .x = workspace.x + (workspace.w - length) * 0.5,
            .y = if (previous) workspace.y + safe_inset else workspace.y + workspace.h - thickness - safe_inset,
            .w = length,
            .h = thickness,
        },
    };
    const expanded: palette.Rect = .{
        .x = button.x - hover_pad,
        .y = button.y - hover_pad,
        .w = button.w + hover_pad * 2.0,
        .h = button.h + hover_pad * 2.0,
    };
    return .{
        .button = button,
        .proximity = intersectRects(expanded, workspace) orelse button,
    };
}

// Hover-only previous/next controls along the scrolling workspace edge.
fn renderScrollingEdgeNavigation(
    state: *runtime.AppState,
    layout: *const runtime.WorkspaceLayout,
    workspace: palette.Rect,
    direction: app_config.WorkspaceScrollDirection,
    pane_count: usize,
) void {
    if (pane_drag.pending or pane_drag.active or resize_drag != null or quick_pane_drag != null or split_menu_open_for != null) return;
    if (state.currentProjectQuickPane()) |quick| if (quick.visible) return;

    const focused_index = if (layout.focused_pane_id) |pane_id| scrollGroupIndexForPane(layout, pane_id) else null;
    const available = scrollingEdgeAvailability(focused_index, pane_count);
    if (!available.previous and !available.next) return;

    const thickness = @min(theme.scaledUi(SCROLLING_EDGE_BUTTON_THICKNESS_CSS), if (direction == .horizontal) workspace.w else workspace.h);
    const length = @min(theme.scaledUi(SCROLLING_EDGE_BUTTON_LENGTH_CSS), if (direction == .horizontal) workspace.h else workspace.w);
    const inset = theme.scaledUi(SCROLLING_EDGE_BUTTON_INSET_CSS);
    const hover_pad = theme.scaledUi(SCROLLING_EDGE_HOVER_PAD_CSS);
    if (available.previous) renderScrollingEdgeControl(state, workspace, direction, .previous, thickness, length, inset, hover_pad);
    if (available.next) renderScrollingEdgeControl(state, workspace, direction, .next, thickness, length, inset, hover_pad);
}

// One previous/next chevron inside the hovered workspace edge.
fn renderScrollingEdgeControl(
    state: *runtime.AppState,
    workspace: palette.Rect,
    direction: app_config.WorkspaceScrollDirection,
    edge: ScrollingEdgeDirection,
    thickness: f32,
    length: f32,
    inset: f32,
    hover_pad: f32,
) void {
    const rects = scrollingEdgeRects(workspace, direction, edge, thickness, length, inset, hover_pad);
    switch (edge) {
        .previous => scrolling_previous_proximity = rects.proximity,
        .next => scrolling_next_proximity = rects.proximity,
    }
    if (!state.transcript_controller.palette_mouse_in_workspace or
        !rectContains(rects.proximity, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y)) return;

    const previous_z = state.palette_overlay_batch.setZIndex(SCROLLING_EDGE_CONTROL_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);
    queueRounded(state, rects.button, paletteColor(theme.withAlpha(theme.COLOR_PANEL_ALT, 232)), theme.scaledUi(9.0));
    queueBorder(state, rects.button, paletteColor(theme.withAlpha(theme.accent(), 190)), theme.scaledUi(9.0), theme.scaledUi(1.5));

    const icon_size = theme.scaledUi(18.0);
    const icon_rect: palette.Rect = .{
        .x = rects.button.x + (rects.button.w - icon_size) * 0.5,
        .y = rects.button.y + (rects.button.h - icon_size) * 0.5,
        .w = icon_size,
        .h = icon_size,
    };
    const glyph = switch (direction) {
        .horizontal => if (edge == .previous) NF_COD_CHEVRON_LEFT else NF_COD_CHEVRON_RIGHT,
        .vertical => if (edge == .previous) NF_COD_CHEVRON_UP else NF_COD_CHEVRON_DOWN,
    };
    queueIcon(state, icon_rect, glyph, paletteColor(theme.COLOR_WHITE), icon_size, workspace);
    appendHit(.{
        .action = if (edge == .previous) .scrolling_previous else .scrolling_next,
        .rect = rects.button,
    });
}

fn scrollingEdgeProximityContains(x: f32, y: f32) bool {
    if (scrolling_previous_proximity) |rect| if (rectContains(rect, x, y)) return true;
    if (scrolling_next_proximity) |rect| if (rectContains(rect, x, y)) return true;
    return false;
}

fn focusScrollingEdgePane(state: *runtime.AppState, edge: ScrollingEdgeDirection) void {
    if (state.project_controller.projects.items.len == 0) return;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    const focused_pane_id = layout.focused_pane_id orelse return;
    const direction: runtime.WorkspacePaneDirection = switch (state.app_config.workspace_scroll_direction) {
        .horizontal => if (edge == .previous) .left else .right,
        .vertical => if (edge == .previous) .up else .down,
    };
    const target = layout.adjacentScrollGroupPaneId(focused_pane_id, direction) orelse return;
    _ = focusPaneNavigationTarget(state, target);
}

// One scrolling workspace item, including any nested tiled panes.
fn renderScrollingGroup(
    state: *runtime.AppState,
    layout: *const runtime.WorkspaceLayout,
    root: *const runtime.WorkspaceNode,
    group_id: runtime.WorkspacePaneId,
    representative_pane_id: runtime.WorkspacePaneId,
    workspace: palette.Rect,
    direction: app_config.WorkspaceScrollDirection,
    origin: f32,
    pane_extent: f32,
    target_pane_width: f32,
    gap: f32,
    offset: f32,
    pane_index: usize,
    viewport_has_margins: bool,
    /// Edge-drag column resizing is part of the scrolling layout; tab mode
    /// (scrolling off, or below "Start after") gets no grips.
    resizable: bool,
) void {
    const screen_origin = origin - offset;
    const rect: palette.Rect = switch (direction) {
        .horizontal => .{ .x = workspace.x + screen_origin, .y = workspace.y, .w = pane_extent, .h = workspace.h },
        .vertical => .{ .x = workspace.x, .y = workspace.y + screen_origin, .w = workspace.w, .h = pane_extent },
    };
    if (intersectRects(rect, workspace) == null) return;
    // The viewport margin already insets the strip; margin-less strips (one
    // tab per view) inset split tabs, while a single-pane tab fills its slot
    // edge-to-edge like zoom.
    const pane_count = layout.scrollGroupPaneCount(group_id);
    const inset_group = !viewport_has_margins and pane_count > 1;
    if (zoomedPaneInScrollGroup(layout, group_id)) |zoomed_pane_id| {
        // Zoom is contained to the tab: the zoomed pane takes the whole slot
        // edge-to-edge and its tile siblings stay hidden, while the rest of
        // the strip keeps rendering around it.
        renderLeafWithTranscriptLayoutWidth(state, zoomed_pane_id, rect, target_pane_width);
    } else {
        renderScrollGroupNode(
            state,
            layout,
            root,
            group_id,
            tiledContentRect(rect, gap, inset_group),
            tiledContentExtent(target_pane_width, gap, inset_group),
        );
    }
    const gutter: palette.Rect = switch (direction) {
        .horizontal => .{ .x = rect.x + rect.w, .y = workspace.y, .w = gap, .h = workspace.h },
        .vertical => .{ .x = workspace.x, .y = rect.y + rect.h, .w = workspace.w, .h = gap },
    };
    if (intersectRects(gutter, workspace) != null) queueRect(state, gutter, paletteColor(theme.background()));
    if (pane_count > 1 or !resizable) return;
    const grip_extent = theme.scaledUi(10.0);
    const axis: runtime.WorkspaceSplitAxis = if (direction == .horizontal) .vertical else .horizontal;
    // Leading grip stays inside this pane so it resizes the pane the pointer
    // is on, not the neighbor that owns the shared gutter.
    const leading_grip: palette.Rect = switch (direction) {
        .horizontal => .{ .x = rect.x, .y = workspace.y, .w = grip_extent, .h = workspace.h },
        .vertical => .{ .x = workspace.x, .y = rect.y, .w = workspace.w, .h = grip_extent },
    };
    const trailing_grip: palette.Rect = switch (direction) {
        .horizontal => .{ .x = rect.x + rect.w - grip_extent * 0.5, .y = workspace.y, .w = grip_extent, .h = workspace.h },
        .vertical => .{ .x = workspace.x, .y = rect.y + rect.h - grip_extent * 0.5, .w = workspace.w, .h = grip_extent },
    };
    appendScrollingResizeHit(representative_pane_id, axis, leading_grip, workspace, pane_index, offset, origin, pane_extent, true);
    appendScrollingResizeHit(representative_pane_id, axis, trailing_grip, workspace, pane_index, offset, origin, pane_extent, false);
}

/// The workspace's zoomed pane when it belongs to `group_id` (this tab).
fn zoomedPaneInScrollGroup(layout: *const runtime.WorkspaceLayout, group_id: runtime.WorkspacePaneId) ?runtime.WorkspacePaneId {
    const zoomed = layout.maximized_pane_id orelse return null;
    if (layout.scrollGroupIdForPane(zoomed) != group_id) return null;
    return zoomed;
}

fn nodeContainsScrollGroup(
    layout: *const runtime.WorkspaceLayout,
    node: *const runtime.WorkspaceNode,
    group_id: runtime.WorkspacePaneId,
) bool {
    return switch (node.*) {
        .leaf => |pane_id| layout.scrollGroupIdForPane(pane_id) == group_id,
        .split => |split| nodeContainsScrollGroup(layout, split.first, group_id) or
            nodeContainsScrollGroup(layout, split.second, group_id),
    };
}

// Nested tiled region inside one scrolling workspace item.
fn renderScrollGroupNode(
    state: *runtime.AppState,
    layout: *const runtime.WorkspaceLayout,
    node: *const runtime.WorkspaceNode,
    group_id: runtime.WorkspacePaneId,
    rect: palette.Rect,
    target_width: f32,
) void {
    switch (node.*) {
        .leaf => |pane_id| {
            if (layout.scrollGroupIdForPane(pane_id) == group_id) {
                renderLeafWithTranscriptLayoutWidth(state, pane_id, rect, target_width);
            }
        },
        .split => |split| {
            const first_visible = nodeContainsScrollGroup(layout, split.first, group_id);
            const second_visible = nodeContainsScrollGroup(layout, split.second, group_id);
            if (!first_visible and !second_visible) return;
            if (!second_visible) return renderScrollGroupNode(state, layout, split.first, group_id, rect, target_width);
            if (!first_visible) return renderScrollGroupNode(state, layout, split.second, group_id, rect, target_width);
            renderScrollGroupSplit(state, layout, split, group_id, rect, target_width);
        },
    }
}

// Split geometry within one scrolling tile group.
fn renderScrollGroupSplit(
    state: *runtime.AppState,
    layout: *const runtime.WorkspaceLayout,
    split: anytype,
    group_id: runtime.WorkspacePaneId,
    rect: palette.Rect,
    target_width: f32,
) void {
    const gap = theme.scaledUi(state.app_config.workspace_pane_gap);
    if (split.axis == .vertical) {
        const widths = verticalSplitWidths(rect.w, split.ratio, gap);
        const target_widths = verticalSplitWidths(target_width, split.ratio, gap);
        const first_rect: palette.Rect = .{ .x = rect.x, .y = rect.y, .w = widths.first, .h = rect.h };
        const gutter_rect: palette.Rect = .{ .x = rect.x + widths.first, .y = rect.y, .w = gap, .h = rect.h };
        const second_rect: palette.Rect = .{ .x = gutter_rect.x + gap, .y = rect.y, .w = widths.second, .h = rect.h };
        renderScrollGroupNode(state, layout, split.first, group_id, first_rect, target_widths.first);
        renderScrollGroupGutter(state, layout, split.first, split.second, group_id, .vertical, gutter_rect, rect);
        renderScrollGroupNode(state, layout, split.second, group_id, second_rect, target_widths.second);
        return;
    }

    const first_h = @max(theme.scaledUi(160.0), rect.h * split.ratio - gap * 0.5);
    const second_h = @max(theme.scaledUi(120.0), rect.h - first_h - gap);
    const clamped_first_h = @max(theme.scaledUi(120.0), rect.h - second_h - gap);
    const first_rect: palette.Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = clamped_first_h };
    const gutter_rect: palette.Rect = .{ .x = rect.x, .y = rect.y + clamped_first_h, .w = rect.w, .h = gap };
    const second_rect: palette.Rect = .{ .x = rect.x, .y = gutter_rect.y + gap, .w = rect.w, .h = @max(rect.h - clamped_first_h - gap, theme.scaledUi(120.0)) };
    renderScrollGroupNode(state, layout, split.first, group_id, first_rect, target_width);
    renderScrollGroupGutter(state, layout, split.first, split.second, group_id, .horizontal, gutter_rect, rect);
    renderScrollGroupNode(state, layout, split.second, group_id, second_rect, target_width);
}

fn firstPaneIdInScrollGroup(
    layout: *const runtime.WorkspaceLayout,
    node: *const runtime.WorkspaceNode,
    group_id: runtime.WorkspacePaneId,
) ?runtime.WorkspacePaneId {
    return switch (node.*) {
        .leaf => |pane_id| if (layout.scrollGroupIdForPane(pane_id) == group_id) pane_id else null,
        .split => |split| firstPaneIdInScrollGroup(layout, split.first, group_id) orelse
            firstPaneIdInScrollGroup(layout, split.second, group_id),
    };
}

// Resize gutter between two branches of a scrolling tile group.
fn renderScrollGroupGutter(
    state: *runtime.AppState,
    layout: *const runtime.WorkspaceLayout,
    first: *const runtime.WorkspaceNode,
    second: *const runtime.WorkspaceNode,
    group_id: runtime.WorkspacePaneId,
    axis: runtime.WorkspaceSplitAxis,
    rect: palette.Rect,
    split_rect: palette.Rect,
) void {
    queueRect(state, rect, paletteColor(theme.background()));
    const hit_rect: palette.Rect = if (axis == .vertical)
        .{ .x = rect.x - theme.scaledUi(4.0), .y = rect.y, .w = rect.w + theme.scaledUi(8.0), .h = rect.h }
    else
        .{ .x = rect.x, .y = rect.y - theme.scaledUi(4.0), .w = rect.w, .h = rect.h + theme.scaledUi(8.0) };
    appendHit(.{
        .pane_id = firstPaneIdInScrollGroup(layout, first, group_id) orelse return,
        .sibling_pane_id = firstPaneIdInScrollGroup(layout, second, group_id) orelse return,
        .action = .resize_split,
        .axis = axis,
        .rect = hit_rect,
        .split_rect = split_rect,
    });
}

fn appendScrollingResizeHit(
    pane_id: runtime.WorkspacePaneId,
    axis: runtime.WorkspaceSplitAxis,
    grip: palette.Rect,
    workspace: palette.Rect,
    pane_index: usize,
    offset: f32,
    origin: f32,
    pane_extent: f32,
    leading_edge: bool,
) void {
    if (intersectRects(grip, workspace) == null) return;
    appendHit(.{
        .pane_id = pane_id,
        .action = .resize_scrolling_column,
        .axis = axis,
        .rect = grip,
        .split_rect = workspace,
        .pane_index = pane_index,
        .scroll_offset = offset,
        .drag_origin = origin,
        .drag_extent = pane_extent,
        .leading_edge = leading_edge,
    });
}

fn scrollGroupIndexForPane(layout: *const runtime.WorkspaceLayout, pane_id: runtime.WorkspacePaneId) ?usize {
    const group_id = runtime.workspace_tabs.tabIdForPane(layout, pane_id) orelse return null;
    var iterator = runtime.workspace_tabs.Iterator{ .layout = layout };
    var index: usize = 0;
    while (iterator.next()) |tab| : (index += 1) {
        if (tab.id == group_id) return index;
    }
    return null;
}

fn scrollingPaneExtent(viewport_extent: f32, gap: f32, panes_per_view: u8) f32 {
    const count: f32 = @floatFromInt(@max(panes_per_view, 1));
    return @max((viewport_extent - gap * (count - 1.0)) / count, 1.0);
}

/// Largest strip extent a pane may take, in physical pixels. The CSS cap
/// bounds drags and grow steps, but it must never sit below the viewport:
/// a persisted full-width pane (ratio 1.0) re-opened on a wider display or
/// larger font scale would otherwise be clamped narrower than the view,
/// and the trailing-aligned reveal would expose the neighbouring pane.
fn scrollingPaneExtentMaximum(viewport_extent: f32, ui_scale: f32) f32 {
    return @max(workspace_layout.MAX_SCROLL_PANE_EXTENT_CSS * @max(ui_scale, 0.001), viewport_extent);
}

fn scrollingViewportUsesMargins(group_count: usize, panes_per_view: u8) bool {
    return group_count > 1 and panes_per_view > 1;
}

fn scrollingViewportExtent(extent: f32, gap: f32, group_count: usize, panes_per_view: u8) f32 {
    if (!scrollingViewportUsesMargins(group_count, panes_per_view)) return extent;
    return tiledContentExtent(extent, gap, true);
}

fn scrollingViewportRect(rect: palette.Rect, gap: f32, group_count: usize, panes_per_view: u8) palette.Rect {
    if (!scrollingViewportUsesMargins(group_count, panes_per_view)) return rect;
    return tiledContentRect(rect, gap, true);
}

fn responsiveScrollingPaneExtent(
    viewport_extent: f32,
    gap: f32,
    panes_per_view: u8,
    override_css: ?f32,
    override_ratio: ?f32,
    ui_scale: f32,
) f32 {
    const default_extent = scrollingPaneExtent(viewport_extent, gap, panes_per_view);
    const custom_css = override_css orelse return default_extent;
    const scale = @max(ui_scale, 0.001);
    const minimum = workspace_layout.MIN_SCROLL_PANE_EXTENT_CSS * scale;
    const maximum = scrollingPaneExtentMaximum(viewport_extent, scale);
    if (override_ratio) |ratio| {
        return theme.clampf((viewport_extent + gap) * ratio - gap, minimum, maximum);
    }

    // Widths saved before viewport-relative persistence must not strand a
    // laptop at a lower density than its configured panes-per-view value.
    const legacy_extent = theme.clampf(custom_css * scale, minimum, maximum);
    return @min(legacy_extent, default_extent);
}

fn collectScrollingGroups(
    layout: *const runtime.WorkspaceLayout,
    group_ids: []runtime.WorkspacePaneId,
    representative_pane_ids: []runtime.WorkspacePaneId,
) usize {
    // Scrolling items are exactly the workspace tabs, so the strip and the
    // tab bar can never disagree about item count or order.
    var iterator = runtime.workspace_tabs.Iterator{ .layout = layout };
    var count: usize = 0;
    while (iterator.next()) |tab| {
        group_ids[count] = tab.id;
        representative_pane_ids[count] = tab.representative_pane_id;
        count += 1;
    }
    return count;
}

fn resolveScrollingGroupExtents(
    layout: *const runtime.WorkspaceLayout,
    group_ids: []const runtime.WorkspacePaneId,
    representative_pane_ids: []const runtime.WorkspacePaneId,
    default_extent: f32,
    viewport_extent: f32,
    gap: f32,
    ui_scale: f32,
    use_saved_widths: bool,
    extents: []f32,
) void {
    for (group_ids, representative_pane_ids, extents) |group_id, representative_pane_id, *extent| {
        var resolved_pane = layout.paneById(representative_pane_id) orelse continue;
        if (!use_saved_widths) {
            extent.* = if (layout.scrollGroupPaneCount(group_id) > 1) @max(viewport_extent, 1.0) else default_extent;
            continue;
        }
        for (layout.panes.items) |*pane| {
            if (layout.scrollGroupIdForPane(pane.id) != group_id) continue;
            if (pane.scroll_extent_css != null or pane.scroll_extent_ratio != null) {
                resolved_pane = pane;
                break;
            }
        }
        extent.* = scrollingGroupResolvedExtent(
            layout,
            group_id,
            resolved_pane,
            default_extent,
            viewport_extent,
            gap,
            ui_scale,
        );
    }
}

fn scrollingGroupResolvedExtent(
    layout: *const runtime.WorkspaceLayout,
    group_id: runtime.WorkspacePaneId,
    pane: *const workspace_layout.WorkspacePane,
    default_extent: f32,
    viewport_extent: f32,
    gap: f32,
    ui_scale: f32,
) f32 {
    // A live tile group owns the full scrolling viewport so its internal split
    // tree has the same usable area as an ordinary tiled workspace. As soon as
    // only one leaf remains, its normal scrolling extent applies again.
    if (layout.scrollGroupPaneCount(group_id) > 1) return @max(viewport_extent, 1.0);
    return scrollingPaneResolvedExtent(pane, default_extent, viewport_extent, gap, ui_scale);
}

fn scrollingPaneResolvedExtent(
    pane: *const workspace_layout.WorkspacePane,
    default_extent: f32,
    viewport_extent: f32,
    gap: f32,
    ui_scale: f32,
) f32 {
    const scale = @max(ui_scale, 0.001);
    const minimum = workspace_layout.MIN_SCROLL_PANE_EXTENT_CSS * scale;
    const maximum = scrollingPaneExtentMaximum(viewport_extent, scale);
    if (pane.scroll_extent_ratio) |ratio| {
        return theme.clampf((viewport_extent + gap) * ratio - gap, minimum, maximum);
    }
    if (pane.scroll_extent_css) |css| {
        return theme.clampf(css * scale, minimum, maximum);
    }
    return default_extent;
}

fn scrollingStripMaxOffset(viewport_extent: f32, extents: []const f32, gap: f32) f32 {
    if (extents.len == 0) return 0.0;
    var total_extent: f32 = 0.0;
    for (extents, 0..) |pane_extent, index| {
        if (index > 0) total_extent += gap;
        total_extent += pane_extent;
    }
    const ordinary_max = @max(0.0, total_extent - viewport_extent);
    var final_pane_origin: f32 = 0.0;
    var index: usize = 0;
    while (index + 1 < extents.len) : (index += 1) {
        final_pane_origin += extents[index] + gap;
    }
    return @max(ordinary_max, final_pane_origin);
}

fn scrollingPaneOrigin(extents: []const f32, gap: f32, pane_index: usize) f32 {
    var origin: f32 = 0.0;
    var index: usize = 0;
    while (index < pane_index and index < extents.len) : (index += 1) {
        origin += extents[index] + gap;
    }
    return origin;
}

fn revealedScrollTargetForPane(
    current: f32,
    viewport_extent: f32,
    extents: []const f32,
    gap: f32,
    pane_index: usize,
    max_offset: f32,
) f32 {
    if (pane_index >= extents.len) return std.math.clamp(current, 0.0, max_offset);
    return revealedColumnScrollTarget(
        current,
        viewport_extent,
        scrollingPaneOrigin(extents, gap, pane_index),
        extents[pane_index],
        max_offset,
    );
}

fn revealedColumnScrollTarget(current: f32, viewport_extent: f32, column_left: f32, column_extent: f32, max_offset: f32) f32 {
    const column_right = column_left + column_extent;
    var target = current;
    if (column_left < current) {
        target = column_left;
    } else if (column_right > current + viewport_extent) {
        target = column_right - viewport_extent;
    }
    return std.math.clamp(target, 0.0, max_offset);
}

fn leadingScrollTargetForPane(extents: []const f32, gap: f32, pane_index: usize, max_offset: f32) f32 {
    return std.math.clamp(scrollingPaneOrigin(extents, gap, pane_index), 0.0, max_offset);
}

fn scrollSnapTargetAfterIdle(
    deadline_ms: i64,
    timestamp_ms: i64,
    current_target: f32,
    extents: []const f32,
    gap: f32,
    max_offset: f32,
) ?f32 {
    if (deadline_ms == 0 or timestamp_ms < deadline_ms) return null;
    return nearestPaneScrollTarget(current_target, extents, gap, max_offset);
}

fn nearestPaneScrollTarget(current_target: f32, extents: []const f32, gap: f32, max_offset: f32) f32 {
    if (extents.len == 0) return std.math.clamp(current_target, 0.0, max_offset);

    var origin: f32 = 0.0;
    var closest = std.math.clamp(origin, 0.0, max_offset);
    var closest_distance = @abs(current_target - closest);
    for (extents, 0..) |_, index| {
        if (index > 0) origin += extents[index - 1] + gap;
        const candidate = std.math.clamp(origin, 0.0, max_offset);
        const distance = @abs(current_target - candidate);
        if (distance < closest_distance) {
            closest = candidate;
            closest_distance = distance;
        }
    }
    return closest;
}

fn scrollingPaneExtentFromTrailingDrag(position: f32, scroll_offset: f32, origin: f32, ui_scale: f32) f32 {
    return (position + scroll_offset - origin) / @max(ui_scale, 0.001);
}

fn scrollingPaneExtentFromLeadingDrag(position: f32, scroll_offset: f32, origin: f32, start_extent: f32, ui_scale: f32) f32 {
    return (origin + start_extent - position - scroll_offset) / @max(ui_scale, 0.001);
}

fn scrollingScrollAfterLeadingResize(start_scroll: f32, start_extent: f32, new_extent: f32) f32 {
    return start_scroll + (new_extent - start_extent);
}

fn scrollingPaneExtentRatio(pane_extent: f32, viewport_extent: f32, gap: f32) f32 {
    return (pane_extent + gap) / @max(viewport_extent + gap, 1.0);
}

fn shouldSkipSlide(from_index: ?usize, to_index: usize, pending_direction: i8) bool {
    if (from_index) |from| {
        if (from == to_index) return false;
        const distance = if (from > to_index) from - to_index else to_index - from;
        return distance > 1;
    }
    return pending_direction != 0;
}

fn beginSkipSlide(
    layout: *runtime.WorkspaceLayout,
    from_group_id: ?runtime.WorkspacePaneId,
    to_group_id: runtime.WorkspacePaneId,
    direction: i8,
    now_ms: i64,
) void {
    layout.scroll_skip_from_group_id = from_group_id;
    layout.scroll_skip_to_group_id = to_group_id;
    layout.scroll_skip_direction = if (direction < 0) -1 else 1;
    layout.scroll_skip_started_ms = now_ms;
}

fn skipSlideProgress(layout: *const runtime.WorkspaceLayout, now_ms: i64, reduced_motion: bool) ?f32 {
    if (layout.scroll_skip_to_group_id == null or layout.scroll_skip_direction == 0) return null;
    if (reduced_motion or layout.scroll_skip_started_ms == 0) return 1.0;
    const elapsed = @max(now_ms - layout.scroll_skip_started_ms, 0);
    return @min(1.0, @as(f32, @floatFromInt(elapsed)) / @as(f32, @floatFromInt(SCROLLING_ANIMATION_DURATION_MS)));
}

fn skipSlideScreenOrigins(direction: i8, progress: f32, step: f32) struct { from: f32, to: f32 } {
    const dir: f32 = if (direction < 0) -1.0 else 1.0;
    const eased = theme.easeOutCubic(progress);
    return .{
        .from = -dir * eased * step,
        .to = dir * (1.0 - eased) * step,
    };
}

fn indexOfScrollGroup(group_ids: []const runtime.WorkspacePaneId, group_id: runtime.WorkspacePaneId) ?usize {
    for (group_ids, 0..) |id, index| {
        if (id == group_id) return index;
    }
    return null;
}

// Skip-jump strip: only the pane we left and the destination, one slot apart.
fn renderSkipSlideStrip(
    state: *runtime.AppState,
    layout: *const runtime.WorkspaceLayout,
    root: *const runtime.WorkspaceNode,
    group_ids: []const runtime.WorkspacePaneId,
    representative_pane_ids: []const runtime.WorkspacePaneId,
    extents: []const f32,
    target_extents: []const f32,
    viewport: palette.Rect,
    direction: app_config.WorkspaceScrollDirection,
    gap: f32,
    viewport_has_margins: bool,
    target_viewport_width: f32,
    vertical: bool,
    progress: f32,
) void {
    const to_group_id = layout.scroll_skip_to_group_id orelse return;
    const to_index = indexOfScrollGroup(group_ids, to_group_id) orelse return;
    const from_index = if (layout.scroll_skip_from_group_id) |from_id| indexOfScrollGroup(group_ids, from_id) else null;
    const from_extent = if (from_index) |index| extents[index] else extents[to_index];
    const step = @max(from_extent, extents[to_index]) + gap;
    const origins = skipSlideScreenOrigins(layout.scroll_skip_direction, progress, step);
    queueRect(state, viewport, paletteColor(theme.background()));
    if (from_index) |index| {
        const target_pane_width = if (vertical) target_viewport_width else target_extents[index];
        renderScrollingGroup(
            state,
            layout,
            root,
            group_ids[index],
            representative_pane_ids[index],
            viewport,
            direction,
            origins.from,
            extents[index],
            target_pane_width,
            gap,
            0.0,
            index,
            viewport_has_margins,
            true,
        );
    }
    const to_target_width = if (vertical) target_viewport_width else target_extents[to_index];
    renderScrollingGroup(
        state,
        layout,
        root,
        group_ids[to_index],
        representative_pane_ids[to_index],
        viewport,
        direction,
        origins.to,
        extents[to_index],
        to_target_width,
        gap,
        0.0,
        to_index,
        viewport_has_margins,
        true,
    );
}

fn setScrollingTarget(state: *runtime.AppState, current_target: *f32, animation_last_ms: *i64, target: f32) void {
    if (@abs(target - current_target.*) <= 0.001) return;
    current_target.* = target;
    animation_last_ms.* = nowMs();
    markCurrentWorkspaceDirty(state);
}

fn clampScrollingOffsets(offset: *f32, target: *f32, max_offset: f32) void {
    target.* = std.math.clamp(target.*, 0.0, max_offset);
    offset.* = std.math.clamp(offset.*, 0.0, max_offset);
}

fn tickScrollingAnimation(offset: *f32, target: f32, animation_last_ms: *i64) void {
    const timestamp = nowMs();
    if (animation_last_ms.* == 0) animation_last_ms.* = timestamp;
    const elapsed_ms = std.math.clamp(timestamp - animation_last_ms.*, 0, SCROLLING_ANIMATION_MAX_STEP_MS);
    animation_last_ms.* = timestamp;
    offset.* = advanceScrollOffset(offset.*, target, elapsed_ms);
    if (@abs(target - offset.*) <= SCROLLING_ANIMATION_EPSILON) {
        offset.* = target;
    } else {
        scrolling_animating = true;
    }
}

fn advanceScrollOffset(current: f32, target: f32, elapsed_ms: i64) f32 {
    if (elapsed_ms <= 0 or @abs(target - current) <= SCROLLING_ANIMATION_EPSILON) return current;
    const progress = @min(1.0, @as(f32, @floatFromInt(elapsed_ms)) / @as(f32, @floatFromInt(SCROLLING_ANIMATION_DURATION_MS)));
    return current + (target - current) * theme.easeOutCubic(progress);
}

fn clipWorkspaceBatch(state: *runtime.AppState, command_start: usize, text_run_start: usize, workspace: palette.Rect) void {
    for (state.palette_overlay_batch.commands.items[command_start..]) |*command| {
        command.clip = intersectOptionalClip(command.clip, workspace);
    }
    for (state.palette_overlay_batch.text_runs.items[text_run_start..]) |*run| {
        run.clip = intersectOptionalClip(run.clip, workspace);
    }
}

fn clipWorkspaceHitCaches(workspace: palette.Rect) void {
    chat_panel.clipTranscriptHitCache(workspace);

    var write_index: usize = 0;
    for (hit_cache.hits[0..hit_cache.count]) |hit| {
        var clipped = hit;
        clipped.rect = intersectRects(hit.rect, workspace) orelse continue;
        hit_cache.hits[write_index] = clipped;
        write_index += 1;
    }
    hit_cache.count = write_index;

    write_index = 0;
    for (pane_rects[0..pane_rect_count]) |entry| {
        const clipped_rect = intersectRects(entry.rect, workspace) orelse continue;
        pane_rects[write_index] = .{ .pane_id = entry.pane_id, .rect = clipped_rect };
        write_index += 1;
    }
    pane_rect_count = write_index;
}

fn intersectOptionalClip(existing: ?palette.Rect, bounds: palette.Rect) palette.Rect {
    return intersectRects(existing orelse bounds, bounds) orelse .{ .x = bounds.x, .y = bounds.y, .w = 0.0, .h = 0.0 };
}

fn intersectRects(a: palette.Rect, b: palette.Rect) ?palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

const VerticalSplitWidths = struct {
    first: f32,
    second: f32,
};

fn verticalSplitWidths(total_width: f32, ratio: f32, gap: f32) VerticalSplitWidths {
    const first_width = @max(theme.scaledUi(180.0), total_width * ratio - gap * 0.5);
    const second_width = @max(theme.scaledUi(180.0), total_width - first_width - gap);
    const clamped_first_width = @max(theme.scaledUi(120.0), total_width - second_width - gap);
    return .{
        .first = clamped_first_width,
        .second = @max(total_width - clamped_first_width - gap, theme.scaledUi(120.0)),
    };
}

fn tiledContentExtent(extent: f32, gap: f32, inset: bool) f32 {
    if (!inset) return extent;
    const margin = @min(gap, @max((extent - 1.0) * 0.5, 0.0));
    return @max(1.0, extent - margin * 2.0);
}

fn tiledContentRect(rect: palette.Rect, gap: f32, inset: bool) palette.Rect {
    if (!inset) return rect;
    const horizontal_inset = @min(gap, @max((rect.w - 1.0) * 0.5, 0.0));
    const vertical_inset = @min(gap, @max((rect.h - 1.0) * 0.5, 0.0));
    return .{
        .x = rect.x + horizontal_inset,
        .y = rect.y + vertical_inset,
        .w = @max(1.0, rect.w - horizontal_inset * 2.0),
        .h = @max(1.0, rect.h - vertical_inset * 2.0),
    };
}

// Tiled workspace region; pane shells animate while transcript widths stay final.
fn renderNode(state: *runtime.AppState, node: *const runtime.WorkspaceNode, rect: palette.Rect, target_width: f32) void {
    switch (node.*) {
        .leaf => |pane_id| renderLeafWithTranscriptLayoutWidth(state, pane_id, easedLeafRect(state, pane_id, rect), target_width),
        .split => |split| {
            const gap = theme.scaledUi(state.app_config.workspace_pane_gap);
            if (split.axis == .vertical) {
                const widths = verticalSplitWidths(rect.w, split.ratio, gap);
                const target_widths = verticalSplitWidths(target_width, split.ratio, gap);
                const first_rect = palette.Rect{ .x = rect.x, .y = rect.y, .w = widths.first, .h = rect.h };
                const gutter_rect = palette.Rect{ .x = rect.x + widths.first, .y = rect.y, .w = gap, .h = rect.h };
                const second_rect = palette.Rect{ .x = rect.x + widths.first + gap, .y = rect.y, .w = widths.second, .h = rect.h };
                // Gutter first so panes still easing toward this layout paint
                // over it instead of a background bar cutting across them.
                renderSplitGutter(state, split.first, split.second, .vertical, gutter_rect, rect);
                renderNode(state, split.first, first_rect, target_widths.first);
                renderNode(state, split.second, second_rect, target_widths.second);
            } else {
                const first_h = @max(theme.scaledUi(160.0), rect.h * split.ratio - gap * 0.5);
                const second_h = @max(theme.scaledUi(120.0), rect.h - first_h - gap);
                const clamped_first_h = @max(theme.scaledUi(120.0), rect.h - second_h - gap);
                const first_rect = palette.Rect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = clamped_first_h };
                const gutter_rect = palette.Rect{ .x = rect.x, .y = rect.y + clamped_first_h, .w = rect.w, .h = gap };
                const second_rect = palette.Rect{ .x = rect.x, .y = rect.y + clamped_first_h + gap, .w = rect.w, .h = @max(rect.h - clamped_first_h - gap, theme.scaledUi(120.0)) };
                renderSplitGutter(state, split.first, split.second, .horizontal, gutter_rect, rect);
                renderNode(state, split.first, first_rect, target_width);
                renderNode(state, split.second, second_rect, target_width);
            }
        },
    }
}

fn renderSplitGutter(state: *runtime.AppState, first: *const runtime.WorkspaceNode, second: *const runtime.WorkspaceNode, axis: runtime.WorkspaceSplitAxis, rect: palette.Rect, split_rect: palette.Rect) void {
    queueRect(state, rect, paletteColor(theme.background()));
    const hit_rect = if (axis == .vertical)
        palette.Rect{ .x = rect.x - theme.scaledUi(4.0), .y = rect.y, .w = rect.w + theme.scaledUi(8.0), .h = rect.h }
    else
        palette.Rect{ .x = rect.x, .y = rect.y - theme.scaledUi(4.0), .w = rect.w, .h = rect.h + theme.scaledUi(8.0) };
    appendHit(.{
        .pane_id = firstPaneId(first) orelse return,
        .sibling_pane_id = firstPaneId(second) orelse return,
        .action = .resize_split,
        .axis = axis,
        .rect = hit_rect,
        .split_rect = split_rect,
    });
}

fn firstPaneId(node: *const runtime.WorkspaceNode) ?runtime.WorkspacePaneId {
    return switch (node.*) {
        .leaf => |pane_id| pane_id,
        .split => |split| firstPaneId(split.first) orelse firstPaneId(split.second),
    };
}

fn updateResizeDrag(state: *runtime.AppState, hit: WorkspacePaneHit, x: f32, y: f32) void {
    if (hit.action == .resize_scrolling_column) {
        if (state.project_controller.selected_index >= state.project_controller.projects.items.len) return;
        const position = if (hit.axis == .vertical) x - hit.split_rect.x else y - hit.split_rect.y;
        const ui_scale = theme.uiScaleFactor();
        const pane_extent_css = if (hit.leading_edge)
            scrollingPaneExtentFromLeadingDrag(position, hit.scroll_offset, hit.drag_origin, hit.drag_extent, ui_scale)
        else
            scrollingPaneExtentFromTrailingDrag(position, hit.scroll_offset, hit.drag_origin, ui_scale);
        const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
        const viewport_extent = if (hit.axis == .vertical) hit.split_rect.w else hit.split_rect.h;
        const extent_ratio = scrollingPaneExtentRatio(
            theme.clampf(
                pane_extent_css * ui_scale,
                workspace_layout.MIN_SCROLL_PANE_EXTENT_CSS * ui_scale,
                scrollingPaneExtentMaximum(viewport_extent, ui_scale),
            ),
            viewport_extent,
            theme.scaledUi(state.app_config.workspace_pane_gap),
        );
        if (!layout.setPaneScrollExtent(hit.pane_id, pane_extent_css, extent_ratio)) return;
        if (hit.leading_edge) {
            const new_extent_px = (layout.paneById(hit.pane_id) orelse return).scroll_extent_css.? * ui_scale;
            const next_scroll = @max(0.0, scrollingScrollAfterLeadingResize(hit.scroll_offset, hit.drag_extent, new_extent_px));
            if (hit.axis == .vertical) {
                layout.scroll_offset_x = next_scroll;
                layout.scroll_target_x = next_scroll;
            } else {
                layout.scroll_offset_y = next_scroll;
                layout.scroll_target_y = next_scroll;
            }
        }
        markCurrentWorkspaceDirty(state);
        return;
    }
    const ratio = if (hit.axis == .vertical)
        (x - hit.split_rect.x) / @max(hit.split_rect.w, 1.0)
    else
        (y - hit.split_rect.y) / @max(hit.split_rect.h, 1.0);
    state.resizeCurrentProjectWorkspaceSplit(hit.pane_id, hit.sibling_pane_id, hit.axis, ratio);
}

fn renderLeafWithTranscriptLayoutWidth(state: *runtime.AppState, pane_id: runtime.WorkspacePaneId, rect: palette.Rect, target_width: f32) void {
    renderLeafWithin(state, pane_id, rect, null, target_width);
}

/// Returns the pane rect recorded during the most recent workspace render.
pub fn recordedPaneRect(pane_id: runtime.WorkspacePaneId) ?palette.Rect {
    for (pane_rects[0..pane_rect_count]) |entry| {
        if (entry.pane_id == pane_id) return entry.rect;
    }
    return null;
}

fn renderLeafWithin(state: *runtime.AppState, pane_id: runtime.WorkspacePaneId, rect: palette.Rect, viewport_clip: ?palette.Rect, target_width: f32) void {
    // Workspace pane contents. Scrolling panes pass the visible workspace so
    // expensive renderers can avoid emitting commands that will be clipped.
    const kind = state.workspacePaneKindById(pane_id) orelse return;
    if (pane_rect_count < pane_rects.len) {
        pane_rects[pane_rect_count] = .{ .pane_id = pane_id, .rect = rect };
        pane_rect_count += 1;
    }
    const maximized = state.isCurrentProjectWorkspacePaneMaximized(pane_id);
    // Zoom is hidden for a lone pane, so its slot collapses too.
    const zoom_slot_css: f32 = if (state.canToggleCurrentProjectWorkspacePaneMaximized(pane_id)) PANE_CHROME_CONTROL_SIZE_CSS + PANE_CHROME_CONTROL_GAP_CSS else 0.0;
    const reserve = if (kind == .chat or kind == .terminal)
        theme.scaledUi(CHAT_PANE_HEADER_RIGHT_RESERVE_CSS - (PANE_CHROME_CONTROL_SIZE_CSS + PANE_CHROME_CONTROL_GAP_CSS) + zoom_slot_css + (if (paneShowsSidePanelToggle(state, kind)) PANE_CHROME_CONTROL_SIZE_CSS + PANE_CHROME_CONTROL_GAP_CSS else 0.0))
    else
        0.0;
    const header_h = switch (kind) {
        .chat => chat_panel.paneHeaderHeight(rect),
        .terminal => terminal_panel.paneHeaderHeight(rect),
        .browser => 0.0,
        .file => file_viewer.headerHeight(),
    };
    switch (kind) {
        .chat => chat_panel.renderWorkspaceAtForPaneWithReserveAndTranscriptLayoutWidth(state, rect, pane_id, reserve, target_width),
        .terminal => {
            const dock_id = state.workspaceTerminalDockIdByPane(pane_id) orelse 0;
            // Mid-tween the grid keeps its current cell size (clipped to the
            // eased rect); the daemon gets one resize once the rect settles.
            terminal_panel.defer_resize_for_motion = viewport_clip == null and moving_pane_id == pane_id;
            defer terminal_panel.defer_resize_for_motion = false;
            const header_rect = palette.Rect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @min(header_h, rect.h) };
            const terminal_rect = palette.Rect{ .x = rect.x, .y = rect.y + header_rect.h, .w = rect.w, .h = @max(rect.h - header_rect.h, 0) };
            if (viewport_clip) |clip| {
                terminal_panel.renderDockAtForDockWithin(state, terminal_rect, dock_id, reserve, clip);
            } else {
                terminal_panel.renderDockAtForDockWithReserve(state, terminal_rect, dock_id, reserve);
            }
            renderTerminalPaneHeader(state, pane_id, dock_id, header_rect);
        },
        .browser => {
            // One live page at a time: a second visible browser waits its turn.
            if (state.claimBrowserPanePresentation(pane_id)) {
                browser_pane_rendered = true;
                browser_panel.renderDockAtWithReserve(state, rect, if (zoom_slot_css > 0.0) theme.scaledUi(BROWSER_TOOLBAR_RIGHT_RESERVE_CSS) else 0.0);
            } else {
                browser_panel.renderPendingPresentation(state, rect);
            }
        },
        .file => file_viewer.renderPane(state, pane_id, rect, viewport_clip),
    }
    // Inline handoff sheet: docks over the source pane (chat or agent TUI)
    // instead of the former window-blocking modal.
    handoff_sheet.renderForPane(state, pane_id, rect);
    // "Rewind to here…" review sheet over the chat it rewinds.
    rewind_sheet.renderForPane(state, pane_id, rect);
    renderInactivePaneFade(state, pane_id, rect);
    if ((kind == .chat or kind == .terminal) and header_h > 0.0) {
        const header_rect = palette.Rect{ .x = rect.x, .y = rect.y, .w = rect.w, .h = header_h };
        if (!state.companionMainViewActive()) renderPaneOverlay(state, pane_id, header_rect);
    }
    renderZoomControl(state, pane_id, kind, rect, header_h, maximized);
    if (kind == .terminal) renderTerminalHeaderFocus(state, pane_id);
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    const lone = !maximized and paneIsLone(layout, pane_id);
    if (paneUsesRestingBorder(layout.rootContainsPane(pane_id), maximized, lone)) {
        queueBorder(state, rect, paletteColor(theme.borderMuted()), 0.0, theme.scaledUi(INACTIVE_BORDER_WIDTH_CSS));
    }
    // Pane status frame. Live agent states intentionally override the ordinary
    // focus/unfocused and zoom colors so they remain legible in tiled and
    // maximized layouts without tinting the pane's content.
    const agent_status = paneAgentVisualStatus(state, pane_id);
    if (agent_status != .idle) {
        const animated = !state.app_config.reduced_motion.status_pulse;
        pane_status_animating = pane_status_animating or animated;
        const pulse = paneStatusPulseForMotion(agent_status, nowMs(), state.app_config.reduced_motion.status_pulse);
        var border_color = switch (agent_status) {
            .done => theme.success(),
            .working => theme.accent(),
            .waiting => theme.COLOR_YELLOW,
            .@"error" => theme.COLOR_DIFF_REMOVE,
            .idle => unreachable,
        };
        const min_alpha: f32 = if (agent_status == .done or agent_status == .@"error") 0.72 else 0.52;
        border_color[3] *= min_alpha + (1.0 - min_alpha) * pulse;
        const border_width = theme.scaledUi(if (maximized)
            STATUS_ZOOM_BORDER_WIDTH_CSS
        else if (lone)
            LONE_PANE_BORDER_WIDTH_CSS
        else
            STATUS_BORDER_WIDTH_CSS);
        queuePaneFrame(state, rect, paletteColor(border_color), border_width, lone);
        return;
    }

    // Quiet panes retain the existing animated focus border, except in
    // single-pane companion main view where no split panes exist to
    // disambiguate and a full-height green left edge reads as a stray stripe.
    if (state.companionMainViewActive() and lone) return;
    const focus_alpha = focusBorderAlpha(pane_id);
    const alpha = @max(focus_alpha, if (maximized) @as(f32, 1.0) else @as(f32, 0.0));
    if (alpha > 0.01) {
        var border_color = if (maximized) zoomBorderAccent() else theme.accent();
        // A full-strength dark accent frame reads heavy on light palettes.
        border_color[3] *= alpha * (if (theme.isLightPalette()) LIGHT_PALETTE_FOCUS_BORDER_ALPHA else 1.0);
        const border_width = theme.scaledUi(if (maximized)
            ZOOM_BORDER_WIDTH_CSS
        else if (lone)
            LONE_PANE_BORDER_WIDTH_CSS
        else
            FOCUS_BORDER_WIDTH_CSS);
        queuePaneFrame(state, rect, paletteColor(border_color), border_width, lone);
    }
}

/// Tiled and zoomed panes draw a full ring. A lone pane fills the workspace
/// edge-to-edge, so a full ring would trace the window's own edges and sit
/// beside the sidebar divider as a doubled line. It draws only the edges that
/// face other app chrome, and its sidebar-facing edge replaces the divider.
fn queuePaneFrame(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, width: f32, lone: bool) void {
    const bounds = frame_workspace_rect;
    const under_strip = workspace_strip.isVisible(state) and @abs(@round(rect.y) - @round(bounds.y)) <= 0.5;
    const panel_split = side_panel.split(state, bounds);
    const companion_reserve = companion.paneReserve(state, panel_split.content);
    const column_edge = panel_split.content.x + @max(panel_split.content.w - companion_reserve, 0.0);
    const against_panel = (panel_split.panel != null or companion_reserve > 0.0) and
        @abs(@round(rect.x + rect.w) - @round(column_edge)) <= 0.5;
    if (!lone and !under_strip and !against_panel) {
        queueBorder(state, rect, color, 0.0, width);
        return;
    }
    const stroke = @max(@round(width), 1.0);
    const left = @round(rect.x);
    const top = @round(rect.y);
    const right = @round(rect.x + rect.w);
    const bottom = @round(rect.y + rect.h);
    const edge_epsilon: f32 = 0.5;
    const at_window_top = top <= edge_epsilon;
    const at_window_bottom = bottom >= @round(bounds.y + bounds.h) - edge_epsilon;
    const at_window_right = right >= @round(bounds.x + bounds.w) - edge_epsilon;
    const at_window_left = left <= edge_epsilon;
    const meets_sidebar = !at_window_left and left <= @round(bounds.x) + edge_epsilon;
    if ((!lone or !at_window_top) and !under_strip) queueRect(state, .{ .x = left, .y = top, .w = right - left, .h = stroke }, color);
    if (!lone or !at_window_bottom) queueRect(state, .{ .x = left, .y = bottom - stroke, .w = right - left, .h = stroke }, color);
    if ((!lone or !at_window_right) and !against_panel) queueRect(state, .{ .x = right - stroke, .y = top, .w = stroke, .h = bottom - top }, color);
    if (lone and meets_sidebar) {
        // Paint over the sidebar's own divider so the seam stays one line.
        queueRect(state, .{ .x = left - stroke, .y = top, .w = stroke, .h = bottom - top }, color);
    } else if (!lone or !at_window_left) {
        queueRect(state, .{ .x = left, .y = top, .w = stroke, .h = bottom - top }, color);
    }
}

/// Terminal controls stay stable; chat headers defer to the visible tab strip.
fn paneShowsSidePanelToggle(state: *runtime.AppState, kind: runtime.WorkspacePaneKind) bool {
    return kind == .terminal or (kind == .chat and (state.companionMainViewActive() or !workspace_strip.isVisible(state)));
}

// Top-right zoom control for chat, terminal, and browser workspace panes.
fn renderZoomControl(
    state: *runtime.AppState,
    pane_id: runtime.WorkspacePaneId,
    kind: runtime.WorkspacePaneKind,
    pane_rect: palette.Rect,
    header_h: f32,
    maximized: bool,
) void {
    // A lone pane in its tab has nothing to zoom over.
    const can_zoom = !state.companionMainViewActive() and state.canToggleCurrentProjectWorkspacePaneMaximized(pane_id);
    if (kind == .terminal and !state.isCurrentProjectWorkspacePaneFocused(pane_id)) return;
    const control_size = theme.scaledUi(PANE_CHROME_CONTROL_SIZE_CSS);
    const margin = theme.scaledUi(PANE_CHROME_RIGHT_MARGIN_CSS);
    // Browser owns the far-right close action; keep zoom immediately to its left.
    const split_reserve = if (state.companionMainViewActive()) @as(f32, 0) else if (kind == .chat or kind == .terminal or kind == .browser or kind == .file)
        theme.scaledUi((PANE_CHROME_CONTROL_SIZE_CSS + PANE_CHROME_CONTROL_GAP_CSS) * (if (kind == .terminal) @as(f32, 2) else 1))
    else
        0.0;
    // The side panel toggle sits between zoom and the pane menu; zoom
    // shifts one slot left to make room whenever that toggle is present.
    const side_toggle = paneShowsSidePanelToggle(state, kind);
    const toggle_reserve = if (side_toggle) theme.scaledUi(PANE_CHROME_CONTROL_SIZE_CSS + PANE_CHROME_CONTROL_GAP_CSS) else 0.0;
    const control_rect: palette.Rect = .{
        .x = pane_rect.x + pane_rect.w - margin - split_reserve - toggle_reserve - control_size,
        .y = switch (kind) {
            .chat => pane_rect.y + @max((header_h - control_size) * 0.5, theme.scaledUi(4.0)),
            .terminal => pane_rect.y + (header_h - control_size) * 0.5,
            .browser => pane_rect.y + (browser_panel.paneToolbarActionRowHeight() - control_size) * 0.5,
            .file => pane_rect.y + (file_viewer.headerHeight() - control_size) * 0.5,
        },
        .w = control_size,
        .h = control_size,
    };
    const hovered = state.transcript_controller.palette_mouse_in_workspace and rectContains(control_rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    if (side_toggle) {
        const toggle_rect: palette.Rect = .{
            .x = pane_rect.x + pane_rect.w - margin - split_reserve - control_size,
            .y = control_rect.y,
            .w = control_size,
            .h = control_size,
        };
        const toggle_hovered = state.transcript_controller.palette_mouse_in_workspace and rectContains(toggle_rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
        const previous_z = state.palette_overlay_batch.setZIndex(PANE_ZOOM_CONTROL_Z);
        defer state.palette_overlay_batch.restoreZIndex(previous_z);
        if (toggle_hovered) queueRounded(state, toggle_rect, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(5.0));
        sidebar_ui.queueSidePanelToggleGlyph(state, toggle_rect, state.isSidePanelOpen(), toggle_hovered, pane_rect);
        appendHit(.{ .pane_id = pane_id, .action = .toggle_side_panel, .rect = toggle_rect });
        tooltip.queueAvoiding(state, toggle_rect, if (state.isSidePanelOpen()) "Hide side panel" else "Show side panel", &.{.{ .x = pane_rect.x, .y = pane_rect.y, .w = pane_rect.w, .h = if (kind == .browser) browser_panel.paneToolbarActionRowHeight() else header_h }});
    }
    if (!can_zoom) return;

    const previous_z = state.palette_overlay_batch.setZIndex(PANE_ZOOM_CONTROL_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);

    const icon_color = if (maximized)
        zoomIconAccent()
    else if (hovered)
        zoomIconAccent()
    else
        theme.COLOR_TEXT_MUTED;
    const icon_size = theme.scaledUi(ZOOM_ICON_SIZE_CSS);
    const icon_rect: palette.Rect = .{
        .x = control_rect.x + (control_rect.w - icon_size) * 0.5,
        .y = control_rect.y + (control_rect.h - icon_size) * 0.5,
        .w = icon_size,
        .h = icon_size,
    };
    queueIcon(
        state,
        icon_rect,
        if (maximized) NF_MD_ARROW_COLLAPSE else NF_MD_ARROW_EXPAND,
        paletteColor(icon_color),
        icon_size,
        pane_rect,
    );
    appendHit(.{ .pane_id = pane_id, .action = .maximize, .rect = control_rect });

    if (state.alt_shortcut_hints_visible and state.isCurrentProjectWorkspacePaneFocused(pane_id)) {
        if (state.command_controller.keyboard_config) |config| {
            var label_buf: [16]u8 = undefined;
            renderPaneShortcutKeyTip(state, control_rect, pane_rect, keybinds.formatAltKeyTip(&label_buf, config.workspace_toggle_maximize));
        }
    }
}

// Compact Alt-reveal badge attached to the focused pane's zoom control.
fn renderPaneShortcutKeyTip(state: *runtime.AppState, target: palette.Rect, clip: palette.Rect, label: []const u8) void {
    if (label.len == 0) return;
    const size = theme.scaledUi(15.0);
    const rect: palette.Rect = .{
        .x = target.x - size + theme.scaledUi(2.5),
        .y = target.y + (target.h - size) * 0.5,
        .w = size,
        .h = size,
    };
    queueRounded(state, rect, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(3.5));
    queueBorder(state, rect, paletteColor(theme.borderMuted()), theme.scaledUi(3.5), theme.scaledUi(0.75));
    const font_size = theme.scaledUi(9.5);
    const text_w = runtime.paletteUiTextPrefixWidth(label, font_size, label.len);
    queueText(state, .{
        .x = rect.x + @max((rect.w - text_w) * 0.5, 0.0),
        .y = rect.y + (rect.h - font_size * 1.25) * 0.5,
        .w = @min(text_w, rect.w),
        .h = font_size * 1.25,
    }, label, paletteColor(theme.accent()), font_size, clip);
}

fn zoomIconAccent() [4]f32 {
    return theme.mix(theme.accent(), theme.current_colors.text, ZOOM_ICON_FOREGROUND_MIX);
}

fn zoomBorderAccent() [4]f32 {
    return theme.mix(theme.accent(), theme.current_colors.text, ZOOM_BORDER_FOREGROUND_MIX);
}

fn renderInactivePaneFade(state: *runtime.AppState, pane_id: runtime.WorkspacePaneId, rect: palette.Rect) void {
    if (state.currentProjectWorkspaceVisiblePaneCount() <= 1) return;
    if (state.isCurrentProjectWorkspacePaneFocused(pane_id)) return;
    queueRect(state, rect, paletteColor(theme.withAlpha(theme.background(), INACTIVE_PANE_FADE_ALPHA)));
}

fn renderTerminalPaneHeader(state: *runtime.AppState, pane_id: runtime.WorkspacePaneId, dock_id: u32, rect: palette.Rect) void {
    // Terminal chrome stays outside the PTY grid and shares chat-pane controls.
    if (state.currentProjectTerminalDock(dock_id) == null) return;
    appendHit(.{ .pane_id = pane_id, .action = .focus, .rect = rect });
    queueRect(state, rect, paletteColor(theme.background()));
    const stroke = @max(@round(theme.scaledUi(1)), 1);
    queueRect(state, .{ .x = rect.x, .y = @round(rect.y + rect.h) - stroke, .w = rect.w, .h = stroke }, paletteColor(theme.borderMuted()));
    const font = theme.scaledUi(18);
    const pad = theme.scaledUi(28);
    var title_buf: sidebar_ui.TerminalTitleBuffer = undefined;
    const label = sidebar_ui.terminalPaneTitle(state, state.project_controller.selected_index, dock_id, &title_buf);
    const buttons: f32 = (if (state.canToggleCurrentProjectWorkspacePaneMaximized(pane_id)) @as(f32, 3) else 2) +
        (if (paneShowsSidePanelToggle(state, .terminal)) @as(f32, 1) else 0);
    const right_reserve = theme.scaledUi(PANE_CHROME_RIGHT_MARGIN_CSS + (PANE_CHROME_CONTROL_SIZE_CSS + PANE_CHROME_CONTROL_GAP_CSS) * buttons);
    const line_h = theme.scaledUi(32);
    // Provider update chip, as in chat pane headers (the layout's toast pass
    // draws it): left of the pane controls when the title keeps 160px.
    var title_right = rect.x + rect.w - right_reserve;
    if (state.isCurrentProjectWorkspacePaneFocused(pane_id)) {
        const update_w = layout_ui.headerUpdateChipWidth(state);
        if (update_w > 0.0) {
            const chip_h = theme.scaledUi(layout_ui.HEADER_UPDATE_CHIP_H_UI);
            const chip_x = title_right - theme.scaledUi(8) - update_w;
            if (chip_x - theme.scaledUi(16) - (rect.x + pad) >= theme.scaledUi(160)) {
                layout_ui.setHeaderUpdateSlot(.{ .x = @round(chip_x), .y = @round(rect.y + (rect.h - chip_h) * 0.5), .w = @round(update_w), .h = @round(chip_h) });
                title_right = chip_x - theme.scaledUi(16);
            }
        }
    }
    const title_rect = palette.Rect{ .x = rect.x + pad, .y = rect.y + @max((rect.h - line_h) * 0.5, theme.scaledUi(4)), .w = @max(title_right - rect.x - pad, 0), .h = line_h };
    var title_end = label.len;
    var shown = label;
    while (text_measure.textWidth(.prose_bold, font, shown) > title_rect.w and title_end > 0) {
        title_end -= 1;
        while (title_end > 0 and (label[title_end] & 0xC0) == 0x80) title_end -= 1;
        shown = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s}…", .{label[0..title_end]}) catch "";
    }
    state.palette_overlay_batch.roleText(state.allocator, title_rect, stableText(state, shown), paletteColor(theme.COLOR_WHITE), font, .prose_bold, null, title_rect) catch {};
    tooltip.queueAvoiding(state, title_rect, label, &.{rect});
    if (!state.isCurrentProjectWorkspacePaneFocused(pane_id)) return;
    const size = theme.scaledUi(PANE_CHROME_CONTROL_SIZE_CSS);
    const close_rect = palette.Rect{ .x = rect.x + rect.w - theme.scaledUi(PANE_CHROME_RIGHT_MARGIN_CSS) - size, .y = rect.y + (rect.h - size) * 0.5, .w = size, .h = size };
    const hovered = rectContains(close_rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    if (hovered) queueRounded(state, close_rect, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(5));
    const icon = theme.scaledUi(15);
    queueIcon(state, .{ .x = close_rect.x + (size - icon) * 0.5, .y = close_rect.y + (size - icon) * 0.5, .w = icon, .h = icon }, "\u{EA76}", paletteColor(if (hovered) theme.danger() else theme.COLOR_TEXT_MUTED), icon, rect);
    appendHit(.{ .pane_id = pane_id, .action = .close, .rect = close_rect });
    if (!menuOpen()) tooltip.queueAvoiding(state, close_rect, "Close terminal pane · F6 for pane controls", &.{rect});
}

fn renderTerminalHeaderFocus(state: *runtime.AppState, pane_id: runtime.WorkspacePaneId) void {
    const focus = terminal_header_focus orelse return;
    if (focus.pane_id != pane_id or !state.isCurrentProjectWorkspacePaneFocused(pane_id) or !state.terminal_controller.focused) return;
    const previous_z = state.palette_overlay_batch.setZIndex(PANE_ZOOM_CONTROL_Z + 1);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);
    for (hit_cache.hits[0..hit_cache.count]) |hit| {
        if (hit.pane_id == pane_id and hit.action == focus.action) {
            queueBorder(state, hit.rect, paletteColor(theme.accent()), theme.scaledUi(5), @max(@round(theme.scaledUi(1)), 1));
            break;
        }
    }
}

/// Drop pane-header keyboard ownership when another surface takes focus.
pub fn clearPaneHeaderFocus() void {
    terminal_header_focus = null;
}

/// F6 moves between the terminal and its header without stealing the PTY's Tab.
/// Once in the header, Tab/arrows traverse controls and Escape returns to input.
pub fn handlePaneHeaderKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!state.terminal_controller.focused or state.project_controller.projects.items.len == 0) {
        terminal_header_focus = null;
        return false;
    }
    const pane_id = state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout.focused_pane_id orelse return false;
    if (state.workspacePaneKindById(pane_id) != .terminal) {
        terminal_header_focus = null;
        return false;
    }
    var controls: [4]WorkspacePaneHit = undefined;
    var count: usize = 0;
    for (hit_cache.hits[0..hit_cache.count]) |hit| {
        if (hit.pane_id != pane_id or (hit.action != .maximize and hit.action != .toggle_side_panel and hit.action != .toggle_split_menu and hit.action != .close)) continue;
        if (count == controls.len) break;
        controls[count] = hit;
        count += 1;
    }
    if (count == 0) {
        terminal_header_focus = null;
        return false;
    }
    std.mem.sort(WorkspacePaneHit, controls[0..count], {}, struct {
        fn less(_: void, a: WorkspacePaneHit, b: WorkspacePaneHit) bool {
            return a.rect.x < b.rect.x;
        }
    }.less);
    var current: ?usize = null;
    if (terminal_header_focus) |focus| for (controls[0..count], 0..) |hit, index| {
        if (focus.pane_id == pane_id and focus.action == hit.action) {
            current = index;
            break;
        }
    };
    // Modifiers arrive as separate key-downs before chords such as Shift+Tab.
    // Preserve a valid header focus, including when Ctrl/Alt are already set
    // on their own press; ordinary modified shortcuts still pass through.
    if (current != null) switch (event.key) {
        .lshift, .rshift, .lctrl, .rctrl, .lalt, .ralt, .lgui, .rgui => return true,
        else => {},
    };
    if (event.mod.primary() or event.mod.alt) {
        terminal_header_focus = null;
        return false;
    }
    if (event.key == .f6) {
        if (event.repeat) return true;
        terminal_header_focus = if (current == null) .{ .pane_id = pane_id, .action = controls[0].action } else null;
    } else if (current) |index| {
        switch (event.key) {
            .escape => terminal_header_focus = null,
            .tab, .left, .right => {
                const backwards = event.key == .left or (event.key == .tab and event.mod.shift);
                const next = (index + (if (backwards) count - 1 else 1)) % count;
                terminal_header_focus = .{ .pane_id = pane_id, .action = controls[next].action };
            },
            .@"return", .kp_enter, .space => {
                const hit = controls[index];
                _ = handlePaneChromeMouseButton(state, hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5, 1, true);
                if (hit.action == .toggle_side_panel or hit.action == .maximize) {
                    terminal_header_focus = .{ .pane_id = pane_id, .action = hit.action };
                }
            },
            else => {
                terminal_header_focus = null;
                return false;
            },
        }
    } else {
        terminal_header_focus = null;
        return false;
    }
    state.markDirty();
    return true;
}

fn renderPaneOverlay(state: *runtime.AppState, pane_id: runtime.WorkspacePaneId, header_rect: palette.Rect) void {
    const focused = state.isCurrentProjectWorkspacePaneFocused(pane_id);
    // Focus hit covers the header area only, registered first so it sits at lowest
    // priority. Clicks on icons (registered later) take precedence; clicks on the
    // chat panel's own buttons (Open/Browser) are resolved by chat_panel before
    // this handler runs.
    if (state.workspacePaneKindById(pane_id) != .terminal) appendHit(.{ .pane_id = pane_id, .action = .focus, .rect = header_rect });

    const menu_open_here = if (split_menu_open_for) |id| id == pane_id else false;
    // Render only when focused — non-focused panes keep their panel header clean.
    if (focused) {
        // Split trigger (+): always visible on focused pane, brightens on direct hover.
        const split_w = theme.scaledUi(PANE_CHROME_CONTROL_SIZE_CSS);
        const split_h = theme.scaledUi(PANE_CHROME_CONTROL_SIZE_CSS);
        const right_margin = theme.scaledUi(PANE_CHROME_RIGHT_MARGIN_CSS + (if (state.workspacePaneKindById(pane_id) == .terminal) PANE_CHROME_CONTROL_SIZE_CSS + PANE_CHROME_CONTROL_GAP_CSS else 0.0));
        const split_x = header_rect.x + header_rect.w - right_margin - split_w;
        const split_y = header_rect.y + (header_rect.h - split_h) * 0.5;
        const split_rect = palette.Rect{ .x = split_x, .y = split_y, .w = split_w, .h = split_h };
        const split_active = menu_open_here;
        const split_emphasized = rectContains(split_rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y) or split_active;
        renderSplitTriggerButton(state, split_rect, split_active, split_emphasized, header_rect);
        appendHit(.{ .pane_id = pane_id, .action = .toggle_split_menu, .rect = split_rect });
        if (menu_open_here and split_menu_kind == .split_button) split_menu_anchor = split_rect;
    }
}

fn renderSplitTriggerButton(state: *runtime.AppState, rect: palette.Rect, active: bool, emphasized: bool, clip: palette.Rect) void {
    if (!menuOpen()) tooltip.queueAvoiding(state, rect, "Pane actions", &.{clip});
    if (active) {
        state.palette_overlay_batch.panel(state.allocator, context_menu.snap(rect), paletteColor(theme.raise(theme.COLOR_PANEL_ALT, 0.08)), paletteColor(theme.accent()), theme.scaledUi(5.0), @max(@round(theme.scaledUi(1.0)), 1.0)) catch {};
    } else if (emphasized) {
        state.palette_overlay_batch.panel(state.allocator, context_menu.snap(rect), paletteColor(theme.COLOR_PANEL_ALT), paletteColor(theme.borderMuted()), theme.scaledUi(5.0), @max(@round(theme.scaledUi(1.0)), 1.0)) catch {};
    }
    const icon_color = if (active or emphasized)
        theme.COLOR_WHITE
    else
        theme.COLOR_TEXT_SUBTLE;

    // Horizontal ellipsis: three round dots, sized and placed on whole
    // pixels so they stay crisp at fractional UI scales.
    const dot = @max(2.0, @round(theme.scaledUi(3.5)));
    const gap = @max(2.0, @round(theme.scaledUi(3.0)));
    const total_w = dot * 3.0 + gap * 2.0;
    const start_x = @round(rect.x + (rect.w - total_w) * 0.5);
    const start_y = @round(rect.y + (rect.h - dot) * 0.5);
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        queueRounded(state, .{
            .x = start_x + @as(f32, @floatFromInt(i)) * (dot + gap),
            .y = start_y,
            .w = dot,
            .h = dot,
        }, paletteColor(icon_color), dot * 0.5);
    }
}

fn renderSplitMenuOverlay(state: *runtime.AppState, workspace_rect: palette.Rect) void {
    const pane_id = split_menu_open_for orelse return;
    menu_keyboard_count = 0;
    rendering_submenu = false;
    const previous_z = state.palette_overlay_batch.setZIndex(PANE_CONTEXT_MENU_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);

    const menu_w = theme.scaledUi(230.0);
    const submenu_w = theme.scaledUi(210.0);
    const row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const row_gap: f32 = 0.0;
    const menu_pad_x = theme.scaledUi(context_menu.PAD_UI);
    const menu_pad_top = theme.scaledUi(context_menu.PAD_UI);
    const menu_pad_bottom = theme.scaledUi(context_menu.PAD_UI);
    const pane_kind = state.workspacePaneKindById(pane_id);
    const is_chat_context = split_menu_kind == .chat_context and pane_kind == .chat;
    const copy_count: usize = if (is_chat_context and state.transcriptMarkdownSelectionActive()) 1 else 0;
    const paste_count: usize = if (is_chat_context and split_menu_show_paste) 1 else 0;
    const chat_command_count: usize = if (is_chat_context) copy_count + paste_count + 2 else 0;
    var link_rows: [9]ContextLinkRow = undefined;
    const link_row_count: usize = if (is_chat_context) contextLinkRows(&link_rows) else 0;
    // A thin rule separates link targets from the pane commands below them.
    const link_separator_h: f32 = if (link_row_count > 0) theme.scaledUi(context_menu.SEPARATOR_HEIGHT_UI) else 0.0;
    // A browser tab can rejoin another tab's side panel.
    const attach_count: usize = if (pane_kind == .browser and state.canAttachBrowserToTab(pane_id)) 1 else 0;
    const zoom_count: usize = if (state.canToggleCurrentProjectWorkspacePaneMaximized(pane_id)) 1 else 0;
    const command_count: usize = link_row_count + chat_command_count + attach_count + zoom_count + 2;
    const split_count: usize = 8;
    const group_separator_h = theme.scaledUi(context_menu.SEPARATOR_HEIGHT_UI);
    const chat_separator_h: f32 = if (chat_command_count > 0) group_separator_h else 0.0;
    const menu_h = menu_pad_top + menu_pad_bottom + link_separator_h + group_separator_h + chat_separator_h +
        @as(f32, @floatFromInt(command_count)) * row_h +
        @as(f32, @floatFromInt(command_count - 1)) * row_gap;
    const submenu_h = menu_pad_top + menu_pad_bottom + group_separator_h +
        @as(f32, @floatFromInt(split_count)) * row_h +
        @as(f32, @floatFromInt(split_count - 1)) * row_gap;

    var menu_x = split_menu_anchor.x;
    const max_x = workspace_rect.x + workspace_rect.w - menu_w - theme.scaledUi(8.0);
    if (menu_x > max_x) menu_x = max_x;
    if (menu_x < workspace_rect.x + theme.scaledUi(8.0)) menu_x = workspace_rect.x + theme.scaledUi(8.0);
    var menu_y = split_menu_anchor.y + split_menu_anchor.h + theme.scaledUi(6.0);
    const max_y = workspace_rect.y + workspace_rect.h - menu_h - theme.scaledUi(8.0);
    if (menu_y > max_y) menu_y = max_y;

    const menu_rect = context_menu.queuePanel(state, .{ .x = menu_x, .y = menu_y, .w = menu_w, .h = menu_h });
    split_menu_rect = menu_rect;
    split_submenu_rect = .{};

    const MenuRow = struct {
        action: WorkspacePaneAction,
        label: []const u8,
    };
    var y = menu_rect.y + menu_pad_top;
    const row_rect_w = menu_rect.w - menu_pad_x * 2.0;
    if (link_row_count > 0) {
        for (link_rows[0..link_row_count]) |row| {
            y = renderContextMenuRow(state, pane_id, row.action, row.label, menu_rect, menu_pad_x, y, row_rect_w, row_h) + row_gap;
        }
        context_menu.queueSeparator(state, menu_rect.x + menu_pad_x, y, row_rect_w);
        y += link_separator_h;
    }
    if (is_chat_context) {
        if (copy_count > 0) y = renderContextMenuRow(state, pane_id, .copy_selection, "Copy", menu_rect, menu_pad_x, y, row_rect_w, row_h) + row_gap;
        if (paste_count > 0) y = renderContextMenuRow(state, pane_id, .paste_into_prompt, "Paste", menu_rect, menu_pad_x, y, row_rect_w, row_h) + row_gap;
        y = renderContextMenuRow(state, pane_id, .new_chat_thread, "New chat thread", menu_rect, menu_pad_x, y, row_rect_w, row_h) + row_gap;
        y = renderContextMenuRow(state, pane_id, .refresh_chat_thread, "Refresh chat thread", menu_rect, menu_pad_x, y, row_rect_w, row_h) + row_gap;
    }
    if (chat_command_count > 0) {
        context_menu.queueSeparator(state, menu_rect.x + menu_pad_x, y, row_rect_w);
        y += chat_separator_h;
    }
    if (attach_count > 0) y = renderContextMenuRow(state, pane_id, .attach_browser_to_tab, "Attach to tab", menu_rect, menu_pad_x, y, row_rect_w, row_h) + row_gap;
    if (zoom_count > 0) {
        const zoom_label = if (state.isCurrentProjectWorkspacePaneMaximized(pane_id)) "Unzoom pane" else "Zoom pane";
        y = renderContextMenuRow(state, pane_id, .maximize, zoom_label, menu_rect, menu_pad_x, y, row_rect_w, row_h) + row_gap;
    }
    const split_trigger_rect = renderContextMenuStaticRow(state, "Split pane", menu_rect, menu_pad_x, y, row_rect_w, row_h, true);
    recordMenuRow(.{ .pane_id = pane_id, .action = .toggle_split_menu, .rect = split_trigger_rect });
    y = split_trigger_rect.y + split_trigger_rect.h + row_gap;
    context_menu.queueSeparator(state, menu_rect.x + menu_pad_x, y, row_rect_w);
    y += group_separator_h;
    _ = renderContextMenuRow(state, pane_id, .close, "Close pane", menu_rect, menu_pad_x, y, row_rect_w, row_h);

    const rows = [_]MenuRow{
        .{ .action = .split_chat_left, .label = "Chat left" },
        .{ .action = .split_chat_right, .label = "Chat right" },
        .{ .action = .split_chat_up, .label = "Chat above" },
        .{ .action = .split_chat_down, .label = "Chat below" },
        .{ .action = .split_terminal_left, .label = "Terminal left" },
        .{ .action = .split_terminal_right, .label = "Terminal right" },
        .{ .action = .split_terminal_up, .label = "Terminal above" },
        .{ .action = .split_terminal_down, .label = "Terminal below" },
    };

    var submenu_x = menu_rect.x + menu_rect.w + theme.scaledUi(6.0);
    if (submenu_x + submenu_w > workspace_rect.x + workspace_rect.w - theme.scaledUi(8.0)) {
        submenu_x = menu_rect.x - submenu_w - theme.scaledUi(6.0);
    }
    var submenu_y = split_trigger_rect.y;
    const submenu_max_y = workspace_rect.y + workspace_rect.h - submenu_h - theme.scaledUi(8.0);
    if (submenu_y > submenu_max_y) submenu_y = submenu_max_y;
    if (submenu_y < workspace_rect.y + theme.scaledUi(8.0)) submenu_y = workspace_rect.y + theme.scaledUi(8.0);
    const submenu_rect = context_menu.snap(.{ .x = submenu_x, .y = submenu_y, .w = submenu_w, .h = submenu_h });
    const submenu_visible = menu_keyboard_submenu or rectContains(split_trigger_rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y) or rectContains(submenu_rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    if (submenu_visible) {
        rendering_submenu = true;
        split_submenu_rect = context_menu.queuePanel(state, submenu_rect);
        y = submenu_rect.y + menu_pad_top;
        const submenu_row_w = submenu_rect.w - menu_pad_x * 2.0;
        for (rows, 0..) |row, index| {
            if (index == 4) {
                context_menu.queueSeparator(state, submenu_rect.x + menu_pad_x, y, submenu_row_w);
                y += group_separator_h;
            }
            y = renderContextMenuRow(state, pane_id, row.action, row.label, submenu_rect, menu_pad_x, y, submenu_row_w, row_h) + row_gap;
        }
    }
}

fn renderContextMenuStaticRow(
    state: *runtime.AppState,
    label: []const u8,
    menu_rect: palette.Rect,
    pad_x: f32,
    y: f32,
    w: f32,
    h: f32,
    arrow: bool,
) palette.Rect {
    const rect = palette.Rect{ .x = menu_rect.x + pad_x, .y = y, .w = w, .h = h };
    const keyboard_focused = menu_focus_action == .toggle_split_menu;
    const hovered = keyboard_focused or rectContains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    context_menu.queueRowState(state, rect, hovered, keyboard_focused);
    const text_color = context_menu.labelColor(true, hovered);
    const trailing = if (arrow) theme.scaledUi(context_menu.CHEVRON_SLOT_UI) else 0.0;
    context_menu.queueIcon(state, rect, "\u{EB56}", text_color, menu_rect);
    context_menu.queueLabel(state, rect, label, text_color, theme.scaledUi(context_menu.CHECK_SLOT_UI), trailing, menu_rect);
    if (arrow) context_menu.queueChevron(state, rect, text_color, menu_rect);
    return rect;
}

fn renderContextMenuRow(
    state: *runtime.AppState,
    pane_id: runtime.WorkspacePaneId,
    action: WorkspacePaneAction,
    label: []const u8,
    menu_rect: palette.Rect,
    pad_x: f32,
    y: f32,
    w: f32,
    h: f32,
) f32 {
    const rect = palette.Rect{ .x = menu_rect.x + pad_x, .y = y, .w = w, .h = h };
    const keyboard_focused = menu_focus_action == action;
    const hovered = keyboard_focused or rectContains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    recordMenuRow(.{ .pane_id = pane_id, .action = action, .rect = rect });
    context_menu.queueRowState(state, rect, hovered, keyboard_focused);
    const text_color = context_menu.actionColor(true, action == .close);
    const glyph: []const u8 = switch (action) {
        .close => "\u{EA76}",
        .maximize => if (state.isCurrentProjectWorkspacePaneMaximized(pane_id)) NF_MD_ARROW_COLLAPSE else NF_MD_ARROW_EXPAND,
        .copy_selection, .copy_link => "\u{EBCC}",
        .paste_into_prompt => "\u{EB9D}",
        .new_chat_thread, .split_chat_left, .split_chat_right, .split_chat_up, .split_chat_down => "\u{EA6B}",
        .refresh_chat_thread => "\u{EB37}",
        .split_terminal_left, .split_terminal_right, .split_terminal_up, .split_terminal_down => "\u{EA85}",
        else => "\u{EB14}",
    };
    context_menu.queueIcon(state, rect, glyph, text_color, menu_rect);
    context_menu.queueLabel(state, rect, label, text_color, theme.scaledUi(context_menu.CHECK_SLOT_UI), 0.0, menu_rect);
    appendHit(.{ .pane_id = pane_id, .action = action, .rect = rect });
    return rect.y + rect.h;
}

pub fn copyTranscriptSelectionToClipboard(state: *runtime.AppState) void {
    const text = (chat_panel.transcriptMarkdownSelectionPlainText(state) catch {
        state.setSidebarNotice("Failed to copy selection.");
        return;
    }) orelse {
        state.setSidebarNotice("No transcript text selected.");
        return;
    };
    defer state.allocator.free(text);
    if (text.len == 0) {
        state.setSidebarNotice("No transcript text selected.");
        return;
    }
    const z = state.allocator.dupeSentinel(u8, text, 0) catch {
        state.setSidebarNotice("Failed to copy selection.");
        return;
    };
    defer state.allocator.free(z);
    host.setClipboardText(z) catch {
        state.setSidebarNotice("Failed to copy selection.");
        return;
    };
    state.setSidebarNotice("Copied selection.");
}

fn appendHit(hit: WorkspacePaneHit) void {
    if (hit_cache.count >= hit_cache.hits.len) return;
    hit_cache.hits[hit_cache.count] = hit;
    hit_cache.count += 1;
}

fn rectContains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h;
}

fn stableText(state: *runtime.AppState, value: []const u8) []const u8 {
    return state.palette_frame_text_arena.allocator().dupe(u8, value) catch "";
}

fn queueRect(state: *runtime.AppState, rect: palette.Rect, color: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, rect, color) catch {};
}

fn queueRounded(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32) void {
    state.palette_overlay_batch.roundedRect(state.allocator, rect, color, radius) catch {};
}

/// One bordered surface per Palette's crisp-chrome rules: a single `panel`
/// command on pixel-snapped edges with a whole-pixel stroke (2px when selected).
fn queuePanel(state: *runtime.AppState, rect: palette.Rect, fill: [4]f32, border: [4]f32, radius: f32, emphasized: bool) void {
    const left = @round(rect.x);
    const top = @round(rect.y);
    const snapped: palette.Rect = .{ .x = left, .y = top, .w = @round(rect.x + rect.w) - left, .h = @round(rect.y + rect.h) - top };
    const stroke = @max(@round(theme.scaledUi(if (emphasized) 2.0 else 1.0)), 1.0);
    state.palette_overlay_batch.panel(state.allocator, snapped, paletteColor(fill), paletteColor(border), radius, stroke) catch {};
}
fn queueBorder(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32, width: f32) void {
    state.palette_overlay_batch.rectBorder(state.allocator, rect, color, radius, width) catch {};
}

fn queueText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.text(state.allocator, rect, stableText(state, value), color, font_size, clip) catch {};
}

fn queueIcon(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roleText(
        state.allocator,
        rect,
        stableText(state, glyph),
        color,
        font_size,
        .icon,
        null,
        clip,
    ) catch {};
}

fn paletteColor(color: [4]f32) palette.Color {
    return .{ .r = color[0], .g = color[1], .b = color[2], .a = color[3] };
}

test "directional navigation transfers zoom unless unzoom is configured" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    // Tiled zoom follows focus; the strip keeps zoom inside its tab instead.
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .workspace_scroll_mode = .disabled }, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    state.lifecycle.clearDirty();

    var project = try runtime.Project.init(allocator, "zoom-navigation", "Zoom Navigation", "/tmp/zoom-navigation", 0);
    const first_pane_id = project.workspace_layout.focused_pane_id.?;
    const second_thread = try project.addThread(allocator);
    const second_pane_id = try project.workspace_layout.createChatPane(allocator, second_thread);
    try project.workspace_layout.splitPaneWithLeaf(allocator, first_pane_id, second_pane_id, .vertical, true);
    // One tabspace holding a tiled split, so the tiled zoom rules apply.
    try std.testing.expect(project.workspace_layout.joinPaneToScrollGroup(first_pane_id, second_pane_id));
    project.workspace_layout.focused_pane_id = first_pane_id;
    project.workspace_layout.maximized_pane_id = first_pane_id;
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    state.project_controller.selected_index = 0;

    const rects = [_]WorkspacePaneRect{
        .{ .pane_id = first_pane_id, .rect = .{ .x = 0.0, .y = 0.0, .w = 100.0, .h = 100.0 } },
        .{ .pane_id = second_pane_id, .rect = .{ .x = 101.0, .y = 0.0, .w = 100.0, .h = 100.0 } },
    };
    try std.testing.expect(focusPaneInDirectionFromRects(&state, first_pane_id, .right, &rects));
    var layout = &state.project_controller.projects.items[0].workspace_layout;
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, second_pane_id), layout.focused_pane_id);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, second_pane_id), layout.maximized_pane_id);

    layout.focused_pane_id = first_pane_id;
    layout.maximized_pane_id = first_pane_id;
    state.app_config.unzoom_on_pane_navigation = true;
    try std.testing.expect(focusPaneInDirectionFromRects(&state, first_pane_id, .right, &rects));
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, second_pane_id), layout.focused_pane_id);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, null), layout.maximized_pane_id);
}

test "scrolling navigation restores the last focused tile child with and without zoom" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    defer {
        pane_rect_count = 0;
        state.lifecycle.clearDirty();
        state.deinit();
    }

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    state.lifecycle.clearDirty();

    var project = try runtime.Project.init(allocator, "scroll-navigation", "Scroll Navigation", "/tmp/scroll-navigation", 0);
    const first_pane_id = project.workspace_layout.focused_pane_id.?;
    const lower_thread = try project.addThread(allocator);
    const lower_chat_pane_id = try project.workspace_layout.createChatPane(allocator, lower_thread);
    try project.workspace_layout.splitPaneWithLeaf(allocator, first_pane_id, lower_chat_pane_id, .horizontal, true);
    try std.testing.expect(project.workspace_layout.joinPaneToScrollGroup(first_pane_id, lower_chat_pane_id));
    const terminal_pane_id = try project.workspace_layout.createTerminalPane(allocator, 7);
    try project.workspace_layout.splitPaneWithLeaf(allocator, first_pane_id, terminal_pane_id, .vertical, true);
    const trailing_thread = try project.addThread(allocator);
    const trailing_chat_pane_id = try project.workspace_layout.createChatPane(allocator, trailing_thread);
    try project.workspace_layout.splitPaneWithLeaf(allocator, first_pane_id, trailing_chat_pane_id, .vertical, true);
    project.workspace_layout.focused_pane_id = first_pane_id;
    project.workspace_layout.maximized_pane_id = first_pane_id;
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    state.project_controller.selected_index = 0;
    state.app_config.workspace_scroll_mode = .always;
    state.app_config.workspace_scroll_direction = .horizontal;

    // Zoom is contained to its tab: stepping onto a hidden tile sibling hands
    // the zoom over, while stepping to another tab along the strip axis
    // focuses that tab and leaves the zoomed tab as it was.
    pane_rect_count = 1;
    pane_rects[0] = .{ .pane_id = first_pane_id, .rect = .{ .x = 0.0, .y = 0.0, .w = 1000.0, .h = 700.0 } };
    const layout = &state.project_controller.projects.items[0].workspace_layout;
    try std.testing.expect(focusPaneInDirection(&state, .down));
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, lower_chat_pane_id), layout.focused_pane_id);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, lower_chat_pane_id), layout.maximized_pane_id);
    try std.testing.expect(focusPaneInDirection(&state, .right));
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, terminal_pane_id), layout.focused_pane_id);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, lower_chat_pane_id), layout.maximized_pane_id);
    try std.testing.expect(focusPaneInDirection(&state, .left));
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, lower_chat_pane_id), layout.focused_pane_id);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, lower_chat_pane_id), layout.maximized_pane_id);
    try std.testing.expect(focusPaneInDirection(&state, .up));
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, first_pane_id), layout.focused_pane_id);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, first_pane_id), layout.maximized_pane_id);
    try std.testing.expect(focusPaneInDirection(&state, .right));
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, terminal_pane_id), layout.focused_pane_id);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, first_pane_id), layout.maximized_pane_id);

    layout.maximized_pane_id = null;
    try std.testing.expect(focusPaneNavigationTarget(&state, lower_chat_pane_id));
    try std.testing.expect(focusPaneInDirection(&state, .right));
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, terminal_pane_id), layout.focused_pane_id);
    try std.testing.expect(focusPaneInDirection(&state, .left));
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, lower_chat_pane_id), layout.focused_pane_id);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, null), layout.maximized_pane_id);
}

test "scrolling column drag resizes only the grabbed pane" {
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), scrollingPaneExtentFromTrailingDrag(500.0, 0.0, 0.0, 1.0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), scrollingPaneExtentFromTrailingDrag(1012.0, 0.0, 512.0, 1.0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), scrollingPaneExtentFromTrailingDrag(812.0, 200.0, 512.0, 1.0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), scrollingPaneExtentFromTrailingDrag(1000.0, 0.0, 0.0, 2.0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), scrollingPaneExtentFromTrailingDrag(625.0, 0.0, 0.0, 1.25), 0.0001);
    // A wider preceding pane must not be folded into a shared strip width.
    try std.testing.expectApproxEqAbs(@as(f32, 420.0), scrollingPaneExtentFromTrailingDrag(1132.0, 0.0, 712.0, 1.0), 0.0001);
}

test "menu split keeps the new pane inside the target scrolling tile" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .workspace_scroll_mode = .automatic }, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    state.lifecycle.clearDirty();

    var project = try runtime.Project.init(allocator, "menu-split", "Menu split", "/tmp/menu-split", 0);
    const first_pane_id = project.workspace_layout.focused_pane_id orelse return error.TestExpectedEqual;
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    state.project_controller.selected_index = 0;

    try std.testing.expect(state.splitCurrentProjectWorkspacePaneTiledWithChatPlacement(first_pane_id, .vertical, true));
    var layout = &state.project_controller.projects.items[0].workspace_layout;
    const tiled_pane_id = layout.focused_pane_id orelse return error.TestExpectedEqual;
    try std.testing.expect(tiled_pane_id != first_pane_id);
    try std.testing.expect(layout.panesShareScrollGroup(first_pane_id, tiled_pane_id));
    try std.testing.expectEqual(@as(usize, 2), layout.scrollGroupPaneCount(layout.scrollGroupIdForPane(first_pane_id).?));

    var group_ids: [MAX_WORKSPACE_PANE_RECTS]runtime.WorkspacePaneId = undefined;
    var representative_ids: [MAX_WORKSPACE_PANE_RECTS]runtime.WorkspacePaneId = undefined;
    try std.testing.expectEqual(@as(usize, 1), collectScrollingGroups(layout, &group_ids, &representative_ids));

    try std.testing.expect(state.splitCurrentProjectWorkspacePaneWithChatPlacement(first_pane_id, .vertical, true));
    layout = &state.project_controller.projects.items[0].workspace_layout;
    const standalone_pane_id = layout.focused_pane_id orelse return error.TestExpectedEqual;
    try std.testing.expect(!layout.panesShareScrollGroup(first_pane_id, standalone_pane_id));
    try std.testing.expectEqual(@as(usize, 2), collectScrollingGroups(layout, &group_ids, &representative_ids));
}

test "scrolling pane extent cap never falls below the viewport" {
    // 2116px viewport at font scale 1.1667 exceeds the 1600 CSS cap; a
    // persisted full-width ratio must still resolve to the whole viewport.
    const viewport: f32 = 2116.0;
    const gap: f32 = 14.0;
    const scale: f32 = 28.0 / 24.0;
    try std.testing.expectApproxEqAbs(viewport, scrollingPaneExtentMaximum(viewport, scale), 0.0001);
    try std.testing.expectApproxEqAbs(workspace_layout.MAX_SCROLL_PANE_EXTENT_CSS * scale, scrollingPaneExtentMaximum(1200.0, scale), 0.0001);
    const pane = workspace_layout.WorkspacePane{ .id = 1, .ref = .{ .chat = .{} }, .scroll_extent_css = 1004.5, .scroll_extent_ratio = 1.0 };
    try std.testing.expectApproxEqAbs(viewport, scrollingPaneResolvedExtent(&pane, viewport, viewport, gap, scale), 0.01);
    try std.testing.expectApproxEqAbs(viewport, responsiveScrollingPaneExtent(viewport, gap, 1, 1004.5, 1.0, scale), 0.01);
}

test "scrolling layout and strip scrolling follow mode and threshold" {
    const thresholds = [_]u8{ 1, 2, 4, 8 };
    for (thresholds) |threshold| {
        if (threshold > 1) {
            try std.testing.expect(!scrollingStripScrolls(.automatic, threshold, @as(usize, threshold - 1)));
            // Below the threshold the multi-tab strip is shown but static.
            try std.testing.expect(scrollingLayoutEnabled(.automatic, threshold, @as(usize, threshold - 1)) == (threshold > 2));
        }
        try std.testing.expect(scrollingStripScrolls(.automatic, threshold, @as(usize, threshold)));
        try std.testing.expect(scrollingStripScrolls(.automatic, threshold, @as(usize, threshold) + 1));
        try std.testing.expect(scrollingLayoutEnabled(.automatic, threshold, @as(usize, threshold)));
    }
    try std.testing.expect(scrollingLayoutEnabled(.automatic, 4, 2));
    try std.testing.expect(scrollingLayoutEnabled(.always, 64, 1));
    try std.testing.expect(!scrollingLayoutEnabled(.always, 1, 0));
    try std.testing.expect(scrollingStripScrolls(.always, 64, 1));
    try std.testing.expect(!scrollingStripScrolls(.always, 1, 0));
    try std.testing.expect(!scrollingStripScrolls(.disabled, 1, 64));
    try std.testing.expect(scrollingLayoutEnabled(.disabled, 1, 64));
    try std.testing.expect(!scrollingLayoutEnabled(.disabled, 1, 1));
}

test "tab mode ignores column widths saved while scrolling" {
    const allocator = std.testing.allocator;
    var layout = try runtime.WorkspaceLayout.initDefaultChat(allocator);
    defer layout.deinit(allocator);
    const second = try layout.createTerminalPane(allocator, 1);
    try layout.splitPaneWithLeaf(allocator, 1, second, .vertical, true);
    try std.testing.expect(layout.setPaneScrollExtent(1, 400.0, 0.4));
    var ids: [2]runtime.WorkspacePaneId = undefined;
    var representatives: [2]runtime.WorkspacePaneId = undefined;
    const count = collectScrollingGroups(&layout, &ids, &representatives);
    try std.testing.expectEqual(@as(usize, 2), count);
    var extents: [2]f32 = undefined;
    const viewport: f32 = 1000.0;
    resolveScrollingGroupExtents(&layout, ids[0..count], representatives[0..count], viewport, viewport, 12.0, 1.0, true, extents[0..count]);
    try std.testing.expect(extents[0] < viewport);
    // Scrolling off: every tab fills the view, so no neighbour peeks in.
    resolveScrollingGroupExtents(&layout, ids[0..count], representatives[0..count], viewport, viewport, 12.0, 1.0, false, extents[0..count]);
    try std.testing.expectApproxEqAbs(viewport, extents[0], 0.0001);
    try std.testing.expectApproxEqAbs(viewport, extents[1], 0.0001);
}

test "manual scrolling settles partial positions to the nearest pane" {
    const extents = [_]f32{ 500.0, 360.0, 640.0 };
    const target = freeScrollTarget(0.0, 4.5, SCROLLING_WHEEL_STEP_CSS, 884.0);
    try std.testing.expectApproxEqAbs(@as(f32, 540.0), target, 0.0001);
    try std.testing.expect(scrollSnapTargetAfterIdle(SCROLLING_SNAP_IDLE_MS, SCROLLING_SNAP_IDLE_MS - 1, target, &extents, 12.0, 884.0) == null);
    try std.testing.expectApproxEqAbs(@as(f32, 512.0), scrollSnapTargetAfterIdle(SCROLLING_SNAP_IDLE_MS, SCROLLING_SNAP_IDLE_MS, target, &extents, 12.0, 884.0).?, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), nearestPaneScrollTarget(200.0, &extents, 12.0, 884.0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 884.0), nearestPaneScrollTarget(800.0, &extents, 12.0, 884.0), 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1200.0), freeScrollTarget(1190.0, 1.0, SCROLLING_WHEEL_STEP_CSS, 1200.0), 0.0001);
}

test "scrolling strip reveals every group beyond the visible rect budget" {
    const allocator = std.testing.allocator;
    var layout = try runtime.WorkspaceLayout.initDefaultChat(allocator);
    defer layout.deinit(allocator);
    var last: runtime.WorkspacePaneId = 1;
    for (0..40) |index| {
        const pane_id = try layout.createTerminalPane(allocator, @intCast(index + 1));
        try layout.splitPaneWithLeaf(allocator, last, pane_id, .vertical, true);
        last = pane_id;
    }
    const capacity = layout.panes.items.len;
    const ids = try allocator.alloc(runtime.WorkspacePaneId, capacity);
    defer allocator.free(ids);
    const representatives = try allocator.alloc(runtime.WorkspacePaneId, capacity);
    defer allocator.free(representatives);
    const count = collectScrollingGroups(&layout, ids, representatives);
    try std.testing.expectEqual(@as(usize, 41), count);
    const extents = try allocator.alloc(f32, count);
    defer allocator.free(extents);
    // Both axes and viewport changes share these one-dimensional bounds.
    for ([_]f32{ 600.0, 1200.0, 2400.0 }) |viewport| {
        resolveScrollingGroupExtents(&layout, ids, representatives, viewport / 2.0, viewport, 12.0, 1.0, true, extents);
        const max_offset = scrollingStripMaxOffset(viewport, extents, 12.0);
        for (ids, 0..) |pane_id, index| {
            try std.testing.expectEqual(@as(?usize, index), scrollGroupIndexForPane(&layout, pane_id));
            const target = revealedScrollTargetForPane(0.0, viewport, extents, 12.0, index, max_offset);
            const origin = scrollingPaneOrigin(extents, 12.0, index);
            try std.testing.expect(target <= max_offset);
            try std.testing.expect(origin >= target);
            try std.testing.expect(origin + extents[index] <= target + viewport);
            const available = scrollingEdgeAvailability(index, count);
            try std.testing.expectEqual(index > 0, available.previous);
            try std.testing.expectEqual(index + 1 < count, available.next);
        }
    }
}

test "fresh install first frames render with no workspaces and onboarding open" {
    const ui_layout = @import("layout.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    // Empty store: no workspace exists yet and the provider dialog is up.
    try std.testing.expectEqual(@as(usize, 0), state.project_controller.projects.items.len);
    state.settings_controller.provider_onboarding_visible = true;
    // Main-loop order: modal hits, then layout/render across window sizes
    // (including a minimized 0x0 framebuffer).
    const sizes = [_][2]f32{ .{ 1280.0, 800.0 }, .{ 640.0, 480.0 }, .{ 0.0, 0.0 } };
    for (sizes) |size| {
        ui_layout.refreshPaletteModalHits(&state, size[0], size[1]);
        state.palette_overlay_batch.clear();
        state.palette_frame_text.clearRetainingCapacity();
        _ = state.palette_frame_text_arena.reset(.retain_capacity);
        ui_layout.renderRoot(&state, size[0], size[1]);
        if (size[0] > 0.0 and size[1] > 0.0) {
            try std.testing.expect(state.palette_overlay_batch.commands.items.len > 0);
        }
    }
}

test "pane menu keys own navigation and dismiss before underlying pane input" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    defer {
        closeMenu();
        menu_keyboard_count = 0;
        state.lifecycle.clearDirty();
        state.deinit();
    }
    split_menu_open_for = 1;
    menu_keyboard_count = 0;
    rendering_submenu = false;
    recordMenuRow(.{ .pane_id = 1, .action = .copy_selection, .rect = .{} });
    recordMenuRow(.{ .pane_id = 1, .action = .toggle_split_menu, .rect = .{} });
    recordMenuRow(.{ .pane_id = 1, .action = .close, .rect = .{} });
    try std.testing.expect(handleMenuKeyDown(&state, &.{ .key = .down }));
    try std.testing.expectEqual(WorkspacePaneAction.copy_selection, menu_focus_action.?);
    try std.testing.expect(handleMenuKeyDown(&state, &.{ .key = .down }));
    try std.testing.expectEqual(WorkspacePaneAction.toggle_split_menu, menu_focus_action.?);
    try std.testing.expect(handleMenuKeyDown(&state, &.{ .key = .right }));
    try std.testing.expect(menu_keyboard_submenu);
    try std.testing.expectEqual(WorkspacePaneAction.split_chat_left, menu_focus_action.?);
    try std.testing.expect(handleMenuKeyDown(&state, &.{ .key = .left }));
    try std.testing.expect(!menu_keyboard_submenu);
    // A non-navigation key is consumed rather than typing into the pane.
    try std.testing.expect(handleMenuKeyDown(&state, &.{ .key = .character, .codepoint = 'x' }));
    try std.testing.expect(handleMenuKeyDown(&state, &.{ .key = .escape }));
    try std.testing.expect(!menuOpen());
    try std.testing.expect(!handleMenuKeyDown(&state, &.{ .key = .down }));
    split_menu_open_for = 1;
    try std.testing.expect(handleMenuKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(!menuOpen());
}

test "terminal header focus preserves PTY input and ignores stale controls" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    const previous_hits = hit_cache;
    defer {
        hit_cache = previous_hits;
        terminal_header_focus = null;
        sidebar_ui.clearKeyboardFocus(&state);
        closeMenu();
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    var project = try runtime.Project.init(allocator, "terminal-header", "Header", "/tmp/header", 0);
    project.workspace_layout.deinit(allocator);
    const pane_id = try project.workspace_layout.createTerminalPane(allocator, 0);
    project.workspace_layout.root = try workspace_layout.WorkspaceLayout.createLeafNode(allocator, pane_id);
    project.workspace_layout.focused_pane_id = pane_id;
    try state.project_controller.projects.append(allocator, project);
    state.project_controller.selected_index = 0;
    state.terminal_controller.focused = true;
    // The title and controls occupy the same header band as a chat pane.
    const pane_rect = palette.Rect{ .x = 10, .y = 20, .w = 720, .h = 600 };
    const header_h = terminal_panel.paneHeaderHeight(pane_rect);
    try std.testing.expectEqual(chat_panel.paneHeaderHeight(pane_rect), header_h);
    const command_start = state.palette_overlay_batch.commands.items.len;
    renderTerminalPaneHeader(&state, pane_id, 0, .{ .x = pane_rect.x, .y = pane_rect.y, .w = pane_rect.w, .h = header_h });
    var title_buf: sidebar_ui.TerminalTitleBuffer = undefined;
    const title = sidebar_ui.terminalPaneTitle(&state, 0, 0, &title_buf);
    var found_title = false;
    for (state.palette_overlay_batch.commands.items[command_start..]) |command| {
        if (command.kind != .text or !std.mem.eql(u8, command.text, title)) continue;
        found_title = true;
        try std.testing.expectEqual(theme.scaledUi(18), command.font_size);
        try std.testing.expectEqual(palette.FontRole.prose_bold, command.font_role.?);
        try std.testing.expect(command.rect.y >= pane_rect.y);
        try std.testing.expect(command.rect.y + command.rect.h <= pane_rect.y + header_h);
    }
    try std.testing.expect(found_title);
    hit_cache.count = 0;
    // Deliberately register in reverse visual order, as rendering does.
    appendHit(.{ .pane_id = pane_id, .action = .close, .rect = .{ .x = 680, .y = 0, .w = 30, .h = 30 } });
    appendHit(.{ .pane_id = pane_id, .action = .toggle_split_menu, .rect = .{ .x = 640, .y = 0, .w = 30, .h = 30 } });
    try std.testing.expect(!handlePaneHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(!handlePaneHeaderKeyDown(&state, &.{ .key = .character, .codepoint = 'x' }));
    // The shared side-panel control is reachable before More and Close.
    state.app_config.workspace_tabs = .always;
    try std.testing.expect(!paneShowsSidePanelToggle(&state, .chat));
    try std.testing.expect(paneShowsSidePanelToggle(&state, .terminal));
    state.app_config.workspace_tabs = .disabled;
    hit_cache.count = 0;
    renderTerminalPaneHeader(&state, pane_id, 0, .{ .x = pane_rect.x, .y = pane_rect.y, .w = pane_rect.w, .h = header_h });
    renderPaneOverlay(&state, pane_id, .{ .x = pane_rect.x, .y = pane_rect.y, .w = pane_rect.w, .h = header_h });
    renderZoomControl(&state, pane_id, .terminal, pane_rect, header_h, false);
    try std.testing.expectEqual(paneShowsSidePanelToggle(&state, .chat), paneShowsSidePanelToggle(&state, .terminal));
    try std.testing.expect(paneShowsSidePanelToggle(&state, .terminal));
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .f6 }));
    try std.testing.expectEqual(WorkspacePaneAction.toggle_side_panel, terminal_header_focus.?.action);
    try std.testing.expect(!state.isSidePanelOpen());
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .@"return" }));
    try std.testing.expect(state.isSidePanelOpen());
    try std.testing.expectEqual(WorkspacePaneAction.toggle_side_panel, terminal_header_focus.?.action);
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .space }));
    try std.testing.expect(!state.isSidePanelOpen());
    try std.testing.expectEqual(WorkspacePaneAction.toggle_side_panel, terminal_header_focus.?.action);
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expectEqual(WorkspacePaneAction.toggle_split_menu, terminal_header_focus.?.action);
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expectEqual(WorkspacePaneAction.close, terminal_header_focus.?.action);
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .tab, .mod = .{ .shift = true } }));
    try std.testing.expectEqual(WorkspacePaneAction.toggle_split_menu, terminal_header_focus.?.action);
    clearPaneHeaderFocus();
    hit_cache.count = 0;
    appendHit(.{ .pane_id = pane_id, .action = .close, .rect = .{ .x = 680, .y = 0, .w = 30, .h = 30 } });
    appendHit(.{ .pane_id = pane_id, .action = .toggle_split_menu, .rect = .{ .x = 640, .y = 0, .w = 30, .h = 30 } });
    // Mirror main's sidebar-before-pane routing. The rail must own
    // Shift+F6 even when the PTY, or its header, currently has focus.
    state.sidebar_hidden = false;
    state.sidebar_collapsed = false;
    sidebar_ui.renderPalette(&state, .{ .x = 0, .y = 0, .w = 280, .h = 700 });
    for ([_]bool{ false, true }) |start_in_header| {
        if (start_in_header) try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .f6 }));
        const enter = palette.event.KeyEvent{ .key = .f6, .mod = .{ .shift = true } };
        try std.testing.expect(sidebar_ui.handleKeyboardFocusKeyDown(&state, &enter));
        clearPaneHeaderFocus();
        try std.testing.expect(sidebar_ui.hasKeyboardFocus());
        try std.testing.expect(!state.terminal_controller.focused);
        try std.testing.expect(sidebar_ui.handleKeyboardFocusKeyDown(&state, &.{ .key = .escape }));
        clearPaneHeaderFocus();
        try std.testing.expect(!sidebar_ui.hasKeyboardFocus());
        try std.testing.expect(state.terminal_controller.focused);
        const tab = palette.event.KeyEvent{ .key = .tab };
        try std.testing.expect(!sidebar_ui.handleKeyboardFocusKeyDown(&state, &tab));
        try std.testing.expect(!handlePaneHeaderKeyDown(&state, &tab));
        try std.testing.expect(!terminal_panel.handlePaletteKeyDown(&state, &tab));
    }
    // Clicking elsewhere clears the rail's ring and releases ordinary keys.
    try std.testing.expect(sidebar_ui.handleKeyboardFocusKeyDown(&state, &.{ .key = .f6, .mod = .{ .shift = true } }));
    sidebar_ui.clearKeyboardFocus(&state);
    try std.testing.expect(!sidebar_ui.hasKeyboardFocus());
    try std.testing.expect(!sidebar_ui.handleKeyboardFocusKeyDown(&state, &.{ .key = .tab }));
    state.terminal_controller.focused = true;
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .f6 }));
    try std.testing.expectEqual(WorkspacePaneAction.toggle_split_menu, terminal_header_focus.?.action);
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expectEqual(WorkspacePaneAction.close, terminal_header_focus.?.action);
    // Real hosts deliver the modifier press before the modified Tab event.
    for ([_]palette.event.KeyEvent{
        .{ .key = .lshift, .scancode = 42, .mod = .{ .shift = true } },
        .{ .key = .rshift, .scancode = 54, .mod = .{ .shift = true } },
        .{ .key = .lctrl, .mod = .{ .ctrl = true } },
        .{ .key = .rctrl, .mod = .{ .ctrl = true } },
        .{ .key = .lalt, .mod = .{ .alt = true } },
        .{ .key = .ralt, .mod = .{ .alt = true } },
        .{ .key = .lgui, .mod = .{ .super = true } },
        .{ .key = .rgui, .mod = .{ .super = true } },
    }) |modifier| {
        try std.testing.expect(handlePaneHeaderKeyDown(&state, &modifier));
        try std.testing.expectEqual(WorkspacePaneAction.close, terminal_header_focus.?.action);
    }
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .lshift, .scancode = 42, .mod = .{ .shift = true } }));
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .tab, .mod = .{ .shift = true } }));
    try std.testing.expectEqual(WorkspacePaneAction.toggle_split_menu, terminal_header_focus.?.action);
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .escape }));
    try std.testing.expect(terminal_header_focus == null);
    try std.testing.expect(!handlePaneHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .f6 }));
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .@"return" }));
    try std.testing.expect(menuOpen());
    closeMenu();
    try std.testing.expect(handlePaneHeaderKeyDown(&state, &.{ .key = .f6 }));
    hit_cache.count = 0; // The pane stopped painting after a workspace change.
    try std.testing.expect(!handlePaneHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(!handlePaneHeaderKeyDown(&state, &.{ .key = .f6 }));
    try std.testing.expect(terminal_header_focus == null);
    try std.testing.expect(!handlePaneHeaderKeyDown(&state, &.{ .key = .lshift, .mod = .{ .shift = true } }));
    try std.testing.expect(!handlePaneHeaderKeyDown(&state, &.{ .key = .character, .codepoint = 'a' }));
    // Toggling the rail/tab strip must retain the same controls and geometry,
    // including a split layout where Zoom is available. More must not paint
    // a second hit over the terminal's Close control.
    const layout = &state.project_controller.projects.items[0].workspace_layout;
    const other_pane = try layout.createTerminalPane(allocator, 1);
    try layout.splitPaneWithLeaf(allocator, pane_id, other_pane, .horizontal, true);
    try std.testing.expect(layout.joinPaneToScrollGroup(pane_id, other_pane));
    layout.focused_pane_id = pane_id;
    try std.testing.expect(state.canToggleCurrentProjectWorkspacePaneMaximized(pane_id));
    var original: [4]WorkspacePaneHit = undefined;
    for ([_]bool{ false, true }) |collapsed| {
        state.sidebar_collapsed = collapsed;
        state.app_config.workspace_tabs = .always;
        hit_cache.count = 0;
        renderTerminalPaneHeader(&state, pane_id, 0, .{ .x = pane_rect.x, .y = pane_rect.y, .w = pane_rect.w, .h = header_h });
        renderPaneOverlay(&state, pane_id, .{ .x = pane_rect.x, .y = pane_rect.y, .w = pane_rect.w, .h = header_h });
        renderZoomControl(&state, pane_id, .terminal, pane_rect, header_h, false);
        var controls: [4]WorkspacePaneHit = undefined;
        var count: usize = 0;
        for (hit_cache.hits[0..hit_cache.count]) |hit| {
            if (hit.action == .focus) continue;
            try std.testing.expect(count < controls.len);
            controls[count] = hit;
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), count);
        std.mem.sort(WorkspacePaneHit, &controls, {}, struct {
            fn less(_: void, a: WorkspacePaneHit, b: WorkspacePaneHit) bool {
                return a.rect.x < b.rect.x;
            }
        }.less);
        for ([_]WorkspacePaneAction{ .maximize, .toggle_side_panel, .toggle_split_menu, .close }, 0..) |action, index| {
            try std.testing.expectEqual(action, controls[index].action);
            if (index > 0) try std.testing.expect(controls[index - 1].rect.x + controls[index - 1].rect.w <= controls[index].rect.x);
            if (collapsed) try std.testing.expectEqual(original[index].rect, controls[index].rect);
        }
        original = controls;
    }
}

test "pane frame leaves the tab strip neutral and retains interior tile edges" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    const previous_bounds = frame_workspace_rect;
    defer {
        frame_workspace_rect = previous_bounds;
        state.lifecycle.clearDirty();
        state.deinit();
    }
    var project = try runtime.Project.init(allocator, "frame-edges", "Edges", "/tmp/edges", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    state.project_controller.selected_index = 0;
    state.app_config.workspace_tabs = .always;
    frame_workspace_rect = .{ .x = 100, .y = 40, .w = 800, .h = 600 };
    const tile: palette.Rect = .{ .x = 100, .y = 40, .w = 350, .h = 300 };
    const start = state.palette_overlay_batch.commands.items.len;
    queuePaneFrame(&state, tile, paletteColor(theme.accent()), 2, false);
    var saw_bottom = false;
    for (state.palette_overlay_batch.commands.items[start..]) |command| {
        try std.testing.expect(!(command.rect.y == tile.y and command.rect.w == tile.w and command.rect.h == 2));
        if (command.rect.y == tile.y + tile.h - 2 and command.rect.w == tile.w) saw_bottom = true;
    }
    try std.testing.expect(saw_bottom);
    const inner: palette.Rect = .{ .x = 100, .y = 360, .w = 350, .h = 240 };
    const inner_start = state.palette_overlay_batch.commands.items.len;
    queuePaneFrame(&state, inner, paletteColor(theme.accent()), 2, false);
    try std.testing.expectEqual(@as(usize, 1), state.palette_overlay_batch.commands.items.len - inner_start);
    try std.testing.expectEqual(@as(f32, 2), state.palette_overlay_batch.commands.items[inner_start].border_width);
}

test "companion pane reserve reflows tiled zoomed and scrolling paint and hit geometry" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = true, .workspace_panes_per_view = 1, .reduced_motion = .{ .pane_layout = true, .pane_scroll = true } }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    const previous_bounds = frame_workspace_rect;
    const previous_last = last_workspace_rect;
    const previous_area = companion.pane_area;
    const previous_hits = hit_cache;
    defer {
        frame_workspace_rect = previous_bounds;
        last_workspace_rect = previous_last;
        companion.pane_area = previous_area;
        hit_cache = previous_hits;
        pane_rect_count = 0;
        pane_rect_slot_count = 0;
        side_panel.resetHitCache();
        terminal_panel.resetHitCache();
        chat_panel.resetWorkspaceHeaderHitCache();
        chat_panel.resetTranscriptHitCache();
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    var project = try runtime.Project.init(allocator, "companion-reflow", "Reflow", "/tmp/reflow", 0);
    project.workspace_layout.deinit(allocator);
    const first = try project.workspace_layout.createTerminalPane(allocator, 0);
    project.workspace_layout.root = try workspace_layout.WorkspaceLayout.createLeafNode(allocator, first);
    const second = try project.workspace_layout.createTerminalPane(allocator, 1);
    try project.workspace_layout.splitPaneWithLeaf(allocator, first, second, .vertical, true);
    try std.testing.expect(project.workspace_layout.joinPaneToScrollGroup(first, second));
    project.workspace_layout.focused_pane_id = first;
    try state.project_controller.projects.append(allocator, project);
    state.project_controller.selected_index = 0;
    state.terminal_controller.focused = true;
    state.transcript_controller.palette_mouse_in_workspace = false;
    state.companion_controller.show();
    state.companion_controller.settleTransition();
    const workspace = palette.Rect{ .x = 100, .y = 40, .w = theme.scaledUi(2400), .h = theme.scaledUi(800) };
    for ([_]bool{ false, true }) |panel_open| {
        if (panel_open) state.setSidePanelView(.agents) else state.setSidePanelOpen(false);
        const split = side_panel.split(&state, workspace);
        companion.pane_area = split.content;
        const reserve = companion.paneReserve(&state, split.content);
        try std.testing.expect(reserve > 0);
        const right = split.content.x + split.content.w - reserve;
        for ([_]app_config.WorkspaceScrollMode{ .disabled, .always }) |mode| {
            state.app_config.workspace_scroll_mode = mode;
            for ([_]bool{ false, true }) |zoom| {
                state.project_controller.projects.items[0].workspace_layout.maximized_pane_id = if (zoom) first else null;
                for (0..3) |_| {
                    state.palette_overlay_batch.clear();
                    renderAtWithTranscriptLayoutWidth(&state, workspace, workspace.w);
                    try std.testing.expectEqual(mode == .always, scrolling_layout_rendered);
                    try std.testing.expectApproxEqAbs(right, last_workspace_rect.x + last_workspace_rect.w, 0.01);
                    try std.testing.expectEqual(@as(usize, if (zoom) 1 else 2), pane_rect_count);
                    for (pane_rects[0..pane_rect_count]) |entry| {
                        try std.testing.expect(entry.rect.x + entry.rect.w <= right + 0.5);
                        try std.testing.expectEqual(entry.pane_id, paneIdAt(entry.rect.x + entry.rect.w * 0.5, entry.rect.y + entry.rect.h * 0.5).?);
                    }
                    for (hit_cache.hits[0..hit_cache.count]) |hit| try std.testing.expect(hit.rect.x + hit.rect.w <= right + 0.5);
                    try std.testing.expect(paneIdAt(right + reserve * 0.5, workspace.y + 100) == null);
                }
            }
        }
    }
    // Near the docking threshold the reduced width would no longer qualify.
    // Re-evaluating against that reduced width would oscillate on each frame.
    state.setSidePanelOpen(false);
    const threshold = palette.Rect{ .x = 100, .y = 40, .w = 1000 * theme.displayScaleFactor(), .h = 600 * theme.displayScaleFactor() };
    companion.pane_area = threshold;
    const reserve = companion.paneReserve(&state, threshold);
    try std.testing.expect(reserve > 0);
    try std.testing.expectEqual(@as(f32, 0), companion.paneReserve(&state, .{ .w = threshold.w - reserve, .h = threshold.h }));
    for (0..3) |_| {
        state.palette_overlay_batch.clear();
        renderAtWithTranscriptLayoutWidth(&state, threshold, threshold.w);
        try std.testing.expectApproxEqAbs(threshold.w - reserve, last_workspace_rect.w, 0.01);
    }
    // The Companion owns the shared seam, just as the right panel does.
    const frame_start = state.palette_overlay_batch.commands.items.len;
    queuePaneFrame(&state, last_workspace_rect, paletteColor(theme.accent()), 2, false);
    for (state.palette_overlay_batch.commands.items[frame_start..]) |command| {
        try std.testing.expect(!(command.rect.x == @round(last_workspace_rect.x + last_workspace_rect.w) - 2 and command.rect.w == 2 and command.rect.h == @round(last_workspace_rect.h)));
    }
    state.companion_controller.expanded = true;
    renderAtWithTranscriptLayoutWidth(&state, threshold, threshold.w);
    try std.testing.expectEqual(threshold, last_workspace_rect);
}
