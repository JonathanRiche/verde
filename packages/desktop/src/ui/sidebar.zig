//! Workspace rail rendering for the native shell.

const std = @import("std");
const builtin = @import("builtin");
const palette = @import("palette");
const theme = @import("theme.zig");
const colors = @import("colors.zig");
const context_menu = @import("context_menu.zig");
const tooltip = @import("tooltip.zig");
const workspace_strip = @import("workspace_strip.zig");
const globe_icon = @import("globe_icon.zig");
const headless = @import("headless");
const orchestrating_icon = @import("orchestrating_icon.zig");
const runtime = @import("runtime.zig");
const workspace_identity = @import("workspace_identity.zig");
const text_measure = @import("text_measure.zig");
const file_icons = @import("file_icons.zig");
const command_palette = @import("command_palette.zig");
const companion_ui = @import("companion.zig");
const keybinds = @import("../app/keybinds.zig");
const utils = @import("../utils.zig");
const profiler = @import("../runtime/profiler.zig");
const platform_runtime = @import("platform_runtime");
const native_state = @import("../state.zig");
const chat_panel = @import("chat_panel.zig");
const lease_run_status = @import("../state/lease_run_status.zig");
const TerminalLaunchKind = @import("../terminal/terminal.zig").TerminalLaunchKind;
const Provider = native_state.Provider;
const SurfaceProvider = native_state.SurfaceProvider;

const log = std.log.scoped(.native_ui_sidebar);

/// Shared ~1.6s breathing pulse (0.35..1.0) for working/waiting pips and badges.
/// Only pips belonging to the selected workspace mark the frame as hosting an
/// active pip animation (the main loop's ~30fps tick); background-workspace
/// pips draw the same clock-driven pulse but deliberately step at the ~1Hz
/// pollSend repaint instead of forcing continuous frames app-wide.
fn attentionPulse(state: *runtime.AppState, project_index: usize) f32 {
    if (state.app_config.reduced_motion.status_pulse) return 1.0;
    if (project_index == state.sidebarProjectIndex()) state.sidebar_pulse_animating = true;
    return 0.35 + 0.65 * theme.activityPulse(profiler.nowNs());
}

/// Saved-thread row: provider bitmap slot (CSS px). Match `COMPOSER_PROVIDER_LOGO_SLOT_CSS` in `chat_panel.zig`.
const SIDEBAR_THREAD_PROVIDER_GLYPH_CSS: f32 = 22.0;
/// Thread row height must fit `SIDEBAR_THREAD_PROVIDER_GLYPH_CSS` with a little vertical air.
const SIDEBAR_THREAD_ROW_HEIGHT_CSS: f32 = 38.0;
/// Vertical advance per thread row (row + gap).
const SIDEBAR_THREAD_ROW_STEP_CSS: f32 = 42.0;
// Mini-rows inside a split-tile group are tighter than standalone rows so a
// tab group does not dominate the OPEN list.
const SIDEBAR_TILE_ROW_HEIGHT_CSS: f32 = 30.0;
const SIDEBAR_THREAD_ICON_LEADING_PAD_CSS: f32 = 10.0;
/// Leading inset of a row's workspace chip; clears the 3px selected bar.
const SIDEBAR_ROW_CHIP_X_CSS: f32 = 8.0;
/// Horizontal gap between the icon slot and the title.
const SIDEBAR_THREAD_ICON_TITLE_GAP_CSS: f32 = 10.0;
/// Width reserved for the live status column ("Working · 59:59"); titles only
/// give up this width while a status label is actually present.
const SIDEBAR_STATUS_COLUMN_CSS: f32 = 96.0;
/// Wider status column for agent waits ("Waiting · 2 agents").
const SIDEBAR_AGENTS_STATUS_COLUMN_CSS: f32 = 118.0;
/// Horizontal padding of the expanded rail's content column. Kept tight so
/// pane titles keep as many characters as possible at typical rail widths.
const SIDEBAR_PAD_X_CSS: f32 = 16.0;
/// Compact workspace-row badge width for Herdr-backed workspaces.
const SIDEBAR_HERDR_BADGE_W_CSS: f32 = 50.0;
const HIDDEN_SIDEBAR_EDGE_REVEAL_CSS: f32 = 8.0;
/// Reserved band at the bottom of the rail for sticky chrome (settings, etc.).
/// The scrolling workspace list stops short of this so its last row never
/// slides under — or past — the pinned footer.
const SIDEBAR_FOOTER_RESERVE_CSS: f32 = 56.0;
/// Visible-row cap for the pinned ACTIVE cluster. Extra rows scroll inside
/// the cluster so a busy machine cannot bury the workspace tree.
const SIDEBAR_ACTIVE_MAX_ROWS: usize = 10;
/// Caption band above ACTIVE rows, including the gap under the label.
const SIDEBAR_ACTIVE_LABEL_H_CSS: f32 = 20.0;
/// Section captions ("Active", "Companions", "Open"): sentence case, shared meta tier.
const SIDEBAR_SECTION_LABEL_FONT_CSS: f32 = theme.ui.FONT_META;
/// Leading inset shared by every section caption and disclosure row
/// (Companions, Companions here, Pinned, Active, Done) so they line up.
const SIDEBAR_SECTION_CAPTION_INSET_CSS: f32 = 4.0;
/// Hairline divider plus trailing gap that separates ACTIVE from the tree.
const SIDEBAR_ACTIVE_TRAILING_H_CSS: f32 = 12.0;
/// Keep at least this much of the workspace tree visible under a tall ACTIVE
/// cluster so short windows still show the selected workspace.
const SIDEBAR_WORKSPACE_MIN_H_CSS: f32 = 96.0;
const THREAD_DRAG_THRESHOLD_CSS: f32 = 5.0;
const THREAD_DRAG_FLOATING_Z: i32 = 160;
/// Sidebar context menus are root overlays: keep them above pane menus and
/// composer popovers (up to 1402), but below Companion (1550) and true modals.
const SIDEBAR_CONTEXT_MENU_Z: i32 = 1450;

const SidebarHitKind = enum {
    /// Header toggle: hides the rail, or pins a hover-revealed rail open.
    collapse,
    new_thread,
    new_terminal,
    /// Workspace switcher trigger; opens the switcher popover.
    workspace_switcher,
    /// "+" beside the switcher trigger; opens the new-workspace creator.
    add_workspace,
    open_pane,
    /// Live pane row in the OPEN section; supports click focus and drag
    /// reordering in addition to the open-pane actions.
    open_pane_reorder,
    /// Search trigger pill; opens the command palette unscoped.
    command_palette,
    settings,
    /// Machines & Usage page (footer, only while the top strip is off).
    insights,
    /// "Needs you" row atop the COMPANIONS section: the main view's Needs-you tab.
    companions,
    /// COMPANIONS caption: folds the list.
    companions_toggle,
    /// "+" in the COMPANIONS caption (or the empty-list row): create sheet.
    companions_add,
    /// One companion (`project_index` = roster index): its main view.
    companion_row,
    /// "Companions here" strip entry (`project_index` = roster index).
    companion_here,
    /// Activity sidebar thread row (`project_index`, `thread_index`): independent of pane layout.
    activity_thread,
    /// Activity sidebar terminal row (`project_index`, `thread_index` = dock_id).
    activity_terminal,
    /// Inline pin/unpin toggle on a thread activity row.
    pin_thread,
    mark_reviewed,
    review_search,
    /// Collapsible "Done" section header in the activity sidebar (collapsed by default).
    done_section_toggle,
};

const SidebarHit = struct {
    rect: palette.Rect,
    kind: SidebarHitKind,
    project_index: usize = 0,
    thread_index: usize = 0,
};

var palette_hits: [512]SidebarHit = undefined;
var palette_hit_count: usize = 0;
var palette_sidebar_rect: palette.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
/// Last-rendered workspace switcher trigger; the switcher popover anchors to
/// it. Zero-sized while the rail is hidden.
var workspace_switcher_anchor: palette.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

pub fn workspaceSwitcherAnchor() palette.Rect {
    return workspace_switcher_anchor;
}
/// The rail's chat lists. Each visible, expanded list scrolls on its own;
/// a hidden or collapsed list has no body, no height and no scroll input.
pub const ListSection = enum(u2) { pinned, active, done };
var list_scroll_y: [3]f32 = @splat(0.0);
var list_max_scroll_y: [3]f32 = @splat(0.0);
/// Scrolling body of each list this frame (zero-sized when it has none).
var list_body_clips: [3]palette.Rect = @splat(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
var sidebar_revealed_project_index: ?usize = null;
var sidebar_revealed_pane_id: ?native_state.WorkspacePaneId = null;
var sidebar_revealed_view_h: f32 = 0.0;
var attention_scroll_y: f32 = 0.0;
var attention_max_scroll_y: f32 = 0.0;
var attention_clip: palette.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

// Item 6: eased ACTIVE cluster geometry. Rows slide to their new sort
// position and the cluster viewport height eases, so a pane entering or
// leaving the cluster glides the tree instead of yanking it a row height.
// Only frames after a change cost anything: `attention_motion_animating`
// is re-derived every sidebar pass and cleared once everything settles.
const ActiveRowSlot = struct {
    project_index: usize,
    pane_id: runtime.WorkspacePaneId,
    /// Shown y offset (px) relative to the top of the row list content.
    y: f32,
    seen: bool,
};
const ATTENTION_MOTION_SETTLE_PX: f32 = 0.5;
var active_row_slots: [palette_hits.len]ActiveRowSlot = undefined;
var active_row_slot_count: usize = 0;
var attention_anim_viewport_h: f32 = -1.0;
var attention_anim_last_ms: i64 = 0;
var attention_motion_animating: bool = false;

/// True while ACTIVE rows or the cluster height are still easing; polled by
/// the frame pacer through `layout.isSidebarAnimating`.
pub fn isAttentionMotionAnimating() bool {
    return attention_motion_animating;
}

/// Per-frame easing step in 0..1 from the time since the previous sidebar
/// pass; 1.0 snaps (first frame, or reduced motion collapses to ~80ms).
fn attentionMotionStep(state: *const runtime.AppState) f32 {
    const now_ms: i64 = @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms));
    const first = attention_anim_last_ms == 0;
    const dt_ms = @max(now_ms - attention_anim_last_ms, 0);
    attention_anim_last_ms = now_ms;
    if (first) return 1.0;
    const duration_ms = theme.motionDurationMs(state.app_config.reduced_motion.chrome, theme.MOTION_BASE_MS);
    if (duration_ms <= 0) return 1.0;
    return theme.easeOutCubic(theme.clampf(@as(f32, @floatFromInt(dt_ms)) / @as(f32, @floatFromInt(duration_ms)), 0.0, 1.0));
}

fn approachEased(current: f32, target: f32, t: f32) f32 {
    const next = current + (target - current) * t;
    return if (@abs(next - target) <= ATTENTION_MOTION_SETTLE_PX) target else next;
}

/// Eases the cluster viewport toward `target_h`; a collapse to zero still
/// eases so the tree slides up rather than jumping when the last row leaves.
fn easedAttentionViewportH(target_h: f32, t: f32) f32 {
    if (attention_anim_viewport_h < 0.0) attention_anim_viewport_h = target_h;
    attention_anim_viewport_h = approachEased(attention_anim_viewport_h, target_h, t);
    if (attention_anim_viewport_h != target_h) attention_motion_animating = true;
    return attention_anim_viewport_h;
}

/// Shown y for one ACTIVE row. Known rows ease from where they were last
/// drawn; rows new to the cluster appear at their target.
fn activeRowShownY(project_index: usize, pane_id: runtime.WorkspacePaneId, target_y: f32, t: f32) f32 {
    for (active_row_slots[0..active_row_slot_count]) |*slot| {
        if (slot.project_index != project_index or slot.pane_id != pane_id) continue;
        slot.seen = true;
        slot.y = approachEased(slot.y, target_y, t);
        if (slot.y != target_y) attention_motion_animating = true;
        return slot.y;
    }
    if (active_row_slot_count < active_row_slots.len) {
        active_row_slots[active_row_slot_count] = .{ .project_index = project_index, .pane_id = pane_id, .y = target_y, .seen = true };
        active_row_slot_count += 1;
    }
    return target_y;
}

/// Drops slots for rows that left the cluster and clears `seen` for the next
/// pass. Slots must be dropped so a pane re-entering later starts fresh.
fn pruneActiveRowSlots() void {
    var keep: usize = 0;
    for (active_row_slots[0..active_row_slot_count]) |slot| {
        if (!slot.seen) continue;
        active_row_slots[keep] = .{ .project_index = slot.project_index, .pane_id = slot.pane_id, .y = slot.y, .seen = false };
        keep += 1;
    }
    active_row_slot_count = keep;
}

const SidebarContextMenuAction = enum {
    workspace_new_chat,
    workspace_open_codex_tui,
    workspace_open_terminal,
    workspace_herdr_handoff,
    workspace_herdr_focus_terminal,
    workspace_herdr_unlink,
    workspace_rename,
    workspace_open_settings,
    workspace_import_codex,
    workspace_import_opencode,
    workspace_import_claude,
    workspace_archive,
    thread_toggle_pin,
    thread_open_tui,
    thread_open_chat,
    thread_rename,
    thread_regenerate_title,
    thread_sync,
    thread_handoff,
    thread_open_new_tab,
    thread_add_to_current_tab,
    thread_close_pane,
    tab_new_chat,
    tab_new_terminal,
    tab_close,
    file_open,
    file_open_right,
    file_open_below,
    file_open_new_tab,
    file_open_side_panel,
    file_open_external,
};

/// Absolute path of the file a `.file` menu acts on.
var file_menu_path_buf: [std.fs.max_path_bytes]u8 = undefined;
var file_menu_path_len: usize = 0;

/// Opens the "open this file" menu (Files explorer row): in the active
/// tabspace, to the right, below, as a new tab, in the side panel, or with
/// the system app. `keyboard` highlights the first row right away.
pub fn openFileMenu(state: *runtime.AppState, abs_path: []const u8, row_rect: palette.Rect, x: f32, y: f32, bounds: palette.Rect, keyboard: bool) void {
    if (abs_path.len == 0 or abs_path.len > file_menu_path_buf.len) return;
    if (state.project_controller.projects.items.len == 0) return;
    @memcpy(file_menu_path_buf[0..abs_path.len], abs_path);
    file_menu_path_len = abs_path.len;
    state.workspace_header_open_menu_open = false;
    state.sidebar_context_menu_anchor_x = x;
    state.sidebar_context_menu_anchor_y = y;
    sidebar_menu_anchor_row = row_rect;
    tab_menu_bounds = bounds;
    state.sidebar_context_menu_project_index = state.contextWorkspaceIndex() orelse 0;
    state.sidebar_context_menu_thread_index = 0;
    state.sidebar_context_menu_kind = .file;
    state.sidebar_context_menu_open = true;
    sidebar_menu_key_index = if (keyboard) 0 else null;
    sidebar_menu_key_visible = keyboard;
    state.blurPaletteComposer();
    state.noteInteraction();
    state.markDirty();
}

/// Placement bounds for a top-bar tab menu (the window), set when it opens.
var tab_menu_bounds: palette.Rect = .{};

/// Opens the context menu of top-bar tabspace `tab_id` below its tab:
/// start a chat or terminal in that tabspace, or close it. `keyboard` shows
/// the row highlight right away (Shift+F10 / Menu key).
pub fn openWorkspaceTabMenu(state: *runtime.AppState, project_index: usize, tab_id: runtime.workspace_tabs.WorkspaceTabId, tab_rect: palette.Rect, x: f32, y: f32, bounds: palette.Rect, keyboard: bool) void {
    if (project_index >= state.project_controller.projects.items.len) return;
    state.workspace_header_open_menu_open = false;
    state.sidebar_context_menu_anchor_x = x;
    state.sidebar_context_menu_anchor_y = y;
    sidebar_menu_anchor_row = tab_rect;
    tab_menu_bounds = bounds;
    state.sidebar_context_menu_project_index = project_index;
    state.sidebar_context_menu_thread_index = tab_id;
    state.sidebar_context_menu_kind = .workspace_tab;
    state.sidebar_context_menu_open = true;
    sidebar_menu_key_index = if (keyboard) 0 else null;
    sidebar_menu_key_visible = keyboard;
    state.blurPaletteComposer();
    state.noteInteraction();
    state.markDirty();
}

/// The workspace pane showing this thread: its chat pane, or the agent TUI
/// terminal pane when the thread is open in TUI mode.
fn threadPaneId(state: *const runtime.AppState, project_index: usize, thread_index: usize) ?runtime.WorkspacePaneId {
    if (project_index >= state.project_controller.projects.items.len) return null;
    const project = &state.project_controller.projects.items[project_index];
    for (project.workspace_layout.panes.items) |pane| {
        switch (pane.ref) {
            .chat => |ref| if (ref.thread_index == thread_index) return pane.id,
            else => {},
        }
    }
    if (thread_index >= project.threads.items.len) return null;
    const dock_id = project.threads.items[thread_index].tui_dock_id orelse return null;
    return project.workspace_layout.visibleTerminalPaneIdForDock(dock_id);
}

var sidebar_menu_panel_rect: palette.Rect = .{};
var sidebar_menu_row_rects: [16]palette.Rect = undefined;
var sidebar_menu_row_actions: [16]SidebarContextMenuAction = undefined;
var sidebar_menu_row_enabled: [16]bool = undefined;
var sidebar_menu_row_labels: [16][]const u8 = undefined;
var sidebar_menu_row_count: usize = 0;
/// Row (or control) the context menu was opened from. The menu opens below
/// it so the right-clicked row stays visible, or above it near the bottom.
var sidebar_menu_anchor_row: ?palette.Rect = null;
/// Hover bands of this frame's list scrollbars (OPEN tree, ACTIVE cluster)
/// and whether the pointer is over one, so motion repaints the thumb.
var scrollbar_bands: [4]palette.Rect = undefined;
var scrollbar_band_count: usize = 0;
var scrollbar_hovered: bool = false;
/// Keyboard highlight in the open context menu; null until an arrow/Tab key.
var sidebar_menu_key_index: ?usize = null;
/// The highlight is drawn only after keyboard input, not on pointer open.
var sidebar_menu_key_visible: bool = false;

var settings_hovered: bool = false;
var add_workspace_hovered: bool = false;
var done_section_expanded: bool = false;
var done_toggle_hovered: bool = false;
var hovered_row_key: ?FocusKey = null;
var hovered_action_key: ?FocusKey = null;
/// Captured when rendering, so an old hit cannot acknowledge a newer result.
var frame_review_at_ms: i64 = 0;

pub fn isDoneSectionExpanded() bool {
    return done_section_expanded;
}

pub fn setDoneSectionExpanded(expanded: bool) void {
    done_section_expanded = expanded;
}
/// Hovered COMPANIONS control (kind and row) to repaint only on change.
var companions_hover: ?FocusKey = null;
var terminal_action_hovered: ?usize = null;
var search_trigger_hovered: bool = false;
var switcher_trigger_hovered: bool = false;
/// Per-frame: OPEN rows are interleaved newest-activity first (All
/// Workspaces), so in-workspace drag reorder is off.
var open_rows_recency_sorted: bool = false;
/// Per-frame: every row carries its workspace identity chip (All
/// Workspaces). Otherwise only rows from another workspace than the
/// selected one do; see `rowShowsWorkspaceChip`.
var open_rows_chip_every_row: bool = false;

/// A row's workspace chip is attribution, not decoration: shown under All
/// Workspaces, or when the row belongs to a workspace other than the
/// selected one. Rows of the selected workspace give the width to titles.
fn rowShowsWorkspaceChip(state: *const runtime.AppState, project_index: usize) bool {
    return open_rows_chip_every_row or project_index != state.sidebarProjectIndex();
}

/// Icon-button tooltips offered while rendering the rail and the workspace
/// tab strip. They are queued from `renderContextMenuOverlay`, which runs
/// after the panes, so the floating label is never clipped by a pane's local
/// command range.
/// Rects a tooltip must stay clear of (e.g. the strip row and the pane
/// title band under it); empty for ordinary placement.
const MAX_TOOLTIP_AVOID: usize = 2;
const TooltipOffer = struct {
    target: palette.Rect,
    label: []const u8,
    avoid: [MAX_TOOLTIP_AVOID]palette.Rect = undefined,
    avoid_count: usize = 0,
    /// Left edge for `tooltip.queueBeside` (e.g. just past the rail).
    beside_x: ?f32 = null,
};
var focused_tooltip: ?TooltipOffer = null;
var tooltip_offers: [64]TooltipOffer = undefined;
var tooltip_offer_count: usize = 0;

const PaneRowDragState = struct {
    pending: bool = false,
    active: bool = false,
    project_index: usize = 0,
    pane_id: native_state.WorkspacePaneId = 0,
    start_x: f32 = 0.0,
    start_y: f32 = 0.0,
    x: f32 = 0.0,
    y: f32 = 0.0,
};

var pane_row_drag: PaneRowDragState = .{};

/// A chat row from the activity list being dragged toward the top tab strip.
/// Pressing a row arms it; moving past the threshold makes it a drag, and a
/// release without a drag is an ordinary click on the row.
const ChatRowDragState = struct {
    pending: bool = false,
    active: bool = false,
    hit: SidebarHit = .{ .rect = .{}, .kind = .activity_thread },
    /// Durable chat identity, re-resolved on drop so a thread list change
    /// mid-drag can never land a different chat.
    local_thread_id: [128]u8 = undefined,
    local_thread_id_len: usize = 0,
    start_x: f32 = 0.0,
    start_y: f32 = 0.0,
    x: f32 = 0.0,
    y: f32 = 0.0,
};

var chat_row_drag: ChatRowDragState = .{};
/// Drop slot in the owning layout's persisted pane array.
var pane_drop_before: usize = 0;
var pane_drop_line_rect: palette.Rect = .{};
var pane_drop_valid: bool = false;
/// Another workspace under the cursor while dragging a chat row; dropping
/// there moves the chat into that workspace instead of reordering.
var pane_drop_target_project: ?usize = null;
var pane_drop_target_rect: palette.Rect = .{};

/// Renders the sidebar with Palette-owned drawing and retained hit regions.
pub fn renderPalette(state: *runtime.AppState, rect: palette.Rect) void {
    palette_sidebar_rect = rect;
    palette_hit_count = 0;
    focus_stop_count = 0;
    scrollbar_band_count = 0;
    attention_clip = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    attention_max_scroll_y = 0.0;
    // Re-armed below by any ACTIVE row or viewport still easing; cleared here
    // (not in the expanded pass) so a collapsed rail can never leave it stuck on.
    attention_motion_animating = false;

    queuePaletteRect(state, rect, paletteColor(theme.ui.surfaceChrome()));
    const divider_w = theme.ui.hairlineWidth();
    queuePaletteRect(state, .{
        .x = @round(rect.x + rect.w) - divider_w,
        .y = rect.y,
        .w = divider_w,
        .h = rect.h,
    }, paletteColor(theme.ui.dividerColor()));

    renderPaletteExpandedSidebar(state, rect);
    renderKeyboardFocusRing(state);
}

/// Renders the context menu and the rail/tab-strip tooltips after
/// workspace-local clipping has completed.
pub fn renderContextMenuOverlay(state: *runtime.AppState) void {
    if (state.sidebar_context_menu_open) renderSidebarContextMenu(state, palette_sidebar_rect);
    flushTooltips(state);
}

/// Selected-row tint: the accent over the panel, opaque. Light themes get
/// a share large enough to read as a tint on its own (not only via the
/// bar), still clearly apart from the neutral hover.
pub fn selectedRowFill() [4]f32 {
    return selectedRowFillFor(theme.COLOR_PANEL, theme.COLOR_GREEN, theme.isLightPalette());
}

/// Accent share of the selected tint: dark themes keep the established
/// wash; light themes need more because a pale tint vanishes on white.
const SELECTED_TINT_DARK: f32 = 72.0 / 255.0;
const SELECTED_TINT_LIGHT: f32 = 0.16;

fn selectedRowFillFor(panel: [4]f32, accent: [4]f32, light: bool) [4]f32 {
    const fill = theme.mix(panel, accent, if (light) SELECTED_TINT_LIGHT else SELECTED_TINT_DARK);
    return .{ fill[0], fill[1], fill[2], 1.0 };
}

/// WCAG non-text contrast for the selected row's 3px bar.
const SELECTED_BAR_MIN_CONTRAST: f32 = 3.0;

/// The selected row's leading bar: the accent, pushed toward the text
/// colour only as far as needed to reach 3:1 against both the panel and
/// the selected tint it sits on.
fn selectedBarColor() [4]f32 {
    return selectedBarColorFor(theme.accent(), theme.COLOR_PANEL, selectedRowFill(), theme.COLOR_WHITE);
}

fn selectedBarColorFor(accent: [4]f32, panel: [4]f32, tint: [4]f32, text: [4]f32) [4]f32 {
    var color: [4]f32 = .{ accent[0], accent[1], accent[2], 1.0 };
    var amount: f32 = 0.0;
    while (@min(theme.contrastRatio(color, panel), theme.contrastRatio(color, tint)) < SELECTED_BAR_MIN_CONTRAST and amount < 1.0) {
        amount = @min(amount + 0.1, 1.0);
        color = theme.mix(.{ accent[0], accent[1], accent[2], 1.0 }, text, amount);
    }
    return color;
}

test "selected row: visible tint in light themes and a 3:1 bar" {
    const white: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 };
    const ink: [4]f32 = .{ 0.06, 0.09, 0.08, 1.0 };
    const verde_light_accent: [4]f32 = .{ 0x15.0 / 255.0, 0x80.0 / 255.0, 0x3D.0 / 255.0, 1.0 };
    const pale_accent: [4]f32 = .{ 0x4F.0 / 255.0, 0xD1.0 / 255.0, 0x8B.0 / 255.0, 1.0 };
    for ([_][4]f32{ verde_light_accent, pale_accent }) |accent| {
        const tint = selectedRowFillFor(white, accent, true);
        // At least ~8% accent: each channel moves noticeably off white.
        const shift = @max(@max(white[0] - tint[0], white[1] - tint[1]), white[2] - tint[2]);
        try std.testing.expect(shift >= 0.08);
        const bar = selectedBarColorFor(accent, white, tint, ink);
        try std.testing.expect(theme.contrastRatio(bar, white) >= SELECTED_BAR_MIN_CONTRAST);
        try std.testing.expect(theme.contrastRatio(bar, tint) >= SELECTED_BAR_MIN_CONTRAST);
    }
}

/// Hover fill shared by rail rows and buttons (and the tab strip): ~6% of
/// the text colour over the panel, opaque so it is one clean layer. Accent
/// fills stay reserved for the selected row.
pub fn hoverFill() [4]f32 {
    const fill = theme.mix(theme.COLOR_PANEL, theme.COLOR_WHITE, 0.06);
    return .{ fill[0], fill[1], fill[2], 1.0 };
}

// Keyboard focus. Shift+F6 moves focus into the rail; Tab/Shift+Tab and
// Up/Down walk its controls in visual order (pinned header controls, ACTIVE
// rows, OPEN rows, settings); Home/End jump; Enter/Space runs the same action
// as a click; Shift+F10 or the Menu key opens the row's context menu;
// Escape or F6 returns focus to the pane. Stops are recorded by the same
// pass that registers hits (with unclipped row rects, so scrolled-out rows
// stay reachable) and focus is tracked by identity, not list position. The
// accent ring is drawn only while focus came from the keyboard.

/// One Tab stop from the last rendered frame.
const FocusStop = struct {
    rect: palette.Rect,
    /// Viewport the stop scrolls in (the rail itself for pinned controls).
    clip: palette.Rect,
    key: FocusKey,
};

/// Identity of a focusable rail control: its action plus the workspace and
/// pane (or thread) it targets.
const FocusKey = struct {
    kind: SidebarHitKind,
    project_index: usize,
    thread_index: usize,

    fn eql(a: FocusKey, b: FocusKey) bool {
        return a.kind == b.kind and a.project_index == b.project_index and a.thread_index == b.thread_index;
    }
};

// Even an off-screen chat has two stops (row and action), plus fixed chrome.
var focus_stops: [palette_hits.len * 2 + 64]FocusStop = undefined;
var focus_stop_count: usize = 0;
/// Focused rail control while the rail owns the keyboard; null otherwise.
var keyboard_focus: ?FocusKey = null;
/// Pane input that owned the keyboard when Shift+F6 moved it into the rail;
/// every keyboard exit hands it back so a passed-through key lands there.
const PaneInput = enum { none, composer, terminal };
var keyboard_focus_return: PaneInput = .none;

/// True while the rail owns keyboard input (its focus ring is showing).
pub fn hasKeyboardFocus() bool {
    return keyboard_focus != null;
}

/// Drops rail keyboard focus without moving focus elsewhere (e.g. a click).
pub fn clearKeyboardFocus(state: *runtime.AppState) void {
    keyboard_focus_return = .none;
    if (keyboard_focus == null) return;
    keyboard_focus = null;
    state.markDirty();
}

fn addFocusStop(rect: palette.Rect, clip: palette.Rect, kind: SidebarHitKind, project_index: usize, thread_index: usize) void {
    if (focus_stop_count >= focus_stops.len or rect.w <= 0.0 or rect.h <= 0.0) return;
    focus_stops[focus_stop_count] = .{ .rect = rect, .clip = clip, .key = .{ .kind = kind, .project_index = project_index, .thread_index = thread_index } };
    focus_stop_count += 1;
}

/// Visual band of a stop: pinned chrome renders last but sits on top, so
/// registration order alone is not the visual order.
fn focusBand(kind: SidebarHitKind) u8 {
    return switch (kind) {
        .collapse, .companions, .companions_toggle, .companions_add, .companion_row, .companion_here, .workspace_switcher, .add_workspace, .command_palette, .new_thread, .new_terminal => 0,
        .open_pane => 1, // legacy ACTIVE cluster rows
        .open_pane_reorder, .activity_thread, .activity_terminal, .pin_thread, .mark_reviewed, .review_search, .done_section_toggle => 2, // Activity list rows
        .settings, .insights => 3,
    };
}

/// Stop indices in Tab order: by band, then registration order (which is
/// top-to-bottom, left-to-right within a band). Returns the filled prefix.
fn focusOrder(stops: []const FocusStop, out: []usize) []usize {
    var count: usize = 0;
    var band: u8 = 0;
    while (band <= 3) : (band += 1) {
        for (stops, 0..) |stop, index| {
            if (focusBand(stop.key.kind) != band or count >= out.len) continue;
            out[count] = index;
            count += 1;
        }
    }
    return out[0..count];
}

/// Position of `key` in `order`, if it is still on screen.
fn focusPosition(stops: []const FocusStop, order: []const usize, key: FocusKey) ?usize {
    for (order, 0..) |stop_index, position| {
        if (stops[stop_index].key.eql(key)) return position;
    }
    return null;
}

/// Next position from `current` by `delta`, wrapping; with no current stop
/// forward starts at the first and backward at the last.
fn nextFocusPosition(count: usize, current: ?usize, delta: i32) ?usize {
    if (count == 0) return null;
    const pos = current orelse return if (delta > 0) 0 else count - 1;
    return if (delta > 0) (pos + 1) % count else (pos + count - 1) % count;
}

test "sidebar keyboard focus follows visual bands and wraps" {
    const r: palette.Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    const stops = [_]FocusStop{
        .{ .rect = r, .clip = r, .key = .{ .kind = .open_pane_reorder, .project_index = 0, .thread_index = 7 } },
        .{ .rect = r, .clip = r, .key = .{ .kind = .settings, .project_index = 0, .thread_index = 0 } },
        .{ .rect = r, .clip = r, .key = .{ .kind = .open_pane, .project_index = 0, .thread_index = 3 } },
        .{ .rect = r, .clip = r, .key = .{ .kind = .collapse, .project_index = 0, .thread_index = 0 } },
    };
    var buf: [8]usize = undefined;
    const order = focusOrder(&stops, &buf);
    try std.testing.expectEqualSlices(usize, &.{ 3, 2, 0, 1 }, order);
    const row = focusPosition(&stops, order, .{ .kind = .open_pane_reorder, .project_index = 0, .thread_index = 7 });
    try std.testing.expectEqual(@as(?usize, 2), row);
    try std.testing.expectEqual(@as(?usize, 3), nextFocusPosition(order.len, row, 1));
    try std.testing.expectEqual(@as(?usize, 0), nextFocusPosition(order.len, 3, 1));
    try std.testing.expectEqual(@as(?usize, 3), nextFocusPosition(order.len, 0, -1));
    try std.testing.expectEqual(@as(?usize, 0), nextFocusPosition(order.len, null, 1));
}

test "sidebar keyboard focus hands a typed key back to the pane input" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    state.setSidebarHidden(false);
    const previous_stop_count = focus_stop_count;
    defer {
        focus_stop_count = previous_stop_count;
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    // One rendered Tab stop is enough for Shift+F6 to enter the rail.
    const r: palette.Rect = .{ .x = 0, .y = 0, .w = 30, .h = 30 };
    focus_stop_count = 0;
    addFocusStop(r, r, .settings, 0, 0);

    const enter: palette.event.KeyEvent = .{ .key = .f6, .mod = .{ .shift = true } };
    const typed: palette.event.KeyEvent = .{ .key = .character, .codepoint = 'x', .base_codepoint = 'x' };

    // Terminal had the keyboard: Shift+F6 takes it, "x" falls through and
    // lands back in the terminal.
    state.terminal_controller.focused = true;
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &enter));
    try std.testing.expect(hasKeyboardFocus());
    try std.testing.expect(!state.terminal_controller.focused);
    try std.testing.expect(!handleKeyboardFocusKeyDown(&state, &typed));
    try std.testing.expect(!hasKeyboardFocus());
    try std.testing.expect(state.terminal_controller.focused);

    // Same for the chat composer.
    state.terminal_controller.focused = false;
    state.restoreComposerFocus();
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &enter));
    try std.testing.expect(!state.composer_controller.focused);
    try std.testing.expect(!handleKeyboardFocusKeyDown(&state, &typed));
    try std.testing.expect(!hasKeyboardFocus());
    try std.testing.expect(state.composer_controller.focused);
    try std.testing.expect(!state.terminal_controller.focused);
}

/// Rail keyboard focus. Returns true when the key was consumed. While the
/// rail owns focus, unhandled keys drop it and fall through, so typing
/// never gets stuck in the rail.
pub fn handleKeyboardFocusKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    // An open context menu owns the keys (its own routing runs first).
    if (!event.down or state.sidebar_context_menu_open) return false;
    // A click into the composer or a terminal took the keyboard back.
    if (keyboard_focus != null and keyboardFocusTaken(state)) {
        keyboard_focus = null;
        keyboard_focus_return = .none;
    }
    const enter_key = event.key == .f6 and event.mod.shift and !event.mod.primary() and !event.mod.alt;
    if (keyboard_focus == null) {
        if (!enter_key or event.repeat or state.isSidebarHidden() or focus_stop_count == 0) return false;
        enterKeyboardFocus(state);
        return true;
    }
    if (state.isSidebarHidden() or focus_stop_count == 0) {
        leaveKeyboardFocus(state);
        return false;
    }
    // Modifiers arrive as their own key-downs before chords like Shift+Tab.
    switch (event.key) {
        .lshift, .rshift, .lctrl, .rctrl, .lalt, .ralt, .lgui, .rgui => return true,
        else => {},
    }
    if (event.mod.primary() or event.mod.alt) {
        leaveKeyboardFocus(state);
        return false;
    }
    var order_buf: [focus_stops.len]usize = undefined;
    const stops = focus_stops[0..focus_stop_count];
    const order = focusOrder(stops, &order_buf);
    const current = focusPosition(stops, order, keyboard_focus.?);
    switch (event.key) {
        .f6, .escape => leaveKeyboardFocus(state),
        .tab => moveKeyboardFocus(state, stops, order, current, if (event.mod.shift) -1 else 1),
        .down, .up => {
            // Arrow keys traverse rows. Tab visits each row's secondary action.
            const delta: i32 = if (event.key == .down) 1 else -1;
            const next = nextFocusPosition(order.len, current, delta) orelse return true;
            const skip = switch (stops[order[next]].key.kind) {
                .pin_thread, .mark_reviewed => true,
                else => false,
            };
            moveKeyboardFocus(state, stops, order, if (skip) next else current, delta);
        },
        .home => moveKeyboardFocus(state, stops, order, null, 1),
        .end => moveKeyboardFocus(state, stops, order, null, -1),
        .@"return", .kp_enter, .space => {
            if (event.repeat) return true;
            const pos = current orelse return true;
            const stop = stops[order[pos]];
            keyboard_focus = null;
            keyboard_focus_return = .none;
            activatePaletteHit(state, .{ .rect = stop.rect, .kind = stop.key.kind, .project_index = stop.key.project_index, .thread_index = stop.key.thread_index });
            state.markDirty();
        },
        .menu, .f10 => {
            if (event.key == .f10 and !event.mod.shift) {
                leaveKeyboardFocus(state);
                return false;
            }
            const pos = current orelse return true;
            openKeyboardContextMenu(state, stops[order[pos]]);
        },
        else => {
            // Not a rail key: give the pane its input back first so this key
            // (and its text input) reaches the composer or terminal.
            leaveKeyboardFocus(state);
            return false;
        },
    }
    return true;
}

/// Focus lands on the selected pane's row when it is listed, else on the
/// first control; pane input (composer, terminal) lets go of the keyboard.
fn enterKeyboardFocus(state: *runtime.AppState) void {
    const stops = focus_stops[0..focus_stop_count];
    var target: ?FocusKey = null;
    if (state.project_controller.projects.items.len > 0) {
        const selected = state.sidebarProjectIndex();
        if (state.project_controller.projects.items[selected].workspace_layout.focused_pane_id) |pane_id| {
            for (stops) |stop| {
                const row = stop.key.kind == .open_pane or stop.key.kind == .open_pane_reorder;
                if (row and stop.key.project_index == selected and stop.key.thread_index == pane_id) {
                    target = stop.key;
                    break;
                }
            }
        }
    }
    if (target == null) {
        var order_buf: [focus_stops.len]usize = undefined;
        const order = focusOrder(stops, &order_buf);
        if (order.len > 0) target = stops[order[0]].key;
    }
    keyboard_focus = target;
    keyboard_focus_return = if (state.terminal_controller.focused) .terminal else if (state.composer_controller.focused) .composer else .none;
    state.blurPaletteComposer();
    state.terminal_controller.focused = false;
    if (target) |key| for (stops) |stop| if (stop.key.eql(key)) revealFocusStop(stop);
    state.markDirty();
}

fn keyboardFocusTaken(state: *const runtime.AppState) bool {
    return state.composer_controller.focused or state.terminal_controller.focused;
}

/// Every keyboard exit (Escape/F6, or a key the rail passes through): hand
/// the keyboard back to the input that had it, else to the focused pane.
fn leaveKeyboardFocus(state: *runtime.AppState) void {
    keyboard_focus = null;
    const previous = keyboard_focus_return;
    keyboard_focus_return = .none;
    state.markDirty();
    switch (previous) {
        .terminal => {
            state.terminal_controller.focused = true;
            return;
        },
        .composer => {
            state.restoreComposerFocus();
            return;
        },
        .none => {},
    }
    if (state.project_controller.projects.items.len > 0) {
        const selected = state.sidebarProjectIndex();
        if (state.project_controller.projects.items[selected].workspace_layout.focused_pane_id) |pane_id| {
            state.focusWorkspaceOpenPaneFromSidebar(selected, pane_id);
        }
    }
    state.markDirty();
}

fn moveKeyboardFocus(state: *runtime.AppState, stops: []const FocusStop, order: []const usize, current: ?usize, delta: i32) void {
    const pos = nextFocusPosition(order.len, current, delta) orelse return;
    const stop = stops[order[pos]];
    keyboard_focus = stop.key;
    revealFocusStop(stop);
    state.markDirty();
}

/// Scrolls the list holding `stop` so the whole row is visible.
fn revealFocusStop(stop: FocusStop) void {
    switch (focusBand(stop.key.kind)) {
        1 => attention_scroll_y = revealSidebarRow(attention_scroll_y, stop.rect.y + attention_scroll_y, stop.rect.h, stop.clip, attention_max_scroll_y),
        2 => for (list_body_clips, 0..) |body, index| {
            if (!std.meta.eql(body, stop.clip) or body.h <= 0.0) continue;
            list_scroll_y[index] = revealSidebarRow(list_scroll_y[index], stop.rect.y + list_scroll_y[index], stop.rect.h, stop.clip, list_max_scroll_y[index]);
            break;
        },
        else => {},
    }
}

/// Shift+F10 / Menu: the right-click menu of the focused control, with its
/// first item highlighted. Controls without a menu ignore the key.
fn openKeyboardContextMenu(state: *runtime.AppState, stop: FocusStop) void {
    const visible = intersectRects(stop.rect, stop.clip) orelse return;
    const cx = visible.x + @min(visible.w * 0.5, theme.scaledUi(24.0));
    const cy = visible.y + visible.h * 0.5;
    if (!handlePaletteSecondaryMouseButton(state, cx, cy, true)) return;
    if (state.sidebar_context_menu_open) {
        populateSidebarContextMenuRows(state);
        moveSidebarContextMenuKeyIndex(state, 1);
    }
}

/// Crisp accent ring around the keyboard-focused control, clipped to its
/// list so a half-scrolled row never draws over pinned chrome.
fn renderKeyboardFocusRing(state: *runtime.AppState) void {
    const key = keyboard_focus orelse return;
    if (state.sidebar_context_menu_open or keyboardFocusTaken(state)) return;
    for (focus_stops[0..focus_stop_count]) |stop| {
        if (!stop.key.eql(key)) continue;
        const ring = snapRect(stop.rect);
        // Same corner radius as each control's hover fill.
        const radius = theme.scaledUi(switch (stop.key.kind) {
            .command_palette => 6.0,
            .workspace_switcher, .open_pane, .open_pane_reorder => 7.0,
            else => 8.0,
        });
        state.palette_overlay_batch.rectBorderClipped(state.allocator, ring, paletteColor(theme.accent()), radius, @max(@round(theme.scaledUi(1.5)), 1.0), stop.clip) catch {};
        return;
    }
}

/// Registers a hover tooltip for an icon-only control (or a truncated tab)
/// drawn this frame. `label` is copied, so stack-formatted text is fine.
pub fn offerTooltip(state: *runtime.AppState, target: palette.Rect, label: []const u8) void {
    offerTooltipAvoiding(state, target, label, &.{});
}

/// Like `offerTooltip`, but the tooltip is placed clear of `avoid` (up to
/// two rects) via `tooltip.queueAvoiding`.
pub fn offerTooltipAvoiding(state: *runtime.AppState, target: palette.Rect, label: []const u8, avoid: []const palette.Rect) void {
    offerTooltipPlaced(state, target, label, avoid, null);
}

/// Like `offerTooltipAvoiding`, preferring the slot whose left edge is
/// `beside_x` (`tooltip.queueBeside`).
fn offerTooltipBeside(state: *runtime.AppState, target: palette.Rect, label: []const u8, avoid: []const palette.Rect, beside_x: f32) void {
    offerTooltipPlaced(state, target, label, avoid, beside_x);
}

fn offerTooltipPlaced(state: *runtime.AppState, target: palette.Rect, label: []const u8, avoid: []const palette.Rect, beside_x: ?f32) void {
    if (label.len == 0 or target.w <= 0.0 or target.h <= 0.0) return;
    if (tooltip_offer_count >= tooltip_offers.len) return;
    const stable = stablePaletteText(state, label) catch return;
    var offer: TooltipOffer = .{ .target = target, .label = stable, .beside_x = beside_x };
    for (avoid[0..@min(avoid.len, MAX_TOOLTIP_AVOID)]) |rect| {
        offer.avoid[offer.avoid_count] = rect;
        offer.avoid_count += 1;
    }
    tooltip_offers[tooltip_offer_count] = offer;
    tooltip_offer_count += 1;
}

/// A keyboard-focused control can explain its badge even without a pointer.
pub fn offerFocusedTooltip(state: *runtime.AppState, target: palette.Rect, label: []const u8, avoid: []const palette.Rect) void {
    const stable = stablePaletteText(state, label) catch return;
    var offer: TooltipOffer = .{ .target = target, .label = stable, .avoid_count = @min(avoid.len, MAX_TOOLTIP_AVOID) };
    @memcpy(offer.avoid[0..offer.avoid_count], avoid[0..offer.avoid_count]);
    focused_tooltip = offer;
}

/// Hands every offered target to the shared tooltip helper, which owns the
/// ~500ms hover delay. Menus and modals above the rail suppress tooltips.
fn flushTooltips(state: *runtime.AppState) void {
    defer tooltip_offer_count = 0;
    defer focused_tooltip = null;
    if (state.sidebar_context_menu_open or state.palette_modal_hits.items.len > 0 or pane_row_drag.active) return;
    if (focused_tooltip) |*offer| {
        const window = @import("host.zig").window() orelse return;
        const size = window.pixelSize();
        tooltip.renderAvoiding(state, .{ .x = 0, .y = 0, .w = @floatFromInt(size.width), .h = @floatFromInt(size.height) }, offer.target, offer.label, offer.avoid[0..offer.avoid_count]);
        return;
    }
    if (!state.transcript_controller.palette_mouse_in_workspace) return;
    for (tooltip_offers[0..tooltip_offer_count]) |*offer| {
        if (offer.beside_x) |x| {
            tooltip.queueBeside(state, offer.target, offer.label, offer.avoid[0..offer.avoid_count], x);
        } else if (offer.avoid_count > 0) {
            tooltip.queueAvoiding(state, offer.target, offer.label, offer.avoid[0..offer.avoid_count]);
        } else {
            tooltip.queue(state, offer.target, offer.label);
        }
    }
}

/// Tooltip text for a control with an optional keyboard shortcut: "Label"
/// or "Label · Ctrl+B". Written into the frame arena.
fn tooltipWithShortcut(state: *runtime.AppState, label: []const u8, bindings: ?[]const keybinds.Keybind) []const u8 {
    const list = bindings orelse return label;
    if (list.len == 0) return label;
    var key_buf: [48]u8 = undefined;
    const key = keybinds.formatKeybind(&key_buf, list[0]);
    if (key.len == 0) return label;
    return std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s} · {s}", .{ label, key }) catch label;
}

/// "Label · <first binding of `field`>" for tooltips outside the rail.
pub fn shortcutTooltip(state: *runtime.AppState, label: []const u8, comptime field: []const u8) []const u8 {
    return tooltipWithShortcut(state, label, keyboardBindings(state, field));
}

fn keyboardBindings(state: *const runtime.AppState, comptime field: []const u8) ?[]const keybinds.Keybind {
    const config = state.command_controller.keyboard_config orelse return null;
    return @field(config, field);
}

pub fn pointerOverSidebar(x: f32, y: f32) bool {
    return rectContainsPoint(palette_sidebar_rect, x, y) or rectContainsPoint(sidebar_menu_panel_rect, x, y);
}

/// True when the mouse rests on a clickable sidebar control (rail buttons,
/// workspace/thread rows, enabled context-menu rows) so the main loop can
/// show a pointer (hand) cursor. Every retained hit rect is actionable in
/// `handlePaletteMouseButton`, so any hit under the point qualifies.
pub fn wantsPointerAt(state: *const runtime.AppState, x: f32, y: f32) bool {
    if (state.sidebar_context_menu_open) {
        var row: usize = 0;
        while (row < sidebar_menu_row_count) : (row += 1) {
            // Disabled rows swallow clicks but perform nothing, so they keep
            // the default cursor.
            if (sidebar_menu_row_enabled[row] and rectContainsPoint(sidebar_menu_row_rects[row], x, y)) return true;
        }
    }
    if (!rectContainsPoint(palette_sidebar_rect, x, y)) return false;
    var index = palette_hit_count;
    while (index > 0) {
        index -= 1;
        if (rectContainsPoint(palette_hits[index].rect, x, y)) return true;
    }
    return false;
}

/// Captured pane-row drags keep a move/grab cursor until mouse release, even
/// after the pointer leaves the sidebar. The platform cursor set exposes
/// `move` as the platform-native grab equivalent.
pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    _ = x;
    _ = y;
    if (pane_row_drag.pending or pane_row_drag.active) return .move;
    if (chat_row_drag.active) return .grabbing;
    return null;
}

pub fn handlePaletteMouseMotion(state: *runtime.AppState, x: f32, y: f32) void {
    if (state.isSidebarHidden()) {
        const edge_min_y: f32 = if (workspace_strip.isVisible(state)) workspace_strip.height() else 0.0;
        const reveal = (y >= edge_min_y and x <= theme.scaledUi(HIDDEN_SIDEBAR_EDGE_REVEAL_CSS)) or rectContainsPoint(palette_sidebar_rect, x, y);
        state.setSidebarHoverRevealed(reveal);
    }

    updatePaneRowDrag(state, x, y);
    updateChatRowDrag(state, x, y);

    var new_new_thread_hover: ?usize = null;
    var new_terminal_hover: ?usize = null;
    var new_search_hover = false;
    var new_switcher_hover = false;
    var new_settings_hover = false;
    var new_add_workspace_hover = false;
    var new_done_toggle_hover = false;
    var new_row_hover: ?FocusKey = null;
    var new_action_hover: ?FocusKey = null;
    var new_companions_hover: ?FocusKey = null;
    if (rectContainsPoint(palette_sidebar_rect, x, y)) {
        // Walk hits in reverse so later (visually-topmost) rows win when
        // overlapping during scroll edge cases.
        var index = palette_hit_count;
        while (index > 0) {
            index -= 1;
            const hit = palette_hits[index];
            if (!rectContainsPoint(hit.rect, x, y)) continue;
            switch (hit.kind) {
                .new_thread => {
                    if (new_new_thread_hover == null) new_new_thread_hover = hit.project_index;
                },
                .new_terminal => {
                    if (new_terminal_hover == null) new_terminal_hover = hit.project_index;
                },
                .workspace_switcher => new_switcher_hover = true,
                .add_workspace => new_add_workspace_hover = true,
                .command_palette => new_search_hover = true,
                .settings => new_settings_hover = true,
                .done_section_toggle => new_done_toggle_hover = true,
                .activity_thread, .activity_terminal => new_row_hover = .{ .kind = hit.kind, .project_index = hit.project_index, .thread_index = hit.thread_index },
                .pin_thread, .mark_reviewed, .review_search, .insights => new_action_hover = .{ .kind = hit.kind, .project_index = hit.project_index, .thread_index = hit.thread_index },
                .companions, .companions_toggle, .companions_add, .companion_row, .companion_here => {
                    if (new_companions_hover == null) new_companions_hover = .{ .kind = hit.kind, .project_index = hit.project_index, .thread_index = 0 };
                },
                else => {},
            }
        }
    }

    const new_thread_changed = state.sidebar_new_thread_hover != new_new_thread_hover;
    const terminal_changed = terminal_action_hovered != new_terminal_hover;
    const search_changed = search_trigger_hovered != new_search_hover;
    const switcher_changed = switcher_trigger_hovered != new_switcher_hover;
    const settings_changed = settings_hovered != new_settings_hover;
    const add_workspace_changed = add_workspace_hovered != new_add_workspace_hover or
        done_toggle_hovered != new_done_toggle_hover or
        !std.meta.eql(hovered_row_key, new_row_hover) or
        !std.meta.eql(hovered_action_key, new_action_hover) or
        !std.meta.eql(companions_hover, new_companions_hover);
    companions_hover = new_companions_hover;
    done_toggle_hovered = new_done_toggle_hover;
    hovered_row_key = new_row_hover;
    hovered_action_key = new_action_hover;
    var new_scrollbar_hover = false;
    for (scrollbar_bands[0..scrollbar_band_count]) |band| {
        if (rectContainsPoint(band, x, y)) new_scrollbar_hover = true;
    }
    const scrollbar_changed = scrollbar_hovered != new_scrollbar_hover;
    scrollbar_hovered = new_scrollbar_hover;
    add_workspace_hovered = new_add_workspace_hover;
    terminal_action_hovered = new_terminal_hover;
    search_trigger_hovered = new_search_hover;
    switcher_trigger_hovered = new_switcher_hover;
    settings_hovered = new_settings_hover;
    if (!new_thread_changed and !terminal_changed and !search_changed and !switcher_changed and !settings_changed and !add_workspace_changed and !scrollbar_changed) return;

    state.sidebar_new_thread_hover = new_new_thread_hover;
    state.markDirty();
}

pub fn handlePaletteMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool) bool {
    // Pointer use hides the keyboard ring (focus rings are keyboard-only).
    if (down) {
        keyboard_focus = null;
        keyboard_focus_return = .none;
    }
    if (!down) {
        if (pane_row_drag.pending or pane_row_drag.active) return finishPaneRowDrag(state, x, y);
        if (chat_row_drag.pending or chat_row_drag.active) return finishChatRowDrag(state, x, y);
        return rectContainsPoint(palette_sidebar_rect, x, y) or (state.sidebar_context_menu_open and rectContainsPoint(sidebar_menu_panel_rect, x, y));
    }

    if (state.sidebar_context_menu_open and handleSidebarContextMenuPrimary(state, x, y)) {
        return true;
    }

    if (!rectContainsPoint(palette_sidebar_rect, x, y)) return false;

    var index = palette_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = palette_hits[index];
        if (!rectContainsPoint(hit.rect, x, y)) continue;

        if (hit.kind == .open_pane_reorder) {
            // Click focuses on release; a drag reorders instead.
            startPaneRowDrag(state, hit.project_index, @intCast(hit.thread_index), x, y);
        } else if (hit.kind == .activity_thread) {
            // Click opens on release; a drag carries the chat to a tab.
            startChatRowDrag(state, hit, x, y);
        } else {
            activatePaletteHit(state, hit);
        }
        return true;
    }
    return true;
}

/// Opening a chat, terminal or new thread from the rail would land behind
/// an open Companion (fully hidden when it is expanded), so it steps aside.
fn stepCompanionAsideFor(state: *runtime.AppState, kind: SidebarHitKind) void {
    switch (kind) {
        .open_pane, .open_pane_reorder, .activity_thread, .activity_terminal, .new_thread, .new_terminal => if (state.isCompanionEnabled() and state.companion_controller.visibility == .sidecar_open) state.closeCompanion(),
        else => {},
    }
}

/// Runs a rail control's action: a click, or Enter/Space on its focus ring.
fn activatePaletteHit(state: *runtime.AppState, hit: SidebarHit) void {
    stepCompanionAsideFor(state, hit.kind);
    switch (hit.kind) {
        // A hover-revealed rail is hidden: the toggle pins it open.
        .collapse => state.toggleSidebarHidden(),
        .workspace_switcher => state.openWorkspaceSwitcher(),
        .add_workspace => state.openAddWorkspace(true),
        .new_thread => {
            if (state.project_controller.projects.items.len > 0) state.createThreadForProject(@min(hit.project_index, state.project_controller.projects.items.len - 1));
        },
        .new_terminal => {
            if (hit.project_index < state.project_controller.projects.items.len) _ = state.openTerminalPaneForProjectIndex(hit.project_index);
        },
        .open_pane, .open_pane_reorder => {
            state.focusWorkspaceOpenPaneFromSidebar(hit.project_index, @intCast(hit.thread_index));
        },
        .activity_thread => {
            focusActivityThread(state, hit.project_index, hit.thread_index);
        },
        .activity_terminal => {
            focusActivityTerminal(state, hit.project_index, @intCast(hit.thread_index));
        },
        .pin_thread => {
            if (hit.project_index < state.project_controller.projects.items.len) {
                const project = &state.project_controller.projects.items[hit.project_index];
                if (hit.thread_index < project.threads.items.len) {
                    _ = state.toggleSidebarThreadPinned(project.id, project.threads.items[hit.thread_index].local_thread_id);
                }
            }
        },
        .mark_reviewed => state.markSidebarReviewed(hit.project_index, hit.thread_index, frame_review_at_ms),
        .review_search => command_palette.openReviewSearch(state),
        .done_section_toggle => {
            done_section_expanded = !done_section_expanded;
            state.markDirty();
        },
        .command_palette => {
            state.openCommandPalette(null);
        },
        .settings => {
            state.openSettingsModal();
        },
        .insights => state.toggleInsights(),
        .companions => @import("needs_you_view.zig").openNeedsYouList(state), // companions-v2 @mention agent: main-area Needs-you list
        .companions_toggle => switch (state.companion_roster.sidebarAction()) {
            .direct_open => |idx| companion_ui.openFullView(state, idx, null),
            .open_empty_create => companion_ui.openNewCompanion(state),
            .open_list, .open_loading => state.companion_controller.sidebar_collapsed = !state.companion_controller.sidebar_collapsed,
        },
        .companions_add => companion_ui.openNewCompanion(state),
        .companion_row, .companion_here => companion_ui.openFullView(state, hit.project_index, null),
    }
}

pub fn handlePaletteWheel(x: f32, y: f32, wheel_y: f32) bool {
    // The workspace tab strip has no wheel route of its own in main.zig; it
    // shares the rail's slot (both are navigation chrome outside the panes).
    if (workspace_strip.handleWheel(x, y, wheel_y)) return true;
    if (wheel_y == 0.0 or !rectContainsPoint(palette_sidebar_rect, x, y)) return false;
    const step = wheel_y * theme.scaledUi(64.0);
    // Overflowing ACTIVE rows own the wheel while the pointer is inside the
    // pinned cluster so that motion cannot steal the workspace tree's scroll.
    if (attention_max_scroll_y > 1.0 and rectContainsPoint(attention_clip, x, y)) {
        attention_scroll_y = theme.clampf(attention_scroll_y - step, 0.0, attention_max_scroll_y);
        return true;
    }
    // Only the overflowing list under the pointer scrolls; Pinned, Active
    // and Done never drag each other along.
    for (list_body_clips, 0..) |body, index| {
        if (list_max_scroll_y[index] <= 1.0 or !rectContainsPoint(body, x, y)) continue;
        list_scroll_y[index] = theme.clampf(list_scroll_y[index] - step, 0.0, list_max_scroll_y[index]);
        break;
    }
    return true;
}

/// Splits `avail` between list bodies wanting `naturals` (0 = no body):
/// lists that fit their fair share keep their natural height and the rest
/// is shared evenly by the ones that overflow. A body is never squeezed
/// below `min_body` (one row) while it has rows.
fn fitListBodies(avail: f32, naturals: [3]f32, min_body: f32) [3]f32 {
    var out: [3]f32 = @splat(0.0);
    var remaining = @max(avail, 0.0);
    var open: [3]bool = undefined;
    var open_count: usize = 0;
    for (naturals, 0..) |natural, index| {
        open[index] = natural > 0.0;
        if (open[index]) open_count += 1;
    }
    while (open_count > 0) {
        const share = remaining / @as(f32, @floatFromInt(open_count));
        var settled = false;
        for (naturals, 0..) |natural, index| {
            if (!open[index] or natural > share) continue;
            out[index] = natural;
            remaining -= natural;
            open[index] = false;
            open_count -= 1;
            settled = true;
        }
        if (settled) continue;
        for (naturals, 0..) |_, index| {
            if (open[index]) out[index] = @floor(share);
        }
        break;
    }
    for (naturals, 0..) |natural, index| {
        if (natural > 0.0) out[index] = @max(out[index], @min(natural, min_body));
    }
    return out;
}

/// Draws one list's rows inside its own scrolling body at `top` and returns
/// the y just below the body.
fn renderListBody(
    state: *runtime.AppState,
    section: ListSection,
    rows: []const ActivityRow,
    shortcuts: bool,
    x: f32,
    w: f32,
    top: f32,
    height: f32,
    row_h: f32,
    row_step: f32,
    list_clip: palette.Rect,
) f32 {
    const index = @backingInt(section);
    const body: palette.Rect = .{ .x = list_clip.x, .y = top, .w = list_clip.w, .h = height };
    const clip = intersectRects(body, list_clip) orelse palette.Rect{ .x = body.x, .y = top, .w = 0, .h = 0 };
    list_body_clips[index] = clip;
    var y = top - list_scroll_y[index];
    for (rows, 0..) |row, row_index| {
        // Off-screen rows still register a focus stop (renderActivityRow),
        // so focusing one scrolls its own list to reveal it.
        renderActivityRow(state, row, .{ .x = x, .y = y, .w = w, .h = row_h }, clip, if (shortcuts) row_index else null, false);
        y += row_step;
    }
    renderSidebarOverflowScrollbar(state, clip, list_scroll_y[index], list_max_scroll_y[index]);
    return top + height;
}

pub fn resetListScrollForTest() void {
    list_scroll_y = @splat(0.0);
}

/// Scroll offset of one list body (tests).
pub fn listScrollForTest(section: ListSection) f32 {
    return list_scroll_y[@backingInt(section)];
}

/// Scrolling body rect of one list this frame; zero-sized when it has none.
pub fn listBodyForTest(section: ListSection) palette.Rect {
    return list_body_clips[@backingInt(section)];
}

pub fn listMaxScrollForTest(section: ListSection) f32 {
    return list_max_scroll_y[@backingInt(section)];
}

/// Platform mouse button id for right-click (`MouseButton.right`).
pub const palette_mouse_button_secondary: u8 = 3;

pub fn handlePaletteSecondaryMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool) bool {
    if (!down) return false;
    if (!rectContainsPoint(palette_sidebar_rect, x, y)) return false;

    var index = palette_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = palette_hits[index];
        if (!rectContainsPoint(hit.rect, x, y)) continue;

        switch (hit.kind) {
            .new_thread => {
                state.workspace_header_open_menu_open = false;
                state.sidebar_context_menu_anchor_x = x;
                state.sidebar_context_menu_anchor_y = y;
                sidebar_menu_anchor_row = hit.rect;
                state.sidebar_context_menu_project_index = hit.project_index;
                state.sidebar_context_menu_thread_index = 0;
                state.sidebar_context_menu_kind = .project_new_thread;
                state.sidebar_context_menu_open = true;
                sidebar_menu_key_index = null;
                sidebar_menu_key_visible = false;
                state.blurPaletteComposer();
                state.noteInteraction();
                state.markDirty();
                return true;
            },
            .workspace_switcher => {
                if (hit.project_index >= state.project_controller.projects.items.len) return true;
                state.workspace_header_open_menu_open = false;
                state.sidebar_context_menu_anchor_x = x;
                state.sidebar_context_menu_anchor_y = y;
                sidebar_menu_anchor_row = hit.rect;
                state.sidebar_context_menu_project_index = hit.project_index;
                state.sidebar_context_menu_thread_index = 0;
                state.sidebar_context_menu_kind = .project;
                state.sidebar_context_menu_open = true;
                sidebar_menu_key_index = null;
                sidebar_menu_key_visible = false;
                state.blurPaletteComposer();
                state.noteInteraction();
                state.markDirty();
                return true;
            },
            .activity_thread, .pin_thread => {
                if (hit.project_index < state.project_controller.projects.items.len and
                    hit.thread_index < state.project_controller.projects.items[hit.project_index].threads.items.len)
                {
                    state.workspace_header_open_menu_open = false;
                    state.sidebar_context_menu_anchor_x = x;
                    state.sidebar_context_menu_anchor_y = y;
                    sidebar_menu_anchor_row = hit.rect;
                    state.sidebar_context_menu_project_index = hit.project_index;
                    state.sidebar_context_menu_thread_index = hit.thread_index;
                    state.sidebar_context_menu_kind = .thread;
                    state.sidebar_context_menu_open = true;
                    sidebar_menu_key_index = null;
                    sidebar_menu_key_visible = false;
                    state.blurPaletteComposer();
                    state.noteInteraction();
                    state.markDirty();
                    return true;
                }
            },
            .open_pane, .open_pane_reorder => {
                if (openPaneChatThreadIndex(state, hit.project_index, @intCast(hit.thread_index))) |thread_index| {
                    state.workspace_header_open_menu_open = false;
                    state.sidebar_context_menu_anchor_x = x;
                    state.sidebar_context_menu_anchor_y = y;
                    sidebar_menu_anchor_row = hit.rect;
                    state.sidebar_context_menu_project_index = hit.project_index;
                    state.sidebar_context_menu_thread_index = thread_index;
                    state.sidebar_context_menu_kind = .thread;
                    state.sidebar_context_menu_open = true;
                    sidebar_menu_key_index = null;
                    sidebar_menu_key_visible = false;
                    state.blurPaletteComposer();
                    state.noteInteraction();
                    state.markDirty();
                    return true;
                }
            },
            else => {},
        }
    }
    return false;
}

pub fn renderFloatingDragPreview(state: *runtime.AppState) void {
    renderPaneRowDragOverlay(state);
    renderChatRowDragOverlay(state);
}

pub fn hasActiveThreadDrag() bool {
    return pane_row_drag.pending or pane_row_drag.active or chat_row_drag.pending or chat_row_drag.active;
}

/// True once a sidebar chat row is being dragged (past the click threshold).
pub fn chatRowDragActive() bool {
    return chat_row_drag.active;
}

/// Visual fixtures: hold a chat drag at (x, y), or clear it with null.
pub fn setChatDragForTest(state: *const runtime.AppState, chat: ?struct { project_index: usize, thread_index: usize }, x: f32, y: f32) void {
    chat_row_drag = .{};
    const c = chat orelse return;
    const id = state.project_controller.projects.items[c.project_index].threads.items[c.thread_index].local_thread_id;
    chat_row_drag = .{ .active = true, .hit = .{ .rect = .{}, .kind = .activity_thread, .project_index = c.project_index, .thread_index = c.thread_index }, .x = x, .y = y };
    @memcpy(chat_row_drag.local_thread_id[0..id.len], id);
    chat_row_drag.local_thread_id_len = id.len;
}

/// True from press on a chat row until release: motion belongs to the row.
pub fn chatRowDragHeld() bool {
    return chat_row_drag.pending or chat_row_drag.active;
}

/// Escape: drop the drag without placing the chat anywhere.
pub fn cancelThreadDrag(state: *runtime.AppState) bool {
    if (!chat_row_drag.active and !pane_row_drag.active) return false;
    chat_row_drag = .{};
    pane_row_drag = .{};
    pane_drop_valid = false;
    pane_drop_target_project = null;
    state.markDirty();
    return true;
}

pub fn finishThreadDragIfMouseReleased(state: *runtime.AppState, x: f32, y: f32, buttons: palette.event.ButtonState) bool {
    if (pane_row_drag.pending or pane_row_drag.active) {
        if (buttons.left) return false;
        return finishPaneRowDrag(state, x, y);
    }
    if (chat_row_drag.pending or chat_row_drag.active) {
        if (buttons.left) return false;
        return finishChatRowDrag(state, x, y);
    }
    return false;
}

fn startChatRowDrag(state: *runtime.AppState, hit: SidebarHit, x: f32, y: f32) void {
    if (hit.project_index >= state.project_controller.projects.items.len) return activatePaletteHit(state, hit);
    const project = &state.project_controller.projects.items[hit.project_index];
    if (hit.thread_index >= project.threads.items.len) return activatePaletteHit(state, hit);
    const id = project.threads.items[hit.thread_index].local_thread_id;
    chat_row_drag = .{ .pending = true, .hit = hit, .start_x = x, .start_y = y, .x = x, .y = y };
    if (id.len > chat_row_drag.local_thread_id.len) {
        // No stable identity to re-resolve: behave as a plain click.
        chat_row_drag = .{};
        return activatePaletteHit(state, hit);
    }
    @memcpy(chat_row_drag.local_thread_id[0..id.len], id);
    chat_row_drag.local_thread_id_len = id.len;
}

fn updateChatRowDrag(state: *runtime.AppState, x: f32, y: f32) void {
    if (!chat_row_drag.pending and !chat_row_drag.active) return;
    chat_row_drag.x = x;
    chat_row_drag.y = y;
    if (chat_row_drag.pending) {
        const dx = x - chat_row_drag.start_x;
        const dy = y - chat_row_drag.start_y;
        const threshold = theme.scaledUi(THREAD_DRAG_THRESHOLD_CSS);
        if (dx * dx + dy * dy < threshold * threshold) return;
        chat_row_drag.pending = false;
        chat_row_drag.active = true;
    }
    state.markDirty();
}

/// Index of the dragged chat now, by its durable id.
fn chatRowDragThreadIndex(state: *const runtime.AppState) ?usize {
    const project_index = chat_row_drag.hit.project_index;
    if (project_index >= state.project_controller.projects.items.len) return null;
    const id = chat_row_drag.local_thread_id[0..chat_row_drag.local_thread_id_len];
    for (state.project_controller.projects.items[project_index].threads.items, 0..) |thread, index| {
        if (std.mem.eql(u8, thread.local_thread_id, id)) return index;
    }
    return null;
}

fn finishChatRowDrag(state: *runtime.AppState, x: f32, y: f32) bool {
    const drag = chat_row_drag;
    if (!drag.active) {
        chat_row_drag = .{};
        activatePaletteHit(state, drag.hit);
        return true;
    }
    const thread_index = chatRowDragThreadIndex(state);
    chat_row_drag = .{};
    if (thread_index) |ti| {
        if (workspace_strip.chatDropTargetAt(drag.hit.project_index, x, y)) |target| {
            stepCompanionAsideFor(state, .activity_thread);
            if (state.companionMainViewActive()) state.closeCompanion();
            _ = state.dropChatIntoWorkspaceTab(drag.hit.project_index, ti, target.drop);
        }
    }
    state.markDirty();
    return true;
}

/// Drag feedback: every tab that accepts the chat gets a quiet accent
/// outline, the one under the pointer a filled highlight, and a ghost by the
/// pointer names the chat and what releasing will do.
fn renderChatRowDragOverlay(state: *runtime.AppState) void {
    if (!chat_row_drag.active) return;
    const project_index = chat_row_drag.hit.project_index;
    if (project_index >= state.project_controller.projects.items.len) return;
    const thread_index = chatRowDragThreadIndex(state) orelse return;
    const project = &state.project_controller.projects.items[project_index];

    const previous_z = state.palette_overlay_batch.setZIndex(THREAD_DRAG_FLOATING_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);

    const radius = theme.scaledUi(theme.ui.RADIUS_SM);
    const stroke = theme.ui.hairlineWidth();
    var candidate_buf: [64]palette.Rect = undefined;
    const candidates = workspace_strip.chatDropCandidateRects(project_index, &candidate_buf);
    for (candidates) |rect| {
        state.palette_overlay_batch.panel(state.allocator, theme.ui.snapEdges(rect), .{ .a = 0 }, paletteColor(theme.withAlpha(theme.accent(), 110)), radius, stroke) catch {};
    }
    const in_tui = state.threadIsOpenInTui(project_index, thread_index);
    const target = if (in_tui) null else workspace_strip.chatDropTargetAt(project_index, chat_row_drag.x, chat_row_drag.y);
    if (target) |t| {
        state.palette_overlay_batch.panel(state.allocator, theme.ui.snapEdges(t.rect), paletteColor(theme.withAlpha(theme.accent(), 48)), paletteColor(theme.accent()), radius, @max(stroke, @round(theme.scaledUi(1.5)))) catch {};
    }

    var action_buf: [160]u8 = undefined;
    const action: []const u8 = if (target) |t| switch (t.drop) {
        .tab => std.fmt.bufPrint(&action_buf, "Add to \u{201C}{s}\u{201D}", .{workspace_strip.utf8Prefix(t.label, 96)}) catch "Add to this tab",
        .new_tab => "Open in a new tab",
    } else if (in_tui)
        "Open it as a chat first to place it in a tab"
    else if (candidates.len > 0)
        "Drop on a tab, or on + for a new tab"
    else if (workspace_strip.dropProjectIndex() != null)
        "Tabs show another workspace"
    else
        "Turn on tabs to drop chats into them";

    const title = chatDisplayTitle(project.threads.items[thread_index].title);
    const font = theme.scaledUi(13.0);
    const meta_font = theme.scaledUi(11.5);
    const pad = theme.scaledUi(10.0);
    // Measured with the bold face (the wider one) so the title never clips.
    const w = @min(theme.scaledUi(300.0), @max(text_measure.textWidth(.ui_bold, font, title), text_measure.textWidth(.ui_bold, meta_font, action)) + pad * 2.0 + theme.scaledUi(6.0));
    const h = theme.scaledUi(44.0);
    const ghost: palette.Rect = .{ .x = chat_row_drag.x + theme.scaledUi(14.0), .y = chat_row_drag.y + theme.scaledUi(10.0), .w = w, .h = h };
    state.palette_overlay_batch.panel(state.allocator, theme.ui.snapEdges(ghost), paletteColor(theme.withAlpha(theme.COLOR_PANEL_ALT, 240)), paletteColor(if (target != null) theme.accent() else theme.borderMuted()), theme.scaledUi(8.0), stroke) catch {};
    queuePaletteText(state, .{ .x = ghost.x + pad, .y = ghost.y + theme.scaledUi(5.0), .w = w - pad * 2.0, .h = font * 1.3 }, title, paletteColor(theme.COLOR_WHITE), font, ghost);
    queuePaletteText(state, .{ .x = ghost.x + pad, .y = ghost.y + theme.scaledUi(23.0), .w = w - pad * 2.0, .h = meta_font * 1.3 }, action, paletteColor(if (target != null) theme.accent() else theme.COLOR_TEXT_MUTED), meta_font, ghost);
}

fn updatePaneRowDrag(state: *runtime.AppState, x: f32, y: f32) void {
    if (!pane_row_drag.pending and !pane_row_drag.active) return;
    pane_row_drag.x = x;
    pane_row_drag.y = y;
    if (pane_row_drag.pending) {
        const dx = x - pane_row_drag.start_x;
        const dy = y - pane_row_drag.start_y;
        const threshold = theme.scaledUi(THREAD_DRAG_THRESHOLD_CSS);
        if (dx * dx + dy * dy >= threshold * threshold) {
            pane_row_drag.pending = false;
            pane_row_drag.active = true;
        }
    }
    if (pane_row_drag.active) {
        if (!computePaneMoveTarget(state, x, y)) computePaneDropTarget(state, y);
    }
    state.markDirty();
}

/// A dragged chat row over another workspace's OPEN rows (All Workspaces
/// scope) targets that workspace. Returns true when a move target is set;
/// reorder is then off. The highlight spans the target's visible rows.
fn computePaneMoveTarget(state: *const runtime.AppState, x: f32, y: f32) bool {
    pane_drop_target_project = null;
    const source = pane_row_drag.project_index;
    if (openPaneChatThreadIndex(state, source, pane_row_drag.pane_id) == null) return false;
    var index = palette_hit_count;
    const target_hit = while (index > 0) {
        index -= 1;
        const hit = palette_hits[index];
        if (hit.project_index == source or !rectContainsPoint(hit.rect, x, y)) continue;
        if (hit.kind == .open_pane_reorder) break hit;
    } else return false;
    const target = target_hit.project_index;
    if (target >= state.project_controller.projects.items.len) return false;
    if (state.project_controller.projects.items[target].herdr_link != null) return false;
    if (open_rows_recency_sorted) {
        // Recency-interleaved rows: a union would span other workspaces'
        // rows, so highlight only the hovered target row.
        pane_drop_target_rect = target_hit.rect;
        pane_drop_target_project = target;
        pane_drop_valid = false;
        return true;
    }
    var bounds: ?palette.Rect = null;
    index = 0;
    while (index < palette_hit_count) : (index += 1) {
        const hit = palette_hits[index];
        if (hit.project_index != target or hit.kind != .open_pane_reorder) continue;
        bounds = if (bounds) |b| unionRects(b, hit.rect) else hit.rect;
    }
    pane_drop_target_rect = bounds orelse return false;
    pane_drop_target_project = target;
    pane_drop_valid = false;
    return true;
}

fn unionRects(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.w, b.x + b.w);
    const y1 = @max(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Finds the insertion slot among the visible rows of the dragged pane's
/// owning workspace. Attention-cluster duplicates are deliberately excluded.
fn computePaneDropTarget(state: *const runtime.AppState, y: f32) void {
    pane_drop_valid = false;
    // Recency order is not layout order; in-place reorder has no meaning there.
    if (open_rows_recency_sorted) return;
    if (pane_row_drag.project_index >= state.project_controller.projects.items.len) return;
    const layout = &state.project_controller.projects.items[pane_row_drag.project_index].workspace_layout;
    var index: usize = 0;
    while (index < palette_hit_count) : (index += 1) {
        const hit = palette_hits[index];
        if (hit.kind != .open_pane_reorder or hit.project_index != pane_row_drag.project_index) continue;
        const r = hit.rect;
        const row_index = layout.paneIndexById(@intCast(hit.thread_index)) orelse continue;
        pane_drop_line_rect = .{ .x = r.x, .y = r.y, .w = r.w, .h = theme.scaledUi(2.0) };
        if (y < r.y + r.h * 0.5) {
            pane_drop_before = row_index;
            pane_drop_valid = true;
            return;
        }
        pane_drop_before = row_index + 1;
        pane_drop_line_rect.y = r.y + r.h;
        pane_drop_valid = true;
    }
}

fn startPaneRowDrag(state: *runtime.AppState, project_index: usize, pane_id: native_state.WorkspacePaneId, x: f32, y: f32) void {
    if (project_index >= state.project_controller.projects.items.len) return;
    const layout = &state.project_controller.projects.items[project_index].workspace_layout;
    _ = layout.paneById(pane_id) orelse return;
    pane_drop_valid = false;
    pane_drop_target_project = null;
    pane_row_drag = .{
        .pending = true,
        .project_index = project_index,
        .pane_id = pane_id,
        .start_x = x,
        .start_y = y,
        .x = x,
        .y = y,
    };
    state.markDirty();
}

fn finishPaneRowDrag(state: *runtime.AppState, x: f32, y: f32) bool {
    _ = x;
    _ = y;
    const drag = pane_row_drag;
    pane_row_drag = .{};
    const move_target = pane_drop_target_project;
    pane_drop_target_project = null;

    if (!drag.active) {
        state.focusWorkspaceOpenPaneFromSidebar(drag.project_index, drag.pane_id);
    } else if (move_target) |target| {
        _ = state.moveChatPaneToProject(drag.project_index, drag.pane_id, target);
    } else if (pane_drop_valid) {
        _ = state.moveWorkspacePaneInSidebarOrder(drag.project_index, drag.pane_id, pane_drop_before);
    }
    pane_drop_valid = false;
    state.markDirty();
    return true;
}

// Renders the pane-row insertion marker and floating drag preview.
fn renderPaneRowDragOverlay(state: *runtime.AppState) void {
    if (!pane_row_drag.active) return;
    if (pane_row_drag.project_index >= state.project_controller.projects.items.len) return;
    const project = &state.project_controller.projects.items[pane_row_drag.project_index];
    const pane = project.workspace_layout.paneById(pane_row_drag.pane_id) orelse return;

    const previous_z = state.palette_overlay_batch.setZIndex(THREAD_DRAG_FLOATING_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);

    if (pane_drop_target_project != null) {
        const radius = theme.scaledUi(6.0);
        queuePaletteRoundedRect(state, pane_drop_target_rect, paletteColor(theme.withAlpha(theme.COLOR_GREEN, 40)), radius);
        queuePaletteBorder(state, pane_drop_target_rect, paletteColor(theme.COLOR_GREEN), radius, theme.scaledUi(1.5));
    } else if (pane_drop_valid) {
        queuePaletteRoundedRect(state, .{
            .x = pane_drop_line_rect.x,
            .y = pane_drop_line_rect.y - pane_drop_line_rect.h * 0.5,
            .w = pane_drop_line_rect.w,
            .h = pane_drop_line_rect.h,
        }, paletteColor(theme.COLOR_GREEN), pane_drop_line_rect.h * 0.5);
    }

    const w = theme.scaledUi(200.0);
    const h = theme.scaledUi(30.0);
    const rect: palette.Rect = .{
        .x = pane_row_drag.x + theme.scaledUi(12.0),
        .y = pane_row_drag.y + theme.scaledUi(8.0),
        .w = w,
        .h = h,
    };
    queuePaletteRoundedRect(state, rect, paletteColor(theme.withAlpha(theme.COLOR_PANEL_ALT, 232)), theme.scaledUi(8.0));
    queuePaletteBorder(state, rect, paletteColor(theme.withAlpha(theme.COLOR_GREEN, 180)), theme.scaledUi(8.0), theme.scaledUi(1.0));
    const font = theme.scaledUi(13.5);
    var term_title_buf: TerminalTitleBuffer = undefined;
    queuePaletteText(state, .{
        .x = rect.x + theme.scaledUi(12.0),
        .y = rect.y + (rect.h - font * 1.25) * 0.5,
        .w = rect.w - theme.scaledUi(20.0),
        .h = font * 1.25,
    }, paneTitle(state, pane_row_drag.project_index, project, pane, &term_title_buf), paletteColor(theme.COLOR_WHITE), font, rect);
}

/// Placeholder title the daemon, CLI and client_core store for an untitled
/// chat. Kept as-is in storage for compatibility; drawn in sentence case.
const STORED_NEW_CHAT_TITLE = "New Chat";

/// Chat title as drawn in the rail, tabs, tooltips and drag preview: the
/// stored "New Chat" placeholder reads "New chat" (as the chat header
/// shows it); every other title is unchanged.
pub fn chatDisplayTitle(title: []const u8) []const u8 {
    return if (std.mem.eql(u8, title, STORED_NEW_CHAT_TITLE)) "New chat" else title;
}

test "chat display title sentence-cases only the stored placeholder" {
    try std.testing.expectEqualStrings("New chat", chatDisplayTitle("New Chat"));
    try std.testing.expectEqualStrings("New Chat ideas", chatDisplayTitle("New Chat ideas"));
    try std.testing.expectEqualStrings("new chat", chatDisplayTitle("new chat"));
    try std.testing.expectEqualStrings("Fix sidebar", chatDisplayTitle("Fix sidebar"));
}

/// Scratch for `Dock.activeProcessLabel`, sized to its buffer contract.
pub const TerminalTitleBuffer = [96]u8;

/// Short human label for a pane, shared by the sidebar rows, the pane drag
/// ghost, and the workspace tab strip: thread title, terminal title, or
/// browser tab title, with a kind-named fallback. `term_title_buf` backs the
/// terminal's live-process label when no surface title is set.
pub fn paneTitle(
    state: *const runtime.AppState,
    project_index: usize,
    project: *const native_state.Project,
    pane: *const native_state.WorkspacePane,
    term_title_buf: *TerminalTitleBuffer,
) []const u8 {
    return switch (pane.ref) {
        .chat => |ref| if (ref.thread_index < project.threads.items.len) chatDisplayTitle(project.threads.items[ref.thread_index].title) else "Chat",
        .terminal => |ref| terminalPaneTitle(state, project_index, ref.dock_id, term_title_buf),
        .browser => browserPaneTitle(pane),
        .file => |ref| std.fs.path.basename(ref.path),
    };
}

/// Terminal pane label, the one naming rule for every surface that names a
/// terminal (sidebar rows, tab strip, drag ghost, pane header). A plain
/// terminal reads "<shell> · <cwd basename>" (or the user's tab rename),
/// with " (2)", " (3)"… on later terminals of the same workspace that would
/// otherwise share the name. An agent TUI keeps its session title (notify
/// hook, pinned/OSC title), which says more than the shell name.
pub fn terminalPaneTitle(
    state: *const runtime.AppState,
    project_index: usize,
    dock_id: u32,
    term_title_buf: *TerminalTitleBuffer,
) []const u8 {
    if (plainTerminalName(state, project_index, dock_id, term_title_buf)) |base| {
        const ordinal = plainTerminalNameOrdinal(state, project_index, dock_id, base);
        return withDuplicateOrdinal(term_title_buf, base.len, ordinal);
    }
    const title = blk: {
        if (state.projectTerminalSurface(project_index, dock_id)) |s| if (s.title.len > 0) break :blk s.title;
        if (state.projectTerminalDock(project_index, dock_id)) |dock| {
            const live = dock.activeProcessLabel(term_title_buf);
            if (live.len > 0) break :blk live;
        }
        break :blk "Terminal";
    };
    // Agents (e.g. Claude Code) prefix their title with a symbol marker like
    // "✳" the UI font can't render; drop it so it doesn't show as a tofu box.
    return stripLeadingTitleSymbols(title);
}

/// Base name of a plain (non-agent) terminal written into `buf`: the user's
/// tab rename, else "<program> · <cwd basename>": the foreground program
/// while one runs, else (idle shell: the engine reports no foreground
/// process) the shell the terminal was launched with. Null for agent TUIs.
fn plainTerminalName(
    state: *const runtime.AppState,
    project_index: usize,
    dock_id: u32,
    buf: *TerminalTitleBuffer,
) ?[]const u8 {
    const dock = state.projectTerminalDock(project_index, dock_id) orelse return null;
    const surface = state.projectTerminalSurface(project_index, dock_id);
    var comm_buf: TerminalTitleBuffer = undefined;
    const process = dock.activeForegroundProcessName(&comm_buf);
    if (terminalAgentProviderForMetadata(if (surface) |s| s.provider else null, process, dock.activeTabPinnedProvider()) != null) return null;
    if (dock.activeTabConst()) |tab| if (tab.title) |renamed| {
        if (renamed.len > 0) return copyInto(buf, renamed);
    };
    const shell = process orelse launchProfileShellName(dock.launch_profile.kind, dock.launch_profile.command, dock.launch_profile.label, loginShellPath());
    const cwd = if (dock.cwd) |path| std.fs.path.basename(path) else "";
    return formatTerminalName(buf, shell, cwd);
}

/// Resolved once: the environment does not change under a running Verde.
var login_shell_cache: ?[]const u8 = null;

/// The login shell the terminal engine launches for shell profiles — the
/// same rule as `defaultInteractiveShell` in terminal.zig (`$SHELL`, else
/// the platform default). Cached after the first call, so naming terminals
/// every frame costs no environment scan.
fn loginShellPath() []const u8 {
    if (login_shell_cache) |cached| return cached;
    const resolved = blk: {
        if (std.c.getenv("SHELL")) |shell_ptr| {
            const shell = std.mem.span(shell_ptr);
            if (shell.len > 0) break :blk shell;
        }
        break :blk switch (builtin.os.tag) {
            .macos => "/bin/zsh",
            .windows => "cmd.exe",
            else => "/bin/bash",
        };
    };
    login_shell_cache = resolved;
    return resolved;
}

/// Program name for a terminal whose foreground process is unknown (not
/// yet started, or a platform without /proc): the login shell's basename
/// for shell profiles, a custom profile's command, the agent CLI for agent
/// profiles; the profile label or "Terminal" only as a last resort.
fn launchProfileShellName(kind: TerminalLaunchKind, command: []const []const u8, label: []const u8, login_shell: []const u8) []const u8 {
    const program = switch (kind) {
        .shell => login_shell,
        .custom => if (command.len > 0) command[0] else "",
        else => @tagName(kind),
    };
    const name = std.fs.path.basename(program);
    if (name.len > 0) return name;
    return if (label.len > 0) label else "Terminal";
}

test "terminal name falls back to the shell basename, not \"Terminal\"" {
    try std.testing.expectEqualStrings("fish", launchProfileShellName(.shell, &.{}, "", "/usr/bin/fish"));
    try std.testing.expectEqualStrings("nu", launchProfileShellName(.custom, &.{ "/opt/bin/nu", "-l" }, "Nushell", "/bin/bash"));
    try std.testing.expectEqualStrings("Mine", launchProfileShellName(.custom, &.{}, "Mine", "/bin/bash"));
    try std.testing.expectEqualStrings("claude", launchProfileShellName(.claude, &.{}, "", "/bin/bash"));
    try std.testing.expectEqualStrings("Terminal", launchProfileShellName(.custom, &.{}, "", "/bin/bash"));
}

/// "<shell> · <cwd>" (or just the shell without a cwd), truncated to `buf`.
fn formatTerminalName(buf: []u8, shell: []const u8, cwd: []const u8) []const u8 {
    if (cwd.len == 0) return copyInto(buf, shell);
    return std.fmt.bufPrint(buf, "{s} · {s}", .{ shell, cwd }) catch copyInto(buf, shell);
}

fn copyInto(buf: []u8, value: []const u8) []const u8 {
    var len = @min(value.len, buf.len);
    // Never split a UTF-8 sequence when the value is longer than the buffer.
    while (len < value.len and len > 0 and (value[len] & 0xC0) == 0x80) len -= 1;
    @memcpy(buf[0..len], value[0..len]);
    return buf[0..len];
}

/// 1-based position of `dock_id` among the workspace's plain terminals named
/// `base`, in pane order; the first keeps the bare name.
fn plainTerminalNameOrdinal(state: *const runtime.AppState, project_index: usize, dock_id: u32, base: []const u8) usize {
    if (project_index >= state.project_controller.projects.items.len) return 1;
    const layout = &state.project_controller.projects.items[project_index].workspace_layout;
    var ordinal: usize = 1;
    for (layout.panes.items) |*pane| {
        const ref = switch (pane.ref) {
            .terminal => |terminal_ref| terminal_ref,
            else => continue,
        };
        if (ref.dock_id == dock_id) break;
        var other_buf: TerminalTitleBuffer = undefined;
        const other = plainTerminalName(state, project_index, ref.dock_id, &other_buf) orelse continue;
        if (std.mem.eql(u8, other, base)) ordinal += 1;
    }
    return ordinal;
}

/// Appends " (N)" to the `base_len`-byte name already in `buf` for N ≥ 2,
/// shortening the name (on a UTF-8 boundary) when the suffix would not fit.
fn withDuplicateOrdinal(buf: *TerminalTitleBuffer, base_len: usize, ordinal: usize) []const u8 {
    if (ordinal < 2) return buf[0..base_len];
    var suffix_buf: [16]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, " ({d})", .{ordinal}) catch return buf[0..base_len];
    var keep = @min(base_len, buf.len - suffix.len);
    while (keep < base_len and keep > 0 and (buf[keep] & 0xC0) == 0x80) keep -= 1;
    @memcpy(buf[keep .. keep + suffix.len], suffix);
    return buf[0 .. keep + suffix.len];
}

test "terminal names: shell · cwd with a duplicate ordinal" {
    var buf: TerminalTitleBuffer = undefined;
    const base = formatTerminalName(&buf, "fish", "verde_workspace");
    try std.testing.expectEqualStrings("fish · verde_workspace", base);
    try std.testing.expectEqualStrings("fish · verde_workspace", withDuplicateOrdinal(&buf, base.len, 1));
    const again = formatTerminalName(&buf, "fish", "verde_workspace");
    try std.testing.expectEqualStrings("fish · verde_workspace (2)", withDuplicateOrdinal(&buf, again.len, 2));
    try std.testing.expectEqualStrings("Terminal", formatTerminalName(&buf, "Terminal", ""));
    // A name that fills the buffer gives up its tail to the suffix.
    const long = @as([120]u8, @splat('a'));
    const clipped = formatTerminalName(&buf, &long, "");
    try std.testing.expectEqual(buf.len, clipped.len);
    const suffixed = withDuplicateOrdinal(&buf, clipped.len, 3);
    try std.testing.expectEqual(buf.len, suffixed.len);
    try std.testing.expect(std.mem.endsWith(u8, suffixed, " (3)"));
}

fn handleSidebarContextMenuPrimary(state: *runtime.AppState, x: f32, y: f32) bool {
    if (!state.sidebar_context_menu_open) return false;

    if (rectContainsPoint(sidebar_menu_panel_rect, x, y)) {
        var idx = sidebar_menu_row_count;
        while (idx > 0) {
            idx -= 1;
            if (!rectContainsPoint(sidebar_menu_row_rects[idx], x, y)) continue;
            activateSidebarContextMenuRow(state, idx);
            return true;
        }
    }

    closeSidebarContextMenuFromUi(state);
    return true;
}

fn closeSidebarContextMenuFromUi(state: *runtime.AppState) void {
    sidebar_menu_key_index = null;
    sidebar_menu_key_visible = false;
    state.closeSidebarContextMenu();
    state.workspace_header_open_menu_open = false;
}

/// Runs one context-menu row (click, Enter or Space) and closes the menu.
/// Disabled rows only close it.
fn activateSidebarContextMenuRow(state: *runtime.AppState, idx: usize) void {
    if (idx >= sidebar_menu_row_count) return;
    const pi = state.sidebar_context_menu_project_index;
    const ti = state.sidebar_context_menu_thread_index;
    const enabled = sidebar_menu_row_enabled[idx];
    const action = sidebar_menu_row_actions[idx];
    closeSidebarContextMenuFromUi(state);
    if (!enabled) return;
    state.blurPaletteComposer();
    state.noteInteraction();
    switch (action) {
        .workspace_new_chat => {
            if (pi < state.project_controller.projects.items.len) state.createThreadForProject(pi);
        },
        .workspace_open_codex_tui => _ = state.openAgentTui(pi, .codex) catch false,
        .workspace_open_terminal => _ = state.openTerminalPaneForProjectIndex(pi),
        .workspace_herdr_handoff => state.handoffProjectToLocalHerdrFromUi(pi),
        .workspace_herdr_focus_terminal => _ = state.focusProjectHerdrAttachTerminal(pi),
        .workspace_herdr_unlink => state.unlinkProjectHerdrFromUi(pi),
        .workspace_rename => state.beginProjectRename(pi),
        .workspace_open_settings => state.openWorkspaceSettingsForProject(pi),
        .workspace_import_codex => state.beginThreadImport(pi, .codex),
        .workspace_import_opencode => state.beginThreadImport(pi, .opencode),
        .workspace_import_claude => state.beginThreadImport(pi, .claude),
        .workspace_archive => state.closeProjectAtIndex(pi),
        .thread_toggle_pin => {
            if (pi < state.project_controller.projects.items.len) {
                const project = &state.project_controller.projects.items[pi];
                if (ti < project.threads.items.len) {
                    _ = state.toggleSidebarThreadPinned(project.id, project.threads.items[ti].local_thread_id);
                }
            }
        },
        .thread_open_tui => state.openThreadInTui(pi, ti),
        .thread_open_chat => state.openThreadInChat(pi, ti),
        .thread_rename => state.beginThreadRename(pi, ti),
        .thread_regenerate_title => state.regenerateThreadTitleAtIndex(pi, ti),
        .thread_sync => state.syncThreadFromProvider(pi, ti),
        .thread_handoff => {
            if (pi < state.project_controller.projects.items.len) {
                for (state.project_controller.projects.items[pi].workspace_layout.panes.items) |pane| {
                    switch (pane.ref) {
                        .chat => |ref| if (ref.thread_index == ti) {
                            state.beginThreadHandoff(pi, ti, pane.id);
                            break;
                        },
                        else => {},
                    }
                }
            }
        },
        .thread_close_pane => if (threadPaneId(state, pi, ti)) |pane_id| {
            _ = state.closeWorkspacePane(pi, pane_id);
        },
        // Keyboard-reachable equivalents of dragging the row onto the strip.
        .thread_open_new_tab => {
            if (state.companionMainViewActive()) state.closeCompanion();
            _ = state.dropChatIntoWorkspaceTab(pi, ti, .new_tab);
        },
        .thread_add_to_current_tab => if (currentTabForChatDrop(state, pi)) |tab_id| {
            if (state.companionMainViewActive()) state.closeCompanion();
            _ = state.dropChatIntoWorkspaceTab(pi, ti, .{ .tab = tab_id });
        },
        // Top-bar tab menu: `ti` is the tab id.
        .tab_new_chat, .tab_new_terminal => {
            if (state.companionMainViewActive()) state.closeCompanion();
            if (!state.openPaneInWorkspaceTab(pi, @intCast(ti), if (action == .tab_new_chat) .chat else .terminal))
                state.setSidebarNotice("Couldn't add a pane to that tab.");
        },
        .tab_close => _ = state.closeWorkspaceTab(pi, @intCast(ti)),
        .file_open, .file_open_right, .file_open_below, .file_open_new_tab, .file_open_side_panel, .file_open_external => {
            const path = file_menu_path_buf[0..file_menu_path_len];
            if (state.companionMainViewActive() and action != .file_open_external and action != .file_open_side_panel) state.closeCompanion();
            switch (action) {
                .file_open => state.openFileInViewerWith(path, .auto),
                .file_open_right => state.openFileInViewerWith(path, .split_right),
                .file_open_below => state.openFileInViewerWith(path, .split_down),
                .file_open_new_tab => state.openFileInViewerWith(path, .new_tab),
                .file_open_side_panel => state.openFileInSidePanel(path),
                .file_open_external => state.openFilePathExternally(path),
                else => unreachable,
            }
        },
    }
}

/// The active tab of workspace `pi` when the strip shows that workspace.
fn currentTabForChatDrop(state: *const runtime.AppState, pi: usize) ?runtime.workspace_tabs.WorkspaceTabId {
    if (!workspace_strip.isVisible(state)) return null;
    if (state.contextWorkspaceIndex() != pi) return null;
    if (pi >= state.project_controller.projects.items.len) return null;
    return runtime.workspace_tabs.focusedTabId(&state.project_controller.projects.items[pi].workspace_layout);
}

/// Keyboard for the open sidebar context menu (workspace and chat rows):
/// Up/Down and Tab/Shift+Tab move a visible highlight over enabled rows
/// (wrapping), Home/End jump, Enter/Space activate, Escape closes. While the
/// menu is open it is the topmost layer, so every key is consumed.
pub fn handleContextMenuKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!state.sidebar_context_menu_open) return false;
    if (!event.down) return true;
    switch (event.key) {
        .escape => closeSidebarContextMenuFromUi(state),
        .up => moveSidebarContextMenuKeyIndex(state, -1),
        .down => moveSidebarContextMenuKeyIndex(state, 1),
        .tab => moveSidebarContextMenuKeyIndex(state, if (event.mod.shift) -1 else 1),
        .home => {
            sidebar_menu_key_index = null;
            moveSidebarContextMenuKeyIndex(state, 1);
        },
        .end => {
            sidebar_menu_key_index = null;
            moveSidebarContextMenuKeyIndex(state, -1);
        },
        .@"return", .kp_enter, .space => if (sidebar_menu_key_index) |idx| activateSidebarContextMenuRow(state, idx),
        else => {},
    }
    return true;
}

fn moveSidebarContextMenuKeyIndex(state: *runtime.AppState, delta: i32) void {
    sidebar_menu_key_visible = true;
    sidebar_menu_key_index = nextEnabledMenuRow(sidebar_menu_row_enabled[0..sidebar_menu_row_count], sidebar_menu_key_index, delta);
    state.markDirty();
}

/// Next enabled row from `current` in direction `delta`, wrapping. With no
/// current row, Down starts at the first enabled row and Up at the last.
fn nextEnabledMenuRow(enabled: []const bool, current: ?usize, delta: i32) ?usize {
    const count = enabled.len;
    if (count == 0) return null;
    var index: usize = if (current) |c| @min(c, count - 1) else if (delta > 0) count - 1 else 0;
    var steps: usize = 0;
    while (steps < count) : (steps += 1) {
        index = if (delta > 0) (index + 1) % count else (index + count - 1) % count;
        if (enabled[index]) return index;
    }
    return null;
}

test "sidebar context menu keyboard skips disabled rows and wraps" {
    const rows = [_]bool{ true, false, true, true };
    try std.testing.expectEqual(@as(?usize, 0), nextEnabledMenuRow(&rows, null, 1));
    try std.testing.expectEqual(@as(?usize, 3), nextEnabledMenuRow(&rows, null, -1));
    try std.testing.expectEqual(@as(?usize, 2), nextEnabledMenuRow(&rows, 0, 1));
    try std.testing.expectEqual(@as(?usize, 0), nextEnabledMenuRow(&rows, 3, 1));
    try std.testing.expectEqual(@as(?usize, 0), nextEnabledMenuRow(&rows, 2, -1));
    try std.testing.expectEqual(@as(?usize, null), nextEnabledMenuRow(&[_]bool{ false, false }, null, 1));
}

fn appendSidebarContextMenuRow(action: SidebarContextMenuAction, enabled: bool, label: []const u8) void {
    if (sidebar_menu_row_count >= sidebar_menu_row_rects.len) return;
    sidebar_menu_row_actions[sidebar_menu_row_count] = action;
    sidebar_menu_row_enabled[sidebar_menu_row_count] = enabled;
    sidebar_menu_row_labels[sidebar_menu_row_count] = label;
    sidebar_menu_row_count += 1;
}

/// Leading codicon for a context-menu action; glyphs match the pane and
/// terminal menus (comment = chat, terminal, edit = rename, close).
fn sidebarMenuActionGlyph(action: SidebarContextMenuAction) []const u8 {
    return switch (action) {
        .thread_toggle_pin => NF_COD_PINNED,
        .workspace_new_chat, .thread_open_chat => "\u{EA6B}", // comment
        .workspace_open_codex_tui, .workspace_open_terminal, .workspace_herdr_focus_terminal, .thread_open_tui => NF_COD_TERMINAL,
        .workspace_herdr_handoff => "\u{EAC3}", // cloud-upload
        .workspace_herdr_unlink => "\u{EA7A}", // device-desktop
        .workspace_rename, .thread_rename => "\u{EA73}", // edit
        .workspace_open_settings => "\u{EB51}", // gear
        .workspace_import_codex, .workspace_import_opencode, .workspace_import_claude => "\u{EA82}", // history
        .thread_regenerate_title => "\u{EB37}", // refresh
        .thread_sync => "\u{EA77}", // sync
        .thread_handoff => "\u{EA9C}", // arrow-right
        .thread_open_new_tab => NF_COD_ADD,
        .thread_add_to_current_tab => "\u{EB57}", // split-vertical
        .tab_new_chat => "\u{EA6B}", // comment
        .file_open => "\u{EA7B}", // file
        .file_open_right => "\u{EB56}", // split-horizontal (side by side)
        .file_open_below => "\u{EB57}", // split-vertical (stacked)
        .file_open_new_tab => NF_COD_ADD,
        .file_open_side_panel => "\u{EBF4}", // layout-sidebar-right
        .file_open_external => "\u{EB14}", // link-external
        .tab_new_terminal => NF_COD_TERMINAL,
        .workspace_archive, .thread_close_pane, .tab_close => NF_COD_CLOSE,
    };
}

/// Close actions get the danger colour and a separator above them.
fn sidebarMenuActionDestructive(action: SidebarContextMenuAction) bool {
    return switch (action) {
        .thread_close_pane, .workspace_archive, .tab_close => true,
        else => false,
    };
}

fn openTuiLabel(provider: Provider) []const u8 {
    return switch (provider) {
        .codex => "Open in TUI: Codex",
        .opencode => "Open in TUI: OpenCode",
        .claude => "Open in TUI: Claude",
        .cursor => "Open in TUI: Cursor",
        .pi => "Open in TUI: Pi",
        .fx => "Open in TUI: FX",
        .antigravity => "Open in TUI: Antigravity",
        .grok => "Open in TUI: Grok",
        .muse => "Open in TUI: Muse",
        .custom_acp => "Open in TUI",
    };
}

/// Gap between the right-clicked row and its context menu.
const CONTEXT_MENU_ANCHOR_GAP_CSS: f32 = 4.0;

/// Top-left of a context menu opened from `row` (at cursor x): just below
/// the row, flipped above it when it would run off the bottom of `bounds`,
/// and clamped inside `bounds` (inset by `pad`) as a last resort. Without an
/// anchor row the menu opens at the cursor.
fn contextMenuOrigin(
    cursor_x: f32,
    cursor_y: f32,
    row: ?palette.Rect,
    menu_w: f32,
    menu_h: f32,
    bounds: palette.Rect,
    pad: f32,
    gap: f32,
) struct { x: f32, y: f32 } {
    const top = bounds.y + pad;
    const bottom = bounds.y + bounds.h - pad;
    var y = cursor_y;
    if (row) |r| {
        y = r.y + r.h + gap;
        if (y + menu_h > bottom) {
            const above = r.y - gap - menu_h;
            if (above >= top) y = above;
        }
    }
    return .{
        .x = theme.clampf(cursor_x, bounds.x + pad, bounds.x + bounds.w - menu_w - pad),
        .y = theme.clampf(y, top, bottom - menu_h),
    };
}

test "context menu opens below its row and flips above near the bottom" {
    const bounds: palette.Rect = .{ .x = 0, .y = 0, .w = 300, .h = 600 };
    const row: palette.Rect = .{ .x = 10, .y = 100, .w = 280, .h = 36 };
    const below = contextMenuOrigin(50, 118, row, 200, 150, bounds, 6, 4);
    try std.testing.expectEqual(@as(f32, 140), below.y);
    try std.testing.expectEqual(@as(f32, 50), below.x);
    const low_row: palette.Rect = .{ .x = 10, .y = 500, .w = 280, .h = 36 };
    const above = contextMenuOrigin(250, 518, low_row, 200, 150, bounds, 6, 4);
    try std.testing.expectEqual(@as(f32, 346), above.y);
    try std.testing.expectEqual(@as(f32, 94), above.x);
    const at_cursor = contextMenuOrigin(50, 118, null, 200, 150, bounds, 6, 4);
    try std.testing.expectEqual(@as(f32, 118), at_cursor.y);
}

fn populateSidebarContextMenuRows(state: *runtime.AppState) void {
    sidebar_menu_row_count = 0;
    switch (state.sidebar_context_menu_kind) {
        .none => return,
        .project => {
            const pi = state.sidebar_context_menu_project_index;
            const herdr_link = if (pi < state.project_controller.projects.items.len) state.project_controller.projects.items[pi].herdr_link else null;
            appendSidebarContextMenuRow(.workspace_new_chat, true, "Start a new chat");
            appendSidebarContextMenuRow(.workspace_open_codex_tui, pi < state.project_controller.projects.items.len, "Open Codex TUI");
            appendSidebarContextMenuRow(.workspace_open_terminal, pi < state.project_controller.projects.items.len, "Open terminal");
            if (herdr_link) |link| {
                appendSidebarContextMenuRow(.workspace_herdr_focus_terminal, pi < state.project_controller.projects.items.len, if (link.attach_dock_id != null) "Focus Herdr terminal" else "Open Herdr terminal");
                appendSidebarContextMenuRow(.workspace_herdr_handoff, pi < state.project_controller.projects.items.len, "Refresh Herdr handoff");
                appendSidebarContextMenuRow(.workspace_herdr_unlink, pi < state.project_controller.projects.items.len, "Run locally (unlink Herdr)");
            } else {
                appendSidebarContextMenuRow(.workspace_herdr_handoff, pi < state.project_controller.projects.items.len, "Handoff to Herdr");
            }
            appendSidebarContextMenuRow(.workspace_rename, true, "Rename workspace");
            appendSidebarContextMenuRow(.workspace_open_settings, pi < state.project_controller.projects.items.len, "Workspace settings");
            appendSidebarContextMenuRow(.workspace_import_codex, true, "Import Codex thread");
            appendSidebarContextMenuRow(.workspace_import_opencode, true, "Import OpenCode thread");
            appendSidebarContextMenuRow(.workspace_import_claude, true, "Import Claude thread");
            var busy = false;
            if (pi < state.project_controller.projects.items.len) {
                for (state.project_controller.projects.items[pi].threads.items) |*th| {
                    if (th.isSendPendingForUi()) {
                        busy = true;
                        break;
                    }
                }
            }
            appendSidebarContextMenuRow(.workspace_archive, !busy, "Close workspace");
        },
        .project_new_thread => {
            const pi = state.sidebar_context_menu_project_index;
            appendSidebarContextMenuRow(.workspace_new_chat, pi < state.project_controller.projects.items.len, "Start a new chat");
            appendSidebarContextMenuRow(.workspace_open_codex_tui, pi < state.project_controller.projects.items.len, "Open Codex TUI");
        },
        .thread => {
            const pi = state.sidebar_context_menu_project_index;
            const ti = state.sidebar_context_menu_thread_index;
            var can_sync = false;
            var can_regenerate_title = false;
            var can_handoff = true;
            var provider: Provider = .opencode;
            var in_tui = false;
            var is_pinned = false;
            if (pi < state.project_controller.projects.items.len) {
                const proj = state.project_controller.projects.items[pi];
                if (ti < proj.threads.items.len) {
                    const th = proj.threads.items[ti];
                    can_sync = th.provider_thread_id != null and !th.isSendPendingForUi();
                    can_regenerate_title = state.canRegenerateThreadTitle(pi, ti);
                    can_handoff = !th.isSendPendingForUi();
                    provider = th.provider;
                    in_tui = state.threadIsOpenInTui(pi, ti);
                    is_pinned = state.isSidebarThreadPinned(proj.id, th.local_thread_id);
                }
            }
            appendSidebarContextMenuRow(.thread_toggle_pin, true, if (is_pinned) "Unpin from sidebar" else "Pin to sidebar");
            appendSidebarContextMenuRow(.thread_rename, true, "Rename chat");
            appendSidebarContextMenuRow(.thread_regenerate_title, can_regenerate_title, "Regenerate title");
            appendSidebarContextMenuRow(.thread_sync, can_sync, "Sync thread");
            appendSidebarContextMenuRow(.thread_handoff, can_handoff, "Handoff to another agent");
            if (in_tui) {
                appendSidebarContextMenuRow(.thread_open_chat, true, "Open as chat");
            } else {
                appendSidebarContextMenuRow(.thread_open_tui, can_sync, openTuiLabel(provider));
            }
            // Tabspace placement (the keyboard path for dragging onto the strip).
            if (workspace_strip.isVisible(state) and state.contextWorkspaceIndex() == pi and !in_tui) {
                appendSidebarContextMenuRow(.thread_open_new_tab, true, "Open in new tab");
                const current_tab = currentTabForChatDrop(state, pi);
                const already_there = if (current_tab) |tab_id| blk: {
                    const pane_id = threadPaneId(state, pi, ti) orelse break :blk false;
                    break :blk runtime.workspace_tabs.tabIdForPane(&state.project_controller.projects.items[pi].workspace_layout, pane_id) == tab_id;
                } else false;
                appendSidebarContextMenuRow(.thread_add_to_current_tab, current_tab != null and !already_there, "Add to current tab");
            }
            // No pane-layout controls in the activity sidebar when the top tab strip is active.
            if (!workspace_strip.isVisible(state)) {
                appendSidebarContextMenuRow(.thread_close_pane, threadPaneId(state, pi, ti) != null, "Close pane");
            }
        },
        .workspace_tab => {
            const pi = state.sidebar_context_menu_project_index;
            const ok = pi < state.project_controller.projects.items.len;
            appendSidebarContextMenuRow(.tab_new_chat, ok, "New chat in this tab");
            appendSidebarContextMenuRow(.tab_new_terminal, ok, "New terminal in this tab");
            appendSidebarContextMenuRow(.tab_close, ok, "Close tab");
        },
        .file => {
            appendSidebarContextMenuRow(.file_open, true, "Open");
            appendSidebarContextMenuRow(.file_open_right, true, "Open to the right");
            appendSidebarContextMenuRow(.file_open_below, true, "Open below");
            appendSidebarContextMenuRow(.file_open_new_tab, true, "Open in new tab");
            appendSidebarContextMenuRow(.file_open_side_panel, true, "Open in side panel");
            appendSidebarContextMenuRow(.file_open_external, true, "Open externally");
        },
    }
}

fn renderSidebarContextMenu(state: *runtime.AppState, sidebar_rect: palette.Rect) void {
    if (!state.sidebar_context_menu_open) return;

    const pad = theme.scaledUi(6.0);
    const menu_w = theme.scaledUi(248.0);
    const menu_pad = theme.scaledUi(context_menu.PAD_UI);
    const menu_row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);

    populateSidebarContextMenuRows(state);

    if (sidebar_menu_row_count == 0) return;

    const previous_z = state.palette_overlay_batch.setZIndex(SIDEBAR_CONTEXT_MENU_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);

    // Destructive actions sit after a separator, in the danger colour.
    const separator_h = theme.scaledUi(context_menu.SEPARATOR_HEIGHT_UI);
    var separator_count: f32 = 0.0;
    for (sidebar_menu_row_actions[0..sidebar_menu_row_count], 0..) |action, ri| {
        if (ri > 0 and sidebarMenuActionDestructive(action)) separator_count += 1.0;
    }
    const menu_h = menu_pad * 2.0 + @as(f32, @floatFromInt(sidebar_menu_row_count)) * menu_row_h + separator_count * separator_h;
    const origin = contextMenuOrigin(
        state.sidebar_context_menu_anchor_x,
        state.sidebar_context_menu_anchor_y,
        sidebar_menu_anchor_row,
        menu_w,
        menu_h,
        if (state.sidebar_context_menu_kind == .workspace_tab or state.sidebar_context_menu_kind == .file) tab_menu_bounds else sidebar_rect,
        pad,
        theme.scaledUi(CONTEXT_MENU_ANCHOR_GAP_CSS),
    );

    sidebar_menu_panel_rect = context_menu.queuePanel(state, .{ .x = origin.x, .y = origin.y, .w = menu_w, .h = menu_h });
    const clip = sidebar_menu_panel_rect;

    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const mouse_ok = state.transcript_controller.palette_mouse_in_workspace;

    var ry = sidebar_menu_panel_rect.y + menu_pad;
    var ri: usize = 0;
    while (ri < sidebar_menu_row_count) : (ri += 1) {
        const destructive = sidebarMenuActionDestructive(sidebar_menu_row_actions[ri]);
        if (ri > 0 and destructive) {
            context_menu.queueSeparator(state, sidebar_menu_panel_rect.x + menu_pad, ry, sidebar_menu_panel_rect.w - menu_pad * 2.0);
            ry += separator_h;
        }
        const rr: palette.Rect = .{
            .x = sidebar_menu_panel_rect.x + menu_pad,
            .y = ry,
            .w = sidebar_menu_panel_rect.w - menu_pad * 2.0,
            .h = menu_row_h,
        };
        sidebar_menu_row_rects[ri] = rr;

        const key_highlight = sidebar_menu_key_visible and sidebar_menu_key_index == ri;
        const row_hover = mouse_ok and sidebar_menu_row_enabled[ri] and rectContainsPoint(rr, mx, my);
        context_menu.queueRowState(state, rr, row_hover, key_highlight);
        // Every item carries a leading icon in the shared reserved column,
        // like the header and pane menus; Close keeps the danger colour.
        const text_color = context_menu.actionColor(sidebar_menu_row_enabled[ri], destructive);
        context_menu.queueIcon(state, rr, sidebarMenuActionGlyph(sidebar_menu_row_actions[ri]), text_color, clip);
        context_menu.queueLabel(state, rr, sidebar_menu_row_labels[ri], text_color, theme.scaledUi(context_menu.CHECK_SLOT_UI), 0.0, clip);

        ry += menu_row_h;
    }
}

/// Expanded workspace rail: one compact pinned header row, a pinned
/// "ACTIVE" attention cluster, then an independently scrolling workspace
/// tree. Only the selected workspace expands its pane list; the others stay
/// one header row tall and surface live work through the cluster. The cluster
/// stays visible while the tree scrolls, and overflows internally after
/// ~10 rows so a busy machine cannot bury the tree.
pub const ActivityBucket = enum {
    pinned,
    active,
    done,
};

pub const ActivityTarget = union(enum) {
    thread: usize,
    terminal: u32,
};

pub const ActivityRow = struct {
    project_index: usize,
    target: ActivityTarget,
    bucket: ActivityBucket,
    status: native_state.SurfaceStatus,
    running: bool = false,
    chat_background: bool = false,
    has_agent_wait: bool = false,
    pinned: bool = false,
    pin_order: usize = 0,
    sort_ms: i64 = 0,
};

pub const ActivityPartition = struct {
    pinned: []const ActivityRow,
    active: []const ActivityRow,
    done: []const ActivityRow,
    review: ?ActivityRow = null,
    review_count: usize = 0,
};

fn sidebarPinIndex(state: *const runtime.AppState, workspace_id: []const u8, local_thread_id: []const u8) ?usize {
    if (workspace_id.len == 0 or local_thread_id.len == 0) return null;
    for (state.sidebar_pinned_threads.items, 0..) |entry, idx| {
        if (entry.len == workspace_id.len + 1 + local_thread_id.len and
            entry[workspace_id.len] == '\t' and
            std.mem.eql(u8, entry[0..workspace_id.len], workspace_id) and
            std.mem.eql(u8, entry[workspace_id.len + 1 ..], local_thread_id))
        {
            return idx;
        }
    }
    return null;
}

/// Shared with the hidden-rail indicator and search. Callers choose the workspace scope.
pub fn sidebarReviewEligible(state: *runtime.AppState, project_index: usize, thread_index: usize) bool {
    if (state.sidebarReviewAt(project_index, thread_index) <= 0) return false;
    const project = &state.project_controller.projects.items[project_index];
    const thread = &project.threads.items[thread_index];
    if (runtime.AppState.isCompanionsWorkspace(project) or thread.isSubagentView() or thread.archived or
        state.isSidebarThreadPinned(project.id, thread.local_thread_id)) return false;
    return switch (thread.activityStatusForUi()) {
        .working, .waiting, .background => false,
        else => !chatAgentActivity(state, project, thread).waiting(),
    };
}

/// Collects sidebar activity items directly from threads and terminal surfaces,
/// completely independent of workspace pane/tab layout.
/// - `pinned`: user-pinned threads in pinned order, irrespective of activity or completion.
/// - `active`: genuinely in-flight current work only (working/waiting/background/linked agents).
/// - `review`: oldest unreviewed result, stable as more arrive.
/// - `done`: completed or settled work (collapsed by default in the sidebar).
pub fn collectActivityRows(state: *runtime.AppState, all_scope: bool, out: []ActivityRow) ActivityPartition {
    const projects = state.project_controller.projects.items;
    const selected_index = state.sidebarProjectIndex();
    var count: usize = 0;
    var review: ?ActivityRow = null;
    var review_count: usize = 0;

    for (projects, 0..) |*project, project_index| {
        if (runtime.AppState.isCompanionsWorkspace(project)) continue;
        if (!all_scope and project_index != selected_index) continue;

        for (project.threads.items, 0..) |*thread, thread_index| {
            // Reviews remain discoverable even when history exceeds the fixed row buffer.
            if (sidebarReviewEligible(state, project_index, thread_index)) {
                const at_ms = state.sidebarReviewAt(project_index, thread_index);
                review_count += 1;
                if (review == null or at_ms < review.?.sort_ms) {
                    review = .{
                        .project_index = project_index,
                        .target = .{ .thread = thread_index },
                        .bucket = .done,
                        .status = chatSurfaceStatusForUi(thread),
                        .sort_ms = at_ms,
                    };
                }
                continue;
            }
            if (count >= out.len or thread.isSubagentView() or thread.archived) continue;
            const pin_order = sidebarPinIndex(state, project.id, thread.local_thread_id);
            const is_pinned = thread.pinned or pin_order != null;
            const resolved_pin_order: usize = pin_order orelse if (thread.pinned_at_ms) |ms|
                (std.math.cast(usize, ms) orelse std.math.maxInt(usize))
            else
                std.math.maxInt(usize);
            const activity = thread.activityStatusForUi();
            const status = chatSurfaceStatusForUi(thread);
            const agent_activity = chatAgentActivity(state, project, thread);
            const running = activity == .working;
            const chat_background = activity == .background;
            const has_agent_wait = agent_activity.waiting();
            const is_active = running or chat_background or activity == .waiting or
                status == .working or status == .waiting or has_agent_wait;
            const has_done_work = thread.committed or thread.completion_pending or
                thread.messages.items.len > 0 or status == .@"error";

            const bucket: ActivityBucket = if (is_pinned)
                .pinned
            else if (is_active)
                .active
            else if (has_done_work)
                .done
            else
                continue;

            const sort_ms: i64 = if (is_active)
                @max(thread.sendStartedAtMsForUi() orelse 0, thread.last_activity_at *| std.time.ms_per_s)
            else
                @max(thread.completed_at_ms, thread.last_activity_at *| std.time.ms_per_s);

            out[count] = .{
                .project_index = project_index,
                .target = .{ .thread = thread_index },
                .bucket = bucket,
                .status = status,
                .running = running,
                .chat_background = chat_background,
                .has_agent_wait = has_agent_wait,
                .pinned = is_pinned,
                .pin_order = resolved_pin_order,
                .sort_ms = sort_ms,
            };
            count += 1;
        }

        for (project.terminal_docks.items) |*entry| {
            if (count >= out.len) break;
            const surface = state.projectTerminalSurface(project_index, entry.id) orelse continue;
            const display_status = state.terminalSurfaceDisplayStatus(surface);
            const running = !surface.completion_pending and surface.status == .working;
            const bucket: ActivityBucket = switch (display_status) {
                .working, .waiting => .active,
                .done, .@"error" => .done,
                .idle => continue,
            };
            const sort_ms: i64 = if (surface.completion_pending and surface.completed_at_ms > 0)
                surface.completed_at_ms
            else
                surface.status_changed_at_ms;
            out[count] = .{
                .project_index = project_index,
                .target = .{ .terminal = entry.id },
                .bucket = bucket,
                .status = display_status,
                .running = running,
                .sort_ms = sort_ms,
            };
            count += 1;
        }
    }

    const slice = out[0..count];
    std.sort.insertion(ActivityRow, slice, {}, activityRowLessThan);

    var pinned_end: usize = 0;
    while (pinned_end < slice.len and slice[pinned_end].bucket == .pinned) : (pinned_end += 1) {}
    var active_end = pinned_end;
    while (active_end < slice.len and slice[active_end].bucket == .active) : (active_end += 1) {}
    return .{
        .pinned = slice[0..pinned_end],
        .active = slice[pinned_end..active_end],
        .done = slice[active_end..],
        .review = review,
        .review_count = review_count,
    };
}

fn activityRowLessThan(_: void, a: ActivityRow, b: ActivityRow) bool {
    const ba = @backingInt(a.bucket);
    const bb = @backingInt(b.bucket);
    if (ba != bb) return ba < bb;
    return switch (a.bucket) {
        .pinned => a.pin_order < b.pin_order,
        .active => blk: {
            const a_wait = a.status == .waiting;
            const b_wait = b.status == .waiting;
            if (a_wait != b_wait) break :blk a_wait;
            if (a.sort_ms != b.sort_ms) break :blk a.sort_ms > b.sort_ms;
            if (a.project_index != b.project_index) break :blk a.project_index < b.project_index;
            break :blk false;
        },
        .done => blk: {
            if (a.sort_ms != b.sort_ms) break :blk a.sort_ms > b.sort_ms;
            if (a.project_index != b.project_index) break :blk a.project_index < b.project_index;
            break :blk false;
        },
    };
}

/// Focuses an activity thread without disturbing unrelated tabs or pane splits:
/// if a pane already hosts the thread, focuses it; otherwise opens it in the workspace.
fn focusActivityThread(state: *runtime.AppState, project_index: usize, thread_index: usize) void {
    if (project_index >= state.project_controller.projects.items.len) return;
    if (thread_index >= state.project_controller.projects.items[project_index].threads.items.len) return;
    if (threadPaneId(state, project_index, thread_index)) |pane_id| {
        state.focusWorkspaceOpenPaneFromSidebar(project_index, pane_id);
        return;
    }
    state.selectThreadForProject(project_index, thread_index);
}

fn focusActivityTerminal(state: *runtime.AppState, project_index: usize, dock_id: u32) void {
    if (project_index >= state.project_controller.projects.items.len) return;
    const project = &state.project_controller.projects.items[project_index];
    if (project.workspace_layout.visibleTerminalPaneIdForDock(dock_id)) |pane_id| {
        state.focusWorkspaceOpenPaneFromSidebar(project_index, pane_id);
        return;
    }
    _ = state.selectProjectAtIndex(project_index);
    _ = state.openTerminalPaneForProjectIndex(project_index);
}

fn focusActivityRow(state: *runtime.AppState, row: ActivityRow) void {
    switch (row.target) {
        .thread => |ti| focusActivityThread(state, row.project_index, ti),
        .terminal => |dock_id| focusActivityTerminal(state, row.project_index, dock_id),
    }
}

fn isActivityRowSelected(state: *const runtime.AppState, row: ActivityRow) bool {
    if (state.companionMainViewActive() or @import("needs_you_view.zig").isOpen()) return false;
    if (row.project_index != state.sidebarProjectIndex()) return false;
    if (row.project_index >= state.project_controller.projects.items.len) return false;
    const project = &state.project_controller.projects.items[row.project_index];
    const focused_pane_id = project.workspace_layout.focused_pane_id orelse return switch (row.target) {
        .thread => |ti| ti == project.selected_thread_index,
        .terminal => false,
    };
    const pane = project.workspace_layout.paneById(focused_pane_id) orelse return false;
    return switch (row.target) {
        .thread => |ti| switch (pane.ref) {
            .chat => |ref| ref.thread_index == ti,
            .terminal => |ref| ti < project.threads.items.len and project.threads.items[ti].tui_dock_id == ref.dock_id,
            else => false,
        },
        .terminal => |dock_id| switch (pane.ref) {
            .terminal => |ref| ref.dock_id == dock_id,
            else => false,
        },
    };
}

/// Sidebar activity view: Search, Needs you + Companions, Activity scope filter,
/// then a unified scrolling Activity list with Pinned, Active (current work only),
/// and Done (collapsed by default). Completely independent of workspace pane layout.
fn renderPaletteExpandedSidebar(state: *runtime.AppState, rect: palette.Rect) void {
    const pad_x = theme.scaledUi(SIDEBAR_PAD_X_CSS);
    const rail_w = @max(rect.w - pad_x * 2.0, theme.scaledUi(140.0));
    const x = rect.x + pad_x;
    const projects = state.project_controller.projects.items;
    const selected_index = state.sidebarProjectIndex();
    const has_selected = selected_index < projects.len;
    if (has_selected) workspace_identity.noteUsed(projects[selected_index].id, unixTimestampMs());
    const all_scope = state.sidebar_all_workspaces or !has_selected;
    const has_top_strip = workspace_strip.isVisible(state);
    open_rows_recency_sorted = all_scope;
    open_rows_chip_every_row = all_scope;

    // When the unified top tab strip is active, it owns the sidebar toggle,
    // new chat/terminal actions, and Settings gear, so the sidebar omits those
    // duplicated chrome rows and starts cleanly with Search & Activity.
    const header_top = rect.y + theme.scaledUi(14.0);
    const header_h = theme.scaledUi(32.0);
    const search_h = theme.scaledUi(30.0);
    const search_top = if (has_top_strip) rect.y + theme.scaledUi(10.0) else header_top + header_h + theme.scaledUi(8.0);
    const companions_h = companionsSectionHeight(state);
    const companions_top = search_top + search_h + theme.scaledUi(8.0);
    // The top bar's workspace pill (and its popover: All workspaces, New
    // workspace) owns switching, so the rail drops its own switcher row and
    // keeps a single hairline between the companions and the chat lists.
    const show_switcher = !has_top_strip;
    const switcher_h: f32 = if (show_switcher) theme.scaledUi(34.0) else 0.0;
    const switcher_pad = theme.scaledUi(SIDEBAR_SWITCHER_PAD_CSS);
    const divider_above = (if (companions_h > 0.0) companions_top + companions_h else companions_top - theme.scaledUi(8.0)) + switcher_pad * 0.5;
    const switcher_top = if (show_switcher) divider_above + switcher_pad * 0.5 else divider_above;
    const divider_below = if (show_switcher) switcher_top + switcher_h + switcher_pad * 0.5 else divider_above;
    const raw_here = if (state.companionSidebarEntryVisible() and has_selected and !all_scope) companion_ui.companionsHere(state, projects[selected_index].id) else companion_ui.Here{};
    const show_here = raw_here.count > 0 and (companion_ui.sidebarCompanionCount(state) > 1 or blk: {
        for (raw_here.entries[0..raw_here.count]) |entry| {
            if (entry.blocked) break :blk true;
        }
        break :blk false;
    });
    const here = if (show_here) raw_here else companion_ui.Here{};
    const here_h: f32 = if (here.count > 0) theme.scaledUi(20.0) + @as(f32, @floatFromInt(here.count)) * theme.scaledUi(26.0) + theme.scaledUi(6.0) else 0.0;
    const here_top = divider_below + switcher_pad * 0.5;
    const list_top = here_top + here_h + theme.scaledUi(4.0);
    const footer_reserve: f32 = if (has_top_strip) 0.0 else theme.scaledUi(SIDEBAR_FOOTER_RESERVE_CSS);
    const list_bottom = @max(rect.y + rect.h - footer_reserve, list_top);
    const list_clip: palette.Rect = .{
        .x = rect.x,
        .y = list_top,
        .w = rect.w,
        .h = @max(list_bottom - list_top, 0.0),
    };

    var activity_buf: [palette_hits.len]ActivityRow = undefined;
    const activity = collectActivityRows(state, all_scope, &activity_buf);
    frame_active_rows = &.{};
    pruneActiveRowSlots();

    const caption_h = theme.scaledUi(SIDEBAR_ACTIVE_LABEL_H_CSS);
    const row_h = theme.scaledUi(SIDEBAR_THREAD_ROW_HEIGHT_CSS);
    const row_step = theme.scaledUi(SIDEBAR_THREAD_ROW_STEP_CSS);
    const section_gap = theme.scaledUi(10.0);
    const hairline = @max(@round(theme.scaledUi(1.0)), 1.0);

    // Pinned, Active and Done each scroll on their own. Captions, the Done
    // toggle and the gaps between lists stay put; only a list that is shown
    // and expanded gets a body. Bodies keep their natural height while they
    // fit; when they overflow they share the rail evenly (a short list gives
    // its leftover to the others) and only the hovered one scrolls.
    const empty_h = theme.scaledUi(26.0);
    const toggle_h = theme.scaledUi(28.0);
    const done_pad = theme.scaledUi(4.0);
    const show_pinned = activity.pinned.len > 0;
    const show_done = activity.done.len > 0 or activity.review != null;
    const done_open = activity.done.len > 0 and done_section_expanded;
    var fixed_h: f32 = caption_h;
    if (show_pinned) fixed_h += caption_h + section_gap;
    if (activity.active.len == 0) fixed_h += empty_h;
    if (show_done) fixed_h += section_gap + toggle_h;
    if (done_open) fixed_h += done_pad;
    // On a short rail retain the queue button, giving active work room to scroll.
    const min_list_rows: usize = @as(usize, @intFromBool(show_pinned)) + @intFromBool(activity.active.len > 0) + @intFromBool(done_open and activity.done.len != 0);
    const show_review = activity.review != null and list_clip.h >= fixed_h + row_step * @as(f32, @floatFromInt(min_list_rows + 1)) + theme.scaledUi(12.0);
    if (show_review) fixed_h += row_step;
    frame_review_at_ms = if (show_review) activity.review.?.sort_ms else 0;
    const naturals = [3]f32{
        if (show_pinned) @as(f32, @floatFromInt(activity.pinned.len)) * row_step else 0.0,
        @as(f32, @floatFromInt(activity.active.len)) * row_step,
        if (done_open) @as(f32, @floatFromInt(activity.done.len)) * row_step else 0.0,
    };
    const body_heights = fitListBodies(list_clip.h - fixed_h - theme.scaledUi(12.0), naturals, row_step);
    for (naturals, 0..) |natural, index| {
        list_max_scroll_y[index] = if (natural > 0.0) @max(0.0, natural - body_heights[index]) else 0.0;
        if (list_max_scroll_y[index] <= 0.5) list_max_scroll_y[index] = 0.0;
        list_scroll_y[index] = theme.clampf(list_scroll_y[index], 0.0, list_max_scroll_y[index]);
        list_body_clips[index] = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    }

    var y = list_clip.y;
    const arena = state.palette_frame_text_arena.allocator();

    // 1. PINNED section (always shown when >= 1 pinned item exists, irrespective of activity).
    if (show_pinned) {
        const cap_rect: palette.Rect = .{ .x = x, .y = y, .w = rail_w, .h = caption_h };
        if (rowVisible(cap_rect, list_clip)) {
            const pin_caption = if (activity.pinned.len > 1)
                (std.fmt.allocPrint(arena, "Pinned ({d})", .{activity.pinned.len}) catch "Pinned")
            else
                "Pinned";
            queuePaletteText(state, .{ .x = x + theme.scaledUi(SIDEBAR_SECTION_CAPTION_INSET_CSS), .y = y, .w = rail_w, .h = theme.scaledUi(18.0) }, pin_caption, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(SIDEBAR_SECTION_LABEL_FONT_CSS), list_clip);
        }
        y += caption_h;
        y = renderListBody(state, .pinned, activity.pinned, false, x, rail_w, y, body_heights[0], row_h, row_step, list_clip);
        const div_rect: palette.Rect = .{ .x = x, .y = @round(y + section_gap * 0.4), .w = rail_w, .h = hairline };
        if (rowVisible(div_rect, list_clip)) {
            queuePaletteRectClipped(state, div_rect, paletteColor(theme.borderMuted()), list_clip);
        }
        y += section_gap;
    }

    // 2. ACTIVE section (current in-flight work ONLY — never completed/idle items).
    {
        const cap_rect: palette.Rect = .{ .x = x, .y = y, .w = rail_w, .h = caption_h };
        if (rowVisible(cap_rect, list_clip)) {
            const active_caption = if (activity.active.len > 0)
                (std.fmt.allocPrint(arena, "Active ({d})", .{activity.active.len}) catch "Active")
            else
                "Active";
            queuePaletteText(state, .{ .x = x + theme.scaledUi(SIDEBAR_SECTION_CAPTION_INSET_CSS), .y = y, .w = rail_w, .h = theme.scaledUi(18.0) }, active_caption, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(SIDEBAR_SECTION_LABEL_FONT_CSS), list_clip);
        }
        y += caption_h;
        if (activity.active.len == 0) {
            const empty_rect: palette.Rect = .{ .x = x + theme.scaledUi(4.0), .y = y + theme.scaledUi(2.0), .w = rail_w, .h = theme.scaledUi(20.0) };
            if (rowVisible(empty_rect, list_clip)) {
                queuePaletteText(state, empty_rect, "No active work", paletteColor(theme.withAlpha(theme.COLOR_TEXT_SUBTLE, 200)), theme.scaledUi(12.5), list_clip);
            }
            y += empty_h;
        } else {
            y = renderListBody(state, .active, activity.active, true, x, rail_w, y, body_heights[1], row_h, row_step, list_clip);
        }
    }

    // 3. DONE section (completed/settled work, COLLAPSED BY DEFAULT).
    if (show_done) {
        const div_rect: palette.Rect = .{ .x = x, .y = @round(y + section_gap * 0.4), .w = rail_w, .h = hairline };
        if (rowVisible(div_rect, list_clip)) {
            queuePaletteRectClipped(state, div_rect, paletteColor(theme.borderMuted()), list_clip);
        }
        y += section_gap;

        if (show_review) {
            renderActivityRow(state, activity.review.?, .{ .x = x, .y = y, .w = rail_w, .h = row_h }, list_clip, null, true);
            y += row_step;
        }

        var review_buf: [40]u8 = undefined;
        const review_label = std.fmt.bufPrint(&review_buf, "{d} to review", .{activity.review_count}) catch "To review";
        const review_width = if (activity.review_count > 0)
            @min(rail_w - theme.scaledUi(64.0), text_measure.textWidth(.ui, theme.scaledUi(12.0), review_label) + theme.scaledUi(24.0))
        else
            0;
        const toggle_rect: palette.Rect = .{ .x = x, .y = y, .w = rail_w - review_width, .h = toggle_h };
        if (rowVisible(toggle_rect, list_clip)) {
            if (done_toggle_hovered) {
                queuePaletteRoundedRectClipped(state, toggle_rect, paletteColor(hoverFill()), theme.scaledUi(theme.ui.RADIUS_SM), list_clip);
            }
            const cy = toggle_rect.y + toggle_rect.h * 0.5;
            const chev_sz = theme.scaledUi(12.0);
            const chev_glyph = if (done_section_expanded) NF_COD_CHEVRON_DOWN else NF_COD_CHEVRON_RIGHT;
            queuePaletteIcon(state, .{
                .x = toggle_rect.x + theme.scaledUi(SIDEBAR_SECTION_CAPTION_INSET_CSS),
                .y = @round(cy - chev_sz * 0.6),
                .w = chev_sz,
                .h = chev_sz * 1.25,
            }, chev_glyph, chev_sz, paletteColor(if (done_toggle_hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE), list_clip);
            const label_font = theme.scaledUi(SIDEBAR_SECTION_LABEL_FONT_CSS);
            queuePaletteText(state, .{
                .x = toggle_rect.x + theme.scaledUi(20.0),
                .y = @round(cy - label_font * 0.65),
                .w = toggle_rect.w - theme.scaledUi(20.0),
                .h = label_font * 1.3,
            }, "Done", paletteColor(if (done_toggle_hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), label_font, list_clip);
            var count_buf: [16]u8 = undefined;
            const count_str = std.fmt.bufPrint(&count_buf, "{d}", .{activity.done.len}) catch "";
            if (count_str.len > 0 and toggle_rect.w >= theme.scaledUi(94.0)) {
                const badge_font = theme.scaledUi(11.0);
                const tw = text_measure.textWidth(.ui, badge_font, count_str);
                const pill_h = theme.scaledUi(17.0);
                const pill_w = @max(tw + theme.scaledUi(10.0), pill_h);
                const pill_rect: palette.Rect = .{
                    .x = toggle_rect.x + toggle_rect.w - theme.scaledUi(6.0) - pill_w,
                    .y = @round(cy - pill_h * 0.5),
                    .w = pill_w,
                    .h = pill_h,
                };
                queuePaletteRoundedRectClipped(state, pill_rect, paletteColor(theme.ui.surfaceControl()), pill_h * 0.5, list_clip);
                queuePaletteUiText(state, .{
                    .x = pill_rect.x + (pill_rect.w - tw) * 0.5,
                    .y = @round(cy - badge_font * 0.65),
                    .w = pill_rect.w,
                    .h = badge_font * 1.3,
                }, count_str, paletteColor(theme.COLOR_TEXT_MUTED), badge_font, list_clip);
            }
            offerTooltip(state, toggle_rect, if (done_section_expanded) "Collapse completed work" else "Expand completed work");
        }
        addClippedPaletteHit(toggle_rect, list_clip, .done_section_toggle, 0, 0);
        if (activity.review_count > 0) {
            const review_hit: palette.Rect = .{ .x = x + toggle_rect.w, .y = y, .w = review_width, .h = toggle_h };
            const active = hovered_action_key != null and hovered_action_key.?.kind == .review_search;
            const pill: palette.Rect = .{ .x = review_hit.x + theme.scaledUi(2.0), .y = y + theme.scaledUi(3.0), .w = review_width - theme.scaledUi(4.0), .h = toggle_h - theme.scaledUi(6.0) };
            queuePaletteRoundedRectClipped(state, pill, paletteColor(if (active) selectedRowFill() else theme.ui.surfaceControl()), pill.h * 0.5, list_clip);
            const font = theme.scaledUi(12.0);
            var compact_buf: [20]u8 = undefined;
            const label = if (text_measure.textWidth(.ui, font, review_label) > pill.w - theme.scaledUi(8.0))
                std.fmt.bufPrint(&compact_buf, "{d}", .{activity.review_count}) catch "…"
            else
                review_label;
            queuePaletteUiText(state, .{
                .x = pill.x + (pill.w - text_measure.textWidth(.ui, font, label)) * 0.5,
                .y = @round(y + (toggle_h - font * 1.3) * 0.5),
                .w = pill.w,
                .h = font * 1.3,
            }, label, paletteColor(if (active) theme.COLOR_WHITE else theme.accent()), font, list_clip);
            addClippedPaletteHit(review_hit, list_clip, .review_search, 0, 0);
            offerTooltip(state, review_hit, "Search chats to review");
        }
        y += toggle_h;

        if (done_open) {
            y += done_pad;
            y = renderListBody(state, .done, activity.done, false, x, rail_w, y, body_heights[2], row_h, row_step, list_clip);
        }
    }

    // Pinned footer band with the global settings gear (legacy top-bar-disabled mode only).
    if (!has_top_strip and list_bottom < rect.y + rect.h) {
        const footer_rect: palette.Rect = .{
            .x = rect.x,
            .y = list_bottom,
            .w = rect.w - theme.scaledUi(1.0),
            .h = rect.y + rect.h - list_bottom,
        };
        queuePaletteRect(state, footer_rect, paletteColor(theme.COLOR_PANEL));
        queuePaletteRect(state, .{
            .x = rect.x,
            .y = list_bottom,
            .w = rect.w - theme.scaledUi(1.0),
            .h = theme.scaledUi(1.0),
        }, paletteColor(theme.borderMuted()));

        const btn = theme.scaledUi(34.0);
        const btn_rect: palette.Rect = .{
            .x = rect.x + rect.w - pad_x - btn,
            .y = footer_rect.y + (footer_rect.h - btn) * 0.5,
            .w = btn,
            .h = btn,
        };
        var insights_rect = btn_rect;
        insights_rect.x -= btn + theme.scaledUi(4.0);
        renderPaletteSidebarActionIcon(state, insights_rect, NF_COD_DASHBOARD, null, footer_rect);
        addPaletteHit(insights_rect, .insights, 0, 0);
        offerTooltip(state, insights_rect, "Machines & Usage");
        renderPaletteSettingsButton(state, btn_rect, footer_rect);
    }

    // Pinned chrome above the scrolling Activity list, painted last so scrolled rows slide under it cleanly.
    queuePaletteRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w - theme.scaledUi(1.0), .h = list_top - rect.y }, paletteColor(theme.COLOR_PANEL));
    if (!has_top_strip) {
        const logo = theme.scaledUi(28.0);
        queuePaletteLogoMark(state, .{ .x = x, .y = header_top + (header_h - logo) * 0.5, .w = logo, .h = logo });
        const btn_w = theme.scaledUi(28.0);
        const toggle_rect: palette.Rect = .{ .x = rect.x + rect.w - pad_x - btn_w, .y = header_top + (header_h - btn_w) * 0.5, .w = btn_w, .h = btn_w };
        renderPaletteSidebarToggle(state, toggle_rect, !state.isSidebarHidden());
    }

    const action_w = theme.scaledUi(30.0);
    const action_gap = theme.scaledUi(2.0);
    const add_gap = theme.scaledUi(6.0);

    // Search pill (full width when top bar owns + chat / >_ terminal).
    const actions_w = if (!has_top_strip and has_selected) action_w * 2.0 + action_gap + theme.scaledUi(6.0) else 0.0;
    renderPaletteSearchTrigger(state, .{ .x = x, .y = search_top, .w = rail_w - actions_w, .h = search_h });
    if (!has_top_strip and has_selected) {
        const new_rect: palette.Rect = .{ .x = x + rail_w - action_w * 2.0 - action_gap, .y = search_top, .w = action_w, .h = search_h };
        const terminal_rect: palette.Rect = .{ .x = x + rail_w - action_w, .y = search_top, .w = action_w, .h = search_h };
        renderPaletteSidebarActionIcon(state, new_rect, NF_COD_EDIT, state.sidebar_new_thread_hover == selected_index, rect);
        addPaletteHit(new_rect, .new_thread, selected_index, 0);
        offerTooltip(state, new_rect, tooltipWithShortcut(state, "New chat", keyboardBindings(state, "new_thread")));
        renderPaletteSidebarActionIcon(state, terminal_rect, NF_COD_TERMINAL, terminal_action_hovered == selected_index, rect);
        addPaletteHit(terminal_rect, .new_terminal, selected_index, 0);
        offerTooltip(state, terminal_rect, "New terminal");
    }

    // "Needs you" + COMPANIONS.
    if (companions_h > 0.0) renderCompanionsSection(state, .{ .x = x, .y = companions_top, .w = rail_w, .h = companions_h }, rect);

    // Activity scope selector between hairlines.
    const dividers = [_]f32{ divider_above, divider_below };
    for (dividers[0..if (show_switcher) 2 else 1]) |divider_y| {
        queuePaletteRect(state, .{ .x = x, .y = @round(divider_y), .w = rail_w, .h = hairline }, paletteColor(theme.borderMuted()));
    }
    if (show_switcher) {
        renderWorkspaceSwitcherTrigger(state, .{ .x = x, .y = switcher_top, .w = rail_w - action_w - add_gap, .h = switcher_h }, if (all_scope) null else selected_index);
        const add_rect: palette.Rect = .{ .x = x + rail_w - action_w, .y = switcher_top + (switcher_h - action_w) * 0.5, .w = action_w, .h = action_w };
        renderPaletteSidebarActionIcon(state, add_rect, NF_COD_ADD, add_workspace_hovered, rect);
        addPaletteHit(add_rect, .add_workspace, 0, 0);
        offerTooltip(state, add_rect, "New workspace");
    }

    if (here.count > 0) renderCompanionsHere(state, here, .{ .x = x, .y = here_top, .w = rail_w, .h = here_h }, rect);
}

fn queuePaletteRectClipped(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, clip: palette.Rect) void {
    const visible = intersectRects(rect, clip) orelse return;
    queuePaletteRect(state, visible, color);
}

fn renderActivityRow(
    state: *runtime.AppState,
    row: ActivityRow,
    rect: palette.Rect,
    clip: palette.Rect,
    active_shortcut_index: ?usize,
    is_review: bool,
) void {
    const projects = state.project_controller.projects.items;
    if (row.project_index >= projects.len) return;
    const project = &projects[row.project_index];

    const hit_kind: SidebarHitKind = switch (row.target) {
        .thread => .activity_thread,
        .terminal => .activity_terminal,
    };
    const hit_id: usize = switch (row.target) {
        .thread => |ti| ti,
        .terminal => |dock_id| dock_id,
    };

    const action_kind: SidebarHitKind = if (is_review) .mark_reviewed else .pin_thread;
    const action_size = theme.scaledUi(if (is_review) 26.0 else 22.0);
    const action_rect: palette.Rect = .{
        .x = @round(rect.x + rect.w - theme.scaledUi(6.0) - action_size),
        .y = @round(rect.y + (rect.h - action_size) * 0.5),
        .w = action_size,
        .h = action_size,
    };
    if (!rowVisible(rect, clip)) {
        addFocusStop(rect, clip, hit_kind, row.project_index, hit_id);
        if (row.target == .thread) addFocusStop(action_rect, clip, action_kind, row.project_index, hit_id);
        return;
    }

    const focused = isActivityRowSelected(state, row);
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const hovered = state.transcript_controller.palette_mouse_in_workspace and
        !state.sidebar_context_menu_open and
        rectContainsPoint(clip, mx, my) and
        rectContainsPoint(rect, mx, my);

    if (focused) {
        queuePaletteRoundedRectClipped(state, rect, paletteColor(selectedRowFill()), theme.scaledUi(8.0), clip);
        const bar_w = @max(@round(theme.scaledUi(3.0)), 2.0);
        const bar_inset = theme.scaledUi(6.0);
        queuePaletteRoundedRectClipped(state, snapRect(.{
            .x = rect.x,
            .y = rect.y + bar_inset,
            .w = bar_w,
            .h = @max(rect.h - bar_inset * 2.0, bar_w),
        }), paletteColor(selectedBarColor()), bar_w * 0.5, clip);
    } else if (hovered or is_review) {
        queuePaletteRoundedRectClipped(state, rect, paletteColor(if (hovered) hoverFill() else theme.ui.surfaceControl()), theme.scaledUi(8.0), clip);
    }

    // Register main row hit first; inline pin button registers after so it wins clicks on its rect.
    addClippedPaletteHit(rect, clip, hit_kind, row.project_index, hit_id);

    const cy = rect.y + rect.h * 0.5;
    var cursor_x = rect.x + theme.scaledUi(10.0);
    if (rowShowsWorkspaceChip(state, row.project_index)) {
        const chip = theme.scaledUi(18.0);
        queueWorkspaceChip(state, .{ .x = cursor_x, .y = cy - chip * 0.5, .w = chip, .h = chip }, project, false, clip);
        cursor_x += chip + theme.scaledUi(6.0);
    }

    var title: []const u8 = "Chat";
    var term_title_buf: TerminalTitleBuffer = undefined;
    var comm_buf: [96]u8 = undefined;
    var status_started_at_ms: ?i64 = null;
    var lease_status: ?lease_run_status.Status = null;
    var agent_activity: chat_panel.AgentActivity = .{};
    var has_unsent_draft = false;
    var reviewed_by: ?[]const u8 = null;
    var working_children: u32 = 0;

    switch (row.target) {
        .thread => |ti| {
            if (ti < project.threads.items.len) {
                const thread = &project.threads.items[ti];
                queuePaletteProviderGlyph(state, thread.provider, cursor_x, cy, clip);
                title = chatDisplayTitle(thread.title);
                has_unsent_draft = !focused and threadHasUnsentDraft(thread);
                agent_activity = chatAgentActivity(state, project, thread);
                working_children = state.orchestrating_chats.workingChildren(project.id, thread.local_thread_id);
                if (thread.reviewed_at_ms != null) {
                    if (thread.reviewed_by) |rb| if (rb.len > 0) {
                        reviewed_by = rb;
                    };
                }
                if (row.running) {
                    status_started_at_ms = thread.sendStartedAtMsForUi();
                    lease_status = lease_run_status.forThread(state.storage.pref_path, thread.local_thread_id);
                }
            }
        },
        .terminal => |dock_id| {
            const surface = state.projectTerminalSurface(row.project_index, dock_id);
            if (surface) |s| {
                if (row.running and s.status_changed_at_ms > 0) status_started_at_ms = s.status_changed_at_ms;
            }
            var foreground_process: ?[]const u8 = null;
            var pinned_provider: ?[]const u8 = null;
            if (state.projectTerminalDock(row.project_index, dock_id)) |dock| {
                foreground_process = dock.activeForegroundProcessName(&comm_buf);
                pinned_provider = dock.activeTabPinnedProvider();
            }
            const agent_provider = terminalAgentProviderForMetadata(
                if (surface) |s| s.provider else null,
                foreground_process,
                pinned_provider,
            );
            if (agent_provider) |prov| {
                queuePaletteAgentTerminalGlyph(state, prov, cursor_x, cy, theme.COLOR_WHITE, clip);
            } else {
                const slot = theme.scaledUi(SIDEBAR_THREAD_PROVIDER_GLYPH_CSS);
                queueTerminalSlotGlyph(state, .{ .x = cursor_x, .y = cy - slot * 0.5, .w = slot, .h = slot }, theme.scaledUi(TERMINAL_SLOT_GLYPH_CSS), theme.COLOR_TEXT_MUTED, clip);
            }
            title = terminalPaneTitle(state, row.project_index, dock_id, &term_title_buf);
        },
    }

    const title_x = cursor_x + theme.scaledUi(SIDEBAR_THREAD_PROVIDER_GLYPH_CSS) + theme.scaledUi(6.0);
    const action_key: FocusKey = .{ .kind = action_kind, .project_index = row.project_index, .thread_index = hit_id };
    const keyboard_row = if (keyboard_focus) |key|
        (key.kind == .activity_thread or key.kind == action_kind) and key.project_index == row.project_index and key.thread_index == hit_id
    else
        false;
    const show_action = is_review or row.pinned or hovered or keyboard_row;
    // On a very narrow rail the orchestrating icon would leave no title, so it
    // sits in the action slot while that is free. Pinning stays on the row's
    // menu and on its Tab stop.
    const icon_in_slot = working_children > 0 and !(is_review or row.pinned or keyboard_row) and
        rect.x + rect.w - title_x < theme.scaledUi(ORCHESTRATING_SLOT_ROW_CSS);
    if (row.target == .thread) {
        // Reserve a Tab stop even while the pointer affordance is hidden.
        if (icon_in_slot) {
            addFocusStop(action_rect, clip, action_kind, row.project_index, hit_id);
            _ = queueOrchestratingIcon(state, working_children, action_rect.x + (action_rect.w + theme.scaledUi(orchestrating_icon.SIZE_CSS)) * 0.5, action_rect.x, rect, focused, clip);
        } else if (show_action) {
            const hot = if (hovered_action_key) |key| key.eql(action_key) else false;
            if (hot or is_review) {
                queuePaletteRoundedRectClipped(state, action_rect, paletteColor(if (hot) theme.ui.surfaceControlHover() else selectedRowFill()), theme.scaledUi(5.0), clip);
            }
            const size = theme.scaledUi(if (is_review) 16.0 else 12.0);
            const glyph = if (is_review) NF_COD_CHECK else NF_COD_PINNED;
            const glyph_w = text_measure.textWidth(.icon, size, glyph);
            const color = if (hot) theme.COLOR_WHITE else if (row.pinned or is_review) theme.accent() else theme.COLOR_TEXT_MUTED;
            queuePaletteIcon(state, .{
                .x = @round(action_rect.x + (action_rect.w - glyph_w) * 0.5),
                .y = @round(cy - size * 0.6),
                .w = glyph_w + theme.scaledUi(2.0),
                .h = size * 1.25,
            }, glyph, size, paletteColor(color), clip);
            addClippedPaletteHit(action_rect, clip, action_kind, row.project_index, hit_id);
            offerTooltip(state, action_rect, if (is_review) "Mark reviewed" else if (row.pinned) "Unpin from sidebar" else "Pin to sidebar");
        } else {
            addFocusStop(action_rect, clip, action_kind, row.project_index, hit_id);
        }
    }

    var shortcut_buf: [16]u8 = undefined;
    const shortcut_label = if (state.ctrl_shortcut_hints_visible and state.shift_shortcut_hints_visible and active_shortcut_index != null)
        if (state.command_controller.keyboard_config) |config|
            keybinds.formatCtrlShiftKeyTipAt(&shortcut_buf, config.workspace_active_select, active_shortcut_index.?)
        else
            ""
    else
        "";

    var status_buf: [64]u8 = undefined;
    var agents_buf: [32]u8 = undefined;
    const agent_wait_label = chat_panel.agentActivitySidebarLabel(&agents_buf, agent_activity);
    const agents_label = if (agent_wait_label.len > 0)
        agent_wait_label
    else if (lease_status) |lease|
        lease_run_status.label(&agents_buf, lease)
    else
        "";

    // Pinned completed rows and Done rows show a quiet "Done" indicator when finished;
    // Active rows show live Working/Waiting/Agent status.
    const effective_status: ?native_state.SurfaceStatus = if (row.bucket == .done and row.status == .idle)
        .done
    else
        row.status;
    const full_label = if (is_review and row.status != .@"error")
        ""
    else if (row.status == .waiting and row.target == .thread)
        "Needs input"
    else if (agents_label.len > 0)
        agents_label
    else if (row.chat_background)
        "Background"
    else if (effective_status == .done and !row.running and reviewed_by != null)
        std.fmt.bufPrint(&status_buf, "Marked done by {s}", .{reviewed_by.?}) catch "Done"
    else
        paneStatusLabelText(&status_buf, effective_status, row.running, status_started_at_ms);
    const passive_wait = row.chat_background or
        (lease_status != null and lease_status.?.phase == .waiting and agent_wait_label.len == 0) or
        (agent_activity.waiting() and agent_activity.attention == 0 and agent_wait_label.len > 0);
    const status_font = theme.scaledUi(STATUS_TEXT_FONT_CSS);
    const needs_input = row.status == .waiting or agent_activity.attention > 0;
    const status_color_opt: ?[4]f32 = if (shortcut_label.len > 0 or (is_review and full_label.len == 0))
        null
    else if (needs_input)
        theme.warning()
    else if (passive_wait)
        theme.COLOR_TEXT_MUTED
    else
        paneStatusColor(effective_status, row.running) orelse
            (if (agent_activity.waiting()) chat_panel.agentActivityColor(agent_activity) else null);

    // The trailing slot holds either elapsed time or the action. Neither
    // hovering nor tabbing changes the available title width or mark position.
    const content_right = if (row.target == .thread) action_rect.x - theme.scaledUi(2.0) else rect.x + rect.w;
    const timed = row.target == .thread and std.mem.startsWith(u8, full_label, "Working · ");
    const base_label = if (timed) "Working" else full_label;
    const base_w = text_measure.textWidth(SIDEBAR_ROW_TITLE_ROLE, status_font, base_label);
    const timer_w = if (timed) text_measure.textWidth(SIDEBAR_ROW_TITLE_ROLE, status_font, full_label) - base_w else 0;
    const timer_space = if (timed and rect.x + rect.w - title_x >= theme.scaledUi(160.0))
        @max(theme.scaledUi(42.0), timer_w)
    else
        0;
    const reserve = @max(0.0, timer_space - (rect.x + rect.w - content_right));
    // The orchestrating icon never eats into the title's minimum: the status
    // words fold into their mark first.
    const icon_space = if (working_children > 0 and !icon_in_slot) theme.scaledUi(orchestrating_icon.SIZE_CSS + orchestrating_icon.GAP_CSS) else 0.0;
    const compact = content_right - reserve - title_x < base_w + icon_space + theme.scaledUi(60.0);
    const status_label = if (compact) "" else if (timer_space > 0 and !show_action) full_label else base_label;
    const trailing = rowTrailingLayout(.{
        .row_right = content_right - reserve,
        .key_tip = shortcut_label.len > 0,
        .has_mark = status_color_opt != null,
        .label_w = if (compact) 0 else base_w,
        .scale = theme.scaledUi(1.0),
    });
    const title_right = if (icon_in_slot) trailing.title_right else queueOrchestratingIcon(state, working_children, trailing.title_right, title_x, rect, focused, clip);
    if (compact and full_label.len > 0) {
        // Ends before the icon: overlapping tooltip targets would fight.
        const tip_right = if (title_right < trailing.title_right) title_right else content_right;
        offerTooltip(state, .{ .x = rect.x, .y = rect.y, .w = tip_right - rect.x, .h = rect.h }, full_label);
    }

    const title_font = theme.scaledUi(13.5);
    var draft_title_buf: [192]u8 = undefined;
    const display_title = if (has_unsent_draft)
        std.fmt.bufPrint(&draft_title_buf, "\u{270E} {s}", .{title}) catch title
    else
        title;
    var title_buf: [192]u8 = undefined;
    const shown = workspace_strip.ellipsize(&title_buf, display_title, @max(title_right - title_x, 0.0), title_font, SIDEBAR_ROW_TITLE_ROLE);
    const emphasis = focused or hovered or row.running or (is_review and row.status == .done);
    const title_color = if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    const title_line = title_font * 1.30;
    queuePaletteText(state, .{
        .x = title_x,
        .y = @round(rect.y + (rect.h - title_line) * 0.5),
        .w = @max(title_right - title_x, 0.0),
        .h = title_line,
    }, shown, paletteColor(title_color), title_font, clip);

    if (shortcut_label.len > 0) {
        renderSidebarShortcutKeyTip(state, .{ .x = rect.x, .y = rect.y, .w = content_right - rect.x, .h = rect.h }, clip, shortcut_label);
    } else if (status_color_opt) |status_color| {
        const pip_color = if (agent_activity.attention > 0) theme.warning() else status_color;
        const mark_kind: StatusMark = if (needs_input)
            .attention
        else if (passive_wait)
            .dot
        else
            statusMarkFor(effective_status, row.running);
        const pulse: f32 = if (mark_kind == .working) attentionPulse(state, row.project_index) else 1.0;
        queueStatusMark(state, mark_kind, trailing.mark_cx, cy, pip_color, pulse, clip);
        if (status_label.len > 0) {
            const label_color = if (focused) theme.COLOR_WHITE else pip_color;
            queuePaletteText(state, .{
                .x = trailing.label_x,
                .y = @round(cy - status_font * 0.65),
                .w = trailing.label_w + timer_space + theme.scaledUi(8.0),
                .h = status_font * 1.3,
            }, status_label, paletteColor(label_color), status_font, clip);
        }
    }
}

/// Clear space around the workspace switcher (split above and below its hairlines).
const SIDEBAR_SWITCHER_PAD_CSS: f32 = 20.0;

const SIDEBAR_COMPANION_ROW_H_CSS: f32 = 30.0;
const SIDEBAR_COMPANION_CAPTION_H_CSS: f32 = 24.0;

/// The "Needs you" row shows while something needs the user or the list is
/// open, and always when there is no top bar to carry the button.
fn needsYouRowShown(state: *runtime.AppState) bool {
    return companion_ui.sidebarNeedsYouTotal(state) > 0 or @import("needs_you_view.zig").isOpen() or !workspace_strip.isVisible(state);
}

/// Needs-you row + COMPANIONS caption + one row per companion (or the
/// "New companion" row when there is none); folded, just the caption.
fn companionsSectionHeight(state: *runtime.AppState) f32 {
    const row = theme.scaledUi(SIDEBAR_COMPANION_ROW_H_CSS);
    const rows: f32 = if (state.companion_controller.sidebar_collapsed) 0.0 else @floatFromInt(@max(companion_ui.sidebarCompanionCount(state), 1));
    const needs_row: f32 = if (needsYouRowShown(state)) row else 0.0;
    if (!state.companionSidebarEntryVisible()) return needs_row;
    return needs_row + theme.scaledUi(SIDEBAR_COMPANION_CAPTION_H_CSS) + rows * row;
}

fn companionsHovered(kind: SidebarHitKind, index: usize) bool {
    const key = companions_hover orelse return false;
    return key.kind == kind and key.project_index == index;
}

// Sidebar top (R2.2): the "Needs you" row, then the COMPANIONS section
// (fold caption with "+", one row per companion: live avatar, name, ★ for
// the lead, and needs-you badge, "N ws", or "idle"). It stands for the
// daemon's Companions workspace, which workspace lists leave out.
fn renderCompanionsSection(state: *runtime.AppState, rect: palette.Rect, clip: palette.Rect) void {
    const row_h = theme.scaledUi(SIDEBAR_COMPANION_ROW_H_CSS);
    const font = theme.scaledUi(13.5);
    const meta_font = theme.scaledUi(11.5);
    var y = rect.y;

    // Needs you, with a warning badge.
    const needs_total = companion_ui.sidebarNeedsYouTotal(state);
    const needs_selected = @import("needs_you_view.zig").isOpen();
    if (needsYouRowShown(state)) {
        const row: palette.Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = row_h };
        const total = needs_total;
        const hovered = companionsHovered(.companions, 0);
        if (needs_selected) {
            queuePaletteRoundedRect(state, row, paletteColor(selectedRowFill()), theme.scaledUi(8.0));
            const bar_w = @max(@round(theme.scaledUi(3.0)), 2.0);
            const bar_inset = theme.scaledUi(6.0);
            queuePaletteRoundedRect(state, snapRect(.{
                .x = row.x,
                .y = row.y + bar_inset,
                .w = bar_w,
                .h = @max(row.h - bar_inset * 2.0, bar_w),
            }), paletteColor(selectedBarColor()), bar_w * 0.5);
        } else if (hovered) {
            queuePaletteRoundedRect(state, row, paletteColor(hoverFill()), theme.scaledUi(8.0));
        }
        const cy = row.y + row.h * 0.5;
        const dot = theme.scaledUi(8.0);
        queuePaletteRoundedRect(state, .{ .x = row.x + theme.scaledUi(12.0), .y = cy - dot * 0.5, .w = dot, .h = dot }, paletteColor(if (total > 0) theme.warning() else theme.COLOR_TEXT_SUBTLE), dot * 0.5);
        queuePaletteText(state, .{ .x = row.x + theme.scaledUi(32.0), .y = @round(cy - font * 0.65), .w = row.w - theme.scaledUi(70.0), .h = font * 1.3 }, "Needs you", paletteColor(if (needs_selected or hovered or total > 0) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, clip);
        if (total > 0) _ = renderCompanionBadge(state, row, total, true, clip);
        addPaletteHit(row, .companions, 0, 0);
        offerTooltip(state, row, tooltipWithShortcut(state, "Everything that needs you", keyboardBindings(state, "companion")));
        y += row_h;
    }

    if (!state.companionSidebarEntryVisible()) return;
    const count = companion_ui.sidebarCompanionCount(state);
    // COMPANIONS caption with fold chevron, companion count (not device count), and "+".
    const caption_h = theme.scaledUi(SIDEBAR_COMPANION_CAPTION_H_CSS);
    const add_w = theme.scaledUi(24.0);
    const caption: palette.Rect = .{ .x = rect.x, .y = y, .w = rect.w - add_w - theme.scaledUi(4.0), .h = caption_h };
    const add: palette.Rect = .{ .x = rect.x + rect.w - add_w, .y = y + (caption_h - add_w) * 0.5, .w = add_w, .h = add_w };
    const collapsed = state.companion_controller.sidebar_collapsed;
    const caption_font = theme.scaledUi(SIDEBAR_SECTION_LABEL_FONT_CSS);
    const arena = state.palette_frame_text_arena.allocator();
    const caption_text = if (count >= 2)
        (if (collapsed)
            (std.fmt.allocPrint(arena, "Companions ({d}) ›", .{count}) catch "Companions ›")
        else
            (std.fmt.allocPrint(arena, "Companions ({d})", .{count}) catch "Companions"))
    else if (collapsed) "Companions ›" else "Companions";
    if (companionsHovered(.companions_toggle, 0)) queuePaletteRoundedRect(state, caption, paletteColor(hoverFill()), theme.scaledUi(theme.ui.RADIUS_SM));
    queuePaletteText(state, .{ .x = caption.x + theme.scaledUi(SIDEBAR_SECTION_CAPTION_INSET_CSS), .y = @round(caption.y + (caption_h - caption_font * 1.3) * 0.5), .w = caption.w, .h = caption_font * 1.3 }, caption_text, paletteColor(theme.COLOR_TEXT_SUBTLE), caption_font, clip);
    addPaletteHit(caption, .companions_toggle, 0, 0);
    offerTooltip(state, caption, if (count == 1) "Open companion" else if (collapsed) "Show companions" else "Hide companions");
    renderPaletteSidebarActionIcon(state, add, NF_COD_ADD, companionsHovered(.companions_add, 0), clip);
    addPaletteHit(add, .companions_add, 0, 0);
    offerTooltip(state, add, "New companion");
    y += caption_h;
    if (collapsed) return;

    const avatar = theme.scaledUi(22.0);
    if (count == 0) {
        const row: palette.Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = row_h };
        const hovered = companionsHovered(.companions_add, 1);
        if (hovered) queuePaletteRoundedRect(state, row, paletteColor(hoverFill()), theme.scaledUi(8.0));
        const cy = row.y + row.h * 0.5;
        companion_ui.drawSidebarAvatar(state, .{ .x = row.x + theme.scaledUi(5.0), .y = cy - avatar * 0.5, .w = avatar, .h = avatar }, clip);
        const loading_remote = state.companion_roster.remote_host_count > 0 and state.companion_roster.anyHostLoading();
        const empty_label = if (loading_remote) "Loading companions…" else "New companion";
        queuePaletteText(state, .{ .x = row.x + avatar + theme.scaledUi(15.0), .y = @round(cy - font * 0.65), .w = row.w - avatar - theme.scaledUi(20.0), .h = font * 1.3 }, empty_label, paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, clip);
        if (!loading_remote) {
            addPaletteHit(row, .companions_add, 1, 0);
            offerTooltip(state, row, "Create your first companion");
        }
        return;
    }
    const panel_open = state.companion_controller.visibility == .sidecar_open;
    const show_home_device = count >= 2 or state.companion_roster.multiHost();
    for (0..count) |index| {
        const info = companion_ui.sidebarCompanion(state, index);
        const row: palette.Rect = .{ .x = rect.x, .y = y, .w = rect.w, .h = row_h };
        y += row_h;
        const hovered = companionsHovered(.companion_row, index);
        const main_selected = !needs_selected and !info.is_remote and state.companionMainViewActive() and state.companion_roster.indexForThread(state.currentProject().id, state.currentThread().local_thread_id) == index;
        if (main_selected or (info.active and panel_open)) {
            queuePaletteRoundedRect(state, row, paletteColor(selectedRowFill()), theme.scaledUi(8.0));
            const bar_w = @max(@round(theme.scaledUi(3.0)), 2.0);
            const bar_inset = theme.scaledUi(6.0);
            queuePaletteRoundedRect(state, snapRect(.{
                .x = row.x,
                .y = row.y + bar_inset,
                .w = bar_w,
                .h = @max(row.h - bar_inset * 2.0, bar_w),
            }), paletteColor(selectedBarColor()), bar_w * 0.5);
        } else if (hovered) {
            queuePaletteRoundedRect(state, row, paletteColor(hoverFill()), theme.scaledUi(8.0));
        }
        const cy = row.y + row.h * 0.5;
        const avatar_rect: palette.Rect = .{ .x = row.x + theme.scaledUi(5.0), .y = cy - avatar * 0.5, .w = avatar, .h = avatar };
        companion_ui.drawSidebarAvatarRing(state, index, avatar_rect, clip);
        companion_ui.drawSidebarAvatarAt(state, index, avatar_rect, clip);
        var right = row.x + row.w - theme.scaledUi(8.0);
        // When a single companion owns every item in the "Needs you" row right
        // above, don't repeat the exact same amber [N] badge 24px below.
        const show_companion_badge = info.needs_you > 0 and !(count == 1 and info.needs_you == needs_total);
        if (show_companion_badge) {
            right = renderCompanionBadge(state, row, info.needs_you, true, clip) - theme.scaledUi(6.0);
        }
        // Always clearly name the companion's home device in multi-companion lists
        // or for remote companions, and surface offline availability clearly.
        {
            var meta_buf: [64]u8 = undefined;
            const setting_up = index < state.companion_roster.count and state.companion_roster.entries[index].setup_pending;
            const meta: []const u8 = if (!info.host_online)
                (std.fmt.bufPrint(&meta_buf, "{s} · offline", .{info.host_label}) catch "offline")
            else if (show_home_device or info.is_remote)
                info.host_label
            else if (show_companion_badge)
                ""
            else if (setting_up)
                "Setting up"
            else if (info.workspaces > 0)
                (std.fmt.bufPrint(&meta_buf, "{d} ws", .{info.workspaces}) catch "")
            else
                "idle";
            if (meta.len > 0) {
                const meta_w = text_measure.textWidth(.ui, meta_font, meta);
                queuePaletteText(state, .{ .x = right - meta_w, .y = @round(cy - meta_font * 0.65), .w = meta_w + 1.0, .h = meta_font * 1.3 }, meta, paletteColor(if (!info.host_online) theme.warning() else theme.COLOR_TEXT_SUBTLE), meta_font, clip);
                right -= meta_w + theme.scaledUi(6.0);
            }
        }
        const label_x = row.x + theme.scaledUi(5.0) + avatar + theme.scaledUi(10.0);
        const label = if (info.lead) std.fmt.allocPrint(arena, "{s} ★", .{info.name}) catch info.name else info.name;
        queuePaletteText(state, .{ .x = label_x, .y = @round(cy - font * 0.65), .w = @max(right - label_x, theme.scaledUi(24.0)), .h = font * 1.3 }, label, paletteColor(if (main_selected or hovered or (info.active and panel_open)) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, clip);
        addPaletteHit(row, .companion_row, index, 0);
        offerTooltip(state, row, std.fmt.allocPrint(arena, "Open {s} ({s})", .{ info.name, info.host_label }) catch "Open companion");
    }
}

// "Companions here": avatar and "<Name> · N chats", or "<Name> can't work
// here (limited to its workspaces)", for the scoped workspace.
fn renderCompanionsHere(state: *runtime.AppState, here: companion_ui.Here, rect: palette.Rect, clip: palette.Rect) void {
    const row_h = theme.scaledUi(26.0);
    const font = theme.scaledUi(12.0);
    const avatar = theme.scaledUi(18.0);
    const arena = state.palette_frame_text_arena.allocator();
    const caption_font = theme.scaledUi(SIDEBAR_SECTION_LABEL_FONT_CSS);
    queuePaletteText(state, .{ .x = rect.x + theme.scaledUi(SIDEBAR_SECTION_CAPTION_INSET_CSS), .y = rect.y, .w = rect.w, .h = caption_font * 1.3 }, "Companions here", paletteColor(theme.COLOR_TEXT_MUTED), caption_font, clip);
    const rows_y = rect.y + theme.scaledUi(20.0);
    for (here.entries[0..here.count], 0..) |entry, index| {
        const row: palette.Rect = .{ .x = rect.x, .y = rows_y + @as(f32, @floatFromInt(index)) * row_h, .w = rect.w, .h = row_h };
        const hovered = companionsHovered(.companion_here, entry.index);
        if (hovered) queuePaletteRoundedRect(state, row, paletteColor(hoverFill()), theme.scaledUi(7.0));
        const cy = row.y + row.h * 0.5;
        companion_ui.drawChipAvatar(state, entry.appearance, .{ .x = row.x + theme.scaledUi(6.0), .y = cy - avatar * 0.5, .w = avatar, .h = avatar }, clip);
        const text = if (entry.blocked)
            std.fmt.allocPrint(arena, "{s} can't work here (limited to {s})", .{ entry.name, entry.limited_to }) catch entry.name
        else if (entry.chats == 1)
            std.fmt.allocPrint(arena, "{s} · 1 chat", .{entry.name}) catch entry.name
        else
            std.fmt.allocPrint(arena, "{s} · {d} chats", .{ entry.name, entry.chats }) catch entry.name;
        const text_x = row.x + avatar + theme.scaledUi(14.0);
        queuePaletteText(state, .{ .x = text_x, .y = @round(cy - font * 0.65), .w = row.x + row.w - text_x, .h = font * 1.3 }, text, paletteColor(if (entry.blocked) theme.COLOR_TEXT_SUBTLE else if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, clip);
        addPaletteHit(row, .companion_here, entry.index, 0);
        offerTooltip(state, row, std.fmt.allocPrint(arena, "Open {s}", .{entry.name}) catch "Open companion");
    }
}

/// Count pill at a row's right edge; returns its left x.
fn renderCompanionBadge(state: *runtime.AppState, row: palette.Rect, count: usize, warning: bool, clip: palette.Rect) f32 {
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{count}) catch return row.x + row.w;
    const font = theme.scaledUi(11.5);
    const pill_h = theme.scaledUi(18.0);
    const pill_w = @max(text_measure.textWidth(.ui_bold, font, text) + theme.scaledUi(12.0), pill_h);
    const cy = row.y + row.h * 0.5;
    const pill: palette.Rect = .{ .x = row.x + row.w - theme.scaledUi(8.0) - pill_w, .y = cy - pill_h * 0.5, .w = pill_w, .h = pill_h };
    queuePaletteRoundedRect(state, pill, paletteColor(if (warning) theme.warning() else theme.borderMuted()), pill_h * 0.5);
    queuePaletteText(state, .{ .x = pill.x + (pill.w - text_measure.textWidth(.ui_bold, font, text)) * 0.5, .y = @round(cy - font * 0.65), .w = pill.w, .h = font * 1.3 }, text, paletteColor(if (warning) theme.COLOR_PANEL else theme.COLOR_TEXT_MUTED), font, clip);
    return pill.x;
}

/// Workspace switcher trigger: scope chip, scope label, Herdr badge, chevron.
/// `scope == null` is All Workspaces. Click opens the switcher popover;
/// right-click opens the selected workspace's context menu.
fn renderWorkspaceSwitcherTrigger(state: *runtime.AppState, rect: palette.Rect, scope: ?usize) void {
    workspace_switcher_anchor = rect;
    const open = state.command_controller.open and state.command_controller.mode == .workspaces;
    const hovered = switcher_trigger_hovered or open;
    const radius = theme.scaledUi(7.0);
    // No resting chrome: the trigger sits flush on the rail and only shows
    // the accent wash on hover / while the switcher is open.
    if (hovered) queuePaletteRoundedRect(state, snapRect(rect), paletteColor(hoverFill()), radius);
    addPaletteHit(rect, .workspace_switcher, state.sidebarProjectIndex(), 0);
    offerTooltip(state, rect, "Switch workspace");

    const projects = state.project_controller.projects.items;
    const chip = theme.scaledUi(22.0);
    const cy = rect.y + rect.h * 0.5;
    const chip_rect: palette.Rect = .{ .x = rect.x + theme.scaledUi(6.0), .y = cy - chip * 0.5, .w = chip, .h = chip };
    const project: ?*const native_state.Project = if (scope) |pi| (if (pi < projects.len) &projects[pi] else null) else null;
    queueWorkspaceChip(state, chip_rect, project, false, rect);

    const chevron_x = rect.x + rect.w - theme.scaledUi(18.0);
    var label_right = chevron_x - theme.scaledUi(6.0);
    if (project) |p| {
        if (herdrRuntimeBadgeLabel(p)) |badge| {
            const badge_w = theme.scaledUi(SIDEBAR_HERDR_BADGE_W_CSS);
            label_right -= badge_w;
            renderHerdrRuntimeBadge(state, .{ .x = label_right, .y = rect.y + theme.scaledUi(8.0), .w = badge_w, .h = rect.h - theme.scaledUi(16.0) }, badge, hovered, rect);
            label_right -= theme.scaledUi(6.0);
        }
    }
    var shortcut_buf: [16]u8 = undefined;
    const shortcut = if (state.alt_shortcut_hints_visible)
        if (state.command_controller.keyboard_config) |config|
            keybinds.formatAltKeyTipAt(&shortcut_buf, config.workspace_show_all, 0)
        else
            ""
    else
        "";
    const label = if (project) |p| p.label else "All workspaces";
    const label_x = chip_rect.x + chip + theme.scaledUi(10.0);
    const font = theme.scaledUi(14.0);
    queuePaletteText(state, .{
        .x = label_x,
        .y = @round(cy - font * 0.65),
        .w = @max(label_right - label_x, theme.scaledUi(24.0)),
        .h = font * 1.3,
    }, label, paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, rect);
    if (shortcut.len > 0) {
        renderSidebarShortcutKeyTip(state, rect, rect, shortcut);
    } else {
        queuePaletteChevron(state, chevron_x, cy, if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE, false);
    }
}

/// One OPEN-list entry: a standalone pane or a whole split tile, addressed
/// by the first pane of its scroll group in persisted pane order.
const OpenUnit = struct {
    project_index: usize,
    pane_index: usize,
    /// Latest activity across the unit's panes (unix ms); orders All Workspaces.
    recency_ms: i64,
};

/// OPEN units in display order. A single-workspace scope keeps layout order;
/// All Workspaces interleaves every workspace's units newest-activity first
/// (stable, so ties keep workspace + layout order).
fn collectOpenUnits(state: *runtime.AppState, all_scope: bool) []OpenUnit {
    const projects = state.project_controller.projects.items;
    const selected_index = state.sidebarProjectIndex();
    var total: usize = 0;
    for (projects, 0..) |*project, index| {
        if (runtime.AppState.isCompanionsWorkspace(project)) continue;
        if (!all_scope and index != selected_index) continue;
        total += project.workspace_layout.panes.items.len;
    }
    const units = state.palette_frame_text_arena.allocator().alloc(OpenUnit, total) catch return &.{};
    var count: usize = 0;
    for (projects, 0..) |*project, project_index| {
        if (runtime.AppState.isCompanionsWorkspace(project)) continue;
        if (!all_scope and project_index != selected_index) continue;
        const layout = &project.workspace_layout;
        for (layout.panes.items, 0..) |pane, pane_index| {
            if (!isOpenUnitHead(layout, pane_index)) continue;
            const group_id = layout.scrollGroupIdForPane(pane.id).?;
            var recency: i64 = 0;
            for (layout.panes.items) |*member| {
                if (layout.scrollGroupIdForPane(member.id) != group_id) continue;
                recency = @max(recency, paneRecencyMs(state, project_index, project, member));
            }
            units[count] = .{ .project_index = project_index, .pane_index = pane_index, .recency_ms = recency };
            count += 1;
        }
    }
    const result = units[0..count];
    if (all_scope) std.sort.insertion(OpenUnit, result, {}, openUnitNewerFirst);
    return result;
}

fn openUnitNewerFirst(_: void, a: OpenUnit, b: OpenUnit) bool {
    return a.recency_ms > b.recency_ms;
}

/// True only in legacy top-bar-disabled mode while the visible sidebar lists
/// every workspace. When the unified top tab strip is active, Ctrl+1..0 and
/// Ctrl+Tab always follow the top tab strip identically in both sidebar-open
/// and sidebar-closed states.
pub fn allWorkspacesOrderActive(state: *const runtime.AppState) bool {
    if (workspace_strip.isVisible(state)) return false;
    return state.sidebar_all_workspaces and !state.isSidebarHidden() and state.project_controller.projects.items.len > 0;
}

fn focusOpenUnit(state: *runtime.AppState, unit: OpenUnit) bool {
    const layout = &state.project_controller.projects.items[unit.project_index].workspace_layout;
    const group_id = layout.scrollGroupIdForPane(layout.panes.items[unit.pane_index].id) orelse return false;
    return state.selectWorkspaceTab(unit.project_index, group_id);
}

/// Index of the unit holding the focused pane of the selected workspace.
fn focusedOpenUnitIndex(state: *runtime.AppState, units: []const OpenUnit) ?usize {
    const projects = state.project_controller.projects.items;
    const selected = state.sidebarProjectIndex();
    if (selected >= projects.len) return null;
    const layout = &projects[selected].workspace_layout;
    const focused = layout.focused_pane_id orelse return null;
    for (units, 0..) |unit, index| {
        if (unit.project_index == selected and openUnitContainsPane(layout, unit.pane_index, focused)) return index;
    }
    return null;
}

/// Ctrl+1…Ctrl+0 / `pane_select`: the N-th row of the sidebar under All
/// Workspaces, else the N-th tab of the selected workspace.
pub fn selectOpenRowAtOrdinal(state: *runtime.AppState, ordinal: usize) bool {
    if (!allWorkspacesOrderActive(state)) return state.selectWorkspaceTabAtIndex(ordinal);
    const units = collectOpenUnits(state, true);
    if (ordinal >= units.len) return false;
    return focusOpenUnit(state, units[ordinal]);
}

/// Steps focus to the previous/next sidebar row under All Workspaces,
/// crossing into other workspaces. Returns false outside that scope (or at
/// an end without `wrap`) so callers can fall back to their own order.
/// `wrap` cycles past either end (Ctrl+Tab) instead of stopping (hjkl).
pub fn focusAdjacentOpenRow(state: *runtime.AppState, forward: bool, wrap: bool) bool {
    if (!allWorkspacesOrderActive(state)) return false;
    const units = collectOpenUnits(state, true);
    if (units.len == 0) return false;
    const current = focusedOpenUnitIndex(state, units) orelse return focusOpenUnit(state, units[0]);
    const target = if (forward)
        (if (current + 1 < units.len) current + 1 else if (wrap) 0 else return false)
    else
        (if (current > 0) current - 1 else if (wrap) units.len - 1 else return false);
    if (target == current) return false;
    return focusOpenUnit(state, units[target]);
}

/// Last activity of one pane in unix ms: a chat's last turn activity, or a
/// terminal's last status change. Browsers carry no activity signal.
fn paneRecencyMs(
    state: *runtime.AppState,
    project_index: usize,
    project: *const native_state.Project,
    pane: *const native_state.WorkspacePane,
) i64 {
    return switch (pane.ref) {
        .chat => |ref| if (ref.thread_index < project.threads.items.len)
            project.threads.items[ref.thread_index].last_activity_at *| std.time.ms_per_s
        else
            0,
        .terminal => |ref| if (state.projectTerminalSurface(project_index, ref.dock_id)) |surface|
            surface.status_changed_at_ms
        else
            0,
        .browser, .file => 0,
    };
}

/// True for a rooted pane that is the first of its scroll group (tile).
fn isOpenUnitHead(layout: *const native_state.WorkspaceLayout, pane_index: usize) bool {
    const pane = layout.panes.items[pane_index];
    // Side-panel browsers belong to their tab, not the OPEN list; listing
    // them would also let Ctrl+N/Ctrl+Tab focus a hidden page.
    if (layout.isDockedPane(pane.id)) return false;
    const group_id = layout.scrollGroupIdForPane(pane.id) orelse return false;
    if (layout.scrollGroupPaneCount(group_id) <= 1) return true;
    if (layout.root == null) return false;
    for (layout.panes.items[0..pane_index]) |earlier| {
        if (layout.scrollGroupIdForPane(earlier.id) == group_id) return false;
    }
    return true;
}

fn openUnitContainsPane(layout: *const native_state.WorkspaceLayout, pane_index: usize, pane_id: native_state.WorkspacePaneId) bool {
    const group_id = layout.scrollGroupIdForPane(layout.panes.items[pane_index].id) orelse return false;
    return layout.scrollGroupIdForPane(pane_id) == group_id;
}

const OpenUnitHeight = struct { row: f32, step: f32 };

/// Drawn height and vertical advance of one OPEN unit.
fn openUnitHeight(layout: *const native_state.WorkspaceLayout, pane_index: usize) OpenUnitHeight {
    const row_h = theme.scaledUi(SIDEBAR_THREAD_ROW_HEIGHT_CSS);
    const group_id = layout.scrollGroupIdForPane(layout.panes.items[pane_index].id) orelse return .{ .row = row_h, .step = theme.scaledUi(SIDEBAR_THREAD_ROW_STEP_CSS) };
    if (layout.scrollGroupPaneCount(group_id) <= 1) return .{ .row = row_h, .step = theme.scaledUi(SIDEBAR_THREAD_ROW_STEP_CSS) };
    const tile_gap = theme.scaledUi(4.0);
    const tile_row_h = theme.scaledUi(SIDEBAR_TILE_ROW_HEIGHT_CSS);
    const rows = if (layout.root) |root| sidebarScrollGroupRows(layout, root, group_id) else 1;
    const group_h = tile_row_h * @as(f32, @floatFromInt(@max(rows, 1))) +
        tile_gap * @as(f32, @floatFromInt(if (rows > 0) rows - 1 else 0));
    return .{ .row = group_h, .step = group_h + tile_gap };
}

fn revealSidebarRow(scroll_y: f32, row_y: f32, row_h: f32, clip: palette.Rect, max_scroll_y: f32) f32 {
    const visible_y = row_y - scroll_y;
    if (visible_y < clip.y) return theme.clampf(scroll_y + visible_y - clip.y, 0.0, max_scroll_y);
    if (visible_y + row_h > clip.y + clip.h) return theme.clampf(scroll_y + visible_y + row_h - clip.y - clip.h, 0.0, max_scroll_y);
    return scroll_y;
}

test "list bodies keep natural heights that fit and share the rest evenly" {
    // Everything fits: natural heights.
    try std.testing.expectEqual([3]f32{ 80, 120, 0 }, fitListBodies(400, .{ 80, 120, 0 }, 40));
    // A short list keeps its height; the overflowing one gets the rest.
    try std.testing.expectEqual([3]f32{ 100, 200, 0 }, fitListBodies(300, .{ 100, 500, 0 }, 40));
    // All overflow: an even share each.
    try std.testing.expectEqual([3]f32{ 100, 100, 100 }, fitListBodies(300, .{ 500, 500, 500 }, 40));
    // Never below one row while a list has rows, even with no room.
    try std.testing.expectEqual([3]f32{ 40, 40, 0 }, fitListBodies(-20, .{ 400, 400, 0 }, 40));
}

test "chat rows draw the orchestrating icon only while linked chats work" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        setDoneSectionExpanded(false);
        list_scroll_y = @splat(0.0);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "ws_orch", "Orch", "/tmp/ws-orch", 0));
    state.project_controller.selected_index = 0;
    const project = &state.project_controller.projects.items[0];
    for (0..2) |n| {
        const index = try project.addThread(allocator);
        const thread = &project.threads.items[index];
        thread.committed = true;
        thread.last_activity_at = @intCast(100 + n);
        // Settled parents: neither has a turn of its own.
        state.setSidebarThreadPinned(project.id, thread.local_thread_id, true);
    }
    const parent = project.threads.items[project.threads.items.len - 1].local_thread_id;
    const Frame = struct {
        fn commands(s: *runtime.AppState, width: f32) usize {
            s.palette_overlay_batch.commands.clearRetainingCapacity();
            renderPalette(s, .{ .x = 0, .y = 0, .w = width, .h = 600 });
            return s.palette_overlay_batch.commands.items.len;
        }
    };
    // One icon is three nodes and four lines.
    // Unpinned rows on the narrow rail carry it in the action slot.
    setDoneSectionExpanded(true);
    for ([_]f32{ 180, 260 }) |width| for ([_]bool{ true, false }) |pinned| {
        state.setSidebarThreadPinned("ws_orch", parent, pinned);
        state.orchestrating_chats.adopt(allocator, null);
        const plain = Frame.commands(&state, width);
        state.orchestrating_chats.adopt(allocator, &.{.{ .workspace_id = "ws_orch", .local_thread_id = parent, .working_children = 2 }});
        try std.testing.expectEqual(plain + 7, Frame.commands(&state, width));
        state.orchestrating_chats.adopt(allocator, &.{});
        try std.testing.expectEqual(plain, Frame.commands(&state, width));
    };

    // The icon costs the title one icon and a gap, and says what it means.
    const row: palette.Rect = .{ .x = 0, .y = 0, .w = 200, .h = 30 };
    tooltip_offer_count = 0;
    defer tooltip_offer_count = 0;
    try std.testing.expectEqual(@as(f32, 150), queueOrchestratingIcon(&state, 0, 150, 30, row, false, row));
    try std.testing.expectEqual(@as(usize, 0), tooltip_offer_count);
    const title_right = queueOrchestratingIcon(&state, 2, 150, 30, row, false, row);
    try std.testing.expectApproxEqAbs(150 - theme.scaledUi(orchestrating_icon.SIZE_CSS + orchestrating_icon.GAP_CSS), title_right, 0.01);
    try std.testing.expectEqual(@as(usize, 1), tooltip_offer_count);
    try std.testing.expectEqualStrings("Orchestrating: 2 chats working", tooltip_offers[0].label);
    try std.testing.expect(tooltip_offers[0].target.x >= title_right);
}

test "Pinned, Active and Done scroll independently; collapsed Done takes no height or wheel" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        setDoneSectionExpanded(false);
        list_scroll_y = @splat(0.0);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    setDoneSectionExpanded(false);
    list_scroll_y = @splat(0.0);
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "ws_lists", "Lists", "/tmp/ws-lists", 0));
    state.project_controller.selected_index = 0;
    // 10 pinned, 10 running (Active) and 10 finished (Done) chats.
    for (0..30) |n| {
        const project = &state.project_controller.projects.items[0];
        const index = try project.addThread(allocator);
        const thread = &project.threads.items[index];
        thread.committed = true;
        thread.last_activity_at = @intCast(100 + n);
        if (n < 10) state.setSidebarThreadPinned(project.id, thread.local_thread_id, true);
        if (n >= 10 and n < 20) thread.send_state.status = .pending;
    }
    defer for (state.project_controller.projects.items[0].threads.items) |*thread| {
        thread.send_state.status = .idle;
    };
    const rail: palette.Rect = .{ .x = 0, .y = 0, .w = 260, .h = 600 };
    const center = struct {
        fn of(r: palette.Rect) [2]f32 {
            return .{ r.x + r.w * 0.5, r.y + r.h * 0.5 };
        }
    }.of;

    // Done collapsed: Pinned and Active both overflow; Done has no body.
    renderPalette(&state, rail);
    const pinned_body = listBodyForTest(.pinned);
    const active_body = listBodyForTest(.active);
    try std.testing.expect(pinned_body.h > 0 and active_body.h > 0);
    try std.testing.expect(listMaxScrollForTest(.pinned) > 0 and listMaxScrollForTest(.active) > 0);
    try std.testing.expectEqual(@as(f32, 0), listBodyForTest(.done).h);
    try std.testing.expectEqual(@as(f32, 0), listMaxScrollForTest(.done));
    try std.testing.expect(pinned_body.y + pinned_body.h <= active_body.y);

    // The wheel scrolls only the hovered list.
    const over_active = center(active_body);
    try std.testing.expect(handlePaletteWheel(over_active[0], over_active[1], -1.0));
    try std.testing.expect(listScrollForTest(.active) > 0);
    try std.testing.expectEqual(@as(f32, 0), listScrollForTest(.pinned));
    const over_pinned = center(pinned_body);
    _ = handlePaletteWheel(over_pinned[0], over_pinned[1], -1.0);
    try std.testing.expect(listScrollForTest(.pinned) > 0);
    const active_scrolled = listScrollForTest(.active);
    // Over the captions or the Done toggle nothing scrolls.
    _ = handlePaletteWheel(over_pinned[0], pinned_body.y - 4.0, -1.0);
    try std.testing.expectEqual(active_scrolled, listScrollForTest(.active));

    // Expanding Done gives it its own body; all three overflow and share.
    setDoneSectionExpanded(true);
    renderPalette(&state, rail);
    const done_body = listBodyForTest(.done);
    try std.testing.expect(done_body.h > 0 and listMaxScrollForTest(.done) > 0);
    try std.testing.expect(listBodyForTest(.active).y + listBodyForTest(.active).h <= done_body.y);
    try std.testing.expect(done_body.y + done_body.h <= rail.y + rail.h);
    try std.testing.expect(listBodyForTest(.pinned).h < pinned_body.h);
    const over_done = center(done_body);
    const pinned_before = listScrollForTest(.pinned);
    const active_before = listScrollForTest(.active);
    _ = handlePaletteWheel(over_done[0], over_done[1], -1.0);
    try std.testing.expect(listScrollForTest(.done) > 0);
    try std.testing.expectEqual(pinned_before, listScrollForTest(.pinned));
    try std.testing.expectEqual(active_before, listScrollForTest(.active));
    // Scrolling far down clamps to that list's own end.
    for (0..40) |_| _ = handlePaletteWheel(over_done[0], over_done[1], -1.0);
    try std.testing.expectEqual(listMaxScrollForTest(.done), listScrollForTest(.done));

    // Collapsing Done hands its height back and drops its scroll input.
    setDoneSectionExpanded(false);
    renderPalette(&state, rail);
    try std.testing.expectEqual(@as(f32, 0), listBodyForTest(.done).h);
    try std.testing.expectEqual(@as(f32, 0), listScrollForTest(.done));
    try std.testing.expectEqual(pinned_body.h, listBodyForTest(.pinned).h);
    try std.testing.expectEqual(active_body.h, listBodyForTest(.active).h);
    _ = handlePaletteWheel(over_done[0], over_done[1], -1.0);
    try std.testing.expectEqual(@as(f32, 0), listScrollForTest(.done));

    // Reopening starts Done at its top; the other lists kept their place.
    setDoneSectionExpanded(true);
    renderPalette(&state, rail);
    try std.testing.expect(listBodyForTest(.done).h > 0);
    try std.testing.expectEqual(@as(f32, 0), listScrollForTest(.done));
    try std.testing.expect(listScrollForTest(.pinned) > 0);
}

test "sidebar reveals a newly focused row past the viewport edge" {
    const clip: palette.Rect = .{ .x = 0.0, .y = 100.0, .w = 240.0, .h = 200.0 };
    try std.testing.expectEqual(@as(f32, 48.0), revealSidebarRow(0.0, 304.0, 44.0, clip, 80.0));
    try std.testing.expectEqual(@as(f32, 12.0), revealSidebarRow(80.0, 112.0, 44.0, clip, 80.0));
    try std.testing.expectEqual(@as(f32, 0.0), revealSidebarRow(0.0, 150.0, 44.0, clip, 80.0));
}

/// Pinned command-palette trigger, kept deliberately quiet: a search glyph,
/// muted "Search" label, and the configured shortcut as plain muted text.
/// No box/border/badge chrome — it uses the same accent hover wash as list
/// rows so it reads as part of the rail under any theme.
fn renderPaletteSearchTrigger(state: *runtime.AppState, rect: palette.Rect) void {
    const hovered = search_trigger_hovered;
    const snapped = theme.ui.snapEdges(rect);
    const fill = if (hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceInput();
    const edge = if (hovered) theme.ui.borderControlHover() else theme.ui.borderSubtle();
    state.palette_overlay_batch.panel(
        state.allocator,
        snapped,
        paletteColor(fill),
        paletteColor(edge),
        theme.scaledUi(theme.ui.RADIUS_SM),
        theme.ui.hairlineWidth(),
    ) catch {};
    addPaletteHit(rect, .command_palette, 0, 0);
    offerTooltip(state, rect, tooltipWithShortcut(state, "Search chats and commands", keyboardBindings(state, "command_palette")));

    const cy = rect.y + rect.h * 0.5;
    const fg = if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    const icon_font = theme.scaledUi(12.5);
    queuePaletteIcon(state, .{
        .x = rect.x + theme.scaledUi(9.0),
        .y = cy - icon_font * 0.55,
        .w = icon_font,
        .h = icon_font,
    }, NF_COD_SEARCH, icon_font, paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_SUBTLE), null);

    const label_font = theme.scaledUi(theme.ui.FONT_META);
    queuePaletteText(state, .{
        .x = rect.x + theme.scaledUi(28.0),
        .y = @round(cy - label_font * 0.65),
        .w = theme.scaledUi(80.0),
        .h = label_font * 1.3,
    }, "Search", paletteColor(fg), label_font, rect);

    const hint = command_palette.commandPaletteShortcutHint(state);
    if (hint.len == 0) return;
    // Shortcut hint at the "Search" label's size (full-opacity muted text):
    // the regular UI face reads a step smaller than the bold rail text, so
    // it does not go below the label beside it.
    const hint_font = label_font;
    const hint_w = runtime.paletteUiTextPrefixWidth(hint, hint_font, hint.len);
    queuePaletteUiText(state, .{
        .x = rect.x + rect.w - hint_w - theme.scaledUi(8.0),
        .y = @round(cy - hint_font * 0.65),
        .w = hint_w + theme.scaledUi(6.0),
        .h = hint_font * 1.3,
    }, hint, paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), hint_font, rect);
}

const AttentionClusterRow = struct {
    project_index: usize,
    pane: *const native_state.WorkspacePane,
    completed_at_ms: ?i64,
};

const AttentionClusterLayout = struct {
    content_h: f32,
    viewport_h: f32,
};

/// Sizes the pinned ACTIVE cluster: grow with row count until the ~10-row
/// cap (or until the remaining rail would starve the workspace tree).
fn attentionClusterLayout(
    row_count: usize,
    available_list_h: f32,
    row_step: f32,
    label_h: f32,
    trailing_h: f32,
    max_rows: usize,
    workspace_min_h: f32,
) AttentionClusterLayout {
    if (row_count == 0 or available_list_h <= 0.0) return .{ .content_h = 0.0, .viewport_h = 0.0 };
    const content_h = label_h + @as(f32, @floatFromInt(row_count)) * row_step + trailing_h;
    const max_rows_h = label_h + @as(f32, @floatFromInt(max_rows)) * row_step + trailing_h;
    const max_from_space = if (available_list_h > workspace_min_h)
        available_list_h - workspace_min_h
    else
        available_list_h * 0.5;
    return .{
        .content_h = content_h,
        .viewport_h = @min(content_h, @min(max_rows_h, max_from_space)),
    };
}

fn attentionClusterLayoutForRail(row_count: usize, available_list_h: f32) AttentionClusterLayout {
    return attentionClusterLayout(
        row_count,
        available_list_h,
        theme.scaledUi(SIDEBAR_THREAD_ROW_STEP_CSS),
        theme.scaledUi(SIDEBAR_ACTIVE_LABEL_H_CSS),
        theme.scaledUi(SIDEBAR_ACTIVE_TRAILING_H_CSS),
        SIDEBAR_ACTIVE_MAX_ROWS,
        theme.scaledUi(SIDEBAR_WORKSPACE_MIN_H_CSS),
    );
}

/// Pinned "ACTIVE" cluster: every working/waiting/done/error pane across all
/// workspaces, including the selected workspace. Pending completions sort
/// first in completion order. The caption and divider stay put; only the
/// row list scrolls when the cluster overflows its cap.
fn renderAttentionClusterSection(
    state: *runtime.AppState,
    x: f32,
    rail_w: f32,
    rows: []const AttentionClusterRow,
    clip: palette.Rect,
    motion_t: f32,
) void {
    if (rows.len == 0 or clip.h <= 0.0) return;

    const label_h = theme.scaledUi(SIDEBAR_ACTIVE_LABEL_H_CSS);
    const trailing_h = theme.scaledUi(SIDEBAR_ACTIVE_TRAILING_H_CSS);
    const row_h = theme.scaledUi(SIDEBAR_THREAD_ROW_HEIGHT_CSS);
    const row_step = theme.scaledUi(SIDEBAR_THREAD_ROW_STEP_CSS);
    const rows_clip: palette.Rect = .{
        .x = clip.x,
        .y = clip.y + label_h,
        .w = clip.w,
        .h = @max(clip.h - label_h - trailing_h, 0.0),
    };
    const content_h = @as(f32, @floatFromInt(rows.len)) * row_step;
    attention_max_scroll_y = @max(0.0, content_h - rows_clip.h);
    attention_scroll_y = theme.clampf(attention_scroll_y, 0.0, attention_max_scroll_y);

    const rows_top = rows_clip.y - attention_scroll_y;
    for (rows, 0..) |row, active_index| {
        const project = &state.project_controller.projects.items[row.project_index];
        const target_y = @as(f32, @floatFromInt(active_index)) * row_step;
        const shown_y = activeRowShownY(row.project_index, row.pane.id, target_y, motion_t);
        const row_rect: palette.Rect = .{ .x = x, .y = rows_top + shown_y, .w = rail_w, .h = row_h };
        if (rowVisible(row_rect, rows_clip)) {
            // Chips follow `rowShowsWorkspaceChip`, shared with OPEN, so both
            // sections keep one icon-slot layout.
            renderOpenPaneRow(state, row.project_index, project, row.pane, row_rect, rows_clip, true, true, active_index, false);
        } else {
            // Scrolled out of the cluster: keep it reachable by keyboard.
            addFocusStop(row_rect, rows_clip, .open_pane, row.project_index, row.pane.id);
        }
    }

    // Caption and divider paint after the rows so a scrolled row cannot cover
    // the section chrome — same overwrite trick as the rail header.
    queuePaletteRect(state, .{
        .x = clip.x,
        .y = clip.y,
        .w = clip.w - theme.scaledUi(1.0),
        .h = label_h,
    }, paletteColor(theme.COLOR_PANEL));
    queuePaletteText(state, .{
        .x = x,
        .y = clip.y,
        .w = rail_w,
        .h = theme.scaledUi(18.0),
    }, "Active", paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(SIDEBAR_SECTION_LABEL_FONT_CSS), clip);

    const divider_band: palette.Rect = .{
        .x = clip.x,
        .y = clip.y + clip.h - trailing_h,
        .w = clip.w - theme.scaledUi(1.0),
        .h = trailing_h,
    };
    queuePaletteRect(state, divider_band, paletteColor(theme.COLOR_PANEL));
    queuePaletteRect(state, .{
        .x = x,
        .y = divider_band.y + theme.scaledUi(2.0),
        .w = rail_w,
        .h = theme.scaledUi(1.0),
    }, paletteColor(theme.borderMuted()));

    renderSidebarOverflowScrollbar(state, rows_clip, attention_scroll_y, attention_max_scroll_y);
}

fn collectAttentionClusterRows(state: *runtime.AppState, rows: []AttentionClusterRow) usize {
    var row_count: usize = 0;
    for (state.project_controller.projects.items, 0..) |*project, project_index| {
        // The hidden Companions workspace is surfaced under COMPANIONS, never ACTIVE.
        if (runtime.AppState.isCompanionsWorkspace(project)) continue;
        // ACTIVE is global: it lists working/waiting panes from every open
        // workspace regardless of the switcher scope (scope filters OPEN only).
        for (project.workspace_layout.panes.items) |*pane| {
            if (!paneNeedsAttention(state, project_index, project, pane)) continue;
            var duplicate = false;
            for (rows[0..row_count]) |row| {
                if (row.project_index != project_index) continue;
                duplicate = switch (pane.ref) {
                    .chat => |ref| switch (row.pane.ref) {
                        .chat => |existing| existing.thread_index == ref.thread_index,
                        else => false,
                    },
                    .terminal => |ref| switch (row.pane.ref) {
                        .terminal => |existing| existing.dock_id == ref.dock_id,
                        else => false,
                    },
                    .browser => false,
                    .file => |ref| switch (row.pane.ref) {
                        .file => |existing| std.mem.eql(u8, existing.path, ref.path),
                        else => false,
                    },
                };
                if (duplicate) break;
            }
            if (duplicate or row_count >= rows.len) continue;
            rows[row_count] = .{
                .project_index = project_index,
                .pane = pane,
                .completed_at_ms = paneCompletionTime(state, project_index, pane),
            };
            row_count += 1;
        }
    }
    return row_count;
}

/// ACTIVE rows of the current sidebar pass; empty outside it.
var frame_active_rows: []const AttentionClusterRow = &.{};

fn paneShownInActive(project_index: usize, pane_id: native_state.WorkspacePaneId) bool {
    for (frame_active_rows) |row| {
        if (row.project_index == project_index and row.pane.id == pane_id) return true;
    }
    return false;
}

/// Focuses the Active row at the same sorted position used by the activity sidebar
/// (current in-flight work only, independent of which panes/tabs are open).
pub fn focusAttentionClusterRowAtIndex(state: *runtime.AppState, row_index: usize) bool {
    var buf: [palette_hits.len]ActivityRow = undefined;
    const activity = collectActivityRows(state, true, &buf);
    if (row_index >= activity.active.len) return false;
    focusActivityRow(state, activity.active[row_index]);
    return true;
}

/// Cycles through only the rows currently shown in the global Active section.
pub fn focusAdjacentAttentionClusterRow(state: *runtime.AppState, delta: i32) bool {
    if (delta == 0) return false;
    var buf: [palette_hits.len]ActivityRow = undefined;
    const activity = collectActivityRows(state, true, &buf);
    if (activity.active.len == 0) return false;
    var current_index: ?usize = null;
    for (activity.active, 0..) |candidate, index| {
        if (isActivityRowSelected(state, candidate)) {
            current_index = index;
            break;
        }
    }
    const target_index: usize = if (current_index) |idx|
        (if (delta < 0) (if (idx == 0) activity.active.len - 1 else idx - 1) else (idx + 1) % activity.active.len)
    else
        (if (delta < 0) activity.active.len - 1 else 0);
    focusActivityRow(state, activity.active[target_index]);
    return true;
}

fn adjacentAttentionClusterRowIndex(
    rows: []const AttentionClusterRow,
    current_project_index: usize,
    current_pane_id: ?native_state.WorkspacePaneId,
    delta: i32,
) usize {
    std.debug.assert(rows.len > 0);
    std.debug.assert(delta != 0);
    var current_index: ?usize = null;
    if (current_pane_id) |pane_id| {
        for (rows, 0..) |row, index| {
            if (row.project_index == current_project_index and row.pane.id == pane_id) {
                current_index = index;
                break;
            }
        }
    }

    if (current_index) |index| {
        if (delta < 0) return if (index == 0) rows.len - 1 else index - 1;
        return if (index + 1 == rows.len) 0 else index + 1;
    }
    return if (delta < 0) rows.len - 1 else 0;
}

fn sortAttentionClusterRows(rows: []AttentionClusterRow) void {
    var sort_index: usize = 1;
    while (sort_index < rows.len) : (sort_index += 1) {
        const current = rows[sort_index];
        var insert_index = sort_index;
        while (insert_index > 0 and attentionClusterRowLessThan(current, rows[insert_index - 1])) : (insert_index -= 1) {
            rows[insert_index] = rows[insert_index - 1];
        }
        rows[insert_index] = current;
    }
}

fn paneCompletionTime(
    state: *const runtime.AppState,
    project_index: usize,
    pane: *const native_state.WorkspacePane,
) ?i64 {
    return switch (pane.ref) {
        .chat => |ref| blk: {
            if (project_index >= state.project_controller.projects.items.len) break :blk null;
            const project = &state.project_controller.projects.items[project_index];
            if (ref.thread_index >= project.threads.items.len) break :blk null;
            const thread = &project.threads.items[ref.thread_index];
            break :blk if (thread.completion_pending) thread.completed_at_ms else null;
        },
        .terminal => |ref| blk: {
            const surface = state.projectTerminalSurface(project_index, ref.dock_id) orelse break :blk null;
            break :blk if (surface.completion_pending) surface.completed_at_ms else null;
        },
        else => null,
    };
}

fn attentionClusterRowLessThan(left: AttentionClusterRow, right: AttentionClusterRow) bool {
    if (left.completed_at_ms != null and right.completed_at_ms == null) return true;
    if (left.completed_at_ms == null or right.completed_at_ms == null) return false;
    if (left.completed_at_ms.? != right.completed_at_ms.?) return left.completed_at_ms.? < right.completed_at_ms.?;
    if (left.project_index != right.project_index) return left.project_index < right.project_index;
    return left.pane.id < right.pane.id;
}

fn herdrRuntimeBadgeLabel(project: *const native_state.Project) ?[]const u8 {
    _ = project.herdr_link orelse return null;
    return "HERDR";
}

// Renders the compact Herdr runtime badge inside a workspace row.
fn renderHerdrRuntimeBadge(state: *runtime.AppState, rect: palette.Rect, label: []const u8, emphasized: bool, clip: palette.Rect) void {
    // Accent washes so the badge follows the active theme; the emphasized
    // state reverses the label out against the stronger fill.
    const bg = if (emphasized)
        theme.withAlpha(theme.COLOR_GREEN, 200)
    else
        theme.wash(theme.COLOR_GREEN, 56);
    queuePaletteRoundedRect(state, rect, paletteColor(bg), theme.scaledUi(6.0));
    queuePaletteText(state, .{
        .x = rect.x + theme.scaledUi(6.0),
        .y = rect.y + theme.scaledUi(1.0),
        .w = rect.w - theme.scaledUi(12.0),
        .h = rect.h,
    }, label, paletteColor(if (emphasized) theme.background() else theme.COLOR_TEXT_MUTED), theme.scaledUi(9.0), clip);
}

/// Renders the sidebar collapse/expand toggle used by both rails: a modern
/// panel-left codicon (filled while expanded, hollow while collapsed) with the
/// same hover treatment as the settings button, replacing the old "<"/">" text.
fn renderPaletteSidebarToggle(state: *runtime.AppState, rect: palette.Rect, expanded: bool) void {
    const hovered = state.transcript_controller.palette_mouse_in_workspace and rectContainsPoint(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    if (hovered) {
        queuePaletteRoundedRect(state, rect, paletteColor(hoverFill()), theme.scaledUi(8.0));
    }
    queueSidebarToggleGlyph(state, rect, expanded, hovered, null);
    addPaletteHit(rect, .collapse, 0, 0);
    // A hover-revealed (hidden) rail pins open on click; a shown one hides.
    const label = if (state.isSidebarHidden()) "Keep sidebar open" else "Hide sidebar";
    offerTooltip(state, rect, tooltipWithShortcut(state, label, keyboardBindings(state, "toggle_sidebar_hidden")));
}

/// Panel-left codicon centered in `rect` (filled while the rail is shown,
/// hollow while hidden). Shared with the workspace tab strip's leading
/// show-sidebar button.
pub fn queueSidebarToggleGlyph(state: *runtime.AppState, rect: palette.Rect, expanded: bool, hovered: bool, clip: ?palette.Rect) void {
    const fg = if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    const icon_font = @min(theme.scaledUi(17.0), rect.h);
    // One glyph in the rail header and the collapsed strip: the same action
    // (show/hide the sidebar) never changes icon; the tooltip says which.
    _ = expanded;
    const glyph = NF_COD_LAYOUT_SIDEBAR_LEFT;
    queuePaletteIcon(state, .{
        .x = rect.x + (rect.w - icon_font) * 0.5,
        .y = rect.y + (rect.h - icon_font) * 0.5,
        .w = icon_font,
        .h = icon_font,
    }, glyph, icon_font, paletteColor(fg), clip);
}

/// Mirror of `queueSidebarToggleGlyph` for the right side panel toggle.
pub fn queueSidePanelToggleGlyph(state: *runtime.AppState, rect: palette.Rect, open: bool, hovered: bool, clip: ?palette.Rect) void {
    const fg = if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    const icon_font = @min(theme.scaledUi(17.0), rect.h);
    const glyph = if (open) NF_COD_LAYOUT_SIDEBAR_RIGHT else NF_COD_LAYOUT_SIDEBAR_RIGHT_OFF;
    queuePaletteIcon(state, .{
        .x = rect.x + (rect.w - icon_font) * 0.5,
        .y = rect.y + (rect.h - icon_font) * 0.5,
        .w = icon_font,
        .h = icon_font,
    }, glyph, icon_font, paletteColor(fg), clip);
}

/// Renders add/edit actions with the same themed geometry as the sidebar toggle.
fn renderPaletteSidebarActionIcon(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8, hover_override: ?bool, clip: ?palette.Rect) void {
    const hovered = hover_override orelse (state.transcript_controller.palette_mouse_in_workspace and rectContainsPoint(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y));
    if (hovered) {
        queuePaletteRoundedRect(state, rect, paletteColor(hoverFill()), theme.scaledUi(8.0));
    }
    const fg = if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    const icon_font = theme.scaledUi(17.0);
    queuePaletteIcon(state, .{
        .x = rect.x + (rect.w - icon_font) * 0.5,
        .y = rect.y + (rect.h - icon_font) * 0.5,
        .w = icon_font,
        .h = icon_font,
    }, glyph, icon_font, paletteColor(fg), clip);
}

/// Renders the sidebar settings gear button used by both expanded and collapsed rails.
fn renderPaletteSettingsButton(state: *runtime.AppState, rect: palette.Rect, clip: ?palette.Rect) void {
    const settings_hover = state.transcript_controller.palette_mouse_in_workspace and rectContainsPoint(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    if (settings_hover) {
        queuePaletteRoundedRect(state, rect, paletteColor(hoverFill()), theme.scaledUi(8.0));
    }
    const fg = if (settings_hover) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    const icon_font = theme.scaledUi(17.0);
    queuePaletteIcon(state, .{
        .x = rect.x + (rect.w - icon_font) * 0.5,
        .y = rect.y + (rect.h - icon_font) * 0.5,
        .w = icon_font,
        .h = icon_font,
    }, NF_COD_GEAR, icon_font, paletteColor(fg), clip);
    addPaletteHit(rect, .settings, 0, 0);
    offerTooltip(state, rect, tooltipWithShortcut(state, "Settings", keyboardBindings(state, "settings")));
}

fn chatSurfaceStatusForUi(thread: *const native_state.ChatThread) native_state.SurfaceStatus {
    return switch (thread.activityStatusForUi()) {
        .idle => .idle,
        .working, .background => .working,
        .waiting => .waiting,
        .done => .done,
        .@"error" => .@"error",
    };
}

pub fn threadHasUnsentDraft(thread: *const native_state.ChatThread) bool {
    return std.mem.trim(u8, thread.currentDraft(), &std.ascii.whitespace).len > 0 or thread.draftImageCount() > 0;
}

const CollapsedPaneIndicator = struct {
    color: [4]f32,
    opacity: f32 = 1.0,
};

fn queuePaletteRect(state: *runtime.AppState, rect: palette.Rect, color: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, rect, color) catch |err| {
        log.warn("failed to queue sidebar palette rect: {s}", .{@errorName(err)});
    };
}

/// Renders one OPEN unit (standalone pane row or split-tile miniature) at
/// `y_in`; returns the advanced y cursor. Rows sit flush: there are no
/// workspace folder rows to nest under.
fn renderOpenPaneUnit(
    state: *runtime.AppState,
    unit: OpenUnit,
    selected_tabs: []const native_state.WorkspaceTab,
    /// Sidebar row ordinal under All Workspaces; overrides the per-workspace
    /// tab ordinal so Ctrl+N badges count down the visible list.
    row_ordinal: ?usize,
    x: f32,
    rail_w: f32,
    list_clip: palette.Rect,
    clip: palette.Rect,
    y_in: f32,
) f32 {
    const project_index = unit.project_index;
    const project = &state.project_controller.projects.items[project_index];
    const layout = &project.workspace_layout;
    const pane = &layout.panes.items[unit.pane_index];
    const group_id = layout.scrollGroupIdForPane(pane.id) orelse return y_in;
    // Ctrl+N tips address the selected workspace's tabs only; a split tile
    // shares one ordinal and its mini-rows show none.
    const shortcuts = row_ordinal != null or project_index == state.sidebarProjectIndex();
    const tab_index = row_ordinal orelse if (shortcuts) native_state.workspace_tabs.indexOfTab(selected_tabs, group_id) else null;
    const height = openUnitHeight(layout, unit.pane_index);
    if (layout.scrollGroupPaneCount(group_id) > 1) {
        const root = layout.root orelse return y_in;
        // The tile carries its tab's Ctrl badge once, in a column beside
        // the mini-rows, so the sidebar numbering has no hole at a split.
        var tile_shortcut_buf: [16]u8 = undefined;
        const tile_shortcut = if (shortcuts) tileShortcutLabel(state, &tile_shortcut_buf, tab_index) else "";
        const badge_column = if (tile_shortcut.len > 0) theme.scaledUi(30.0) else 0.0;
        // Under All Workspaces the group gets the same identity chip as a
        // standalone row, in a leading column centred on the whole group.
        const chip = theme.scaledUi(18.0);
        // Mini-row glyphs land on the standalone rows' icon column.
        const show_chip = rowShowsWorkspaceChip(state, project_index);
        const chip_column = if (show_chip) theme.scaledUi(SIDEBAR_ROW_CHIP_X_CSS) + chip + theme.scaledUi(4.0) else 0.0;
        const group_rect: palette.Rect = .{ .x = x + chip_column, .y = y_in, .w = rail_w - badge_column - chip_column, .h = height.row };
        if (rowVisible(.{ .x = x, .y = y_in, .w = rail_w, .h = height.row }, list_clip)) {
            if (show_chip) {
                const chip_rect: palette.Rect = .{ .x = x + theme.scaledUi(SIDEBAR_ROW_CHIP_X_CSS), .y = y_in + (height.row - chip) * 0.5, .w = chip, .h = chip };
                queueWorkspaceChip(state, chip_rect, project, false, clip);
            }
            renderOpenPaneGroupNode(state, project_index, project, root, group_id, group_rect, clip);
            if (tile_shortcut.len > 0) {
                renderSidebarShortcutKeyTip(state, .{ .x = x, .y = y_in, .w = rail_w, .h = height.row }, clip, tile_shortcut);
            }
        }
        return y_in + height.step;
    }
    const row_rect: palette.Rect = .{ .x = x, .y = y_in, .w = rail_w, .h = height.row };
    if (rowVisible(row_rect, list_clip)) {
        renderOpenPaneRow(state, project_index, project, pane, row_rect, clip, false, false, tab_index, false);
    } else {
        addFocusStop(row_rect, clip, .open_pane_reorder, project_index, pane.id);
    }
    return y_in + height.step;
}

fn sidebarScrollGroupRows(
    layout: *const native_state.WorkspaceLayout,
    node: *const native_state.WorkspaceNode,
    group_id: native_state.WorkspacePaneId,
) usize {
    return switch (node.*) {
        .leaf => |pane_id| if (layout.scrollGroupIdForPane(pane_id) == group_id) 1 else 0,
        .split => |split| blk: {
            const first = sidebarScrollGroupRows(layout, split.first, group_id);
            const second = sidebarScrollGroupRows(layout, split.second, group_id);
            if (first == 0) break :blk second;
            if (second == 0) break :blk first;
            break :blk if (split.axis == .horizontal) first + second else @max(first, second);
        },
    };
}

// Clickable miniature split tree beneath one workspace row.
fn renderOpenPaneGroupNode(
    state: *runtime.AppState,
    project_index: usize,
    project: *const native_state.Project,
    node: *const native_state.WorkspaceNode,
    group_id: native_state.WorkspacePaneId,
    rect: palette.Rect,
    clip: palette.Rect,
) void {
    const layout = &project.workspace_layout;
    switch (node.*) {
        .leaf => |pane_id| {
            if (layout.scrollGroupIdForPane(pane_id) != group_id) return;
            const pane = layout.paneById(pane_id) orelse return;
            queuePaletteRoundedRect(state, snapRect(rect), paletteColor(theme.withAlpha(theme.COLOR_PANEL_ALT, 150)), theme.scaledUi(6.0));
            renderOpenPaneRow(state, project_index, project, pane, rect, clip, false, false, null, true);
            queuePaletteBorder(state, snapRect(rect), paletteColor(theme.withAlpha(theme.COLOR_TEXT_SUBTLE, 105)), theme.scaledUi(6.0), theme.scaledUi(1.0));
        },
        .split => |split| {
            const first_rows = sidebarScrollGroupRows(layout, split.first, group_id);
            const second_rows = sidebarScrollGroupRows(layout, split.second, group_id);
            if (first_rows == 0 and second_rows == 0) return;
            if (second_rows == 0) return renderOpenPaneGroupNode(state, project_index, project, split.first, group_id, rect, clip);
            if (first_rows == 0) return renderOpenPaneGroupNode(state, project_index, project, split.second, group_id, rect, clip);
            renderOpenPaneGroupSplit(state, project_index, project, split, group_id, rect, clip);
        },
    }
}

// Geometry for one branch point in the sidebar tile miniature.
fn renderOpenPaneGroupSplit(
    state: *runtime.AppState,
    project_index: usize,
    project: *const native_state.Project,
    split: anytype,
    group_id: native_state.WorkspacePaneId,
    rect: palette.Rect,
    clip: palette.Rect,
) void {
    const gap = theme.scaledUi(4.0);
    const ratio = std.math.clamp(split.ratio, 0.22, 0.78);
    if (split.axis == .vertical) {
        const available = @max(rect.w - gap, 0.0);
        const first_w = available * ratio;
        const first_rect: palette.Rect = .{ .x = rect.x, .y = rect.y, .w = first_w, .h = rect.h };
        const second_rect: palette.Rect = .{ .x = rect.x + first_w + gap, .y = rect.y, .w = available - first_w, .h = rect.h };
        renderOpenPaneGroupNode(state, project_index, project, split.first, group_id, first_rect, clip);
        renderOpenPaneGroupNode(state, project_index, project, split.second, group_id, second_rect, clip);
        return;
    }
    const available = @max(rect.h - gap, 0.0);
    const first_h = available * ratio;
    const first_rect: palette.Rect = .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = first_h };
    const second_rect: palette.Rect = .{ .x = rect.x, .y = rect.y + first_h + gap, .w = rect.w, .h = available - first_h };
    renderOpenPaneGroupNode(state, project_index, project, split.first, group_id, first_rect, clip);
    renderOpenPaneGroupNode(state, project_index, project, split.second, group_id, second_rect, clip);
}

/// Renders one live pane row: provider glyph, truncated title, and a trailing
/// status column ("Working · m:ss" / "Waiting" / "Done" / "Failed"). With
/// `show_workspace_tag` (attention-cluster rows) the row focuses only (no
/// reorder drag); the identity chip follows `rowShowsWorkspaceChip`.
fn renderOpenPaneRow(
    state: *runtime.AppState,
    project_index: usize,
    project: *const native_state.Project,
    pane: *const native_state.WorkspacePane,
    rect: palette.Rect,
    clip: palette.Rect,
    show_workspace_tag: bool,
    active_shortcut: bool,
    shortcut_index: ?usize,
    compact_tile: bool,
) void {
    const layout = &project.workspace_layout;
    const quick = if (layout.quick_pane) |value|
        if (value.pane_id == pane.id) value else null
    else
        null;
    // One selected treatment per pane: a pane that is also an ACTIVE row
    // keeps its selected fill on the ACTIVE row only.
    const focused = state.sidebarPaneSelected(project_index, pane.id) and
        (show_workspace_tag or !paneShownInActive(project_index, pane.id));
    const hovered = state.transcript_controller.palette_mouse_in_workspace and rectContainsPoint(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    // Selection is the only accent fill; hover is a neutral tint so a
    // hovered row never reads as a second selection.
    // The selected row is the same in every theme: the tint plus a solid
    // accent bar at the leading edge, with the title in the primary text
    // colour (accent text on an accent tint read at ~2.4:1).
    if (focused) {
        queuePaletteRoundedRectClipped(state, rect, paletteColor(selectedRowFill()), theme.scaledUi(7.0), clip);
        const bar_w = @max(@round(theme.scaledUi(3.0)), 2.0);
        const bar_inset = theme.scaledUi(if (compact_tile) 5.0 else 8.0);
        queuePaletteRoundedRectClipped(state, snapRect(.{
            .x = rect.x,
            .y = rect.y + bar_inset,
            .w = bar_w,
            .h = @max(rect.h - bar_inset * 2.0, bar_w),
        }), paletteColor(selectedBarColor()), bar_w * 0.5, clip);
    } else if (hovered) {
        queuePaletteRoundedRectClipped(state, rect, paletteColor(hoverFill()), theme.scaledUi(7.0), clip);
    }
    addClippedPaletteHit(rect, clip, if (show_workspace_tag) .open_pane else .open_pane_reorder, project_index, pane.id);

    const cy = rect.y + rect.h * 0.5;
    const leading_pad = if (compact_tile) 6.0 else SIDEBAR_THREAD_ICON_LEADING_PAD_CSS;
    const icon_title_gap = if (compact_tile) 5.0 else SIDEBAR_THREAD_ICON_TITLE_GAP_CSS;
    var icon_x = rect.x + theme.scaledUi(leading_pad);
    var title_left = theme.scaledUi(leading_pad + SIDEBAR_THREAD_PROVIDER_GLYPH_CSS + icon_title_gap);
    const muted = theme.COLOR_TEXT_MUTED;

    // Workspace identity chip while the rail spans several workspaces, so
    // rows stay attributable; ACTIVE and OPEN rows share this slot layout.
    // The chip clears the selected row's accent bar.
    if (rowShowsWorkspaceChip(state, project_index) and !compact_tile) {
        const chip = theme.scaledUi(18.0);
        const chip_rect: palette.Rect = .{ .x = rect.x + theme.scaledUi(SIDEBAR_ROW_CHIP_X_CSS), .y = cy - chip * 0.5, .w = chip, .h = chip };
        queueWorkspaceChip(state, chip_rect, project, false, clip);
        const shift = chip + theme.scaledUi(SIDEBAR_ROW_CHIP_X_CSS);
        icon_x += shift;
        title_left += shift;
    }

    // Chats a companion started carry a compact 14px companion avatar badge
    // with hover tooltip, preserving horizontal room for readable task titles.
    if (!compact_tile) switch (pane.ref) {
        .chat => |ref| if (ref.thread_index < project.threads.items.len) {
            if (companion_ui.crewOwnerFor(state, project.id, project.threads.items[ref.thread_index].local_thread_id)) |owner| {
                const avatar = theme.scaledUi(14.0);
                const badge: palette.Rect = .{ .x = rect.x + title_left - theme.scaledUi(1.0), .y = cy - avatar * 0.5, .w = avatar, .h = avatar };
                companion_ui.drawChipAvatar(state, owner.appearance, badge, clip);
                if (rectContainsPoint(clip, badge.x, badge.y)) {
                    const tip = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "Started by {s}", .{owner.name}) catch "Started by companion";
                    offerTooltip(state, badge, tip);
                }
                title_left += avatar + theme.scaledUi(5.0);
            }
        },
        else => {},
    };

    // Backing storage for the terminal pane's live tab title and the foreground
    // process name used for provider detection; must outlive the render below,
    // so they live at function scope.
    var term_title_buf: [96]u8 = undefined;
    var comm_buf: [96]u8 = undefined;
    var title: []const u8 = "";
    var running = false;
    var chat_background = false;
    var has_unsent_draft = false;
    var status: ?native_state.SurfaceStatus = null;
    // Unix ms when the pane's live work began, when known; drives the elapsed
    // portion of the status label.
    var status_started_at_ms: ?i64 = null;
    // Agents a working chat is waiting on; replaces the elapsed timer.
    var agent_activity: chat_panel.AgentActivity = .{};
    // A `verde lease run` command of this chat waiting for or holding a lease.
    var lease_status: ?lease_run_status.Status = null;
    // Linked chats working for this one: draws the orchestrating icon.
    var working_children: u32 = 0;
    // Uncommitted files this chat owns, shown as "±N" in the status column.
    var changes_badge: ?GitChangesBadge = null;
    switch (pane.ref) {
        .chat => |ref| {
            if (ref.thread_index < project.threads.items.len) {
                const thread = &project.threads.items[ref.thread_index];
                queuePaletteProviderGlyph(state, thread.provider, icon_x, cy, clip);
                if (!compact_tile) changes_badge = gitChangesBadge(state, project, thread);
                title = chatDisplayTitle(thread.title);
                const activity = thread.activityStatusForUi();
                chat_background = activity == .background;
                status = chatSurfaceStatusForUi(thread);
                running = activity == .working;
                has_unsent_draft = !focused and threadHasUnsentDraft(thread);
                agent_activity = chatAgentActivity(state, project, thread);
                working_children = state.orchestrating_chats.workingChildren(project.id, thread.local_thread_id);
                if (running) {
                    status_started_at_ms = thread.sendStartedAtMsForUi();
                    lease_status = lease_run_status.forThread(state.storage.pref_path, thread.local_thread_id);
                }
            } else {
                if (intersectRects(.{ .x = icon_x, .y = cy - theme.scaledUi(8.0), .w = theme.scaledUi(12.0), .h = theme.scaledUi(16.0) }, clip) != null)
                    queuePaletteChatBubbleIcon(state, icon_x, cy, muted);
                title = "Chat";
            }
        },
        .terminal => |ref| {
            const surface = state.projectTerminalSurface(project_index, ref.dock_id);
            if (surface) |s| {
                status = state.terminalSurfaceDisplayStatus(s);
                if (!s.completion_pending and s.status == .working) {
                    running = true;
                    if (s.status_changed_at_ms > 0) status_started_at_ms = s.status_changed_at_ms;
                }
            }
            // Prefer the live process over retained surface metadata so an
            // already-stale hook claim cannot mask the agent actually running.
            var foreground_process: ?[]const u8 = null;
            var pinned_provider: ?[]const u8 = null;
            if (state.projectTerminalDock(project_index, ref.dock_id)) |dock| {
                foreground_process = dock.activeForegroundProcessName(&comm_buf);
                pinned_provider = dock.activeTabPinnedProvider();
            }
            const agent_provider = terminalAgentProviderForMetadata(
                if (surface) |s| s.provider else null,
                foreground_process,
                pinned_provider,
            );
            if (agent_provider) |prov| {
                // Neutral/white prompt mark so it contrasts with the provider logo
                // instead of blending into it (the accent shares the logo's hue).
                const mark_color = theme.COLOR_WHITE;
                queuePaletteAgentTerminalGlyph(state, prov, icon_x, cy, mark_color, clip);
            } else {
                const slot = theme.scaledUi(SIDEBAR_THREAD_PROVIDER_GLYPH_CSS);
                queueTerminalSlotGlyph(state, .{ .x = icon_x, .y = cy - slot * 0.5, .w = slot, .h = slot }, theme.scaledUi(TERMINAL_SLOT_GLYPH_CSS), muted, clip);
            }
            title = terminalPaneTitle(state, project_index, ref.dock_id, &term_title_buf);
        },
        .browser => {
            // Center in the shared provider glyph slot so the smaller globe
            // lines up with chat/provider icons rather than hugging the left.
            const globe_size = theme.scaledUi(13.0);
            const slot = theme.scaledUi(SIDEBAR_THREAD_PROVIDER_GLYPH_CSS);
            // Unclipped primitive: skip it when the row straddles the list
            // edge so the globe cannot bleed into the section below.
            if (intersectRects(.{ .x = icon_x, .y = cy - globe_size * 0.5, .w = slot, .h = globe_size }, clip)) |visible| {
                // Tolerate float rounding: eased rows sit at fractional y, so a
                // fully visible globe can intersect to a hair under its size.
                if (visible.h + 0.5 >= globe_size) globe_icon.queue(state, icon_x + slot * 0.5, cy, globe_size, paletteColor(muted));
            }
            title = browserPaneTitle(pane);
        },
        .file => |ref| {
            // File-type glyph centred in the shared provider glyph slot.
            const name = std.fs.path.basename(ref.path);
            const icon = file_icons.forFile(name);
            const glyph_size = theme.scaledUi(13.0);
            const slot = theme.scaledUi(SIDEBAR_THREAD_PROVIDER_GLYPH_CSS);
            const glyph_w = text_measure.textWidth(.icon, glyph_size, icon.glyph);
            queuePaletteIcon(
                state,
                .{ .x = icon_x + (slot - glyph_w) * 0.5, .y = cy - glyph_size * 0.65, .w = glyph_w, .h = glyph_size * 1.3 },
                icon.glyph,
                glyph_size,
                paletteColor(theme.legibleOn(icon.color, theme.background())),
                clip,
            );
            title = name;
        },
    }

    // Small top-right badge on the existing pane glyph: accent while shown and
    // muted while hidden. Keeping it in the glyph slot corner avoids
    // changing the row's established icon-to-title spacing.
    if (quick) |quick_state| {
        const badge_size = theme.scaledUi(8.0);
        const badge_rect: palette.Rect = .{
            .x = icon_x + theme.scaledUi(15.0),
            .y = cy - theme.scaledUi(9.0),
            .w = badge_size,
            .h = badge_size,
        };
        const badge_color = if (quick_state.visible) theme.COLOR_GREEN else theme.COLOR_TEXT_SUBTLE;
        queuePaletteIcon(state, badge_rect, NF_FA_WINDOW_RESTORE, badge_size, paletteColor(badge_color), clip);
    }

    // Status label computed before truncation so the title only surrenders
    // width while a label is actually present.
    var status_buf: [64]u8 = undefined;
    var agents_buf: [32]u8 = undefined;
    const agent_wait_label = if (compact_tile) "" else chat_panel.agentActivitySidebarLabel(&agents_buf, agent_activity);
    // Agents first; otherwise a leased build this chat is waiting on/running.
    const agents_label = if (agent_wait_label.len > 0 or compact_tile)
        agent_wait_label
    else if (lease_status) |lease|
        lease_run_status.label(&agents_buf, lease)
    else
        "";
    const status_label = if (compact_tile)
        ""
    else if (agents_label.len > 0)
        agents_label
    else if (chat_background)
        "Background"
    else
        paneStatusLabelText(&status_buf, status, running, status_started_at_ms);
    const passive_wait = chat_background or
        (lease_status != null and lease_status.?.phase == .waiting and agent_wait_label.len == 0) or
        (agent_activity.waiting() and agent_activity.attention == 0 and agent_wait_label.len > 0);
    var shortcut_buf: [16]u8 = undefined;
    const shortcut_label = if (state.ctrl_shortcut_hints_visible and shortcut_index != null and active_shortcut and state.shift_shortcut_hints_visible)
        if (state.command_controller.keyboard_config) |config|
            keybinds.formatCtrlShiftKeyTipAt(&shortcut_buf, config.workspace_active_select, shortcut_index.?)
        else
            ""
    else if (state.ctrl_shortcut_hints_visible and shortcut_index != null and !active_shortcut and !state.shift_shortcut_hints_visible)
        if (state.command_controller.keyboard_config) |config|
            keybinds.formatCtrlKeyTipAt(&shortcut_buf, config.workspace_pane_select, shortcut_index.?)
        else
            ""
    else
        "";
    // Status words and the "±N" badge share one 12px tier and one face, so
    // the badge is never the smallest, dimmest text in the row.
    const status_font = theme.scaledUi(STATUS_TEXT_FONT_CSS);
    const badge_font = status_font;
    const status_color_opt: ?[4]f32 = if (shortcut_label.len > 0)
        null
    else if (passive_wait)
        theme.COLOR_TEXT_MUTED
    else
        paneStatusColor(status, running) orelse
            (if (agent_activity.waiting()) chat_panel.agentActivityColor(agent_activity) else null);
    // One measured layout places the trailing column (status words, mark,
    // "±N" badge) and ends the title before its leftmost piece, so the
    // title can never run under the badge whatever the label's width.
    var badge_text_buf: [16]u8 = undefined;
    const badge_text = if (changes_badge) |badge| gitChangesBadgeText(&badge_text_buf, badge.files) else "";
    const trailing = rowTrailingLayout(.{
        .row_right = rect.x + rect.w,
        .key_tip = shortcut_label.len > 0,
        .has_mark = status_color_opt != null,
        .label_w = if (status_label.len > 0) text_measure.textWidth(SIDEBAR_ROW_TITLE_ROLE, status_font, status_label) else 0.0,
        .badge_w = if (shortcut_label.len > 0 or badge_text.len == 0) 0.0 else text_measure.textWidth(SIDEBAR_ROW_TITLE_ROLE, badge_font, badge_text),
        .min_column = if (shortcut_label.len > 0)
            0.0
        else if (agents_label.len > 0)
            theme.scaledUi(SIDEBAR_AGENTS_STATUS_COLUMN_CSS)
        else if (status_label.len > 0)
            theme.scaledUi(SIDEBAR_STATUS_COLUMN_CSS)
        else
            0.0,
        .scale = theme.scaledUi(1.0),
    });

    const title_right = queueOrchestratingIcon(state, working_children, trailing.title_right, rect.x + title_left, rect, focused, clip);
    const title_font = theme.scaledUi(13.5);
    // Measured, codepoint-safe ellipsis in the title's own face (rows draw
    // with the batch default role), never a per-character width guess.
    var draft_title_buf: [192]u8 = undefined;
    const display_title = if (has_unsent_draft)
        std.fmt.bufPrint(&draft_title_buf, "\u{270E} {s}", .{title}) catch title
    else
        title;
    var title_buf: [192]u8 = undefined;
    const shown = workspace_strip.ellipsize(&title_buf, display_title, @max(title_right - (rect.x + title_left), 0.0), title_font, SIDEBAR_ROW_TITLE_ROLE);

    // Accent stays on the indicators (bar, status pip); running and selected
    // titles use the primary text colour so they read on the accent tint.
    const emphasis = focused or hovered or running;
    const title_color = if (emphasis) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;

    const title_line = title_font * 1.30;
    queuePaletteText(state, .{
        .x = rect.x + title_left,
        .y = @round(rect.y + (rect.h - title_line) * 0.5),
        .w = @max(title_right - (rect.x + title_left), 0.0),
        .h = title_line,
    }, shown, paletteColor(title_color), title_font, clip);

    // Trailing status column: a status mark plus the status text in the same
    // color. The at-a-glance words/elapsed-time are what the expanded rail
    // offers over the collapsed rail's bare dots. Marks differ by shape, not
    // only colour: done = check, failed = cross, working = pulsing dot in a
    // ring, waiting = pulsing dot.
    // The "±N" changes badge leads the status mark, or ends the row alone.
    if (shortcut_label.len > 0) {
        renderSidebarShortcutKeyTip(state, rect, clip, shortcut_label);
    } else if (status_color_opt) |status_color| {
        const pip_color = if (agent_activity.attention > 0) theme.warning() else status_color;
        const animated = running or agent_activity.waiting() or (if (status) |s| s == .working or s == .waiting else false);
        const pulse: f32 = if (animated) attentionPulse(state, project_index) else 1.0;
        const label_x = trailing.label_x;
        const mark_kind: StatusMark = if (agents_label.len > 0 or chat_background)
            .dot
        else
            statusMarkFor(status, running);
        queueStatusMark(state, mark_kind, trailing.mark_cx, cy, pip_color, pulse, clip);
        if (changes_badge) |badge| queueGitChangesBadge(state, badge, trailing.badge_right, cy, badge_font, rowBacking(focused, hovered), rect, clip);
        if (status_label.len > 0) {
            // On the selected row's accent tint the words use the primary
            // text colour (status-coloured text on a tint of a similar hue
            // read poorly); the mark alone carries the status colour.
            const label_color = if (focused) theme.COLOR_WHITE else pip_color;
            queuePaletteText(state, .{
                .x = label_x,
                .y = @round(cy - status_font * 0.65),
                .w = trailing.label_w + theme.scaledUi(8.0),
                .h = status_font * 1.3,
            }, status_label, paletteColor(label_color), status_font, clip);
        }
    } else if (changes_badge) |badge| {
        queueGitChangesBadge(state, badge, trailing.badge_right, cy, badge_font, rowBacking(focused, hovered), rect, clip);
    }
}

/// Rows with less room than this from their title to their end move the
/// orchestrating icon into the action slot.
const ORCHESTRATING_SLOT_ROW_CSS: f32 = 130.0;

/// Draws the orchestrating icon at the end of a chat row's title space while
/// linked chats work for it, and returns where the title must now stop. It
/// takes one icon's width from the title and nothing from the status column.
fn queueOrchestratingIcon(state: *runtime.AppState, working_children: u32, title_right: f32, title_x: f32, row: palette.Rect, focused: bool, clip: palette.Rect) f32 {
    if (working_children == 0) return title_right;
    const size = theme.scaledUi(orchestrating_icon.SIZE_CSS);
    const icon_x = @max(title_right - size, title_x);
    const cy = row.y + row.h * 0.5;
    // On the selected row's accent tint an accent glyph would read poorly.
    orchestrating_icon.queue(state, icon_x + size * 0.5, cy, paletteColor(if (focused) theme.COLOR_WHITE else theme.accent()), clip);
    var label_buf: [64]u8 = undefined;
    const pad = theme.scaledUi(3.0);
    if (intersectRects(.{ .x = icon_x - pad, .y = row.y, .w = size + pad * 2.0, .h = row.h }, clip)) |target| {
        offerTooltip(state, target, headless.store.OrchestratingChat.label(&label_buf, working_children));
    }
    return icon_x - theme.scaledUi(orchestrating_icon.GAP_CSS);
}

/// Inputs to `rowTrailingLayout`, in device pixels (`scale` = one UI px).
const RowTrailingInput = struct {
    row_right: f32,
    /// The Ctrl-number key tip replaces the whole column (badge included).
    key_tip: bool = false,
    has_mark: bool = false,
    label_w: f32 = 0.0,
    /// Measured "±N" text width; 0 without a badge.
    badge_w: f32 = 0.0,
    /// Stable minimum for the label + mark, so the title does not twitch as
    /// a "Working · m:ss" timer ticks between digit widths.
    min_column: f32 = 0.0,
    scale: f32 = 1.0,
};

/// Geometry of a row's trailing column, right to left: status words, mark,
/// "±N" badge. `title_right` ends the title `TITLE_TRAILING_GAP_CSS` before
/// the leftmost of them (or the row's end padding when there is none).
const RowTrailingLayout = struct {
    title_right: f32,
    label_x: f32,
    label_w: f32,
    mark_cx: f32,
    badge_left: f32,
    badge_right: f32,
};

/// Space between the title and the trailing column.
const TITLE_TRAILING_GAP_CSS: f32 = 8.0;
/// Row end padding after the status words (or the lone badge).
const STATUS_RIGHT_INSET_CSS: f32 = 10.0;
/// Title end padding when the row has no trailing column at all.
const TITLE_RIGHT_INSET_CSS: f32 = 14.0;
/// Width the Ctrl-number key tip takes at the row's end.
const KEY_TIP_COLUMN_CSS: f32 = 30.0;

fn rowTrailingLayout(in: RowTrailingInput) RowTrailingLayout {
    const right = in.row_right - STATUS_RIGHT_INSET_CSS * in.scale;
    if (in.key_tip) {
        return .{ .title_right = in.row_right - KEY_TIP_COLUMN_CSS * in.scale, .label_x = right, .label_w = 0.0, .mark_cx = right, .badge_left = right, .badge_right = right };
    }
    var out: RowTrailingLayout = .{ .title_right = in.row_right - TITLE_RIGHT_INSET_CSS * in.scale, .label_x = right - in.label_w, .label_w = in.label_w, .mark_cx = right, .badge_left = right, .badge_right = right };
    // Left edge of the status group (mark + words), or the row end without one.
    var group_left = right;
    if (in.has_mark) {
        out.mark_cx = out.label_x - STATUS_MARK_GAP_CSS * in.scale;
        group_left = @min(out.mark_cx - STATUS_MARK_RADIUS_CSS * in.scale, right - in.min_column);
    }
    var leftmost = group_left;
    if (in.badge_w > 0.0) {
        out.badge_right = if (in.has_mark) out.mark_cx - (STATUS_MARK_RADIUS_CSS + CHANGES_BADGE_GAP_CSS) * in.scale else right;
        out.badge_left = out.badge_right - in.badge_w;
        leftmost = @min(leftmost, out.badge_left);
    } else {
        out.badge_left = group_left;
        out.badge_right = group_left;
    }
    if (in.has_mark or in.badge_w > 0.0) out.title_right = @min(out.title_right, leftmost - TITLE_TRAILING_GAP_CSS * in.scale);
    return out;
}

test "sidebar row title always ends before the changes badge and status" {
    // Measured widths at 1.25x for the live labels; the badge texts span
    // "±1" to "±999". Selection, hover, chips and split tiles do not move
    // the trailing column (they only shift where the title starts), so
    // every status × badge × scale combination covers them.
    const labels = [_]f32{ 0.0, 28.0, 34.0, 41.0, 83.0, 96.0, 128.0 }; // none, Done, Failed, Waiting, Working · 1:21, Working · 12:34, Waiting · 2 agents
    const badges = [_]f32{ 0.0, 14.0, 22.0, 31.0 };
    const scales = [_]f32{ 1.0, 1.25, 1.5, 2.0 };
    const row_right: f32 = 300.0;
    for (scales) |scale| for (labels) |label_w| for ([_]bool{ false, true }) |has_mark| for (badges) |badge_w| {
        if (label_w > 0.0 and !has_mark) continue; // status words always come with a mark
        for ([_]f32{ 0.0, 96.0 * scale, 118.0 * scale }) |min_column| {
            const layout = rowTrailingLayout(.{ .row_right = row_right, .has_mark = has_mark, .label_w = label_w * scale, .badge_w = badge_w * scale, .min_column = min_column, .scale = scale });
            const gap = TITLE_TRAILING_GAP_CSS * scale;
            if (badge_w > 0.0) {
                // Title rect [.., title_right) never meets the badge rect.
                try std.testing.expect(layout.title_right + gap <= layout.badge_left + 0.001);
                try std.testing.expect(layout.badge_right <= row_right);
            }
            if (has_mark) {
                const mark_left = layout.mark_cx - STATUS_MARK_RADIUS_CSS * scale;
                try std.testing.expect(layout.title_right + gap <= mark_left + 0.001);
                // The badge sits left of the mark, never under it.
                if (badge_w > 0.0) try std.testing.expect(layout.badge_right <= mark_left);
                try std.testing.expect(layout.title_right + gap <= layout.label_x + 0.001);
            }
            try std.testing.expect(layout.title_right <= row_right);
        }
    };
    // The live regression: selected running row, "Working · 1:21" + "±26".
    const live = rowTrailingLayout(.{ .row_right = 300.0, .has_mark = true, .label_w = 104.0, .badge_w = 28.0, .min_column = 120.0, .scale = 1.25 });
    try std.testing.expect(live.title_right + 10.0 <= live.badge_left + 0.001);
    // Key tip replaces the column: title stops before it.
    const tip = rowTrailingLayout(.{ .row_right = 300.0, .key_tip = true, .badge_w = 28.0, .scale = 1.0 });
    try std.testing.expectEqual(@as(f32, 270.0), tip.title_right);
}

/// Face sidebar row titles are drawn in: `queuePaletteText` sets no role,
/// so the batch default applies (Palette's `default_font_role`).
const SIDEBAR_ROW_TITLE_ROLE: palette.FontRole = .prose_bold;

/// Distance from a status mark's centre to its label.
const STATUS_MARK_GAP_CSS: f32 = 9.0;
/// Half the widest status mark (the 12px working ring / check glyph).
const STATUS_MARK_RADIUS_CSS: f32 = 6.0;

/// Shape of a pane status mark; shared by sidebar rows and strip tabs so
/// a state reads the same everywhere and never by colour alone.
pub const StatusMark = enum { dot, working, attention, check, cross };

/// Waiting for input has its own glyph. Passive waits still use a quiet dot.
pub fn statusMarkFor(status: ?native_state.SurfaceStatus, running: bool) StatusMark {
    if (running) return .working;
    const s = status orelse return .dot;
    return switch (s) {
        .working => .working,
        .done => .check,
        .@"error" => .cross,
        .waiting => .attention,
        .idle => .dot,
    };
}

/// Draws a status mark centred at (`cx`, `cy`). `pulse` (0..1) breathes the
/// dot of animated marks; the working ring and settled glyphs stay solid.
/// The working ring is drawn here at full strength in every theme (a faint
/// ring vanished on light tints and read as a plain dot); themes only
/// supply the colour.
pub fn queueStatusMark(state: *runtime.AppState, kind: StatusMark, cx: f32, cy: f32, color: [4]f32, pulse: f32, clip: palette.Rect) void {
    switch (kind) {
        .dot, .working => {
            const dot = theme.scaledUi(if (kind == .working) 5.0 else 6.0);
            queuePaletteRoundedRectClipped(state, .{
                .x = cx - dot * 0.5,
                .y = cy - dot * 0.5,
                .w = dot,
                .h = dot,
            }, paletteColor(theme.withAlpha(color, @intFromFloat(pulse * 255.0))), dot * 0.5, clip);
            if (kind == .working) {
                const ring = theme.scaledUi(12.0);
                const stroke = @max(@round(theme.scaledUi(1.5)), 1.0);
                state.palette_overlay_batch.rectBorderClipped(state.allocator, snapRect(.{
                    .x = cx - ring * 0.5,
                    .y = cy - ring * 0.5,
                    .w = ring,
                    .h = ring,
                }), paletteColor(color), ring * 0.5, stroke, clip) catch {};
            }
        },
        .attention, .check, .cross => {
            const size = theme.scaledUi(12.0);
            const glyph = if (kind == .attention) NF_COD_WARNING else if (kind == .check) NF_COD_CHECK else NF_COD_CLOSE;
            const glyph_w = text_measure.textWidth(.icon, size, glyph);
            queuePaletteIcon(state, .{
                .x = cx - glyph_w * 0.5,
                .y = cy - size * 0.65,
                .w = glyph_w,
                .h = size * 1.3,
            }, glyph, size, paletteColor(color), clip);
        },
    }
}

// Plain-Ctrl key tip for a split tile's tab ordinal; empty while hints are
// hidden, during the Ctrl+Shift reveal, or when the tile is not a tab.
fn tileShortcutLabel(state: *const runtime.AppState, buf: []u8, tab_index: ?usize) []const u8 {
    if (!state.ctrl_shortcut_hints_visible or state.shift_shortcut_hints_visible) return "";
    const index = tab_index orelse return "";
    const config = state.command_controller.keyboard_config orelse return "";
    return keybinds.formatCtrlKeyTipAt(buf, config.workspace_pane_select, index);
}

// Minimal Ctrl-number badge in the row's existing trailing status slot.
fn renderSidebarShortcutKeyTip(state: *runtime.AppState, row_rect: palette.Rect, clip: palette.Rect, label: []const u8) void {
    const size = theme.scaledUi(18.0);
    const rect: palette.Rect = .{
        .x = row_rect.x + row_rect.w - size - theme.scaledUi(8.0),
        .y = row_rect.y + (row_rect.h - size) * 0.5,
        .w = size,
        .h = size,
    };
    // One SDF command owns fill and stroke, avoiding the doubled AA fringe
    // produced by overlapping rounded-fill and border commands.
    queuePalettePanel(
        state,
        rect,
        paletteColor(theme.COLOR_PANEL_ALT),
        paletteColor(theme.borderMuted()),
        theme.scaledUi(5.0),
        theme.scaledUi(1.0),
    );
    const font_size = theme.scaledUi(11.0);
    const text_w = runtime.paletteUiTextPrefixWidth(label, font_size, label.len);
    queuePaletteUiText(state, .{
        .x = rect.x + @max((rect.w - text_w) * 0.5, 0.0),
        .y = rect.y + (rect.h - font_size * 1.25) * 0.5,
        .w = @min(text_w, rect.w),
        .h = font_size * 1.25,
    }, label, paletteColor(theme.accent()), font_size, clip);
}

/// Formats a pane row's live status label; empty when the pane is quiet.
/// Working panes show elapsed time ("Working · 1:20", or "h:mm:ss" once the
/// word no longer fits alongside an hours-long timer).
const MAX_SANE_ELAPSED_SECONDS: u64 = 48 * 3600;

fn paneStatusLabelText(buf: []u8, status: ?native_state.SurfaceStatus, running: bool, started_at_ms: ?i64) []const u8 {
    const working = running or (if (status) |s| s == .working else false);
    if (working) {
        if (started_at_ms) |start| {
            if (start > 0) {
                const elapsed_ms = unixTimestampMs() - start;
                if (elapsed_ms >= 0) {
                    const total_seconds: u64 = @intCast(@divTrunc(elapsed_ms, std.time.ms_per_s));
                    if (total_seconds <= MAX_SANE_ELAPSED_SECONDS) {
                        const hours = total_seconds / 3600;
                        const minutes = (total_seconds / 60) % 60;
                        const seconds = total_seconds % 60;
                        if (hours > 0) return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, seconds }) catch "Working";
                        return std.fmt.bufPrint(buf, "Working · {d}:{d:0>2}", .{ minutes, seconds }) catch "Working";
                    }
                }
            }
        }
        return "Working";
    }
    if (status) |s| {
        return switch (s) {
            .waiting => "Waiting",
            .done => "Done",
            .@"error" => "Failed",
            else => "",
        };
    }
    return "";
}

fn openPaneChatThreadIndex(state: *const runtime.AppState, project_index: usize, pane_id: native_state.WorkspacePaneId) ?usize {
    if (project_index >= state.project_controller.projects.items.len) return null;
    const project = &state.project_controller.projects.items[project_index];
    const pane = project.workspace_layout.paneById(pane_id) orelse return null;
    return switch (pane.ref) {
        .chat => |ref| if (ref.thread_index < project.threads.items.len) ref.thread_index else null,
        else => null,
    };
}

/// Agents a chat row's thread is waiting on, including linked chats that
/// outlive the parent's turn. Marks the thread as a wanted linked-chats
/// parent so listed rows keep polling their children.
fn chatAgentActivity(state: *runtime.AppState, project: *const native_state.Project, thread: *const native_state.ChatThread) chat_panel.AgentActivity {
    if (!thread.committed or thread.isSubagentView()) return .{};
    _ = state.linked_chats.markWanted(state.allocator, project.id, thread.local_thread_id, unixTimestampMs());
    return chat_panel.agentActivityForThread(state, project.id, thread);
}

/// True when a pane should punch through to the attention cluster: chat sends
/// in flight, or terminal surfaces working/waiting/done/errored. A done pane
/// stays visible until focusing it acknowledges the completion and resets it
/// to idle.
fn paneNeedsAttention(
    state: *runtime.AppState,
    project_index: usize,
    project: *const native_state.Project,
    pane: *const native_state.WorkspacePane,
) bool {
    switch (pane.ref) {
        .chat => |ref| {
            if (ref.thread_index >= project.threads.items.len) return false;
            const thread = &project.threads.items[ref.thread_index];
            if (chatSurfaceStatusForUi(thread) != .idle) return true;
            // A parent whose turn ended but whose linked chats still run.
            return chatAgentActivity(state, project, thread).waiting();
        },
        .terminal => |ref| {
            const surface = state.projectTerminalSurface(project_index, ref.dock_id) orelse return false;
            // Done remains visible here until the terminal focus path
            // acknowledges it by resetting the surface to idle.
            return switch (state.terminalSurfaceDisplayStatus(surface)) {
                .working, .waiting, .done, .@"error" => true,
                .idle => false,
            };
        },
        .browser, .file => return false,
    }
}

/// Status pip for one pane, shared by the sidebar rows' semantics and the
/// workspace tab strip. `rank` orders competing pips within a tab:
/// waiting > error > working > done.
pub const PanePip = struct {
    color: [4]f32,
    animated: bool,
    rank: u8,
    /// Shape cue so the strip matches the sidebar rows (check = done, ...).
    mark: StatusMark = .dot,
};

pub fn panePip(
    state: *runtime.AppState,
    project_index: usize,
    project: *const native_state.Project,
    pane: *const native_state.WorkspacePane,
) ?PanePip {
    var status: ?native_state.SurfaceStatus = null;
    var running = false;
    switch (pane.ref) {
        .chat => |ref| {
            if (ref.thread_index >= project.threads.items.len) return null;
            const thread = &project.threads.items[ref.thread_index];
            const activity_state = thread.activityStatusForUi();
            if (activity_state == .background) {
                return .{ .color = theme.COLOR_TEXT_MUTED, .animated = false, .rank = 1, .mark = .dot };
            }
            status = chatSurfaceStatusForUi(thread);
            running = activity_state == .working;
            if (status.? == .idle) {
                const activity = chatAgentActivity(state, project, thread);
                if (activity.waiting()) {
                    const color = if (activity.attention > 0) theme.warning() else theme.COLOR_TEXT_MUTED;
                    return .{ .color = color, .animated = activity.attention > 0, .rank = if (activity.attention > 0) 4 else 2, .mark = if (activity.attention > 0) .attention else .dot };
                }
            }
        },
        .terminal => |ref| {
            const surface = state.projectTerminalSurface(project_index, ref.dock_id) orelse return null;
            status = state.terminalSurfaceDisplayStatus(surface);
            running = !surface.completion_pending and surface.status == .working;
        },
        .browser, .file => return null,
    }
    const color = paneStatusColor(status, running) orelse return null;
    const s = status orelse .idle;
    const rank: u8 = switch (s) {
        .waiting => 4,
        .@"error" => 3,
        .working => 2,
        .done => 1,
        .idle => if (running) 2 else 0,
    };
    return .{ .color = color, .animated = running or s == .working or s == .waiting, .rank = rank, .mark = statusMarkFor(status, running) };
}

/// Pulse alpha (0.35..1.0) for an animated pip; see `attentionPulse`.
pub fn pipPulse(state: *runtime.AppState, project_index: usize) f32 {
    return attentionPulse(state, project_index);
}

/// Maps a terminal surface status (and chat running state) to a sidebar status
/// pip color, or null when the pane needs no attention indicator.
fn paneStatusColor(status: ?native_state.SurfaceStatus, running: bool) ?[4]f32 {
    // Shared status roles: running never shares a hue with done/success,
    // even in themes whose accent is green (Verde Dark/Light).
    if (status) |s| {
        return switch (s) {
            .working => theme.sidebarRunning(),
            .waiting => theme.warning(),
            .@"error" => theme.statusFailed(),
            // Quiet check for unread completion: reserves bright colour for
            // actionable attention (amber) and failures (red).
            .done => theme.COLOR_TEXT_MUTED,
            .idle => if (running) theme.sidebarRunning() else null,
        };
    }
    if (running) return theme.sidebarRunning();
    return null;
}

/// Best-effort human label for the workspace browser pane.
fn browserPaneTitle(pane: *const native_state.WorkspacePane) []const u8 {
    const ref = switch (pane.ref) {
        .browser => |browser| browser,
        else => return "Browser",
    };
    const tab = ref.activeTabConst() orelse return "Browser";
    if (tab.title) |title| {
        if (title.len > 0 and !std.mem.eql(u8, title, "about:blank")) return title;
    }
    const url = tab.url orelse return "Browser";
    if (url.len == 0 or std.mem.eql(u8, url, "about:blank")) return "New tab";
    return url;
}

fn rowVisible(row: palette.Rect, viewport: palette.Rect) bool {
    return row.y + row.h >= viewport.y and row.y <= viewport.y + viewport.h;
}

fn intersectRects(a: palette.Rect, b: palette.Rect) ?palette.Rect {
    const left = @max(a.x, b.x);
    const top = @max(a.y, b.y);
    const right = @min(a.x + a.w, b.x + b.w);
    const bottom = @min(a.y + a.h, b.y + b.h);
    if (right <= left or bottom <= top) return null;
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

/// Registers a pinned control's hit region and its keyboard Tab stop.
fn addPaletteHit(rect: palette.Rect, kind: SidebarHitKind, project_index: usize, thread_index: usize) void {
    addFocusStop(rect, palette_sidebar_rect, kind, project_index, thread_index);
    appendPaletteHit(rect, kind, project_index, thread_index);
}

fn appendPaletteHit(rect: palette.Rect, kind: SidebarHitKind, project_index: usize, thread_index: usize) void {
    if (palette_hit_count >= palette_hits.len) return;
    palette_hits[palette_hit_count] = .{
        .rect = rect,
        .kind = kind,
        .project_index = project_index,
        .thread_index = thread_index,
    };
    palette_hit_count += 1;
}

/// A scrolling row: the hit is clipped to the list, the Tab stop keeps the
/// unclipped rect so keyboard focus can scroll it fully into view.
fn addClippedPaletteHit(rect: palette.Rect, clip: palette.Rect, kind: SidebarHitKind, project_index: usize, thread_index: usize) void {
    addFocusStop(rect, clip, kind, project_index, thread_index);
    if (intersectRects(rect, clip)) |hit_rect| appendPaletteHit(hit_rect, kind, project_index, thread_index);
}

fn renderSidebarOverflowScrollbar(
    state: *runtime.AppState,
    clip: palette.Rect,
    scroll_y: f32,
    max_scroll_y: f32,
) void {
    if (max_scroll_y <= 1.0 or clip.h <= theme.scaledUi(32.0)) return;
    const track: palette.Rect = .{
        .x = clip.x + clip.w - theme.scaledUi(4.0),
        .y = clip.y + theme.scaledUi(4.0),
        .w = theme.scaledUi(3.0),
        .h = clip.h - theme.scaledUi(8.0),
    };
    const thumb_h = @max(theme.scaledUi(34.0), track.h * (track.h / (track.h + max_scroll_y)));
    const thumb_y = track.y + (track.h - thumb_h) * (scroll_y / max_scroll_y);
    queuePaletteRoundedRect(state, track, paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 120)), theme.scaledUi(2.0));
    // Shared thumb colour: quiet at rest, firmer while the pointer is over
    // the scrollbar edge of the list.
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const hover_band: palette.Rect = .{ .x = clip.x + clip.w - theme.scaledUi(12.0), .y = clip.y, .w = theme.scaledUi(12.0), .h = clip.h };
    if (scrollbar_band_count < scrollbar_bands.len) {
        scrollbar_bands[scrollbar_band_count] = hover_band;
        scrollbar_band_count += 1;
    }
    const hovered = state.transcript_controller.palette_mouse_in_workspace and rectContainsPoint(hover_band, mx, my);
    queuePaletteRoundedRect(state, .{ .x = track.x, .y = thumb_y, .w = track.w, .h = thumb_h }, paletteColor(theme.scrollbarThumb(hovered)), theme.scaledUi(2.0));
}

fn rectContainsPoint(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn queuePaletteRoundedRect(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32) void {
    state.palette_overlay_batch.roundedRect(state.allocator, snapRect(rect), color, radius) catch |err| {
        log.warn("failed to queue sidebar palette rounded rect: {s}", .{@errorName(err)});
    };
}

/// Clipped variant for shapes inside a scrolling list: a row straddling the
/// viewport edge must not bleed its fill, chip, or pip past the section.
fn queuePaletteRoundedRectClipped(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, snapRect(rect), color, radius, clip) catch |err| {
        log.warn("failed to queue sidebar palette rounded rect: {s}", .{@errorName(err)});
    };
}

fn queuePaletteBorder(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32, width: f32) void {
    state.palette_overlay_batch.rectBorder(state.allocator, snapRect(rect), color, radius, width) catch |err| {
        log.warn("failed to queue sidebar palette border: {s}", .{@errorName(err)});
    };
}

fn queuePalettePanel(state: *runtime.AppState, rect: palette.Rect, fill: palette.Color, border: palette.Color, radius: f32, width: f32) void {
    state.palette_overlay_batch.panel(state.allocator, snapRect(rect), fill, border, radius, width) catch |err| {
        log.warn("failed to queue sidebar palette panel: {s}", .{@errorName(err)});
    };
}

// Nerd Font Symbols codicon glyphs used throughout the sidebar. Codepoints
// confirmed against SymbolsNerdFontMono-Regular.ttf's cmap.
const NF_COD_CHEVRON_RIGHT = "\u{EAB6}";
const NF_COD_CHEVRON_DOWN = "\u{EAB4}";
const NF_COD_ADD = "\u{EA60}";
const NF_COD_EDIT = "\u{EA73}";
const NF_COD_GEAR = "\u{EB51}";
const NF_COD_DASHBOARD = "\u{EACD}";
const NF_COD_TERMINAL = "\u{EA85}";
const NF_COD_HISTORY = "\u{EA82}";
const NF_COD_SEARCH = "\u{EA6D}";
const NF_COD_WARNING = "\u{EA6C}";
const NF_COD_CHECK = "\u{EAB2}";
const NF_COD_CLOSE = "\u{EA76}";
const NF_COD_PINNED = "\u{EB2B}";
// Font Awesome's overlapping-window mark. It badges floating panes without
// replacing the pane-kind/provider glyph users already recognize.
const NF_FA_WINDOW_RESTORE = "\u{F2D2}";
// Panel-style sidebar toggle (VS Code's layout-sidebar-left): filled left pane
// while the rail is expanded, hollow "off" variant while collapsed.
const NF_COD_LAYOUT_SIDEBAR_LEFT = "\u{EBF3}";
const NF_COD_LAYOUT_SIDEBAR_RIGHT = "\u{EBF4}";
const NF_COD_LAYOUT_SIDEBAR_RIGHT_OFF = "\u{EC00}";

/// Renders a centered codicon glyph through the icon font. Replaces the
/// hand-drawn shapes / PNGs we used before.
fn queuePaletteIcon(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8, font_size: f32, color: palette.Color, clip: ?palette.Rect) void {
    const stable_value = stablePaletteText(state, glyph) catch |err| {
        log.warn("failed to retain sidebar icon: {s}", .{@errorName(err)});
        return;
    };
    state.palette_overlay_batch.roleText(
        state.allocator,
        snapRect(rect),
        stable_value,
        color,
        font_size,
        .icon,
        null,
        clip,
    ) catch |err| {
        log.warn("failed to queue sidebar icon: {s}", .{@errorName(err)});
    };
}

/// Workspace identity chip: the workspace's hashed icon in its theme-derived
/// slot color on a tinted rounded square (see
/// docs/workspace-switcher-sidebar.md). `project == null` draws the All
/// Workspaces chip in the accent color. User overrides win over the hash.
pub fn queueWorkspaceChip(state: *runtime.AppState, rect: palette.Rect, project: ?*const native_state.Project, dimmed: bool, clip: ?palette.Rect) void {
    if (project) |p| {
        const identity = workspace_identity.resolve(p.id, p.icon_index, p.color_index);
        queueIdentityChip(state, rect, workspace_identity.glyphAt(identity.icon_index), workspace_identity.slotColor(identity.color_index), dimmed, clip);
    } else {
        queueIdentityChip(state, rect, workspace_identity.ALL_WORKSPACES_GLYPH, theme.accent(), dimmed, clip);
    }
}

/// Draws one identity chip (glyph tinted `base_color` on a tinted square).
pub fn queueIdentityChip(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8, base_color: [4]f32, dimmed: bool, clip: ?palette.Rect) void {
    workspace_identity.drawChip(&state.palette_overlay_batch, state.allocator, rect, glyph, base_color, dimmed, clip) catch |err| {
        log.warn("failed to queue workspace chip: {s}", .{@errorName(err)});
    };
}

fn queuePaletteChevron(state: *runtime.AppState, x: f32, center_y: f32, color: [4]f32, collapsed: bool) void {
    const font_size = theme.scaledUi(13.0);
    const glyph = if (collapsed) NF_COD_CHEVRON_RIGHT else NF_COD_CHEVRON_DOWN;
    queuePaletteIcon(state, .{
        .x = x - theme.scaledUi(4.0),
        .y = center_y - font_size * 0.5,
        .w = theme.scaledUi(14.0),
        .h = font_size,
    }, glyph, font_size, paletteColor(color), null);
}

/// The Verde mark (tinted mask texture, or a drawn fallback) fitted in `rect`.
pub fn queueLogoMark(state: *runtime.AppState, rect: palette.Rect) void {
    queuePaletteLogoMark(state, rect);
}

fn queuePaletteLogoMark(state: *runtime.AppState, rect: palette.Rect) void {
    if (rect.w <= 0.0 or rect.h <= 0.0) return;
    if (state.logo_texture) |cached| {
        const dims = runtime.scaledImageSize(cached.width, cached.height, rect.w, rect.h);
        const image_rect: palette.Rect = .{
            .x = rect.x + (rect.w - dims[0]) * 0.5,
            .y = rect.y + (rect.h - dims[1]) * 0.5,
            .w = dims[0],
            .h = dims[1],
        };
        if (queuePaletteImage(state, image_rect, cached, paletteColor(theme.COLOR_GREEN), null)) return;
    }

    const mark_color = paletteColor(theme.COLOR_GREEN);
    const thickness = theme.scaledUi(3.0);
    queuePaletteBorder(state, rect, mark_color, theme.scaledUi(6.0), thickness);
    queuePaletteRect(state, .{
        .x = rect.x + rect.w * 0.5 - thickness * 0.5,
        .y = rect.y + rect.h * 0.25,
        .w = thickness,
        .h = rect.h * 0.5,
    }, mark_color);
    queuePaletteRect(state, .{
        .x = rect.x + rect.w * 0.25,
        .y = rect.y + rect.h * 0.5 - thickness * 0.5,
        .w = rect.w * 0.5,
        .h = thickness,
    }, mark_color);
}

fn queuePaletteText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    const stable_value = stablePaletteText(state, value) catch |err| {
        log.warn("failed to retain sidebar palette text: {s}", .{@errorName(err)});
        return;
    };
    state.palette_overlay_batch.fixedText(
        state.allocator,
        snapRect(rect),
        stable_value,
        color,
        font_size,
        clip,
        .{},
        font_size * 0.55,
        font_size * 1.25,
        false,
    ) catch |err| {
        log.warn("failed to queue sidebar palette text: {s}", .{@errorName(err)});
    };
}

fn queuePaletteUiText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    const stable_value = stablePaletteText(state, value) catch |err| {
        log.warn("failed to retain sidebar UI text: {s}", .{@errorName(err)});
        return;
    };
    state.palette_overlay_batch.roleText(
        state.allocator,
        snapRect(rect),
        stable_value,
        color,
        font_size,
        .ui,
        null,
        clip,
    ) catch |err| {
        log.warn("failed to queue sidebar UI text: {s}", .{@errorName(err)});
    };
}

fn stablePaletteText(state: *runtime.AppState, value: []const u8) ![]const u8 {
    return try state.palette_frame_text_arena.allocator().dupe(u8, value);
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn queuePaletteImage(state: *runtime.AppState, rect: palette.Rect, cached: native_state.CachedImageTexture, tint: palette.Color, clip: ?palette.Rect) bool {
    if (!cached.valid or cached.texture_id == 0 or rect.w <= 0.0 or rect.h <= 0.0) return false;
    state.palette_overlay_batch.image(
        state.allocator,
        snapRect(rect),
        palette.TextureId.init(cached.texture_id),
        .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 },
        tint,
        clip,
    ) catch |err| {
        log.warn("failed to queue sidebar palette image: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

/// Snaps each edge to the pixel grid (not origin + size) so adjacent rects
/// share edges without one-pixel gaps or overlaps.
fn snapRect(rect: palette.Rect) palette.Rect {
    const x = @round(rect.x);
    const y = @round(rect.y);
    return .{ .x = x, .y = y, .w = @round(rect.x + rect.w) - x, .h = @round(rect.y + rect.h) - y };
}

/// Strips a leading run of non-ASCII bytes (a symbol/emoji marker such as the
/// "✳" agents prepend to their terminal title) when it is separated from the
/// real title by a space. Falls back to the original string otherwise, so plain
/// or fully non-ASCII titles are left untouched.
pub fn stripLeadingTitleSymbols(title: []const u8) []const u8 {
    if (title.len == 0 or title[0] < 0x80) return title;
    var i: usize = 0;
    while (i < title.len and title[i] >= 0x80) {
        i += if (title[i] >= 0xF0) 4 else if (title[i] >= 0xE0) 3 else if (title[i] >= 0xC0) 2 else 1;
    }
    if (i < title.len and (title[i] == ' ' or title[i] == '\t')) {
        const rest = std.mem.trimStart(u8, title[i..], " \t");
        if (rest.len > 0 and rest[0] < 0x80) return rest;
    }
    return title;
}

fn unixTimestampMs() i64 {
    return platform_runtime.unixTimestampMs();
}

fn unixTimestampSeconds() i64 {
    return @divTrunc(unixTimestampMs(), std.time.ms_per_s);
}

/// Formats a relative timestamp for sidebar metadata.
pub fn formatRelativeTime(buffer: []u8, timestamp: i64) []const u8 {
    if (timestamp <= 0) return "—";
    const now = unixTimestampSeconds();
    const elapsed = @max(0, now - timestamp);
    if (elapsed < 60) return "now";
    if (elapsed < 3600) {
        const minutes = @divFloor(elapsed, 60);
        return std.fmt.bufPrint(buffer, "{d}m", .{minutes}) catch "…";
    }
    if (elapsed < 86_400) {
        const hours = @divFloor(elapsed, 3600);
        return std.fmt.bufPrint(buffer, "{d}h", .{hours}) catch "…";
    }
    const days = @divFloor(elapsed, 86_400);
    return std.fmt.bufPrint(buffer, "{d}d", .{days}) catch "…";
}

/// Uncommitted-change counts a chat row shows as its "±N" badge, or null
/// when the chat owns no uncommitted files.
const GitChangesBadge = struct { files: u32, attention: u32 };

fn gitChangesBadge(state: *runtime.AppState, project: *const native_state.Project, thread: *const native_state.ChatThread) ?GitChangesBadge {
    state.ensureGitChangesSummary(project.id);
    if (!thread.committed) return null;
    const summary = state.gitChangesThreadSummary(thread.local_thread_id) orelse return null;
    if (summary.files == 0) return null;
    return .{ .files = summary.files, .attention = summary.attention };
}

/// Gap between the "±N" changes badge and the status mark.
const CHANGES_BADGE_GAP_CSS: f32 = 8.0;
/// Status words and "±N" badge text size (UI px): the 12px floor.
const STATUS_TEXT_FONT_CSS: f32 = 12.0;

/// Muted "±N" text badge in the trailing status column, right-aligned at
/// `right`; hovering it explains the count.
fn queueGitChangesBadge(state: *runtime.AppState, badge: GitChangesBadge, right: f32, cy: f32, font: f32, backing: [4]f32, row: palette.Rect, clip: palette.Rect) void {
    var text_buf: [16]u8 = undefined;
    const text = gitChangesBadgeText(&text_buf, badge.files);
    // Same face as the status words beside it (rows draw with the batch
    // default role), measured the same way the trailing layout measured it.
    const w = text_measure.textWidth(SIDEBAR_ROW_TITLE_ROLE, font, text);
    const rect: palette.Rect = .{ .x = right - w, .y = @round(cy - font * 0.65), .w = w, .h = font * 1.3 };
    queuePaletteText(state, .{ .x = rect.x, .y = rect.y, .w = w + theme.scaledUi(4.0), .h = rect.h }, text, paletteColor(readableMutedOn(backing)), font, clip);
    if (intersectRects(rect, clip)) |target| {
        var label_buf: [80]u8 = undefined;
        // Just right of the rail, level with this row, so the explanation
        // covers neither neighbouring row nor this row's status; the
        // fallback still keeps it off the row below, which the eye reads next.
        const next_row: palette.Rect = .{ .x = row.x, .y = row.y + row.h, .w = row.w, .h = theme.scaledUi(SIDEBAR_THREAD_ROW_STEP_CSS) };
        offerTooltipBeside(state, target, gitChangesBadgeLabel(&label_buf, badge.files, badge.attention), &.{next_row}, clip.x + clip.w + theme.scaledUi(8.0));
    }
}

/// WCAG AA body-text contrast for small meta text.
const META_TEXT_MIN_CONTRAST: f32 = 4.5;

/// Muted text that still reads at ≥4.5:1 on `backing` (opaque): the muted
/// tier, mixed toward the primary text colour only as far as needed.
fn readableMutedOn(backing: [4]f32) [4]f32 {
    var color = theme.COLOR_TEXT_MUTED;
    var amount: f32 = 0.0;
    while (theme.contrastRatio(color, backing) < META_TEXT_MIN_CONTRAST and amount < 1.0) {
        amount = @min(amount + 0.1, 1.0);
        color = theme.mix(theme.COLOR_TEXT_MUTED, theme.COLOR_WHITE, amount);
    }
    return color;
}

/// Opaque fill under a pane row: selected accent tint, neutral hover, or
/// the bare panel. Mirrors the fills `renderOpenPaneRow` draws.
fn rowBacking(focused: bool, hovered: bool) [4]f32 {
    if (focused) return selectedRowFill();
    if (hovered) return hoverFill();
    return .{ theme.COLOR_PANEL[0], theme.COLOR_PANEL[1], theme.COLOR_PANEL[2], 1.0 };
}

fn gitChangesBadgeText(buf: []u8, files: u32) []const u8 {
    return std.fmt.bufPrint(buf, "±{d}", .{files}) catch "±";
}

/// Tooltip for the "±N" changes badge: "3 uncommitted files" plus how many
/// need an ownership decision.
/// Plain-language "±N" tooltip. `files` are the uncommitted files this chat
/// changed; `attention` counts those also changed by another chat or with
/// no clear owner (git_changes_protocol `ThreadSummary.attention`).
fn gitChangesBadgeLabel(buf: []u8, files: u32, attention: u32) []const u8 {
    const noun = if (files == 1) "file" else "files";
    if (attention == 0) return std.fmt.bufPrint(buf, "{d} changed {s}", .{ files, noun }) catch "Changed files";
    return std.fmt.bufPrint(buf, "{d} changed {s} · {d} not clearly owned by this chat", .{ files, noun, attention }) catch "Changed files";
}

test "git changes badge tooltip explains the count" {
    var buf: [80]u8 = undefined;
    try std.testing.expectEqualStrings("1 changed file", gitChangesBadgeLabel(&buf, 1, 0));
    try std.testing.expectEqualStrings("22 changed files · 18 not clearly owned by this chat", gitChangesBadgeLabel(&buf, 22, 18));
    try std.testing.expectEqualStrings("4 changed files · 1 not clearly owned by this chat", gitChangesBadgeLabel(&buf, 4, 1));
}

pub fn queuePaletteProviderGlyph(state: *runtime.AppState, provider: Provider, x: f32, center_y: f32, clip: palette.Rect) void {
    const image_size = theme.scaledUi(SIDEBAR_THREAD_PROVIDER_GLYPH_CSS);
    queuePaletteProviderGlyphInRect(state, terminalAgentProviderFromChatProvider(provider), .{
        .x = x,
        .y = center_y - image_size * 0.5,
        .w = image_size,
        .h = image_size,
    }, clip);
}

/// Compact pane-kind glyph fitted in a square `slot`: the chat's provider
/// logo, a terminal's agent logo (or the terminal glyph), the browser globe, or the file
/// type icon. Used by the workspace tab strip so tabs carry the same identity
/// cue as sidebar rows.
pub fn queuePaneGlyph(
    state: *runtime.AppState,
    project_index: usize,
    project: *const native_state.Project,
    pane: *const native_state.WorkspacePane,
    slot: palette.Rect,
    clip: palette.Rect,
) void {
    const cy = slot.y + slot.h * 0.5;
    switch (pane.ref) {
        .chat => |ref| {
            if (ref.thread_index >= project.threads.items.len) return;
            const provider = terminalAgentProviderFromChatProvider(project.threads.items[ref.thread_index].provider);
            queuePaletteProviderGlyphInRect(state, provider, slot, clip);
        },
        .terminal => |ref| {
            var comm_buf: [96]u8 = undefined;
            var foreground_process: ?[]const u8 = null;
            var pinned_provider: ?[]const u8 = null;
            if (state.projectTerminalDock(project_index, ref.dock_id)) |dock| {
                foreground_process = dock.activeForegroundProcessName(&comm_buf);
                pinned_provider = dock.activeTabPinnedProvider();
            }
            const surface = state.projectTerminalSurface(project_index, ref.dock_id);
            if (terminalAgentProviderForMetadata(if (surface) |sf| sf.provider else null, foreground_process, pinned_provider)) |prov| {
                queuePaletteProviderGlyphInRect(state, prov, slot, clip);
            } else {
                queueTerminalSlotGlyph(state, slot, slot.h * 0.85, theme.COLOR_TEXT_MUTED, clip);
            }
        },
        .browser => {
            const globe_size = slot.h * 0.8;
            if (intersectRects(slot, clip)) |visible| {
                if (visible.w + 0.5 >= slot.w) globe_icon.queue(state, slot.x + slot.w * 0.5, cy, globe_size, paletteColor(theme.COLOR_TEXT_MUTED));
            }
        },
        .file => |ref| {
            const icon = file_icons.forFile(std.fs.path.basename(ref.path));
            const glyph_size = slot.h * 0.8;
            const glyph_w = text_measure.textWidth(.icon, glyph_size, icon.glyph);
            queuePaletteIcon(
                state,
                .{ .x = slot.x + (slot.w - glyph_w) * 0.5, .y = cy - glyph_size * 0.65, .w = glyph_w, .h = glyph_size * 1.3 },
                icon.glyph,
                glyph_size,
                paletteColor(theme.legibleOn(icon.color, theme.background())),
                clip,
            );
        },
    }
}

pub fn queuePaletteAgentTuiProviderGlyph(state: *runtime.AppState, provider: native_state.AgentTuiHistoryProvider, x: f32, center_y: f32, clip: palette.Rect) void {
    const terminal_provider: TerminalAgentProvider = switch (provider) {
        .codex => .codex,
        .opencode => .opencode,
        .claude => .claude,
        .cursor => .cursor,
        .pi => .pi,
        .fx => .fx,
        .antigravity => .antigravity,
        .grok => .grok,
        .amp => .amp,
        .muse => .muse,
    };
    queuePaletteAgentTerminalGlyph(state, terminal_provider, x, center_y, theme.COLOR_WHITE, clip);
}

const TerminalAgentProvider = enum {
    codex,
    opencode,
    claude,
    cursor,
    grok,
    amp,
    pi,
    fx,
    muse,
    custom_acp,
    antigravity,
};

fn terminalAgentProviderFromChatProvider(provider: Provider) TerminalAgentProvider {
    return switch (provider) {
        .codex => .codex,
        .opencode => .opencode,
        .claude => .claude,
        .cursor => .cursor,
        .pi => .pi,
        .fx => .fx,
        .antigravity => .antigravity,
        .grok => .grok,
        .muse => .muse,
        .custom_acp => .custom_acp,
    };
}

fn terminalAgentProviderFromProvider(provider: ?SurfaceProvider) ?TerminalAgentProvider {
    return switch (provider orelse return null) {
        .codex => .codex,
        .opencode => .opencode,
        .claude => .claude,
        .cursor => .cursor,
        .grok => .grok,
        .amp => .amp,
        .pi => .pi,
        .fx => .fx,
        .antigravity => .antigravity,
        .muse => .muse,
    };
}

pub fn terminalAgentProviderForMetadata(
    surface_provider: ?SurfaceProvider,
    foreground_process: ?[]const u8,
    pinned_provider: ?[]const u8,
) ?TerminalAgentProvider {
    if (foreground_process) |comm| {
        if (providerFromComm(comm)) |provider| return provider;
    }
    if (terminalAgentProviderFromProvider(surface_provider)) |provider| return provider;
    if (pinned_provider) |name| return std.meta.stringToEnum(TerminalAgentProvider, name);
    return null;
}

/// Draws a provider logo (or letter fallback) fitted within `box`.
fn queuePaletteProviderGlyphInRect(state: *runtime.AppState, provider: TerminalAgentProvider, box: palette.Rect, clip: ?palette.Rect) void {
    const texture = switch (provider) {
        .codex => state.codex_logo_texture,
        .opencode => state.opencode_logo_texture,
        .claude => state.claude_logo_texture,
        .cursor => state.cursor_logo_texture,
        .grok => state.grok_logo_texture,
        .amp => state.amp_logo_texture,
        .pi => state.pi_logo_texture,
        .fx => state.fx_logo_texture,
        .antigravity => state.antigravity_logo_texture,
        .muse => state.muse_logo_texture,
        .custom_acp => null,
    };
    if (texture) |cached| {
        const r = utils.snapImageRectToPixels(utils.imageRectContain(cached.width, cached.height, box.x, box.y, box.w, box.h));
        const draw = snapRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
        if (queuePaletteImage(state, draw, cached, paletteColor(theme.providerLogoTint(@tagName(provider))), clip)) return;
    }

    const label = switch (provider) {
        .codex => "C",
        .opencode => "O",
        .claude => "Cl",
        .cursor => "Cu",
        .grok => "G",
        .amp => "A",
        .pi => "P",
        .fx => "F",
        .muse => "M",
        .custom_acp => "Ag",
        .antigravity => "AG",
    };
    const font_size = @min(theme.scaledUi(11.0), box.h);
    const color = if (provider == .amp) theme.COLOR_YELLOW else theme.COLOR_TEXT_SUBTLE;
    queuePaletteText(state, .{
        .x = box.x,
        .y = box.y + (box.h - font_size * 1.25) * 0.5,
        .w = box.w,
        .h = font_size * 1.25,
    }, label, paletteColor(color), font_size, clip);
}

/// Maps a foreground process `comm` name to a known agent provider, so a
/// terminal pane running e.g. `claude` shows that provider's split icon.
fn providerFromComm(comm: []const u8) ?TerminalAgentProvider {
    if (std.mem.eql(u8, comm, "claude")) return .claude;
    if (std.mem.eql(u8, comm, "codex")) return .codex;
    if (std.mem.eql(u8, comm, "opencode") or std.mem.eql(u8, comm, "opencode2")) return .opencode;
    if (std.mem.startsWith(u8, comm, "cursor")) return .cursor;
    if (std.mem.eql(u8, comm, "agent")) return .cursor;
    if (std.mem.eql(u8, comm, "grok")) return .grok;
    if (std.mem.eql(u8, comm, "amp")) return .amp;
    if (std.mem.eql(u8, comm, "fx")) return .fx;
    if (std.mem.eql(u8, comm, "agy")) return .antigravity;
    if (std.mem.eql(u8, comm, "muse") or std.mem.startsWith(u8, comm, "muse-bin-")) return .muse;
    return null;
}

/// Composite glyph for an agent running in a terminal pane: the provider logo
/// followed by a small terminal mark.
fn queuePaletteAgentTerminalGlyph(state: *runtime.AppState, provider: TerminalAgentProvider, x: f32, center_y: f32, term_color: [4]f32, clip: palette.Rect) void {
    // Provider logo, then the terminal mark — laid out horizontally and
    // vertically centered. Kept deliberately simple (no diagonal/divider primitives) so it
    // renders cleanly at sidebar size.
    const logo = theme.scaledUi(15.0);
    queuePaletteProviderGlyphInRect(state, provider, .{ .x = x, .y = center_y - logo * 0.5, .w = logo, .h = logo }, clip);
    queuePaletteTerminalMark(state, x + logo + theme.scaledUi(1.0), center_y, theme.scaledUi(11.0), term_color, clip);
}

/// Unscaled size of the terminal glyph in a row's 22px icon slot; matches
/// the optical size of the provider logos beside it.
const TERMINAL_SLOT_GLYPH_CSS: f32 = 18.0;

/// Codicon terminal glyph centred in an icon `slot`, so terminal rows and
/// tabs share the provider logos' slot (and the rail's "New terminal" icon)
/// instead of a smaller, left-hugging `>_` text mark.
fn queueTerminalSlotGlyph(state: *runtime.AppState, slot: palette.Rect, size: f32, color: [4]f32, clip: palette.Rect) void {
    const glyph_w = text_measure.textWidth(.icon, size, NF_COD_TERMINAL);
    queuePaletteIcon(state, .{
        .x = slot.x + (slot.w - glyph_w) * 0.5,
        .y = slot.y + (slot.h - size * 1.3) * 0.5,
        .w = glyph_w,
        .h = size * 1.3,
    }, NF_COD_TERMINAL, size, paletteColor(color), clip);
}

/// Small codicon terminal mark trailing an agent logo (agent TUI rows).
fn queuePaletteTerminalMark(state: *runtime.AppState, x: f32, center_y: f32, size: f32, color: [4]f32, clip: ?palette.Rect) void {
    const glyph_w = text_measure.textWidth(.icon, size, NF_COD_TERMINAL);
    queuePaletteIcon(state, .{
        .x = x,
        .y = center_y - size * 0.65,
        .w = glyph_w,
        .h = size * 1.3,
    }, NF_COD_TERMINAL, size, paletteColor(color), clip);
}

/// Draws a thick line segment between two points using two triangles.
fn queuePaletteDiagLine(state: *runtime.AppState, x0: f32, y0: f32, x1: f32, y1: f32, thickness: f32, color: [4]f32, clip: palette.Rect) void {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const len = @sqrt(dx * dx + dy * dy);
    if (len <= 0.0) return;
    const nx = -dy / len * (thickness * 0.5);
    const ny = dx / len * (thickness * 0.5);
    const c = paletteColor(color);
    const a: palette.draw.Vec2 = .{ .x = x0 + nx, .y = y0 + ny };
    const b: palette.draw.Vec2 = .{ .x = x0 - nx, .y = y0 - ny };
    const cc: palette.draw.Vec2 = .{ .x = x1 - nx, .y = y1 - ny };
    const d: palette.draw.Vec2 = .{ .x = x1 + nx, .y = y1 + ny };
    state.palette_overlay_batch.triangleClipped(state.allocator, a, b, cc, c, clip) catch {};
    state.palette_overlay_batch.triangleClipped(state.allocator, a, cc, d, c, clip) catch {};
}

/// Queues a small speech bubble icon for thread rows.
fn queuePaletteChatBubbleIcon(state: anytype, x: f32, center_y: f32, color: [4]f32) void {
    const bw = theme.scaledUi(11.0); // bubble width
    const bh = theme.scaledUi(8.0); // bubble height
    const r = theme.scaledUi(2.0); // corner rounding
    const bubble_top = center_y - bh * 0.5 - theme.scaledUi(1.0);
    const palette_color = paletteColor(color);

    queuePaletteRoundedRect(state, .{
        .x = x,
        .y = bubble_top,
        .w = bw,
        .h = bh,
    }, palette_color, r);
    queuePaletteRect(state, .{
        .x = x + theme.scaledUi(2.5),
        .y = bubble_top + bh - theme.scaledUi(0.5),
        .w = theme.scaledUi(3.0),
        .h = theme.scaledUi(2.5),
    }, palette_color);
}

test "live Amp process wins over stale Cursor terminal metadata" {
    try std.testing.expectEqual(
        TerminalAgentProvider.amp,
        terminalAgentProviderForMetadata(.cursor, "amp", "cursor").?,
    );
}

test "paneStatusLabelText clamps bogus or >48h elapsed timers back to Working" {
    var buf: [32]u8 = undefined;
    const now_ms = unixTimestampMs();
    // Seconds accidentally passed as milliseconds (~499,000h ago) must never render bogus hours.
    try std.testing.expectEqualStrings("Working", paneStatusLabelText(&buf, .working, true, @divTrunc(now_ms, 1000)));
    // Over 48h clamps cleanly to "Working".
    try std.testing.expectEqualStrings("Working", paneStatusLabelText(&buf, .working, true, now_ms - 49 * 3600 * 1000));
    // Future skew clamps cleanly to "Working".
    try std.testing.expectEqualStrings("Working", paneStatusLabelText(&buf, .working, true, now_ms + 60_000));
    // Normal in-flight duration renders cleanly.
    const recent = paneStatusLabelText(&buf, .working, true, now_ms - 135_000);
    try std.testing.expect(std.mem.startsWith(u8, recent, "Working · 2:"));
}

test "ACTIVE rows put durable completions first in finish order" {
    var panes = [_]native_state.WorkspacePane{
        .{ .id = 1, .ref = .{ .browser = .{} } },
        .{ .id = 2, .ref = .{ .browser = .{} } },
        .{ .id = 3, .ref = .{ .browser = .{} } },
    };
    var rows = [_]AttentionClusterRow{
        .{ .project_index = 0, .pane = &panes[0], .completed_at_ms = null },
        .{ .project_index = 1, .pane = &panes[1], .completed_at_ms = 200 },
        .{ .project_index = 0, .pane = &panes[2], .completed_at_ms = 100 },
    };

    sortAttentionClusterRows(&rows);
    try std.testing.expectEqual(@as(native_state.WorkspacePaneId, 3), rows[0].pane.id);
    try std.testing.expectEqual(@as(native_state.WorkspacePaneId, 2), rows[1].pane.id);
    try std.testing.expectEqual(@as(native_state.WorkspacePaneId, 1), rows[2].pane.id);
}

test "ACTIVE row cycling wraps and enters from either edge" {
    var panes = [_]native_state.WorkspacePane{
        .{ .id = 11, .ref = .{ .browser = .{} } },
        .{ .id = 22, .ref = .{ .browser = .{} } },
        .{ .id = 33, .ref = .{ .browser = .{} } },
    };
    const rows = [_]AttentionClusterRow{
        .{ .project_index = 0, .pane = &panes[0], .completed_at_ms = null },
        .{ .project_index = 1, .pane = &panes[1], .completed_at_ms = null },
        .{ .project_index = 1, .pane = &panes[2], .completed_at_ms = null },
    };

    try std.testing.expectEqual(@as(usize, 2), adjacentAttentionClusterRowIndex(&rows, 0, 11, -1));
    try std.testing.expectEqual(@as(usize, 1), adjacentAttentionClusterRowIndex(&rows, 0, 11, 1));
    try std.testing.expectEqual(@as(usize, 0), adjacentAttentionClusterRowIndex(&rows, 1, 33, 1));
    try std.testing.expectEqual(@as(usize, 2), adjacentAttentionClusterRowIndex(&rows, 0, null, -1));
    try std.testing.expectEqual(@as(usize, 0), adjacentAttentionClusterRowIndex(&rows, 0, null, 1));
}

test "All Workspaces keyboard order follows the displayed OPEN rows" {
    const allocator = std.testing.allocator;
    var state: runtime.AppState = undefined;
    // Fields read by modal key/text routing and new-chat defaults.
    state.folder_browser = .{};
    state.custom_agent_form = .{};
    state.settings_controller.provider_setup = .{};
    state.provider_controller = .{};
    state.allocator = allocator;
    state.palette_frame_text_arena = std.heap.ArenaAllocator.init(allocator);
    defer state.palette_frame_text_arena.deinit();
    state.project_controller.projects = .empty;
    state.project_controller.selected_index = 0;
    defer {
        for (state.project_controller.projects.items) |*project| project.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
    }
    const activity = [_]i64{ 10, 30, 20 };
    for (activity, 0..) |seconds, index| {
        var id_buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "ws-{d}", .{index});
        var project = try native_state.Project.init(allocator, id, id, "/tmp/ws", 0);
        project.threads.items[0].last_activity_at = seconds;
        project.workspace_layout.focused_pane_id = project.workspace_layout.panes.items[0].id;
        state.project_controller.projects.append(allocator, project) catch |err| {
            project.deinit(allocator);
            return err;
        };
    }

    // Displayed order is ws-1, ws-2, ws-0 (newest first). The selected
    // workspace's focused row sits at that displayed position, so Ctrl+N and
    // next/previous step from what the user sees, not layout order.
    const units = collectOpenUnits(&state, true);
    state.project_controller.selected_index = 2;
    try std.testing.expectEqual(@as(?usize, 1), focusedOpenUnitIndex(&state, units));
    state.project_controller.selected_index = 0;
    try std.testing.expectEqual(@as(?usize, 2), focusedOpenUnitIndex(&state, units));
    state.project_controller.selected_index = 1;
    try std.testing.expectEqual(@as(?usize, 0), focusedOpenUnitIndex(&state, units));
}

test "pinned Companions row shows by default and hides with its setting" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    const rail: palette.Rect = .{ .x = 0, .y = 0, .w = 260, .h = 700 };
    const hasCompanionsHit = struct {
        fn check() ?palette.Rect {
            for (palette_hits[0..palette_hit_count]) |hit| if (hit.kind == .companions_toggle) return hit.rect;
            return null;
        }
    }.check;

    // With the top bar showing (the default), its workspace pill owns
    // switching: the rail has no second switcher row or "New workspace" +.
    renderPalette(&state, rail);
    for (palette_hits[0..palette_hit_count]) |hit| {
        try std.testing.expect(hit.kind != .workspace_switcher and hit.kind != .add_workspace);
        // Nothing needs the user, and the top bar has the button: no row.
        try std.testing.expect(hit.kind != .companions);
    }
    try std.testing.expect(hasCompanionsHit() != null);
    // Without the top bar the rail keeps its own switcher row.
    state.app_config.workspace_tabs = .disabled;
    defer state.app_config.workspace_tabs = .always;
    state.palette_overlay_batch.clear();
    renderPalette(&state, rail);
    const row = hasCompanionsHit() orelse return error.TestExpectedEqual;
    // Top to bottom (R3): search, "Needs you" + COMPANIONS, then the
    // workspace switcher dividing them from the thread lists.
    var search_rect: ?palette.Rect = null;
    var switcher_rect: ?palette.Rect = null;
    for (palette_hits[0..palette_hit_count]) |hit| {
        if (hit.kind == .workspace_switcher) switcher_rect = hit.rect;
        if (hit.kind == .command_palette) search_rect = hit.rect;
    }
    try std.testing.expect(search_rect.?.y + search_rect.?.h <= row.y);
    try std.testing.expect(switcher_rect.?.y >= row.y + row.h);
    // Tab order follows the same order.
    var order_buf: [focus_stops.len]usize = undefined;
    const order = focusOrder(focus_stops[0..focus_stop_count], &order_buf);
    var search_pos: ?usize = null;
    var companions_pos: ?usize = null;
    var switcher_pos: ?usize = null;
    for (order, 0..) |stop_index, position| switch (focus_stops[stop_index].key.kind) {
        .command_palette => search_pos = position,
        .companions_toggle => companions_pos = position,
        .workspace_switcher => switcher_pos = position,
        else => {},
    };
    try std.testing.expect(search_pos.? < companions_pos.? and companions_pos.? < switcher_pos.?);
    var stop_found = false;
    for (focus_stops[0..focus_stop_count]) |stop| if (stop.key.kind == .companions_toggle) {
        stop_found = true;
    };
    try std.testing.expect(stop_found);
    // Without the top bar's button the "Needs you" row shows even at zero.
    try std.testing.expectEqual(@as(usize, 0), companion_ui.sidebarNeedsYouTotal(&state));
    var needs_row_found = false;
    for (palette_hits[0..palette_hit_count]) |hit| if (hit.kind == .companions) {
        needs_row_found = true;
    };
    try std.testing.expect(needs_row_found);
    try std.testing.expect(wantsPointerAt(&state, row.x + 4.0, row.y + 4.0));

    // COMPANIONS: the "+" caption button, and one row per companion.
    var adds: usize = 0;
    for (palette_hits[0..palette_hit_count]) |hit| if (hit.kind == .companions_add) {
        adds += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), adds); // caption "+" and the empty-list row
    state.companion_roster.loaded = true;
    state.companion_roster.count = 2;
    state.companion_roster.entries[0].name.set("Juniper");
    state.companion_roster.entries[0].lead = true;
    state.companion_roster.entries[1].name.set("Otto");
    state.companion_roster.entries[1].needs_you = 1;
    state.palette_overlay_batch.clear();
    renderPalette(&state, rail);
    var rows: usize = 0;
    for (palette_hits[0..palette_hit_count]) |hit| if (hit.kind == .companion_row) {
        rows += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), rows);
    try std.testing.expectEqual(@as(usize, 1), companion_ui.sidebarNeedsYouTotal(&state));
    // Still one "Needs you" row once something needs the user.
    var needs_rows: usize = 0;
    for (palette_hits[0..palette_hit_count]) |hit| if (hit.kind == .companions) {
        needs_rows += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), needs_rows);
    state.companion_controller.sidebar_collapsed = true;
    state.palette_overlay_batch.clear();
    renderPalette(&state, rail);
    rows = 0;
    for (palette_hits[0..palette_hit_count]) |hit| if (hit.kind == .companion_row) {
        rows += 1;
    };
    try std.testing.expectEqual(@as(usize, 0), rows);
    state.companion_controller.sidebar_collapsed = false;
    state.companion_roster.count = 0;

    state.app_config.companion_sidebar_entry = false;
    state.palette_overlay_batch.clear();
    renderPalette(&state, rail);
    try std.testing.expect(hasCompanionsHit() == null);

    // Companion off entirely: no row either.
    state.app_config.companion_sidebar_entry = true;
    state.app_config.companion_enabled = false;
    state.palette_overlay_batch.clear();
    renderPalette(&state, rail);
    try std.testing.expect(hasCompanionsHit() == null);
}

test "desktop sidebar unified multi-host roster: 0/1/2+, identical names, home device labels, and Herdr coexistence" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    const rail: palette.Rect = .{ .x = 0, .y = 0, .w = 260, .h = 700 };

    // 0 companions settled -> empty/create flow.
    try state.companion_roster.applyList(allocator, "{\"revision\":1,\"companions\":[]}");
    try std.testing.expectEqual(@import("../state/companion_roster.zig").SidebarAction.open_empty_create, state.companion_roster.sidebarAction());

    // 1 remote companion while local has 0 -> single row, direct open on toggle!
    try state.companion_roster.applyRemoteHostList(allocator, "prof-lightning", "rt-lightning", "Lightning", true,
        \\{"revision":1,"active_id":"cmp_j","companions":[{"id":"cmp_j","name":"Juniper","thread_id":"th-l","workspace_id":"verde-companions"}]}
    );
    state.palette_overlay_batch.clear();
    renderPalette(&state, rail);
    var rows: usize = 0;
    for (palette_hits[0..palette_hit_count]) |hit| if (hit.kind == .companion_row) {
        rows += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), rows);
    try std.testing.expectEqualStrings("Lightning", companion_ui.sidebarCompanion(&state, 0).host_label);

    // 2 identically named companions across local + remote -> 2 distinct selectable rows with home device labels!
    try state.companion_roster.applyList(allocator,
        \\{"revision":2,"active_id":"cmp_j","companions":[{"id":"cmp_j","name":"Juniper","thread_id":"th-local","workspace_id":"verde-companions"}]}
    );
    state.palette_overlay_batch.clear();
    renderPalette(&state, rail);
    rows = 0;
    for (palette_hits[0..palette_hit_count]) |hit| if (hit.kind == .companion_row) {
        rows += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), rows);
    try std.testing.expectEqualStrings("This device", companion_ui.sidebarCompanion(&state, 0).host_label);
    try std.testing.expectEqualStrings("Lightning", companion_ui.sidebarCompanion(&state, 1).host_label);
    try std.testing.expect(!companion_ui.sidebarCompanion(&state, 0).is_remote);
    try std.testing.expect(companion_ui.sidebarCompanion(&state, 1).is_remote);
}

test "activity sidebar: Active only current work, Done collapsed by default, pinned completed persists, completion keeps tab open, toggle preserves layout" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const layout_ui = @import("layout.zig");
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = true }, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    defer {
        setDoneSectionExpanded(false);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    setDoneSectionExpanded(false);

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "ws_act", "Workspace A", "/tmp/ws-act", 0));
    state.project_controller.selected_index = 0;

    // Thread 0: open tab, completed/settled (NOT active!).
    {
        const t0 = &state.project_controller.projects.items[0].threads.items[0];
        try t0.setTitleText(allocator, "Settled Open Tab");
        t0.committed = true;
        t0.last_activity_at = 100;
    }
    // Thread 1: open tab, currently running (Active!).
    state.createThreadForProject(0);
    {
        const t1 = &state.project_controller.projects.items[0].threads.items[1];
        try t1.setTitleText(allocator, "Live Streaming Task");
        t1.committed = true;
        t1.send_state.status = .pending;
        t1.last_activity_at = 200;
    }
    // Thread 2: NOT open in any workspace pane/tab, currently running in background (still Active!).
    const t2_idx = try state.project_controller.projects.items[0].addThread(allocator);
    {
        const t2 = &state.project_controller.projects.items[0].threads.items[t2_idx];
        try t2.setTitleText(allocator, "Headless Background Run");
        t2.committed = true;
        t2.send_state.status = .pending;
        t2.last_activity_at = 300;
    }
    // Thread 3: open tab, completed with completion_pending (Done, NOT Active!).
    state.createThreadForProject(0);
    {
        const t3 = &state.project_controller.projects.items[0].threads.items[3];
        try t3.setTitleText(allocator, "Finished Review");
        t3.committed = true;
        t3.completion_pending = true;
        t3.completed_at_ms = 400_000;
        t3.last_activity_at = 400;
    }

    // Also create a horizontal split inside Thread 0's tab to verify sidebar toggle preserves split layout.
    state.selectThreadForProject(0, 0);
    const tab0_pane = state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?;
    try std.testing.expect(state.splitWorkspacePaneWithChatPlacement(0, tab0_pane, .horizontal, true));
    // Focus Thread 1's tab and verify completion while tab stays open.
    state.selectThreadForProject(0, 1);
    const selected_pane_before = state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?;
    const pane_count_before = state.project_controller.projects.items[0].workspace_layout.panes.items.len;

    // 1. Active contains ONLY current work (Thread 1 + un-opened Thread 2); Done contains completed work (Thread 3 + Thread 0).
    var buf: [64]ActivityRow = undefined;
    var part = collectActivityRows(&state, true, &buf);
    try std.testing.expectEqual(@as(usize, 0), part.pinned.len);
    try std.testing.expectEqual(@as(usize, 2), part.active.len);
    try std.testing.expectEqual(@as(usize, 2), part.done.len);
    var saw_t1_active = false;
    var saw_t2_active = false;
    for (part.active) |r| {
        if (r.target == .thread and r.target.thread == 1) saw_t1_active = true;
        if (r.target == .thread and r.target.thread == 2) saw_t2_active = true;
    }
    try std.testing.expect(saw_t1_active and saw_t2_active);

    // 2. Completion while tab stays open: Thread 1 finishes -> leaves Active, enters Done, tab stays open & focused!
    {
        const t1 = &state.project_controller.projects.items[0].threads.items[1];
        t1.send_state.status = .idle;
        t1.completion_pending = true;
        t1.completed_at_ms = 500_000;
    }
    part = collectActivityRows(&state, true, &buf);
    try std.testing.expectEqual(@as(usize, 1), part.active.len); // only Thread 2 remains active
    try std.testing.expectEqual(@as(usize, 3), part.done.len); // Thread 1 moved to Done
    try std.testing.expectEqual(selected_pane_before, state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?);
    try std.testing.expectEqual(pane_count_before, state.project_controller.projects.items[0].workspace_layout.panes.items.len);

    // 3. Pinned completed work stays in Pinned irrespective of completion and persists across reload.
    const t3_id = state.project_controller.projects.items[0].threads.items[3].local_thread_id;
    try std.testing.expect(state.toggleSidebarThreadPinned("ws_act", t3_id));
    part = collectActivityRows(&state, true, &buf);
    try std.testing.expectEqual(@as(usize, 1), part.pinned.len);
    try std.testing.expectEqual(@as(usize, 3), part.pinned[0].target.thread);
    try std.testing.expectEqual(@as(usize, 1), part.active.len);
    try std.testing.expectEqual(@as(usize, 2), part.done.len); // NOT duplicated in Done
    // Reload into a fresh AppState sharing the same pref_path -> pin survives!
    {
        var reloaded = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = true }, .{
            .gl_texture_uploads_enabled = false,
            .browser_textures_enabled = false,
        });
        defer {
            reloaded.lifecycle.clearDirty();
            reloaded.deinit();
        }
        try std.testing.expect(reloaded.isSidebarThreadPinned("ws_act", t3_id));
    }

    // 4. Done is collapsed by default; sidebar has NO pane-layout controls; toggling Done reveals completed rows.
    try std.testing.expect(!isDoneSectionExpanded());
    state.setSidebarHidden(false);
    layout_ui.snapSidebarAnimationForTest();
    state.palette_overlay_batch.clear();
    renderPalette(&state, .{ .x = 0, .y = workspace_strip.height(), .w = 280, .h = 700 });
    var activity_hits_collapsed: usize = 0;
    var done_toggle_rect: ?palette.Rect = null;
    var pin_hit_rect: ?palette.Rect = null;
    for (palette_hits[0..palette_hit_count]) |hit| {
        try std.testing.expect(hit.kind != .open_pane_reorder);
        try std.testing.expect(hit.kind != .new_thread and hit.kind != .new_terminal and hit.kind != .collapse and hit.kind != .settings);
        if (hit.kind == .activity_thread) activity_hits_collapsed += 1;
        if (hit.kind == .done_section_toggle) done_toggle_rect = hit.rect;
        if (hit.kind == .pin_thread and hit.thread_index == 3) pin_hit_rect = hit.rect;
    }
    try std.testing.expectEqual(@as(usize, 2), activity_hits_collapsed); // 1 Pinned + 1 Active (2 Done hidden!)
    try std.testing.expect(done_toggle_rect != null);
    try std.testing.expect(pin_hit_rect != null);
    // Click Done toggle -> expands Done rows.
    try std.testing.expect(handlePaletteMouseButton(&state, done_toggle_rect.?.x + 8.0, done_toggle_rect.?.y + 8.0, true));
    try std.testing.expect(isDoneSectionExpanded());
    state.palette_overlay_batch.clear();
    renderPalette(&state, .{ .x = 0, .y = workspace_strip.height(), .w = 280, .h = 700 });
    var activity_hits_expanded: usize = 0;
    for (palette_hits[0..palette_hit_count]) |hit| {
        if (hit.kind == .activity_thread) activity_hits_expanded += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), activity_hits_expanded); // 1 Pinned + 1 Active + 2 Done

    // Clicking the inline unpin button unpins Thread 3 and moves it cleanly back to Done.
    try std.testing.expect(handlePaletteMouseButton(&state, pin_hit_rect.?.x + 4.0, pin_hit_rect.?.y + 4.0, true));
    try std.testing.expect(!state.isSidebarThreadPinned("ws_act", t3_id));
    part = collectActivityRows(&state, true, &buf);
    try std.testing.expectEqual(@as(usize, 0), part.pinned.len);
    try std.testing.expectEqual(@as(usize, 3), part.done.len);

    // 5. Same top tab strip controls in sidebar-open and sidebar-closed states + toggle preserves selected tab & split arrangement!
    // The toggle, switcher and right cluster never move; with the sidebar open
    // the tab row starts on the pane column so the rail reads full height.
    state.setSidebarHidden(true);
    layout_ui.snapSidebarAnimationForTest();
    state.palette_overlay_batch.clear();
    layout_ui.renderRoot(&state, 1600.0, 960.0);
    const closed_hits_slice = workspace_strip.hitSliceForTest();
    var closed_hits_copy: [128]workspace_strip.StripHit = undefined;
    const closed_count = closed_hits_slice.len;
    @memcpy(closed_hits_copy[0..closed_count], closed_hits_slice);

    state.toggleSidebarHidden();
    try std.testing.expect(!state.isSidebarHidden());
    layout_ui.snapSidebarAnimationForTest();
    state.palette_overlay_batch.clear();
    layout_ui.renderRoot(&state, 1600.0, 960.0);
    const open_hits_slice = workspace_strip.hitSliceForTest();
    try std.testing.expectEqual(closed_count, open_hits_slice.len);
    const rail_right = palette_sidebar_rect.x + palette_sidebar_rect.w;
    for (closed_hits_copy[0..closed_count], open_hits_slice) |c_hit, o_hit| {
        try std.testing.expectEqual(c_hit.kind, o_hit.kind);
        try std.testing.expectEqual(c_hit.pane_id, o_hit.pane_id);
        try std.testing.expectApproxEqAbs(c_hit.rect.y, o_hit.rect.y, 0.5);
        switch (o_hit.kind) {
            .tab, .close_tab, .add_tab, .add_terminal => try std.testing.expect(o_hit.rect.x >= rail_right),
            else => {
                try std.testing.expectApproxEqAbs(c_hit.rect.x, o_hit.rect.x, 0.5);
                try std.testing.expectApproxEqAbs(c_hit.rect.w, o_hit.rect.w, 0.5);
            },
        }
    }
    try std.testing.expectEqual(selected_pane_before, state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?);
    try std.testing.expectEqual(pane_count_before, state.project_controller.projects.items[0].workspace_layout.panes.items.len);

    state.toggleSidebarHidden();
    try std.testing.expect(state.isSidebarHidden());
    try std.testing.expectEqual(selected_pane_before, state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?);
    try std.testing.expectEqual(pane_count_before, state.project_controller.projects.items[0].workspace_layout.panes.items.len);
}

test "activity sidebar keeps one review above Done through focus and new arrivals" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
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
        setDoneSectionExpanded(false);
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "reviews", "Reviews", "/tmp/ws-review", 0));
    state.project_controller.selected_index = 0;
    const project = &state.project_controller.projects.items[0];
    _ = try project.addThread(allocator);
    _ = try project.addThread(allocator);
    for (project.threads.items) |*thread| thread.committed = true;
    state.setSidebarHidden(false);
    setDoneSectionExpanded(false);
    state.noteSidebarReview(0, 1, 10);
    state.noteSidebarReview(0, 2, 20);
    var small_buf: [1]ActivityRow = undefined;
    const part = collectActivityRows(&state, true, &small_buf);
    try std.testing.expectEqual(2, part.review_count);
    try std.testing.expectEqual(1, part.review.?.target.thread);
    try std.testing.expectEqual(1, part.done.len);
    try std.testing.expectEqual(0, part.active.len);

    const rect: palette.Rect = .{ .x = 0, .y = workspace_strip.height(), .w = 280, .h = 700 };
    renderPalette(&state, rect);
    var check: ?palette.Rect = null;
    var toggle: ?palette.Rect = null;
    var search: ?palette.Rect = null;
    var title: ?palette.Rect = null;
    for (palette_hits[0..palette_hit_count]) |hit| switch (hit.kind) {
        .mark_reviewed => check = hit.rect,
        .activity_thread => {
            try std.testing.expectEqual(1, hit.thread_index);
            title = hit.rect;
        },
        .review_search => search = hit.rect,
        .done_section_toggle => toggle = hit.rect,
        else => {},
    };
    try std.testing.expect(check.?.y + check.?.h <= toggle.?.y);
    try std.testing.expect(toggle.?.x + toggle.?.w <= search.?.x);
    const tx = title.?.x + 12;
    const ty = title.?.y + 12;
    try std.testing.expect(handlePaletteMouseButton(&state, tx, ty, true));
    try std.testing.expect(handlePaletteMouseButton(&state, tx, ty, false));
    try std.testing.expectEqual(10, state.sidebarReviewAt(0, 1));
    // A stale hit must not clear a more recent result on the same thread.
    state.noteSidebarReview(0, 1, 30);
    try std.testing.expect(handlePaletteMouseButton(&state, check.?.x + 5, check.?.y + 5, true));
    try std.testing.expectEqual(30, state.sidebarReviewAt(0, 1));
    state.palette_overlay_batch.clear();
    renderPalette(&state, rect);
    try std.testing.expect(handlePaletteMouseButton(&state, check.?.x + 5, check.?.y + 5, true));
    try std.testing.expectEqual(0, state.sidebarReviewAt(0, 2));
    try std.testing.expect(!isDoneSectionExpanded());
    var buf: [3]ActivityRow = undefined;
    const next = collectActivityRows(&state, true, &buf);
    try std.testing.expectEqual(1, next.review_count);
    try std.testing.expectEqual(1, next.review.?.target.thread);
    try std.testing.expectEqual(2, next.done.len);

    // The keyboard action follows its row even when no pointer is present.
    state.palette_overlay_batch.clear();
    renderPalette(&state, rect);
    enterKeyboardFocus(&state);
    keyboard_focus = .{ .kind = .activity_thread, .project_index = 0, .thread_index = 1 };
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expectEqual(SidebarHitKind.mark_reviewed, keyboard_focus.?.kind);
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &.{ .key = .space }));
    try std.testing.expectEqual(0, state.sidebarReviewAt(0, 1));
    try std.testing.expectEqual(3, collectActivityRows(&state, true, &buf).done.len);

    // Automated / MCP / scheduled chats never enter To review, and pre-existing
    // backlog entries for them stop qualifying while staying in Done history.
    const auto_idx = try project.addThread(allocator);
    project.threads.items[auto_idx].committed = true;
    project.threads.items[auto_idx].human_initiated = false;
    state.noteSidebarReview(0, auto_idx, 50);
    try std.testing.expectEqual(@as(i64, 0), state.sidebarReviewAt(0, auto_idx));
    // Simulate a pre-upgrade sidebar-reviews backlog entry on disk for an automated chat.
    try state.sidebar_reviews.put(allocator, project.id, project.threads.items[auto_idx].local_thread_id, 60);
    try std.testing.expectEqual(@as(i64, 0), state.sidebarReviewAt(0, auto_idx));
    try std.testing.expect(!sidebarReviewEligible(&state, 0, auto_idx));
    // Legacy daemon fallback: cli-thread-* without explicit flag is excluded.
    const legacy_idx = try project.addThread(allocator);
    project.threads.items[legacy_idx].committed = true;
    allocator.free(project.threads.items[legacy_idx].local_thread_id);
    project.threads.items[legacy_idx].local_thread_id = try allocator.dupeSentinel(u8, "cli-thread-legacy-1", 0);
    try state.sidebar_reviews.put(allocator, project.id, project.threads.items[legacy_idx].local_thread_id, 70);
    try std.testing.expectEqual(@as(i64, 0), state.sidebarReviewAt(0, legacy_idx));
    // All settled chats (human + automated) stay in Done history.
    var big_buf: [8]ActivityRow = undefined;
    const final_part = collectActivityRows(&state, true, &big_buf);
    try std.testing.expectEqual(@as(usize, 0), final_part.review_count);
    try std.testing.expectEqual(@as(usize, 5), final_part.done.len);
}

test "activity sidebar distinguishes work, approval, completion and failure marks" {
    try std.testing.expectEqual(StatusMark.working, statusMarkFor(.working, true));
    try std.testing.expectEqual(StatusMark.attention, statusMarkFor(.waiting, false));
    try std.testing.expectEqual(StatusMark.check, statusMarkFor(.done, false));
    try std.testing.expectEqual(StatusMark.cross, statusMarkFor(.@"error", false));
}

test "dragging a sidebar chat onto a top-bar tab joins it there, onto + opens a new tab, and a click still opens it" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const layout_ui = @import("layout.zig");
    const workspace_tabs = runtime.workspace_tabs;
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
        chat_row_drag = .{};
        state.lifecycle.clearDirty();
        state.deinit();
    }
    try std.testing.expectEqual(app_config.WorkspaceTabsMode.always, state.app_config.workspace_tabs);

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "ws_drag", "Workspace D", "/tmp/ws-drag", 0));
    state.project_controller.selected_index = 0;
    const project = &state.project_controller.projects.items[0];
    // Alpha and Beta are open tabs; Gamma has history but no pane. All three
    // are running so they list under Active.
    try project.threads.items[0].setTitleText(allocator, "Alpha");
    state.createThreadForProject(0);
    try project.threads.items[1].setTitleText(allocator, "Beta");
    const gamma = try project.addThread(allocator);
    try project.threads.items[gamma].setTitleText(allocator, "Gamma");
    try state.appendProjectedMessageToThread(&project.threads.items[gamma], .user, "You", "Keep this history.", null, &.{});
    for (project.threads.items) |*thread| {
        thread.committed = true;
        thread.send_state.status = .pending;
    }
    const gamma_id = try allocator.dupe(u8, project.threads.items[gamma].local_thread_id);
    defer allocator.free(gamma_id);
    const gamma_messages = project.threads.items[gamma].messages.items.len;
    state.setSidebarThreadPinned(project.id, gamma_id, true);
    state.selectThreadForProject(0, 0);

    const layout = &state.project_controller.projects.items[0].workspace_layout;
    const alpha_pane = layout.visibleChatPaneIdForThread(0).?;
    const beta_pane = layout.visibleChatPaneIdForThread(1).?;
    const alpha_tab = workspace_tabs.tabIdForPane(layout, alpha_pane).?;
    const beta_tab = workspace_tabs.tabIdForPane(layout, beta_pane).?;
    try std.testing.expect(alpha_tab != beta_tab);
    try std.testing.expect(layout.visibleChatPaneIdForThread(gamma) == null);

    state.setSidebarHidden(false);
    layout_ui.snapSidebarAnimationForTest();
    const W: f32 = 1600.0;
    const H: f32 = 960.0;

    const Helpers = struct {
        fn frame(s: *runtime.AppState) void {
            s.palette_overlay_batch.clear();
            layout_ui.renderRoot(s, W, H);
        }
        fn rowCenter(thread_index: usize) [2]f32 {
            for (palette_hits[0..palette_hit_count]) |hit| {
                if (hit.kind == .activity_thread and hit.project_index == 0 and hit.thread_index == thread_index) return .{ hit.rect.x + hit.rect.w * 0.3, hit.rect.y + hit.rect.h * 0.5 };
            }
            unreachable;
        }
        fn stripCenter(kind: workspace_strip.HitKind, tab_id: workspace_tabs.WorkspaceTabId) [2]f32 {
            for (workspace_strip.hitSliceForTest()) |hit| {
                if (hit.kind != kind) continue;
                if (kind == .tab and hit.tab_id != tab_id) continue;
                return .{ hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5 };
            }
            unreachable;
        }
        fn drag(s: *runtime.AppState, from: [2]f32, to: [2]f32) !void {
            try std.testing.expect(handlePaletteMouseButton(s, from[0], from[1], true));
            try std.testing.expect(hasActiveThreadDrag() and !chatRowDragActive());
            handlePaletteMouseMotion(s, to[0], to[1]);
            try std.testing.expect(chatRowDragActive());
            try std.testing.expect(workspace_strip.chatDropTargetAt(0, to[0], to[1]) != null);
            // The drag overlay renders target feedback mid-drag.
            frame(s);
            try std.testing.expect(handlePaletteMouseButton(s, to[0], to[1], false));
            try std.testing.expect(!hasActiveThreadDrag());
            frame(s);
        }
        fn tabs(l: *const runtime.WorkspaceLayout, buf: []workspace_tabs.WorkspaceTab) []workspace_tabs.WorkspaceTab {
            return workspace_tabs.collect(l, buf);
        }
    };
    var tab_buf: [16]workspace_tabs.WorkspaceTab = undefined;

    // 1. Gamma (no pane yet) onto the INACTIVE Beta tab: it joins Beta.
    Helpers.frame(&state);
    try Helpers.drag(&state, Helpers.rowCenter(gamma), Helpers.stripCenter(.tab, beta_tab));
    var tabs = Helpers.tabs(layout, &tab_buf);
    try std.testing.expectEqual(@as(usize, 2), tabs.len);
    try std.testing.expectEqual(alpha_tab, tabs[0].id);
    try std.testing.expectEqual(beta_tab, tabs[1].id);
    const gamma_pane = layout.visibleChatPaneIdForThread(gamma).?;
    try std.testing.expectEqual(beta_tab, workspace_tabs.tabIdForPane(layout, gamma_pane).?);
    try std.testing.expectEqual(beta_tab, workspace_tabs.tabIdForPane(layout, beta_pane).?);
    try std.testing.expectEqual(alpha_tab, workspace_tabs.tabIdForPane(layout, alpha_pane).?);
    try std.testing.expectEqual(gamma_pane, layout.focused_pane_id.?);
    // Same chat: identity, history and pin intact.
    try std.testing.expectEqualStrings(gamma_id, project.threads.items[gamma].local_thread_id);
    try std.testing.expectEqual(gamma_messages, project.threads.items[gamma].messages.items.len);
    try std.testing.expect(state.isSidebarThreadPinned(project.id, gamma_id));

    // 2. Gamma onto "+": it leaves Beta (Beta keeps its own pane) as a new last tab.
    try Helpers.drag(&state, Helpers.rowCenter(gamma), Helpers.stripCenter(.add_tab, 0));
    tabs = Helpers.tabs(layout, &tab_buf);
    try std.testing.expectEqual(@as(usize, 3), tabs.len);
    try std.testing.expectEqual(alpha_tab, tabs[0].id);
    try std.testing.expectEqual(beta_tab, tabs[1].id);
    try std.testing.expectEqual(gamma_pane, layout.visibleChatPaneIdForThread(gamma).?);
    const gamma_tab = workspace_tabs.tabIdForPane(layout, gamma_pane).?;
    try std.testing.expectEqual(gamma_tab, tabs[2].id);
    try std.testing.expectEqual(@as(usize, 1), layout.scrollGroupPaneCount(beta_tab));
    try std.testing.expectEqual(gamma_pane, layout.focused_pane_id.?);

    // 3. Beta (a lone tab) onto Gamma's tab: the Beta tab folds into Gamma's.
    try Helpers.drag(&state, Helpers.rowCenter(1), Helpers.stripCenter(.tab, gamma_tab));
    tabs = Helpers.tabs(layout, &tab_buf);
    try std.testing.expectEqual(@as(usize, 2), tabs.len);
    try std.testing.expectEqual(alpha_tab, tabs[0].id);
    try std.testing.expectEqual(gamma_tab, tabs[1].id);
    try std.testing.expectEqual(@as(usize, 2), layout.scrollGroupPaneCount(gamma_tab));
    try std.testing.expectEqual(beta_pane, layout.visibleChatPaneIdForThread(1).?);

    // 4. A press and release without moving is still a click: it opens Alpha.
    const alpha_row = Helpers.rowCenter(0);
    try std.testing.expect(handlePaletteMouseButton(&state, alpha_row[0], alpha_row[1], true));
    try std.testing.expect(handlePaletteMouseButton(&state, alpha_row[0], alpha_row[1], false));
    try std.testing.expectEqual(alpha_pane, layout.focused_pane_id.?);

    // 5. Escape cancels a drag: nothing moves.
    Helpers.frame(&state);
    const from = Helpers.rowCenter(gamma);
    const to = Helpers.stripCenter(.tab, alpha_tab);
    try std.testing.expect(handlePaletteMouseButton(&state, from[0], from[1], true));
    handlePaletteMouseMotion(&state, to[0], to[1]);
    try std.testing.expect(cancelThreadDrag(&state));
    _ = handlePaletteMouseButton(&state, to[0], to[1], false);
    try std.testing.expectEqual(gamma_tab, workspace_tabs.tabIdForPane(layout, gamma_pane).?);
    try std.testing.expectEqual(@as(usize, 2), Helpers.tabs(layout, &tab_buf).len);
}

test "a tab's right-click menu starts a chat inside that tabspace; the file menu opens files where asked" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const layout_ui = @import("layout.zig");
    const viewer = @import("../state/file_viewer_controller.zig");
    const workspace_tabs = runtime.workspace_tabs;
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
    viewer.test_hold_requests = true;
    defer {
        viewer.test_hold_requests = false;
        viewer.testResetRequests();
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    const home = "/tmp/verde-tab-menu-ws";
    try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "ws_menu", "Menu", home, 0));
    state.project_controller.selected_index = 0;
    const project = &state.project_controller.projects.items[0];
    state.createThreadForProject(0);
    state.selectThreadForProject(0, 0);
    try viewer.testSetReadyRoots(&state, &.{.{ .id = "home", .name = "ws", .path = home }});
    const layout = &project.workspace_layout;
    const alpha_pane = layout.visibleChatPaneIdForThread(0).?;
    const beta_pane = layout.visibleChatPaneIdForThread(1).?;
    const alpha_tab = workspace_tabs.tabIdForPane(layout, alpha_pane).?;
    const beta_tab = workspace_tabs.tabIdForPane(layout, beta_pane).?;
    _ = state.focusCurrentProjectWorkspacePane(alpha_pane);

    const W: f32 = 1600.0;
    const H: f32 = 960.0;
    const Helpers = struct {
        fn frame(s: *runtime.AppState) void {
            s.palette_overlay_batch.clear();
            layout_ui.renderRoot(s, W, H);
        }
        fn tabCenter(tab_id: workspace_tabs.WorkspaceTabId) [2]f32 {
            for (workspace_strip.hitSliceForTest()) |hit| {
                if (hit.kind == .tab and hit.tab_id == tab_id) return .{ hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5 };
            }
            unreachable;
        }
        fn clickRow(s: *runtime.AppState, action: SidebarContextMenuAction) !void {
            for (sidebar_menu_row_actions[0..sidebar_menu_row_count], 0..) |row_action, index| {
                if (row_action != action) continue;
                const rect = sidebar_menu_row_rects[index];
                try std.testing.expect(handlePaletteMouseButton(s, rect.x + rect.w * 0.5, rect.y + rect.h * 0.5, true));
                return;
            }
            return error.RowNotDrawn;
        }
    };

    // Right-click the INACTIVE Beta tab: its menu opens under the tab.
    Helpers.frame(&state);
    const beta_center = Helpers.tabCenter(beta_tab);
    try std.testing.expect(workspace_strip.handlePaletteSecondaryMouseButton(&state, beta_center[0], beta_center[1]));
    try std.testing.expect(state.sidebar_context_menu_open);
    try std.testing.expectEqual(native_state.SidebarContextMenuKind.workspace_tab, state.sidebar_context_menu_kind);
    Helpers.frame(&state);
    try std.testing.expect(sidebar_menu_panel_rect.y >= beta_center[1]);
    const threads_before = project.threads.items.len;
    try Helpers.clickRow(&state, .tab_new_chat);
    try std.testing.expect(!state.sidebar_context_menu_open);
    // A brand-new chat now lives in Beta, focused; tab order is unchanged.
    try std.testing.expectEqual(threads_before + 1, project.threads.items.len);
    const new_pane = layout.visibleChatPaneIdForThread(threads_before).?;
    try std.testing.expectEqual(beta_tab, workspace_tabs.tabIdForPane(layout, new_pane).?);
    try std.testing.expectEqual(new_pane, layout.focused_pane_id.?);
    var tab_buf: [16]workspace_tabs.WorkspaceTab = undefined;
    var tabs = workspace_tabs.collect(layout, &tab_buf);
    try std.testing.expectEqual(@as(usize, 2), tabs.len);
    try std.testing.expectEqual(alpha_tab, tabs[0].id);
    try std.testing.expectEqual(beta_tab, tabs[1].id);

    // Keyboard: Shift+F10 on a keyboard-focused tab opens the same menu.
    Helpers.frame(&state);
    workspace_strip.setTabKeyboardFocusForTest(alpha_pane);
    const shift_f10: palette.event.KeyEvent = .{ .key = .f10, .mod = .{ .shift = true } };
    try std.testing.expect(workspace_strip.handleKeyboardFocusKeyDown(&state, &shift_f10));
    try std.testing.expect(state.sidebar_context_menu_open and state.sidebar_context_menu_kind == .workspace_tab);
    const escape: palette.event.KeyEvent = .{ .key = .escape };
    try std.testing.expect(handleContextMenuKeyDown(&state, &escape));
    try std.testing.expect(!state.sidebar_context_menu_open);

    // The file menu: "Open below" splits the focused pane inside its tab;
    // "Open in new tab" makes the file a tabspace's first content.
    _ = state.focusCurrentProjectWorkspacePane(alpha_pane);
    Helpers.frame(&state);
    openFileMenu(&state, home ++ "/README.md", .{ .x = 1300, .y = 200, .w = 280, .h = 28 }, 1320, 214, .{ .x = 0, .y = 0, .w = W, .h = H }, false);
    Helpers.frame(&state);
    try Helpers.clickRow(&state, .file_open_below);
    const readme = layout.filePaneIdForPath(home ++ "/README.md").?;
    try std.testing.expectEqual(alpha_tab, workspace_tabs.tabIdForPane(layout, readme).?);
    openFileMenu(&state, home ++ "/build.zig", .{ .x = 1300, .y = 200, .w = 280, .h = 28 }, 1320, 214, .{ .x = 0, .y = 0, .w = W, .h = H }, true);
    Helpers.frame(&state);
    try Helpers.clickRow(&state, .file_open_new_tab);
    const build_pane = layout.filePaneIdForPath(home ++ "/build.zig").?;
    tabs = workspace_tabs.collect(layout, &tab_buf);
    try std.testing.expectEqual(@as(usize, 3), tabs.len);
    try std.testing.expectEqual(workspace_tabs.tabIdForPane(layout, build_pane).?, tabs[2].id);
    // The tab menu closes a tabspace too.
    Helpers.frame(&state);
    const build_center = Helpers.tabCenter(tabs[2].id);
    try std.testing.expect(workspace_strip.handlePaletteSecondaryMouseButton(&state, build_center[0], build_center[1]));
    Helpers.frame(&state);
    try Helpers.clickRow(&state, .tab_close);
    try std.testing.expect(layout.paneById(build_pane) == null);
}

test "openKeyboardContextMenu populates menu rows and highlights first enabled item immediately" {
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
        palette_hit_count = 0;
        sidebar_menu_row_count = 0;
        sidebar_menu_key_index = null;
        sidebar_menu_key_visible = false;
        state.lifecycle.clearDirty();
        state.deinit();
    }
    if (state.project_controller.projects.items.len == 0) {
        try state.project_controller.projects.append(allocator, try native_state.Project.init(allocator, "ws_kbd", "Menu", "/tmp/verde-sidebar-menu-test", 0));
    }

    const row_rect: palette.Rect = .{ .x = 12.0, .y = 60.0, .w = 200.0, .h = 28.0 };
    const sidebar_bounds: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = 240.0, .h = 600.0 };
    palette_sidebar_rect = sidebar_bounds;
    palette_hit_count = 1;
    palette_hits[0] = .{
        .rect = row_rect,
        .kind = .activity_thread,
        .project_index = 0,
        .thread_index = 0,
    };
    sidebar_menu_row_count = 0;
    sidebar_menu_key_index = null;
    sidebar_menu_key_visible = false;
    state.sidebar_context_menu_open = false;

    openKeyboardContextMenu(&state, .{
        .key = .{ .kind = .activity_thread, .project_index = 0, .thread_index = 0 },
        .rect = row_rect,
        .clip = sidebar_bounds,
    });
    try std.testing.expect(state.sidebar_context_menu_open);
    try std.testing.expect(sidebar_menu_row_count > 0);
    try std.testing.expectEqual(@as(?usize, 0), sidebar_menu_key_index);
    try std.testing.expect(sidebar_menu_key_visible);
}
