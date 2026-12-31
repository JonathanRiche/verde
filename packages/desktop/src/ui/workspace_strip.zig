//! Primary Herdr-style top navigation bar across the top of the workspace:
//! leading sidebar toggle (when hidden) and workspace switcher pill, center
//! scrollable workspace tabs (one per tile) with pinned "+" chat and ">_"
//! terminal triggers, and right utility cluster (Search, Companion with
//! Needs-you badge, Settings, and Right Inspector toggle). Fully usable with
//! the sidebar closed and fully keyboard operable.

const std = @import("std");
const palette = @import("palette");
const app_config = @import("../app/config.zig");
const keybinds = @import("../app/keybinds.zig");
const storage_mod = @import("../state/storage.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const runtime = @import("runtime.zig");
const sidebar = @import("sidebar.zig");
const chat_panel = @import("chat_panel.zig");
const companion_ui = @import("companion.zig");
const needs_you_view = @import("needs_you_view.zig");
const companion_roster = @import("../state/companion_roster.zig");
const settings_controller = @import("../state/settings_controller.zig");
const workspace_panes = @import("workspace_panes.zig");
const profiler = @import("../runtime/profiler.zig");

/// Strip height in unscaled UI units: one compact tab row, matching the
/// sidebar header row so the pane region loses the least height possible.
pub const STRIP_HEIGHT_UI: f32 = theme.ui.STRIP_H;
/// Vertical inset between the strip edge and the tab body; tabs are full
/// rectangles inside it so every tab shares one height and the bottom gap
/// to pane content stays constant.
pub const TAB_INSET_Y_UI: f32 = 4.0;
/// Verde mark at the left end of the bar: glyph size and its slot width.
const LOGO_MARK_UI: f32 = 20.0;
const LOGO_SLOT_UI: f32 = 24.0;
/// Leading/trailing breathing room so the first tab does not butt against
/// the sidebar rail edge and the "+" tab never touches the window edge.
pub const STRIP_PAD_X_UI: f32 = 8.0;
/// Narrowest tab on wide windows: provider glyph plus a readable title.
/// Shrinks slightly on narrow windows (<960px) so 2-3 tabs stay legible before
/// overflowing and scrolling.
pub const MIN_TAB_WIDTH_UI: f32 = 128.0;
const MIN_TAB_WIDTH_NARROW_UI: f32 = 108.0;
/// Widest tab; keeps long labels from swallowing the strip on wide windows.
pub const MAX_TAB_WIDTH_UI: f32 = 220.0;
/// Leading pane-kind glyph (provider logo, terminal, globe, file icon).
const ICON_SLOT_UI: f32 = 16.0;
const ICON_GAP_UI: f32 = 7.0;
/// Horizontal scroll per wheel notch over an overflowing strip.
const WHEEL_STEP_UI: f32 = 64.0;
/// Overflow chevron buttons reserved at both ends of the tab viewport while
/// tabs run off it, and the fade that softens the clipped tab edge.
const OVERFLOW_CHEVRON_W_UI: f32 = 22.0;
const OVERFLOW_CHEVRON_GLYPH_UI: f32 = 12.0;
const OVERFLOW_FADE_W_UI: f32 = 24.0;
const OVERFLOW_FADE_STEPS: usize = 6;
const NF_COD_CHEVRON_DOWN = "\u{EAB4}";
const NF_COD_CHEVRON_LEFT = "\u{EAB5}";
const NF_COD_CHEVRON_RIGHT = "\u{EAB6}";
const NF_COD_TERMINAL = "\u{EA85}";
const NF_COD_SEARCH = "\u{EA6D}";
const NF_COD_GEAR = "\u{EB51}";
const NF_COD_DASHBOARD = "\u{EACD}";
const NF_COD_HUBOT = "\u{EB08}";
const NF_COD_BELL = "\u{EAA2}";
/// Adjacent tabs are separated by a hairline gap instead of a border so they
/// read as one tab row (Herdr-style) rather than floating pills.
pub const TAB_GAP_UI: f32 = 4.0;
pub const TAB_PAD_X_UI: f32 = 12.0;
/// Compact square icon button width in the top bar ("+", ">_", Search, etc.).
pub const PLUS_TAB_WIDTH_UI: f32 = 28.0;
const LABEL_FONT_UI: f32 = theme.ui.FONT_BODY;
const TAB_RADIUS_UI: f32 = theme.ui.RADIUS_SM;
const PIP_SIZE_UI: f32 = 6.0;
const PIP_GAP_UI: f32 = 6.0;
/// Ctrl-reveal key tip: same square badge the sidebar pane rows draw so the
/// Ctrl+N ordinal reads identically in both places.
const KEY_TIP_SIZE_UI: f32 = 18.0;
const KEY_TIP_FONT_UI: f32 = 11.0;
const KEY_TIP_RADIUS_UI: f32 = 5.0;
const KEY_TIP_INSET_X_UI: f32 = 4.0;
/// Close X on closable tabs (file viewer tabs), right-aligned in the tab.
const CLOSE_SIZE_UI: f32 = 18.0;
const CLOSE_GLYPH_UI: f32 = 12.0;
const CLOSE_INSET_X_UI: f32 = 4.0;
const NF_COD_CLOSE = "\u{EA76}";
/// Same line box the other Palette UI text queues use (see sidebar/layout).
const LINE_HEIGHT_FACTOR: f32 = 1.25;
/// Bounded label buffer; tabs are short so longer titles are truncated.
const LABEL_BUFFER_LEN: usize = 96;

/// Interactive controls on the Herdr-style top navigation bar.
/// `close_tab` precedes its tab's hit so it wins the overlap.
/// `scroll_left`/`scroll_right` are the overflow chevrons at the ends of
/// an overflowing tab row.
pub const HitKind = enum {
    sidebar_toggle,
    workspace_switcher,
    tab,
    companion_tab,
    add_tab,
    add_terminal,
    search,
    needs_you,
    update_pill,
    update_dismiss,
    /// Machines & Usage page.
    insights,
    settings,
    side_panel_toggle,
    close_tab,
    scroll_left,
    scroll_right,
};

pub const StripHit = struct {
    rect: palette.Rect,
    kind: HitKind,
    project_index: usize,
    /// Pane focused when the tab is activated; unused for non-tab hits.
    pane_id: runtime.WorkspacePaneId,
    /// Tabspace ID targeted by tab/close actions.
    tab_id: runtime.workspace_tabs.WorkspaceTabId = 0,
    /// Explicit accessible name for controls (e.g. "Close Fix Unconfirmed Steer Cards").
    accessible_name: []const u8 = "",
};

const FocusKey = struct {
    kind: HitKind,
    pane_id: runtime.WorkspacePaneId = 0,
};

const FocusReturn = enum { none, composer, terminal };

/// Mirrors the sidebar's fixed hit array so pointer routing needs no allocation.
var strip_hits: [128]StripHit = undefined;
var strip_hit_count: usize = 0;
var strip_rect: palette.Rect = .{};
var workspace_switcher_anchor: palette.Rect = .{};
var hovered_hit: ?usize = null;
var keyboard_focus: ?FocusKey = null;
var keyboard_focus_return: FocusReturn = .none;
/// Horizontal scroll of the tab row when tabs overflow (pixels).
var scroll_x: f32 = 0.0;
var max_scroll_x: f32 = 0.0;
/// Visible tab viewport width; a chevron click scrolls most of one page.
var page_w: f32 = 0.0;
/// Re-reveal the focused tab only when focus or the viewport changes, so a
/// wheel scroll is not undone on the next frame.
var revealed_project_index: ?usize = null;
var revealed_tab_id: ?runtime.workspace_tabs.WorkspaceTabId = null;
var revealed_viewport_w: f32 = 0.0;

/// Chat drop zones for a sidebar drag: the "+" button and the empty strip
/// after the add buttons (zero rects when absent), for `drop_project_index`.
var new_tab_drop_rects: [2]palette.Rect = .{ .{}, .{} };
var drop_project_index: ?usize = null;
const PLUS_LABELED = "+  New tab";

/// Where a chat dragged from the sidebar would land under the pointer.
pub const ChatDropTarget = struct {
    drop: runtime.AppState.ChatTabDrop,
    /// Highlight rect: the hovered tab or the "+" button.
    rect: palette.Rect,
    /// Tab title for the drag label; empty for a new tab.
    label: []const u8 = "",
};

/// The strip's drop target at (x, y) for a chat of workspace
/// `project_index`. Tabs only accept chats of the workspace they show.
pub fn chatDropTargetAt(project_index: usize, x: f32, y: f32) ?ChatDropTarget {
    const target_project = drop_project_index orelse return null;
    if (target_project != project_index) return null;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind != .tab or hit.project_index != project_index) continue;
        if (!rectContains(hit.rect, x, y)) continue;
        return .{ .drop = .{ .tab = hit.tab_id }, .rect = hit.rect, .label = hit.accessible_name };
    }
    for (new_tab_drop_rects) |rect| {
        if (rect.w > 0.0 and rectContains(rect, x, y)) return .{ .drop = .new_tab, .rect = new_tab_drop_rects[0] };
    }
    return null;
}

/// Every drop-capable rect for a chat of `project_index` (visible tabs then
/// "+"), so an active drag can outline all of them. Writes into `out`.
pub fn chatDropCandidateRects(project_index: usize, out: []palette.Rect) []palette.Rect {
    const target_project = drop_project_index orelse return out[0..0];
    if (target_project != project_index) return out[0..0];
    var count: usize = 0;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (count >= out.len) break;
        if (hit.kind != .tab or hit.project_index != project_index) continue;
        out[count] = hit.rect;
        count += 1;
    }
    if (count < out.len and new_tab_drop_rects[0].w > 0.0) {
        out[count] = new_tab_drop_rects[0];
        count += 1;
    }
    return out[0..count];
}

/// Workspace whose tabs the strip shows (null without a strip or context).
pub fn dropProjectIndex() ?usize {
    return drop_project_index;
}

/// Last rendered rect of the top-bar workspace switcher trigger, used by
/// `command_palette.zig` to anchor the switcher popover when the sidebar is
/// closed.
pub fn workspaceSwitcherAnchor() palette.Rect {
    return workspace_switcher_anchor;
}

pub fn hitSliceForTest() []const StripHit {
    return strip_hits[0..strip_hit_count];
}

/// Visual fixtures: show the keyboard focus ring on a strip control.
pub fn setKeyboardFocusForTest(kind: ?HitKind) void {
    keyboard_focus = if (kind) |k| .{ .kind = k } else null;
    keyboard_focus_return = .none;
}

/// Tests: keyboard focus on a specific tab (its preferred pane).
pub fn setTabKeyboardFocusForTest(pane_id: runtime.WorkspacePaneId) void {
    keyboard_focus = .{ .kind = .tab, .pane_id = pane_id };
    keyboard_focus_return = .none;
}

pub fn hasKeyboardFocus() bool {
    return keyboard_focus != null;
}

pub fn clearKeyboardFocus(state: *runtime.AppState) void {
    if (keyboard_focus == null) return;
    keyboard_focus = null;
    keyboard_focus_return = .none;
    state.markDirty();
}

pub const Split = struct {
    strip: ?palette.Rect,
    content: palette.Rect,
};

/// Primary Herdr-style top navigation is shown by default (`.always`) so core
/// workspace, tab, search, companion, and settings navigation stays usable
/// even when the sidebar is closed or before the first workspace is added.
pub fn isVisible(state: *const runtime.AppState) bool {
    return switch (state.app_config.workspace_tabs) {
        .disabled => false,
        .always => true,
        .automatic => state.isSidebarCollapsed() or state.isSidebarHidden(),
    };
}

pub fn height() f32 {
    return theme.scaledUi(STRIP_HEIGHT_UI);
}

/// Carves the strip off the top of the workspace rect exactly once; callers
/// lay out panes in `content` so tiled and scrolling layouts never overlap it.
pub fn splitWorkspaceRect(state: *const runtime.AppState, workspace: palette.Rect) Split {
    if (!isVisible(state)) {
        // No strip this frame: drop stale rects so wheel/hover/switcher routing
        // cannot claim the old region.
        strip_rect = .{};
        workspace_switcher_anchor = .{};
        strip_hit_count = 0;
        // Only the floating Needs-you button (`renderNeedsYouOverlay`) is left.
        if (keyboard_focus) |focus| if (focus.kind != .needs_you or !needsYouFloats(state)) {
            keyboard_focus = null;
        };
        new_tab_drop_rects = .{ .{}, .{} };
        drop_project_index = null;
        return .{ .strip = null, .content = workspace };
    }
    const strip_h = @min(height(), workspace.h);
    return .{
        .strip = .{ .x = workspace.x, .y = workspace.y, .w = workspace.w, .h = strip_h },
        .content = .{ .x = workspace.x, .y = workspace.y + strip_h, .w = workspace.w, .h = workspace.h - strip_h },
    };
}

/// Width every tab may use once the "+" tab has its fixed share.
pub fn tabWidthCap(strip_w: f32, tab_count: usize) f32 {
    if (tab_count == 0) return 0.0;
    const gap = theme.scaledUi(TAB_GAP_UI);
    const count: f32 = @floatFromInt(tab_count);
    const available = @max(strip_w - theme.scaledUi(STRIP_PAD_X_UI) * 2.0 - theme.scaledUi(PLUS_TAB_WIDTH_UI) - gap * count, 0.0);
    return theme.clampf(available / count, theme.scaledUi(MIN_TAB_WIDTH_UI), theme.scaledUi(MAX_TAB_WIDTH_UI));
}

/// Tabs are content-sized (label plus balanced padding) so short names stay
/// compact; on narrow windows the shared cap shrinks every tab together and
/// labels truncate rather than trailing tabs vanishing.
pub fn tabWidth(label_w: f32, cap: f32) f32 {
    const natural = label_w + theme.scaledUi(TAB_PAD_X_UI) * 2.0;
    return theme.clampf(natural, theme.scaledUi(MIN_TAB_WIDTH_UI), cap);
}

pub fn tabRect(strip: palette.Rect, x: f32, w: f32) palette.Rect {
    const inset = theme.scaledUi(TAB_INSET_Y_UI);
    return .{ .x = x, .y = strip.y + inset, .w = w, .h = @max(strip.h - inset * 2.0, 0.0) };
}

/// The "+" tab follows the last tab but never leaves the strip: on overflow
/// it pins to the right edge so opening a new tab stays reachable.
pub fn plusTabRect(strip: palette.Rect, after_x: f32) palette.Rect {
    const w = theme.scaledUi(PLUS_TAB_WIDTH_UI);
    const pad = theme.scaledUi(STRIP_PAD_X_UI);
    // The side panel toggle keeps the last slot at the right edge.
    const toggle_slot = w + theme.scaledUi(TAB_GAP_UI);
    const x = @min(after_x, strip.x + strip.w - pad - toggle_slot - w);
    return tabRect(strip, @max(x, strip.x + pad), w);
}

/// Label shown on a tab: the title of its preferred pane (the last-focused
/// child of a split tile), so a chat│terminal tile reads as the chat you
/// were working in rather than an arbitrary member.
fn tabHasUnsentDraft(state: *const runtime.AppState, project_index: usize, tab: runtime.WorkspaceTab) bool {
    const project = &state.project_controller.projects.items[project_index];
    const pane = project.workspace_layout.paneById(tab.preferred_pane_id) orelse return false;
    return switch (pane.ref) {
        .chat => |ref| ref.thread_index < project.threads.items.len and sidebar.threadHasUnsentDraft(&project.threads.items[ref.thread_index]),
        else => false,
    };
}

/// True when a file pane in the tab holds unsaved edits (any tab, active
/// or not): its label carries a dot so the work is not forgotten.
fn tabHasUnsavedFile(state: *const runtime.AppState, project_index: usize, tab: runtime.WorkspaceTab) bool {
    const layout = &state.project_controller.projects.items[project_index].workspace_layout;
    for (layout.panes.items) |pane| {
        if (pane.ref != .file or pane.docked_tab_id != null) continue;
        if (runtime.workspace_tabs.tabIdForPane(layout, pane.id) != tab.id) continue;
        if (state.fileViewerPaneUnsaved(project_index, pane.id)) return true;
    }
    return false;
}

pub fn tabLabel(state: *const runtime.AppState, project_index: usize, tab: runtime.WorkspaceTab, term_title_buf: *sidebar.TerminalTitleBuffer) []const u8 {
    const project = &state.project_controller.projects.items[project_index];
    const pane = project.workspace_layout.paneById(tab.preferred_pane_id) orelse return "Pane";
    return sidebar.paneTitle(state, project_index, project, pane, term_title_buf);
}

/// The Needs-you button floats over the panes when neither the strip nor an
/// open sidebar can carry it.
pub fn needsYouFloats(state: *const runtime.AppState) bool {
    return !isVisible(state) and (state.isSidebarHidden() or state.isSidebarCollapsed()) and !needs_you_view.isOpen();
}

/// The strip or the floating button may take pointer and keyboard input.
fn takesInput(state: *const runtime.AppState) bool {
    return isVisible(state) or (strip_hit_count > 0 and needsYouFloats(state));
}

/// Draws that button at the top right of `area`, under the pane's header row
/// of height `header_h`, and says where it is.
pub fn renderNeedsYouOverlay(state: *runtime.AppState, area: palette.Rect, header_h: f32) ?palette.Rect {
    if (!needsYouFloats(state)) return null;
    const size = theme.scaledUi(PLUS_TAB_WIDTH_UI);
    const margin = theme.scaledUi(10.0);
    if (area.w < size + margin * 2.0 or area.h < header_h + size + margin * 2.0) return null;
    const rect = theme.ui.snapEdges(palette.Rect{ .x = area.x + area.w - margin - size, .y = area.y + header_h + margin, .w = size, .h = size });
    // The count badge hangs over the corner.
    const clip: palette.Rect = .{ .x = rect.x - margin, .y = rect.y - margin, .w = rect.w + margin * 2.0, .h = rect.h + margin * 2.0 };
    strip_hit_count = 0;
    strip_rect = rect;
    state.palette_overlay_batch.panel(state.allocator, rect, paletteColor(theme.ui.surfaceControl()), paletteColor(theme.ui.borderSubtle()), theme.scaledUi(TAB_RADIUS_UI), theme.ui.hairlineWidth()) catch {};
    renderNeedsYouButton(state, rect, clip, 0);
    renderKeyboardFocusRing(state, clip);
    return rect;
}

/// "Needs you": always there, companions on or off, with the count of what
/// waits for the user anywhere. A second press closes the list again.
fn renderNeedsYouButton(state: *runtime.AppState, rect: palette.Rect, clip: palette.Rect, project_index: usize) void {
    const total = companion_ui.sidebarNeedsYouTotal(state);
    renderIconChip(state, rect, clip, NF_COD_BELL, true, hovered_hit == strip_hit_count, needs_you_view.isOpen());
    queueCountBadge(state, rect, clip, total, theme.warning());
    const arena = state.palette_frame_text_arena.allocator();
    const name = if (total == 0) "Needs you" else std.fmt.allocPrint(arena, "Needs you · {d} waiting", .{total}) catch "Needs you";
    addTabHit(rect, .needs_you, project_index, 0, 0, name);
    offerStripTooltip(state, rect, name);
}

/// Primary Herdr-style top navigation bar:
/// - Left cluster: optional sidebar toggle (when sidebar is closed) and active
///   workspace switcher pill (opens switcher popover anchored directly below).
/// - Center cluster: scrollable workspace tabs (one per tile, with status pips,
///   draft cues, Ctrl+N key-tips, overflow chevrons + fades) plus pinned "+"
///   (new chat) and ">_" (new terminal) triggers.
/// - Right cluster: global Search, Needs you with its count, Companion toggle,
///   Settings, and Right Inspector toggle.
pub fn render(state: *runtime.AppState, strip: palette.Rect) void {
    renderBesideSidebar(state, strip, 0.0);
}

/// `sidebar_right` is the right edge of the open sidebar column below the
/// strip (0 when the sidebar is hidden). When the leading controls fit inside
/// that column, the strip's span above it becomes the sidebar's header: no
/// hairline under it, the sidebar's divider continues up to the window top,
/// and tabs start at the pane column, so the sidebar reads as one full-height
/// rail (as it does with tabs on Auto) instead of being cut off by the bar.
pub fn renderBesideSidebar(state: *runtime.AppState, strip: palette.Rect, sidebar_right: f32) void {
    strip_hit_count = 0;
    strip_rect = strip;
    workspace_switcher_anchor = .{};
    new_tab_drop_rects = .{ .{}, .{} };
    drop_project_index = null;
    queueRect(state, strip, paletteColor(theme.ui.surfaceChrome()));
    var rule_left = strip.x;
    // Neutral hairline under the strip, drawn last so nothing covers it.
    defer queueBottomRule(state, .{ .x = rule_left, .y = strip.y, .w = @max(strip.x + strip.w - rule_left, 0.0), .h = strip.h });
    defer renderKeyboardFocusRing(state, strip);
    const has_projects = state.project_controller.projects.items.len > 0;
    const in_companion = state.companionMainViewActive();
    const context_index = state.contextWorkspaceIndex();
    const project_index = context_index orelse if (has_projects) @min(state.project_controller.selected_index, state.project_controller.projects.items.len - 1) else 0;
    const project: ?*const runtime.Project = if (has_projects) &state.project_controller.projects.items[project_index] else null;
    const layout: ?*const runtime.WorkspaceLayout = if (project) |p| &p.workspace_layout else null;
    const arena = state.palette_frame_text_arena.allocator();
    const tab_buffer = arena.alloc(runtime.WorkspaceTab, if (context_index != null and layout != null) layout.?.panes.items.len else 0) catch return;
    const tabs = if (context_index != null and layout != null) runtime.workspace_tabs.collect(layout.?, tab_buffer) else tab_buffer[0..0];
    const focused_tab_id = if (context_index != null and layout != null and !in_companion) runtime.workspace_tabs.focusedTabId(layout.?) else null;

    const gap = theme.scaledUi(TAB_GAP_UI);
    const font_size = theme.scaledUi(LABEL_FONT_UI);
    const pad_x = theme.scaledUi(TAB_PAD_X_UI);
    const btn_w = theme.scaledUi(PLUS_TAB_WIDTH_UI);
    const strip_pad = theme.scaledUi(STRIP_PAD_X_UI);
    const icon_slot = theme.scaledUi(ICON_SLOT_UI);
    const icon_reserve = icon_slot + theme.scaledUi(ICON_GAP_UI);
    const sep_w = theme.ui.hairlineWidth();
    const sep_gap = theme.scaledUi(6.0);
    const narrow = strip.w < theme.scaledUi(960.0);
    const show_terminal_btn = context_index != null and strip.w >= theme.scaledUi(680.0);
    // Keep the exact same top tab strip controls in both sidebar-open and
    // sidebar-closed states so toggling the activity sidebar never shifts tabs.
    const show_sidebar_toggle = true;
    const show_settings_btn = true;
    const show_companion_btn = state.isCompanionEnabled();
    const companion_labeled = show_companion_btn and !narrow;

    // ---- 1. Left cluster: [Verde] [Sidebar toggle] [Workspace switcher ▾] |
    var x = strip.x + strip_pad;
    // The Verde mark leads the bar whether the sidebar is open or closed; it
    // gives way first when the window is too narrow for the tabs.
    if (strip.w >= theme.scaledUi(720.0)) {
        const mark = theme.scaledUi(LOGO_MARK_UI);
        const slot_w = theme.scaledUi(LOGO_SLOT_UI);
        sidebar.queueLogoMark(state, .{ .x = @round(x + (slot_w - mark) * 0.5), .y = @round(strip.y + (strip.h - mark) * 0.5), .w = mark, .h = mark });
        x += slot_w + gap;
    }
    if (show_sidebar_toggle) {
        const toggle_rect = tabRect(strip, x, btn_w);
        const toggle_hovered = hovered_hit == strip_hit_count;
        const toggle_focused = keyboard_focus != null and keyboard_focus.?.kind == .sidebar_toggle;
        const sidebar_open = !state.isSidebarHidden();
        // Neutral at rest whether the sidebar is open or not, like the rail's
        // own toggle and the right panel toggle: an open sidebar is not a
        // selection. Hover gets the shared wash; keyboard focus keeps its ring
        // (renderKeyboardFocusRing) and brightens the glyph.
        if (toggle_hovered) {
            queueRoundedRectClipped(state, toggle_rect, paletteColor(sidebar.hoverFill()), theme.scaledUi(TAB_RADIUS_UI), strip);
        }
        sidebar.queueSidebarToggleGlyph(state, toggle_rect, sidebar_open, toggle_hovered or toggle_focused, strip);
        const background = if (!sidebar_open and has_projects) backgroundActivityPip(state, project_index) else null;
        const reviews = if (!sidebar_open) hiddenReviewCount(state) else 0;
        if (background) |bg| {
            queueCountBadge(state, toggle_rect, strip, bg.working + bg.waiting, bg.pip.color);
        } else if (reviews > 0) {
            const d = @round(theme.scaledUi(8.0));
            const dot: palette.Rect = .{ .x = @round(toggle_rect.x + toggle_rect.w - d), .y = @round(toggle_rect.y), .w = d, .h = d };
            queueRoundedRectClipped(state, dot, paletteColor(theme.accent()), d * 0.5, strip);
        }
        addHit(toggle_rect, .sidebar_toggle, project_index, 0);
        const toggle_tip = sidebar.shortcutTooltip(state, if (sidebar_open) "Hide sidebar" else "Show sidebar", "toggle_sidebar_hidden");
        const activity_tip = if (background) |bg| blk: {
            var activity_buf: [64]u8 = undefined;
            const activity = backgroundActivityLabel(&activity_buf, bg.working, bg.waiting);
            break :blk std.fmt.allocPrint(arena, "{s} · {s}", .{ toggle_tip, activity }) catch toggle_tip;
        } else toggle_tip;
        const tip = if (reviews == 0) activity_tip else std.fmt.allocPrint(arena, "{s} · {d} to review {s}", .{
            activity_tip, reviews, if (state.sidebar_all_workspaces) "across workspaces" else "here",
        }) catch activity_tip;
        if (layout) |active_layout| {
            const avoid = [_]palette.Rect{ toggle_rect, paneTitleBand(active_layout, strip) };
            if (toggle_focused and reviews > 0)
                sidebar.offerFocusedTooltip(state, toggle_rect, tip, &avoid)
            else
                sidebar.offerTooltipAvoiding(state, toggle_rect, tip, &avoid);
        } else {
            offerStripTooltip(state, toggle_rect, tip);
        }
        x += btn_w + gap;
    }

    // Workspace switcher pill: reflects the open sidebar's scope ("All
    // workspaces" or the scoped workspace) because the top bar owns switching
    // while visible; when the sidebar is closed it names the active context
    // workspace whose tabs are displayed in the strip.
    const switcher_scope: ?usize = if (!state.isSidebarHidden() and state.sidebar_all_workspaces)
        null
    else
        context_index;
    const switcher_label: []const u8 = if (switcher_scope) |ctx|
        state.project_controller.projects.items[ctx].label
    else if (state.sidebar_all_workspaces)
        "All workspaces"
    else
        "Workspaces";
    const switcher_min_w = theme.scaledUi(if (narrow) 76.0 else 92.0);
    const switcher_max_w = theme.scaledUi(if (narrow) 124.0 else 168.0);
    // Size for both labels the pill can show in this scope so toggling the
    // sidebar never moves the switcher or the controls after it.
    const switcher_text_w = @max(
        text_measure.textWidth(.ui_bold, font_size, switcher_label),
        if (state.sidebar_all_workspaces and context_index != null)
            text_measure.textWidth(.ui_bold, font_size, if (switcher_scope == null) state.project_controller.projects.items[context_index.?].label else "All workspaces")
        else
            0.0,
    );
    const switcher_chev_w = text_measure.textWidth(.icon, theme.scaledUi(12.0), NF_COD_CHEVRON_DOWN);
    const switcher_w = theme.clampf(
        theme.scaledUi(7.0) * 2.0 + theme.scaledUi(16.0) + theme.scaledUi(6.0) + switcher_text_w + theme.scaledUi(4.0) + switcher_chev_w + theme.scaledUi(2.0),
        switcher_min_w,
        switcher_max_w,
    );
    const switcher_rect = tabRect(strip, x, switcher_w);
    workspace_switcher_anchor = switcher_rect;
    renderWorkspaceSwitcherButton(state, switcher_rect, strip, switcher_scope, switcher_label, hovered_hit == strip_hit_count);
    addHit(switcher_rect, .workspace_switcher, project_index, 0);
    offerStripTooltip(state, switcher_rect, "Switch workspace (Alt+1..9)");
    x += switcher_w + sep_gap;
    const column_edge = @round(sidebar_right);
    if (column_edge > 0.0 and x + sep_w + sep_gap <= column_edge and column_edge < strip.x + strip.w) {
        // Sidebar header band: continue the sidebar's divider through the
        // strip and start the tab row on the pane column.
        rule_left = column_edge;
        queueRect(state, .{ .x = column_edge - sep_w, .y = strip.y, .w = sep_w, .h = strip.h }, paletteColor(theme.ui.dividerColor()));
        x = column_edge + strip_pad;
    } else {
        queueVerticalDivider(state, x, strip);
        x += sep_w + sep_gap;
    }

    // ---- 2. Measure right utility cluster so tabs never collide ------------
    const comp = if (show_companion_btn) selectedCompanion(state) else SelectedCompanion{ .name = "", .appearance = state.companion_controller.identity.appearance };
    const comp_name = comp.name;
    const comp_btn_w: f32 = if (!show_companion_btn)
        0.0
    else if (companion_labeled) blk: {
        const label_w = runtime.paletteUiTextPrefixWidth(comp_name, font_size, comp_name.len);
        break :blk theme.clampf(theme.scaledUi(10.0) + icon_slot + theme.scaledUi(6.0) + label_w + theme.scaledUi(10.0), theme.scaledUi(86.0), theme.scaledUi(160.0));
    } else btn_w;

    const update_notice = settings_controller.updateShellNotice(state);
    const show_update_pill = update_notice.kind != .hidden and strip.w >= theme.scaledUi(640.0);
    var update_label_buf: [48]u8 = undefined;
    const update_label = updatePillLabel(&update_label_buf, update_notice);
    const update_has_dismiss = show_update_pill and switch (update_notice.kind) {
        .ready, .failed => true,
        .running => update_notice.can_cancel,
        .ready_to_restart, .hidden => false,
    };
    const update_dismiss_w: f32 = if (update_has_dismiss) theme.scaledUi(CLOSE_SIZE_UI) + theme.scaledUi(4.0) else 0.0;
    const update_pill_w: f32 = if (show_update_pill)
        @round(theme.scaledUi(10.0) + runtime.paletteUiTextPrefixWidth(update_label, font_size, update_label.len) + update_dismiss_w + theme.scaledUi(10.0))
    else
        0.0;

    var right_cluster_w: f32 = btn_w; // side_panel_toggle
    right_cluster_w += btn_w + gap; // machines & usage
    if (show_settings_btn) right_cluster_w += btn_w + gap;
    if (show_companion_btn) right_cluster_w += comp_btn_w + gap;
    right_cluster_w += (btn_w + gap) * 2.0; // search and Needs you
    if (show_update_pill) right_cluster_w += update_pill_w + gap;
    const right_cluster_left = strip.x + strip.w - strip_pad - right_cluster_w;
    const right_sep_x = right_cluster_left - sep_gap - sep_w;

    // With few tabs, "+" spells out what it makes so creating your own
    // tabspaces is discoverable; it shrinks back to "+" once tabs need room.
    const plus_labeled = context_index != null and !narrow and tabs.len <= 2;
    const plus_w: f32 = if (plus_labeled)
        @round(runtime.paletteUiTextPrefixWidth(PLUS_LABELED, font_size, PLUS_LABELED.len) + theme.scaledUi(20.0))
    else
        btn_w;
    const add_cluster_w: f32 = if (context_index == null)
        0.0
    else if (show_terminal_btn)
        plus_w + gap + btn_w + gap
    else
        plus_w + gap;
    const tabs_right = @max(right_sep_x - sep_gap - add_cluster_w, x);

    // ---- 3. Center scrolling Herdr tab row ---------------------------------
    const min_tab_w = theme.scaledUi(if (narrow) MIN_TAB_WIDTH_NARROW_UI else MIN_TAB_WIDTH_UI);
    const max_tab_w = theme.scaledUi(MAX_TAB_WIDTH_UI);
    const avail_tabs_w = @max(tabs_right - x, 0.0);
    const cap: f32 = if (tabs.len == 0)
        0.0
    else
        theme.clampf((avail_tabs_w - gap * @as(f32, @floatFromInt(tabs.len - 1))) / @as(f32, @floatFromInt(tabs.len)), min_tab_w, max_tab_w);

    const key_tip_w = theme.scaledUi(KEY_TIP_SIZE_UI) + theme.scaledUi(KEY_TIP_INSET_X_UI);
    var viewport: palette.Rect = .{ .x = x, .y = strip.y, .w = avail_tabs_w, .h = strip.h };

    const widths = arena.alloc(f32, tabs.len) catch return;
    const lefts = arena.alloc(f32, tabs.len) catch return;
    var content_w: f32 = 0.0;
    var focused_left: ?f32 = null;
    var focused_w: f32 = 0.0;
    for (tabs, 0..) |tab, tab_index| {
        var term_title_buf: sidebar.TerminalTitleBuffer = undefined;
        const title = tabLabel(state, project_index, tab, &term_title_buf);
        var key_tip_buf: [16]u8 = undefined;
        const tip_reserve = tabTrailingReserve(state, layout.?, tab, tab_index, &key_tip_buf, key_tip_w);
        const pip_reserve = if (tabActivityPip(state, project_index, layout.?, tab.id) != null) theme.scaledUi(PIP_SIZE_UI) + theme.scaledUi(PIP_GAP_UI) else 0.0;
        const label_w = runtime.paletteUiTextPrefixWidth(title, font_size, title.len);
        const natural = label_w + icon_reserve + tip_reserve + pip_reserve + pad_x * 1.75;
        widths[tab_index] = theme.clampf(natural, min_tab_w, cap);
        if (tab_index > 0) content_w += gap;
        lefts[tab_index] = content_w;
        if (focused_tab_id != null and focused_tab_id.? == tab.id) {
            focused_left = content_w;
            focused_w = widths[tab_index];
        }
        content_w += widths[tab_index];
    }

    const chevron_w = theme.scaledUi(OVERFLOW_CHEVRON_W_UI);
    const overflowing = content_w > viewport.w + 0.5 and viewport.w > chevron_w * 4.0;
    var left_chevron: palette.Rect = .{};
    var right_chevron: palette.Rect = .{};
    if (overflowing) {
        left_chevron = tabRect(strip, viewport.x, chevron_w);
        right_chevron = tabRect(strip, viewport.x + viewport.w - chevron_w, chevron_w);
        viewport.x += chevron_w + gap;
        viewport.w = @max(viewport.w - (chevron_w + gap) * 2.0, 0.0);
    }
    page_w = viewport.w;
    max_scroll_x = @max(content_w - viewport.w, 0.0);
    const project_changed = revealed_project_index != project_index;
    if (project_changed) {
        scroll_x = 0.0;
        if (keyboard_focus) |fk| {
            if (fk.kind == .tab or fk.kind == .close_tab) keyboard_focus = null;
        }
    }
    if (project_changed or focused_tab_id != revealed_tab_id or viewport.w != revealed_viewport_w) {
        if (focused_left) |left| scroll_x = revealSpan(scroll_x, left, focused_w, viewport.w);
        revealed_project_index = project_index;
        revealed_tab_id = focused_tab_id;
        revealed_viewport_w = viewport.w;
    }
    scroll_x = theme.clampf(scroll_x, 0.0, max_scroll_x);

    const hidden = hiddenTabCounts(lefts, widths, scroll_x, viewport.w);
    const left_slot: ?usize = if (overflowing and hidden.before > 0) strip_hit_count else null;
    if (left_slot != null) addHit(left_chevron, .scroll_left, project_index, 0);
    const right_slot: ?usize = if (overflowing and hidden.after > 0) strip_hit_count else null;
    if (right_slot != null) addHit(right_chevron, .scroll_right, project_index, 0);

    var tab_cursor_x = viewport.x - scroll_x;
    for (tabs, 0..) |tab, tab_index| {
        const rect = tabRect(strip, tab_cursor_x, widths[tab_index]);
        tab_cursor_x = rect.x + rect.w + gap;
        const visible = intersect(rect, viewport) orelse continue;
        var term_title_buf: sidebar.TerminalTitleBuffer = undefined;
        const title = tabLabel(state, project_index, tab, &term_title_buf);
        var key_tip_buf: [16]u8 = undefined;
        const key_tip = tabKeyTip(state, &key_tip_buf, tab_index);
        const tip_reserve = tabTrailingReserve(state, layout.?, tab, tab_index, &key_tip_buf, key_tip_w);
        const closable = tabClosable(layout.?, tab);
        const pip = tabActivityPip(state, project_index, layout.?, tab.id);
        const pip_reserve = if (pip != null) theme.scaledUi(PIP_SIZE_UI) + theme.scaledUi(PIP_GAP_UI) else 0.0;
        const clip = viewport;
        const selected = focused_tab_id != null and focused_tab_id.? == tab.id;
        const show_close = closable and key_tip.len == 0;
        const close_slot = strip_hit_count;
        const tab_slot = if (show_close) strip_hit_count + 1 else strip_hit_count;
        const close_focused = keyboard_focus != null and keyboard_focus.?.kind == .close_tab and keyboard_focus.?.pane_id == tab.preferred_pane_id;
        const tab_focused = keyboard_focus != null and keyboard_focus.?.kind == .tab and keyboard_focus.?.pane_id == tab.preferred_pane_id;
        const close_hovered = show_close and hovered_hit == close_slot;
        const hovered = hovered_hit == tab_slot or close_hovered;
        renderTab(state, rect, clip, selected, hovered);
        const cy = rect.y + rect.h * 0.5;
        var content_x = rect.x + pad_x * 0.75;
        if (pip) |p| {
            const dot = theme.scaledUi(PIP_SIZE_UI);
            const alpha: f32 = if (p.animated) sidebar.pipPulse(state, project_index) else 1.0;
            sidebar.queueStatusMark(state, p.mark, content_x + dot * 0.5, cy, p.color, alpha, clip);
            content_x += pip_reserve;
        }
        if (layout.?.paneById(tab.preferred_pane_id)) |pane| {
            sidebar.queuePaneGlyph(state, project_index, project.?, pane, .{ .x = content_x, .y = cy - icon_slot * 0.5, .w = icon_slot, .h = icon_slot }, clip);
        }
        content_x += icon_reserve;
        var draft_buf: [LABEL_BUFFER_LEN]u8 = undefined;
        const display_title = if (tabHasUnsavedFile(state, project_index, tab))
            std.fmt.bufPrint(&draft_buf, "\u{25CF} {s}", .{title}) catch title
        else if (!selected and tabHasUnsentDraft(state, project_index, tab))
            std.fmt.bufPrint(&draft_buf, "\u{270E} {s}", .{title}) catch title
        else
            title;
        var label_buf: [LABEL_BUFFER_LEN]u8 = undefined;
        const label_right = rect.x + rect.w - @max(tip_reserve, pad_x * 0.75);
        const label = truncatedLabel(&label_buf, display_title, @max(label_right - content_x, 0.0), font_size);
        const text_color = if (selected) theme.COLOR_WHITE else if (hovered) theme.raise(theme.COLOR_TEXT_MUTED, 0.12) else theme.COLOR_TEXT_MUTED;
        const line_h = font_size * LINE_HEIGHT_FACTOR;
        queueText(state, .{ .x = content_x, .y = rect.y + @max((rect.h - line_h) * 0.5, 0.0), .w = @max(label_right - content_x, 0.0), .h = line_h }, label, paletteColor(text_color), font_size, clip);
        if (key_tip.len > 0) renderTabKeyTip(state, rect, clip, key_tip);
        if (show_close) renderTabClose(state, rect, clip, project_index, tab.id, tab.preferred_pane_id, title, selected or hovered or tab_focused or close_focused, close_hovered or close_focused);
        addTabHit(visible, .tab, project_index, tab.id, tab.preferred_pane_id, arena.dupe(u8, title) catch title);
        if (label.ptr != title.ptr or label.len != title.len or visible.w < rect.w) offerStripTooltip(state, visible, title);
    }
    if (overflowing) {
        if (hidden.before > 0) queueOverflowFade(state, viewport, .left);
        if (hidden.after > 0) queueOverflowFade(state, viewport, .right);
        renderOverflowChevron(state, left_chevron, strip, .left, left_slot, hidden.before);
        renderOverflowChevron(state, right_chevron, strip, .right, right_slot, hidden.after);
    }

    // Pinned "+" (new chat) and ">_" (new terminal) follow tabs directly, never scrolling away.
    if (context_index != null) {
        const after_tabs = if (overflowing) right_chevron.x + right_chevron.w + gap else @min(tab_cursor_x, tabs_right);
        const max_plus_x = @max(right_sep_x - sep_gap - add_cluster_w, x);
        const plus_x = @min(after_tabs, max_plus_x);
        const plus_rect = tabRect(strip, plus_x, plus_w);
        const plus_hovered = hovered_hit == strip_hit_count;
        renderIconChip(state, plus_rect, strip, if (plus_labeled) PLUS_LABELED else "+", false, plus_hovered, false);
        addHit(plus_rect, .add_tab, project_index, 0);
        offerStripTooltip(state, plus_rect, "New tab (Ctrl+B c) · or drag a chat from the sidebar here");
        new_tab_drop_rects[0] = plus_rect;
        var add_end = plus_rect.x + plus_rect.w;

        if (show_terminal_btn) {
            const term_rect = tabRect(strip, plus_rect.x + plus_rect.w + gap, btn_w);
            const term_hovered = hovered_hit == strip_hit_count;
            renderIconChip(state, term_rect, strip, NF_COD_TERMINAL, true, term_hovered, false);
            addHit(term_rect, .add_terminal, project_index, 0);
            offerStripTooltip(state, term_rect, "New terminal (Ctrl+B t)");
            add_end = term_rect.x + term_rect.w;
        }
        // The empty strip after the add buttons also opens a dropped chat
        // as a new tab: a generous target for a drag.
        const empty_left = add_end + gap;
        const empty_right = right_sep_x - sep_gap;
        if (empty_right - empty_left >= btn_w) new_tab_drop_rects[1] = tabRect(strip, empty_left, empty_right - empty_left);
        drop_project_index = project_index;
    }

    // ---- 4. Right cluster: | [Update] [🔍] [Needs you (N)] [Companion] [Usage] [⚙] [◨] --
    queueVerticalDivider(state, right_sep_x, strip);
    var rx = right_cluster_left;
    if (show_update_pill) {
        const pill_rect = tabRect(strip, rx, update_pill_w);
        renderUpdatePill(state, pill_rect, strip, update_notice, update_label, update_has_dismiss, project_index);
        rx += update_pill_w + gap;
    }
    const search_rect = tabRect(strip, rx, btn_w);
    const search_hovered = hovered_hit == strip_hit_count;
    renderIconChip(state, search_rect, strip, NF_COD_SEARCH, true, search_hovered, false);
    addHit(search_rect, .search, project_index, 0);
    offerStripTooltip(state, search_rect, "Search chats & commands (Ctrl+Shift+P)");
    rx += btn_w + gap;

    renderNeedsYouButton(state, tabRect(strip, rx, btn_w), strip, project_index);
    rx += btn_w + gap;

    if (show_companion_btn) {
        const comp_rect = tabRect(strip, rx, comp_btn_w);
        const comp_hovered = hovered_hit == strip_hit_count;
        renderCompanionButton(state, comp_rect, strip, comp, companion_labeled, in_companion, comp_hovered);
        addHit(comp_rect, .companion_tab, state.project_controller.selected_index, 0);
        offerStripTooltip(state, comp_rect, sidebar.shortcutTooltip(state, if (in_companion) "Return to workspace" else "Open companion", "companion"));
        rx += comp_btn_w + gap;
    }

    const insights_rect = tabRect(strip, rx, btn_w);
    renderIconChip(state, insights_rect, strip, NF_COD_DASHBOARD, true, hovered_hit == strip_hit_count, state.insights.open);
    addHit(insights_rect, .insights, project_index, 0);
    offerStripTooltip(state, insights_rect, "Machines & Usage");
    rx += btn_w + gap;

    if (show_settings_btn) {
        const settings_rect = tabRect(strip, rx, btn_w);
        const settings_hovered = hovered_hit == strip_hit_count;
        renderIconChip(state, settings_rect, strip, NF_COD_GEAR, true, settings_hovered, false);
        addHit(settings_rect, .settings, project_index, 0);
        offerStripTooltip(state, settings_rect, "Settings");
        rx += btn_w + gap;
    }

    renderSidePanelToggle(state, strip, tabRect(strip, rx, btn_w), project_index);
}

fn queueVerticalDivider(state: *runtime.AppState, x: f32, strip: palette.Rect) void {
    const stroke = theme.ui.hairlineWidth();
    const h = @round(theme.scaledUi(16.0));
    const y = @round(strip.y + (strip.h - h) * 0.5);
    queueRect(state, .{ .x = @round(x), .y = y, .w = stroke, .h = h }, paletteColor(theme.ui.dividerColor()));
}

fn renderIconChip(state: *runtime.AppState, rect: palette.Rect, strip: palette.Rect, glyph: []const u8, is_icon_font: bool, hovered: bool, selected: bool) void {
    const snapped = theme.ui.snapEdges(rect);
    const radius = theme.scaledUi(TAB_RADIUS_UI);
    if (selected) {
        state.palette_overlay_batch.panel(state.allocator, snapped, paletteColor(theme.ui.surfaceSelected()), paletteColor(theme.ui.borderSelected()), radius, theme.ui.hairlineWidth()) catch {};
    } else if (hovered) {
        state.palette_overlay_batch.panel(state.allocator, snapped, paletteColor(theme.ui.surfaceRowHover()), paletteColor(theme.ui.borderControlHover()), radius, theme.ui.hairlineWidth()) catch {};
    }
    const fg = if (selected or hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    if (is_icon_font) {
        const size = theme.scaledUi(14.0);
        const w = text_measure.textWidth(.icon, size, glyph);
        state.palette_overlay_batch.roleText(state.allocator, .{
            .x = @round(snapped.x + (snapped.w - w) * 0.5),
            .y = @round(snapped.y + (snapped.h - size * 1.25) * 0.5),
            .w = w + theme.scaledUi(2.0),
            .h = size * 1.25,
        }, glyph, paletteColor(fg), size, .icon, null, strip) catch {};
    } else {
        const font_size = theme.scaledUi(LABEL_FONT_UI);
        const w = runtime.paletteUiTextPrefixWidth(glyph, font_size, glyph.len);
        queueCenteredText(state, snapped, glyph, w, paletteColor(fg), font_size, strip);
    }
}

fn renderWorkspaceSwitcherButton(state: *runtime.AppState, rect: palette.Rect, strip: palette.Rect, scope_index: ?usize, label: []const u8, hovered: bool) void {
    const snapped = theme.ui.snapEdges(rect);
    const open = state.command_controller.open and state.command_controller.mode == .workspaces;
    const radius = theme.scaledUi(TAB_RADIUS_UI);
    const fill = if (open) theme.ui.surfaceSelected() else if (hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceControl();
    const border = if (open) theme.ui.borderSelected() else if (hovered) theme.ui.borderControlHover() else theme.ui.borderSubtle();
    state.palette_overlay_batch.panel(state.allocator, snapped, paletteColor(fill), paletteColor(border), radius, theme.ui.hairlineWidth()) catch {};

    const cy = snapped.y + snapped.h * 0.5;
    const chip_sz = theme.scaledUi(16.0);
    const pad = theme.scaledUi(7.0);
    const project: ?*const runtime.Project = if (scope_index) |ctx|
        &state.project_controller.projects.items[ctx]
    else
        null;
    sidebar.queueWorkspaceChip(state, .{ .x = snapped.x + pad, .y = cy - chip_sz * 0.5, .w = chip_sz, .h = chip_sz }, project, false, strip);

    const chev_sz = theme.scaledUi(12.0);
    const chev_w = text_measure.textWidth(.icon, chev_sz, NF_COD_CHEVRON_DOWN);
    const chev_x = snapped.x + snapped.w - pad - chev_w;
    state.palette_overlay_batch.roleText(state.allocator, .{
        .x = @round(chev_x),
        .y = @round(cy - chev_sz * 0.6),
        .w = chev_w + theme.scaledUi(2.0),
        .h = chev_sz * 1.25,
    }, NF_COD_CHEVRON_DOWN, paletteColor(if (hovered or open) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), chev_sz, .icon, null, strip) catch {};

    const font_size = theme.scaledUi(LABEL_FONT_UI);
    const text_x = snapped.x + pad + chip_sz + theme.scaledUi(6.0);
    const text_w = @max(chev_x - theme.scaledUi(4.0) - text_x, 0.0);
    var buf: [LABEL_BUFFER_LEN]u8 = undefined;
    const shown = ellipsize(&buf, label, text_w, font_size, .ui_bold);
    const line_h = font_size * LINE_HEIGHT_FACTOR;
    const stable = state.palette_frame_text_arena.allocator().dupe(u8, shown) catch shown;
    state.palette_overlay_batch.roleText(state.allocator, .{
        .x = text_x,
        .y = snapped.y + @max((snapped.h - line_h) * 0.5, 0.0),
        .w = text_w,
        .h = line_h,
    }, stable, paletteColor(theme.COLOR_WHITE), font_size, .ui_bold, null, strip) catch {};
}

const SelectedCompanion = struct {
    name: []const u8,
    appearance: companion_roster.Appearance,
};

/// The companion the sidebar marks as selected (the roster's active entry,
/// local or remote), so the top-bar button shows the same name and avatar as
/// its sidebar row. Before the roster loads it falls back to the local
/// identity, then to a generic "Companion".
fn selectedCompanion(state: *runtime.AppState) SelectedCompanion {
    if (state.displayedCompanionIndex()) |index| {
        const row = companion_ui.sidebarCompanion(state, index);
        if (row.name.len > 0) return .{ .name = row.name, .appearance = row.appearance };
    }
    const identity = &state.companion_controller.identity;
    const name = identity.name.slice();
    return .{ .name = if (name.len > 0) name else "Companion", .appearance = identity.appearance };
}

/// Companion art is rasterized into a texture; the live app uploads through
/// the renderer callback rather than the legacy GL path, so either counts.
fn avatarTexturesAvailable(state: *const runtime.AppState) bool {
    return state.gl_texture_uploads_enabled or state.texture_upload_fn != null;
}

fn updatePillLabel(buf: *[48]u8, notice: settings_controller.UpdateShellNotice) []const u8 {
    return switch (notice.kind) {
        .hidden => "",
        .ready, .ready_to_restart => "Restart to update",
        .running => blk: {
            if (notice.exchanging) break :blk "Installing…";
            if (notice.bytes_total) |total| {
                if (total > 0) {
                    const pct = @min(@as(u64, 100), (notice.bytes_done * 100) / total);
                    break :blk std.fmt.bufPrint(buf, "Updating {d}%", .{pct}) catch "Updating…";
                }
            }
            break :blk "Updating…";
        },
        .failed => "Update failed · Try again",
    };
}

fn renderUpdatePill(
    state: *runtime.AppState,
    rect: palette.Rect,
    strip: palette.Rect,
    notice: settings_controller.UpdateShellNotice,
    label: []const u8,
    has_dismiss: bool,
    project_index: usize,
) void {
    const snapped = theme.ui.snapEdges(rect);
    const radius = theme.scaledUi(TAB_RADIUS_UI);
    const dismiss_slot = strip_hit_count;
    const pill_slot = if (has_dismiss) strip_hit_count + 1 else strip_hit_count;
    const dismiss_hovered = has_dismiss and hovered_hit == dismiss_slot;
    const pill_hovered = hovered_hit == pill_slot;

    const fill = if (notice.kind == .failed)
        theme.withAlpha(theme.danger(), 40)
    else if (pill_hovered)
        theme.ui.surfaceControlHover()
    else
        theme.ui.surfaceControl();
    const border = if (notice.kind == .failed)
        theme.withAlpha(theme.danger(), 150)
    else if (pill_hovered)
        theme.ui.borderControlHover()
    else
        theme.withAlpha(theme.accent(), 140);
    state.palette_overlay_batch.panel(state.allocator, snapped, paletteColor(fill), paletteColor(border), radius, theme.ui.hairlineWidth()) catch {};

    const font_size = theme.scaledUi(LABEL_FONT_UI);
    const pad_x = theme.scaledUi(10.0);
    const dismiss_size = @min(theme.scaledUi(CLOSE_SIZE_UI), snapped.h);
    const text_right = if (has_dismiss)
        snapped.x + snapped.w - dismiss_size - theme.scaledUi(6.0)
    else
        snapped.x + snapped.w - pad_x;
    const text_x = snapped.x + pad_x;
    const line_h = font_size * LINE_HEIGHT_FACTOR;
    const text_color = if (notice.kind == .failed)
        theme.COLOR_WHITE
    else if (pill_hovered)
        theme.COLOR_WHITE
    else
        theme.COLOR_TEXT_MUTED;
    queueText(state, .{
        .x = text_x,
        .y = snapped.y + @max((snapped.h - line_h) * 0.5, 0.0),
        .w = @max(text_right - text_x, 0.0),
        .h = line_h,
    }, label, paletteColor(text_color), font_size, strip);

    if (has_dismiss) {
        const dismiss_rect: palette.Rect = .{
            .x = snapped.x + snapped.w - dismiss_size - theme.scaledUi(4.0),
            .y = snapped.y + @max((snapped.h - dismiss_size) * 0.5, 0.0),
            .w = dismiss_size,
            .h = dismiss_size,
        };
        if (dismiss_hovered) {
            queueRoundedRectClipped(state, dismiss_rect, paletteColor(theme.ui.surfaceControlHover()), theme.scaledUi(KEY_TIP_RADIUS_UI), strip);
        }
        const glyph_size = theme.scaledUi(CLOSE_GLYPH_UI);
        const glyph_w = text_measure.textWidth(.icon, glyph_size, NF_COD_CLOSE);
        state.palette_overlay_batch.roleText(state.allocator, .{
            .x = dismiss_rect.x + (dismiss_rect.w - glyph_w) * 0.5,
            .y = dismiss_rect.y + (dismiss_rect.h - glyph_size * 1.3) * 0.5,
            .w = glyph_w,
            .h = glyph_size * 1.3,
        }, NF_COD_CLOSE, paletteColor(if (dismiss_hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), glyph_size, .icon, null, strip) catch {};
        const dismiss_tip = if (notice.kind == .running) "Cancel update" else "Dismiss until next version";
        addTabHit(dismiss_rect, .update_dismiss, project_index, 0, 0, dismiss_tip);
        offerStripTooltip(state, dismiss_rect, dismiss_tip);
    }

    const arena = state.palette_frame_text_arena.allocator();
    const pill_tip = switch (notice.kind) {
        .ready => std.fmt.allocPrint(arena, "Verde {s} is ready · Click to update and restart", .{notice.version}) catch "Click to update and restart",
        .ready_to_restart => std.fmt.allocPrint(arena, "Verde {s} is installed · Click to restart Verde", .{notice.version}) catch "Click to restart Verde",
        .running => if (notice.exchanging) "Installing update…" else "Updating Verde… Click to view details",
        .failed => notice.failure_text,
        .hidden => "",
    };
    addTabHit(snapped, .update_pill, project_index, 0, 0, pill_tip);
    if (pill_tip.len > 0) offerStripTooltip(state, snapped, pill_tip);
}

fn renderCompanionButton(state: *runtime.AppState, rect: palette.Rect, strip: palette.Rect, comp: SelectedCompanion, labeled: bool, active: bool, hovered: bool) void {
    const name = comp.name;
    const snapped = theme.ui.snapEdges(rect);
    const radius = theme.scaledUi(TAB_RADIUS_UI);
    const fill = if (active) theme.ui.surfaceSelected() else if (hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceControl();
    const border = if (active) theme.ui.borderSelected() else if (hovered) theme.ui.borderControlHover() else theme.ui.borderSubtle();
    state.palette_overlay_batch.panel(state.allocator, snapped, paletteColor(fill), paletteColor(border), radius, theme.ui.hairlineWidth()) catch {};

    const cy = snapped.y + snapped.h * 0.5;
    const icon_sz = theme.scaledUi(15.0);
    if (!labeled) {
        const icon_rect = palette.Rect{ .x = @round(snapped.x + (snapped.w - icon_sz) * 0.5), .y = @round(cy - icon_sz * 0.5), .w = icon_sz, .h = icon_sz };
        if (avatarTexturesAvailable(state)) {
            companion_ui.drawChipAvatar(state, comp.appearance, icon_rect, strip);
        } else {
            const gw = text_measure.textWidth(.icon, icon_sz, NF_COD_HUBOT);
            state.palette_overlay_batch.roleText(state.allocator, .{
                .x = @round(snapped.x + (snapped.w - gw) * 0.5),
                .y = @round(cy - icon_sz * 0.6),
                .w = gw + theme.scaledUi(2.0),
                .h = icon_sz * 1.25,
            }, NF_COD_HUBOT, paletteColor(if (active) theme.accent() else theme.COLOR_WHITE), icon_sz, .icon, null, strip) catch {};
        }
        return;
    }

    const pad = theme.scaledUi(8.0);
    const icon_rect = palette.Rect{ .x = snapped.x + pad, .y = cy - icon_sz * 0.5, .w = icon_sz, .h = icon_sz };
    if (avatarTexturesAvailable(state)) {
        companion_ui.drawChipAvatar(state, comp.appearance, icon_rect, strip);
    } else {
        const gw = text_measure.textWidth(.icon, icon_sz, NF_COD_HUBOT);
        state.palette_overlay_batch.roleText(state.allocator, .{
            .x = @round(icon_rect.x + (icon_sz - gw) * 0.5),
            .y = @round(cy - icon_sz * 0.6),
            .w = gw + theme.scaledUi(2.0),
            .h = icon_sz * 1.25,
        }, NF_COD_HUBOT, paletteColor(theme.accent()), icon_sz, .icon, null, strip) catch {};
    }

    const font_size = theme.scaledUi(LABEL_FONT_UI);
    const label_x = icon_rect.x + icon_sz + theme.scaledUi(6.0);
    const label_w = @max(snapped.x + snapped.w - pad - label_x, 0.0);
    var name_buf: [LABEL_BUFFER_LEN]u8 = undefined;
    const shown = truncatedLabel(&name_buf, name, label_w, font_size);
    const line_h = font_size * LINE_HEIGHT_FACTOR;
    queueText(state, .{ .x = label_x, .y = snapped.y + @max((snapped.h - line_h) * 0.5, 0.0), .w = label_w, .h = line_h }, shown, paletteColor(if (active or hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font_size, strip);
}

fn renderKeyboardFocusRing(state: *runtime.AppState, strip: palette.Rect) void {
    const target = keyboard_focus orelse return;
    for (strip_hits[0..strip_hit_count]) |hit| {
        const matches_pane = (hit.kind != .tab and hit.kind != .close_tab) or hit.pane_id == target.pane_id;
        if (hit.kind == target.kind and matches_pane and hit.rect.w > 0.0 and hit.rect.h > 0.0) {
            const ring = theme.ui.focusRingRect(hit.rect, 1.0);
            state.palette_overlay_batch.panel(
                state.allocator,
                ring,
                .{ .a = 0 },
                paletteColor(theme.ui.focusRingColor()),
                theme.scaledUi(if (hit.kind == .close_tab) KEY_TIP_RADIUS_UI else TAB_RADIUS_UI) + 1.0,
                theme.ui.focusRingWidth(),
            ) catch {};
            _ = strip;
            return;
        }
    }
}

fn isFocusableHit(hit: StripHit) bool {
    if (hit.rect.w <= 0.0 or hit.rect.h <= 0.0) return false;
    return switch (hit.kind) {
        .scroll_left, .scroll_right => false,
        else => true,
    };
}

fn focusNextControlAfterTabClose(state: *runtime.AppState, project_index: usize, closed_tab_id: runtime.workspace_tabs.WorkspaceTabId) void {
    if (project_index < state.project_controller.projects.items.len) {
        const layout = &state.project_controller.projects.items[project_index].workspace_layout;
        if (layout.focused_pane_id) |next_pane_id| {
            _ = closed_tab_id;
            keyboard_focus = .{ .kind = .tab, .pane_id = next_pane_id };
            keyboard_focus_return = .none;
            state.markDirty();
            return;
        }
    }
    // Last tabspace closed: land keyboard focus on "+" (New chat) so the user is never stranded.
    keyboard_focus = .{ .kind = .add_tab, .pane_id = 0 };
    keyboard_focus_return = .none;
    state.markDirty();
}

fn leaveKeyboardFocus(state: *runtime.AppState) void {
    const ret = keyboard_focus_return;
    keyboard_focus = null;
    keyboard_focus_return = .none;
    switch (ret) {
        .composer => state.restoreComposerFocus(),
        .terminal => state.terminal_controller.focused = true,
        .none => {},
    }
    state.markDirty();
}

/// Top-bar keyboard focus loop: Shift+F6 enters when the sidebar is closed
/// (and Alt+F6 enters anytime the top bar is visible). Left/Right/Tab move
/// across every top-bar control in visual order; Enter/Space activates;
/// Escape/F6 restores focus to the active pane.
pub fn handleKeyboardFocusKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down or !takesInput(state)) return false;
    const shift_f6 = event.key == .f6 and event.mod.shift and !event.mod.primary() and !event.mod.alt;
    const alt_f6 = event.key == .f6 and event.mod.alt and !event.mod.primary() and !event.mod.shift;
    const enter_key = (shift_f6 and (state.isSidebarHidden() or !isVisible(state))) or alt_f6;

    if (keyboard_focus == null) {
        if (!enter_key or event.repeat or strip_hit_count == 0) return false;
        keyboard_focus_return = if (state.composer_controller.focused)
            .composer
        else if (state.terminal_controller.focused)
            .terminal
        else
            .none;
        state.blurPaletteComposer();
        state.terminal_controller.focused = false;
        // Start on the workspace switcher (or first focusable control).
        for (strip_hits[0..strip_hit_count]) |hit| {
            if (hit.kind == .workspace_switcher) {
                keyboard_focus = .{ .kind = hit.kind, .pane_id = hit.pane_id };
                state.markDirty();
                return true;
            }
        }
        for (strip_hits[0..strip_hit_count]) |hit| {
            if (isFocusableHit(hit)) {
                keyboard_focus = .{ .kind = hit.kind, .pane_id = hit.pane_id };
                state.markDirty();
                return true;
            }
        }
        return false;
    }

    switch (event.key) {
        .lshift, .rshift, .lctrl, .rctrl, .lalt, .ralt, .lgui, .rgui => return true,
        else => {},
    }
    if (event.mod.primary() or event.mod.alt) {
        leaveKeyboardFocus(state);
        return false;
    }

    var focusable: [128]usize = undefined;
    var count: usize = 0;
    for (strip_hits[0..strip_hit_count], 0..) |hit, slot| {
        if (!isFocusableHit(hit)) continue;
        focusable[count] = slot;
        count += 1;
    }
    // Pointer hit order puts .close_tab before its enclosing .tab so clicks on
    // the X win; swap each adjacent pair so keyboard Tab/Arrows visit the tab
    // first and its X close button immediately after in visual order.
    var pair_i: usize = 0;
    while (pair_i + 1 < count) : (pair_i += 1) {
        const a = strip_hits[focusable[pair_i]];
        const b = strip_hits[focusable[pair_i + 1]];
        if ((a.kind == .close_tab and b.kind == .tab and a.pane_id == b.pane_id) or
            (a.kind == .update_dismiss and b.kind == .update_pill))
        {
            const tmp = focusable[pair_i];
            focusable[pair_i] = focusable[pair_i + 1];
            focusable[pair_i + 1] = tmp;
            pair_i += 1;
        }
    }
    var current: ?usize = null;
    if (keyboard_focus) |fk| {
        for (focusable[0..count], 0..) |slot, pos| {
            const hit = strip_hits[slot];
            const matches_pane = (hit.kind != .tab and hit.kind != .close_tab) or hit.pane_id == fk.pane_id;
            if (hit.kind == fk.kind and matches_pane) {
                current = pos;
                break;
            }
        }
    }
    if (count == 0) {
        leaveKeyboardFocus(state);
        return false;
    }

    switch (event.key) {
        .f6, .escape => leaveKeyboardFocus(state),
        .right, .tab => {
            const backward = event.key == .tab and event.mod.shift;
            const next_idx: usize = if (current) |pos|
                if (backward) (if (pos == 0) count - 1 else pos - 1) else (pos + 1) % count
            else
                0;
            const hit = strip_hits[focusable[next_idx]];
            keyboard_focus = .{ .kind = hit.kind, .pane_id = hit.pane_id };
            state.markDirty();
        },
        .left => {
            const next_idx: usize = if (current) |pos| (if (pos == 0) count - 1 else pos - 1) else count - 1;
            const hit = strip_hits[focusable[next_idx]];
            keyboard_focus = .{ .kind = hit.kind, .pane_id = hit.pane_id };
            state.markDirty();
        },
        .home => {
            const hit = strip_hits[focusable[0]];
            keyboard_focus = .{ .kind = hit.kind, .pane_id = hit.pane_id };
            state.markDirty();
        },
        .end => {
            const hit = strip_hits[focusable[count - 1]];
            keyboard_focus = .{ .kind = hit.kind, .pane_id = hit.pane_id };
            state.markDirty();
        },
        .delete, .backspace => {
            if (event.repeat) return true;
            const pos = current orelse return true;
            const hit = strip_hits[focusable[pos]];
            if (hit.kind == .tab or hit.kind == .close_tab) {
                _ = state.closeWorkspaceTab(hit.project_index, hit.tab_id);
                focusNextControlAfterTabClose(state, hit.project_index, hit.tab_id);
            }
        },
        .menu, .f10 => {
            // Menu key / Shift+F10: the focused tab's context menu.
            if (event.key == .f10 and !event.mod.shift) {
                leaveKeyboardFocus(state);
                return false;
            }
            const pos = current orelse return true;
            const hit = strip_hits[focusable[pos]];
            if (hit.kind != .tab and hit.kind != .close_tab) return true;
            leaveKeyboardFocus(state);
            const anchor = if (hit.kind == .tab) hit.rect else tabRectFor(hit) orelse hit.rect;
            openTabMenu(state, hit, anchor.x, anchor.y + anchor.h, true);
        },
        .@"return", .kp_enter, .space => {
            if (event.repeat) return true;
            const pos = current orelse return true;
            const hit = strip_hits[focusable[pos]];
            if (hit.kind == .close_tab) {
                _ = state.closeWorkspaceTab(hit.project_index, hit.tab_id);
                focusNextControlAfterTabClose(state, hit.project_index, hit.tab_id);
                return true;
            }
            keyboard_focus = null;
            keyboard_focus_return = .none;
            activateHit(state, hit);
            state.markDirty();
        },
        else => {
            leaveKeyboardFocus(state);
            return false;
        },
    }
    return true;
}

/// Header band of the panes directly under the strip: full strip width,
/// as tall as the focused pane's header (last frame's recorded rect), so a
/// tooltip that avoids it clears every pane title in the row.
fn paneTitleBand(layout: *const runtime.WorkspaceLayout, strip: palette.Rect) palette.Rect {
    const top = strip.y + strip.h;
    const header_h = blk: {
        const pane_id = layout.focused_pane_id orelse break :blk theme.scaledUi(PANE_TITLE_BAND_FALLBACK_UI);
        const pane = workspace_panes.recordedPaneRect(pane_id) orelse break :blk theme.scaledUi(PANE_TITLE_BAND_FALLBACK_UI);
        break :blk chat_panel.paneHeaderHeight(pane) + @max(pane.y - top, 0.0);
    };
    return .{ .x = strip.x, .y = top, .w = strip.w, .h = header_h };
}

/// Pane header height used before any pane rect has been recorded.
const PANE_TITLE_BAND_FALLBACK_UI: f32 = 42.0;

/// Strip control tooltip (tab, "+", overflow chevron, right-panel toggle):
/// kept off the strip row it describes, like the header tooltips.
fn offerStripTooltip(state: *runtime.AppState, target: palette.Rect, label: []const u8) void {
    sidebar.offerTooltipAvoiding(state, target, label, &.{strip_rect});
}

const OverflowSide = enum { left, right };

/// Tabs at least partly scrolled out of the viewport before/after it.
fn hiddenTabCounts(lefts: []const f32, widths: []const f32, scroll: f32, view_w: f32) struct { before: usize, after: usize } {
    var before: usize = 0;
    var after: usize = 0;
    for (lefts, widths) |left, w| {
        if (left < scroll - 0.5) before += 1;
        if (left + w > scroll + view_w + 0.5) after += 1;
    }
    return .{ .before = before, .after = after };
}

/// Softens the clipped edge of the tab row: stepped strip-colour bands
/// (Palette has no gradient primitive), opaque at the viewport edge and
/// fading toward the tabs.
fn queueOverflowFade(state: *runtime.AppState, viewport: palette.Rect, side: OverflowSide) void {
    const fade_w = @min(theme.scaledUi(OVERFLOW_FADE_W_UI), viewport.w * 0.25);
    if (fade_w < 1.0) return;
    const steps: f32 = @floatFromInt(OVERFLOW_FADE_STEPS);
    var i: usize = 0;
    while (i < OVERFLOW_FADE_STEPS) : (i += 1) {
        const fi: f32 = @floatFromInt(i);
        // Band 0 touches the edge; alpha falls linearly to ~0 at the tabs.
        const inner = @round(fade_w * fi / steps);
        const outer = @round(fade_w * (fi + 1.0) / steps);
        if (outer <= inner) continue;
        const alpha = 1.0 - fi / steps;
        const x = switch (side) {
            .left => @round(viewport.x) + inner,
            .right => @round(viewport.x + viewport.w) - outer,
        };
        queueRect(state, .{ .x = x, .y = viewport.y, .w = outer - inner, .h = viewport.h }, paletteColor(theme.withAlpha(theme.COLOR_PANEL, @intFromFloat(alpha * 255.0))));
    }
}

/// Overflow chevron: a tab-shaped button that pages the row toward hidden
/// tabs; tooltip says how many are out of view. Dimmed (no hit) when that
/// side has nothing hidden.
fn renderOverflowChevron(state: *runtime.AppState, rect: palette.Rect, strip: palette.Rect, side: OverflowSide, slot: ?usize, hidden_count: usize) void {
    const enabled = slot != null;
    const hovered = enabled and hovered_hit == slot.?;
    renderTab(state, rect, strip, false, hovered);
    const glyph = switch (side) {
        .left => NF_COD_CHEVRON_LEFT,
        .right => NF_COD_CHEVRON_RIGHT,
    };
    const size = theme.scaledUi(OVERFLOW_CHEVRON_GLYPH_UI);
    const glyph_w = text_measure.textWidth(.icon, size, glyph);
    const color = if (!enabled) theme.COLOR_TEXT_SUBTLE else if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    state.palette_overlay_batch.roleText(state.allocator, .{
        .x = @round(rect.x + (rect.w - glyph_w) * 0.5),
        .y = rect.y + (rect.h - size * 1.3) * 0.5,
        .w = glyph_w,
        .h = size * 1.3,
    }, glyph, paletteColor(color), size, .icon, null, strip) catch {};
    if (!enabled) return;
    var label_buf: [32]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "{d} more tab{s}", .{ hidden_count, if (hidden_count == 1) "" else "s" }) catch "More tabs";
    offerStripTooltip(state, rect, label);
}

/// One whole-pixel neutral rule along the strip's bottom edge.
fn queueBottomRule(state: *runtime.AppState, strip: palette.Rect) void {
    const t = @max(@round(theme.scaledUi(1.0)), 1.0);
    const left = @round(strip.x);
    const bottom = @round(strip.y + strip.h);
    queueRect(state, .{ .x = left, .y = bottom - t, .w = @round(strip.x + strip.w) - left, .h = t }, paletteColor(theme.borderMuted()));
}

/// Width a tab reserves at its trailing edge: the Ctrl+N key tip while Ctrl
/// is held, else the close X of closable tabs.
fn tabTrailingReserve(
    state: *const runtime.AppState,
    layout: *const runtime.WorkspaceLayout,
    tab: runtime.WorkspaceTab,
    tab_index: usize,
    key_tip_buf: []u8,
    key_tip_w: f32,
) f32 {
    if (tabKeyTip(state, key_tip_buf, tab_index).len > 0) return key_tip_w;
    if (tabClosable(layout, tab)) return theme.scaledUi(CLOSE_SIZE_UI) + theme.scaledUi(CLOSE_INSET_X_UI);
    return 0.0;
}

/// Scroll offset that brings the span [`left`, `left + w`) fully into a
/// viewport of width `view_w`, moving as little as possible.
fn revealSpan(current: f32, left: f32, w: f32, view_w: f32) f32 {
    if (left < current) return left;
    if (left + w > current + view_w) return left + w - view_w;
    return current;
}

/// Scroll offset after paging the tab row one step: most of a viewport, so
/// the tab cut at the edge stays visible as context.
fn pagedScroll(current: f32, max_scroll: f32, view_w: f32, forward: bool) f32 {
    const step = @max(view_w * 0.75, 1.0);
    return theme.clampf(if (forward) current + step else current - step, 0.0, max_scroll);
}

test "overflow chevrons page the tab row and count hidden tabs" {
    try std.testing.expectEqual(@as(f32, 75.0), pagedScroll(0.0, 500.0, 100.0, true));
    try std.testing.expectEqual(@as(f32, 0.0), pagedScroll(50.0, 500.0, 100.0, false));
    try std.testing.expectEqual(@as(f32, 500.0), pagedScroll(480.0, 500.0, 100.0, true));
    const lefts = [_]f32{ 0.0, 103.0, 206.0, 309.0 };
    const widths = [_]f32{ 100.0, 100.0, 100.0, 100.0 };
    const at_start = hiddenTabCounts(&lefts, &widths, 0.0, 250.0);
    try std.testing.expectEqual(@as(usize, 0), at_start.before);
    try std.testing.expectEqual(@as(usize, 2), at_start.after);
    const mid = hiddenTabCounts(&lefts, &widths, 120.0, 250.0);
    try std.testing.expectEqual(@as(usize, 2), mid.before);
    try std.testing.expectEqual(@as(usize, 1), mid.after);
}

/// Wheel over an overflowing strip scrolls the tabs horizontally (wheel up
/// = toward the first tab). Routed through `sidebar.handlePaletteWheel`.
pub fn handleWheel(x: f32, y: f32, wheel_y: f32) bool {
    if (wheel_y == 0.0 or strip_rect.w <= 0.0 or !rectContains(strip_rect, x, y)) return false;
    if (max_scroll_x <= 0.0) return true;
    scroll_x = theme.clampf(scroll_x - wheel_y * theme.scaledUi(WHEEL_STEP_UI), 0.0, max_scroll_x);
    return true;
}

fn intersect(a: palette.Rect, b: palette.Rect) ?palette.Rect {
    const left = @max(a.x, b.x);
    const top = @max(a.y, b.y);
    const right = @min(a.x + a.w, b.x + b.w);
    const bottom = @min(a.y + a.h, b.y + b.h);
    if (right <= left or bottom <= top) return null;
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

fn renderSidePanelToggle(state: *runtime.AppState, strip: palette.Rect, rect: palette.Rect, project_index: usize) void {
    const hovered = hovered_hit == strip_hit_count;
    if (hovered) queueRoundedRectClipped(state, rect, paletteColor(sidebar.hoverFill()), theme.scaledUi(TAB_RADIUS_UI), strip);
    const open = state.isSidePanelOpen();
    sidebar.queueSidePanelToggleGlyph(state, rect, open, hovered, strip);
    var agents_active: usize = 0;
    if (!open) {
        if (state.sidePanelChatPaneId()) |pane_id| {
            // Agents still working while the panel is hidden: a count badge
            // tinted by the most urgent status; the tooltip names it.
            const activity = chat_panel.agentActivityForPane(state, pane_id);
            if (activity.waiting()) {
                renderAgentCountBadge(state, rect, strip, activity);
                agents_active = activity.active;
            }
        }
    }
    addHit(rect, .side_panel_toggle, project_index, 0);
    const toggle_tip = sidebar.shortcutTooltip(state, if (open) "Hide right panel" else "Show right panel", "toggle_side_panel");
    if (agents_active > 0) {
        const tip = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s} · {d} agent{s} working", .{ toggle_tip, agents_active, if (agents_active == 1) "" else "s" }) catch toggle_tip;
        offerStripTooltip(state, rect, tip);
    } else {
        offerStripTooltip(state, rect, toggle_tip);
    }
}

fn renderAgentCountBadge(state: *runtime.AppState, toggle: palette.Rect, strip: palette.Rect, activity: chat_panel.AgentActivity) void {
    queueCountBadge(state, toggle, strip, activity.active, chat_panel.agentActivityColor(activity));
}

/// Count badge size (UI px): pill height and digit size.
const COUNT_BADGE_H_UI: f32 = 15.0;
const COUNT_BADGE_FONT_UI: f32 = 10.5;

/// Numbered status badge on a toggle's top-right corner (agents still
/// working behind a hidden panel, or live panes in other workspaces).
/// Opaque status fill with on-colour digits so the number always reads;
/// the toggle's tooltip names what is counted. Counts over 9 show "9+".
fn queueCountBadge(state: *runtime.AppState, toggle: palette.Rect, strip: palette.Rect, count: usize, color: [4]f32) void {
    if (count == 0) return;
    var count_buf: [8]u8 = undefined;
    const label = countBadgeLabel(&count_buf, count);
    const font_size = theme.scaledUi(COUNT_BADGE_FONT_UI);
    const text_w = runtime.paletteUiTextPrefixWidth(label, font_size, label.len);
    const h = @round(theme.scaledUi(COUNT_BADGE_H_UI));
    const w = @round(@max(h, text_w + theme.scaledUi(8.0)));
    const badge: palette.Rect = .{
        .x = @round(toggle.x + toggle.w - w + theme.scaledUi(4.0)),
        .y = @round(toggle.y - theme.scaledUi(1.0)),
        .w = w,
        .h = h,
    };
    const fill: [4]f32 = .{ color[0], color[1], color[2], 1.0 };
    queueRoundedRectClipped(state, badge, paletteColor(fill), h * 0.5, strip);
    queueCenteredText(state, badge, label, text_w, paletteColor(theme.foregroundOn(fill)), font_size, strip);
}

fn countBadgeLabel(buf: []u8, count: usize) []const u8 {
    if (count > 9) return "9+";
    return std.fmt.bufPrint(buf, "{d}", .{count}) catch "9+";
}

test "count badges show the number, capped at 9+" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("2", countBadgeLabel(&buf, 2));
    try std.testing.expectEqualStrings("9", countBadgeLabel(&buf, 9));
    try std.testing.expectEqualStrings("9+", countBadgeLabel(&buf, 12));
}

/// One tab body: rectangular background with a hairline edge so adjacent
/// tabs separate cleanly; the active tab carries the accent tint.
/// Strongest status pip among the panes of tab `tab_id`, or null when idle.
fn tabActivityPip(state: *runtime.AppState, project_index: usize, layout: *const runtime.WorkspaceLayout, tab_id: runtime.workspace_tabs.WorkspaceTabId) ?sidebar.PanePip {
    const project = &state.project_controller.projects.items[project_index];
    var best: ?sidebar.PanePip = null;
    for (layout.panes.items) |*pane| {
        if (runtime.workspace_tabs.tabIdForPane(layout, pane.id) != tab_id) continue;
        const pip = sidebar.panePip(state, project_index, project, pane) orelse continue;
        if (best == null or pip.rank > best.?.rank) best = pip;
    }
    return best;
}

/// Review scope follows the sidebar, including chats with no pane.
fn hiddenReviewCount(state: *runtime.AppState) usize {
    if (state.sidebar_reviews.entries.count() == 0) return 0;
    const selected = state.sidebarProjectIndex();
    var count: usize = 0;
    for (state.project_controller.projects.items, 0..) |*project, pi| {
        if (!state.sidebar_all_workspaces and selected != pi) continue;
        for (project.threads.items, 0..) |_, ti| {
            if (sidebar.sidebarReviewEligible(state, pi, ti)) count += 1;
        }
    }
    return count;
}

/// Strongest live pip outside the current workspace, plus how many panes
/// there are working vs waiting (the toggle tooltip names them).
const BackgroundPip = struct { project_index: usize, pip: sidebar.PanePip, working: usize = 0, waiting: usize = 0 };

/// Strongest working/waiting pip in any workspace other than `current`.
/// Settled states (done/error) stay off the toggle; they are not "happening".
fn backgroundActivityPip(state: *runtime.AppState, current: usize) ?BackgroundPip {
    var best: ?BackgroundPip = null;
    var working: usize = 0;
    var waiting: usize = 0;
    for (state.project_controller.projects.items, 0..) |*project, project_index| {
        if (project_index == current or runtime.AppState.isCompanionsWorkspace(project)) continue;
        for (project.workspace_layout.panes.items) |*pane| {
            const pip = sidebar.panePip(state, project_index, project, pane) orelse continue;
            if (!pip.animated) continue;
            if (pip.mark == .working) working += 1 else waiting += 1;
            if (best == null or pip.rank > best.?.pip.rank) best = .{ .project_index = project_index, .pip = pip };
        }
    }
    if (best) |*b| {
        b.working = working;
        b.waiting = waiting;
    }
    return best;
}

/// "2 working in other workspaces", "1 waiting in another workspace", or
/// both counts joined.
fn backgroundActivityLabel(buf: []u8, working: usize, waiting: usize) []const u8 {
    const total = working + waiting;
    const where = if (total == 1) "in another workspace" else "in other workspaces";
    if (working > 0 and waiting > 0) return std.fmt.bufPrint(buf, "{d} working, {d} waiting {s}", .{ working, waiting, where }) catch "Activity in other workspaces";
    if (working > 0) return std.fmt.bufPrint(buf, "{d} working {s}", .{ working, where }) catch "Activity in other workspaces";
    return std.fmt.bufPrint(buf, "{d} waiting {s}", .{ waiting, where }) catch "Activity in other workspaces";
}

test "sidebar toggle dot explains background activity" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1 working in another workspace", backgroundActivityLabel(&buf, 1, 0));
    try std.testing.expectEqualStrings("3 waiting in other workspaces", backgroundActivityLabel(&buf, 0, 3));
    try std.testing.expectEqualStrings("2 working, 1 waiting in other workspaces", backgroundActivityLabel(&buf, 2, 1));
}

fn renderTab(state: *runtime.AppState, rect: palette.Rect, clip: palette.Rect, selected: bool, hovered: bool) void {
    const radius = theme.scaledUi(TAB_RADIUS_UI);
    const fill: [4]f32 = if (selected)
        theme.ui.surfaceSelected()
    else if (hovered)
        theme.ui.surfaceRowHover()
    else
        theme.ui.surfaceElevated();
    const edge: [4]f32 = if (selected)
        theme.ui.borderSelected()
    else if (hovered)
        theme.ui.borderControlHover()
    else
        theme.ui.borderSubtle();
    const snapped = theme.ui.snapEdges(rect);
    const clipped = intersect(snapped, clip) orelse return;
    if (clipped.w < snapped.w - 0.5 or clipped.h < snapped.h - 0.5) {
        queueRoundedRectClipped(state, snapped, paletteColor(fill), radius, clip);
        queueBorderClipped(state, snapped, paletteColor(edge), radius, theme.ui.hairlineWidth(), clip);
    } else {
        state.palette_overlay_batch.panel(
            state.allocator,
            snapped,
            paletteColor(fill),
            paletteColor(edge),
            radius,
            theme.ui.hairlineWidth(),
        ) catch {};
    }
}

/// Key label for the tab's Ctrl+N binding while plain Ctrl is held (the
/// Ctrl+Shift reveal belongs to the attention cluster, not tabs). Empty when
/// hints are hidden or the ordinal has no plain-Ctrl binding.
fn tabKeyTip(state: *const runtime.AppState, buf: []u8, tab_index: usize) []const u8 {
    if (!state.ctrl_shortcut_hints_visible or state.shift_shortcut_hints_visible) return "";
    const config = state.command_controller.keyboard_config orelse return "";
    return keybinds.formatCtrlKeyTipAt(buf, config.workspace_pane_select, tab_index);
}

/// Square key-tip badge at the tab's right edge, styled like the sidebar's
/// pane-row badge.
fn renderTabKeyTip(state: *runtime.AppState, tab: palette.Rect, clip: palette.Rect, label: []const u8) void {
    const size = theme.scaledUi(KEY_TIP_SIZE_UI);
    const rect: palette.Rect = .{
        .x = tab.x + tab.w - size - theme.scaledUi(KEY_TIP_INSET_X_UI),
        .y = tab.y + @max((tab.h - size) * 0.5, 0.0),
        .w = size,
        .h = @min(size, tab.h),
    };
    const radius = theme.scaledUi(KEY_TIP_RADIUS_UI);
    queueRoundedRectClipped(state, rect, paletteColor(theme.COLOR_PANEL_ALT), radius, clip);
    queueBorderClipped(state, rect, paletteColor(theme.borderMuted()), radius, 1.0, clip);
    const font_size = theme.scaledUi(KEY_TIP_FONT_UI);
    const text_w = runtime.paletteUiTextPrefixWidth(label, font_size, label.len);
    queueCenteredText(state, rect, label, text_w, paletteColor(theme.accent()), font_size, clip);
}

/// Every tabspace in the top strip exposes a discoverable close control that
/// closes the tabspace view while preserving underlying chat work/history and
/// sidebar pins.
fn tabClosable(layout: *const runtime.WorkspaceLayout, tab: runtime.WorkspaceTab) bool {
    return layout.paneById(tab.preferred_pane_id) != null;
}

/// Discoverable close X at each tabspace's trailing edge (temporarily yielded
/// to Ctrl+N key tips while Ctrl is held). Carries an explicit accessible name
/// ("Close <title>") and tooltip, and stays subtly visible on idle tabs while
/// brightening on active, hovered, or keyboard-focused tabs.
fn renderTabClose(
    state: *runtime.AppState,
    tab: palette.Rect,
    clip: palette.Rect,
    project_index: usize,
    tab_id: runtime.workspace_tabs.WorkspaceTabId,
    pane_id: runtime.WorkspacePaneId,
    tab_title: []const u8,
    emphasized: bool,
    hovered: bool,
) void {
    const size = @min(theme.scaledUi(CLOSE_SIZE_UI), tab.h);
    const rect: palette.Rect = .{
        .x = tab.x + tab.w - size - theme.scaledUi(CLOSE_INSET_X_UI),
        .y = tab.y + @max((tab.h - size) * 0.5, 0.0),
        .w = size,
        .h = size,
    };
    const arena = state.palette_frame_text_arena.allocator();
    const accessible_name = std.fmt.allocPrint(arena, "Close {s}", .{tab_title}) catch "Close tab";
    // Always register (possibly empty) so the tab's hit slot stays `+1`.
    const hit_rect = intersect(rect, clip) orelse palette.Rect{ .x = rect.x, .y = rect.y, .w = 0.0, .h = 0.0 };
    addTabHit(hit_rect, .close_tab, project_index, tab_id, pane_id, accessible_name);
    if (hit_rect.w > 0.0 and hit_rect.h > 0.0) {
        offerStripTooltip(state, hit_rect, accessible_name);
    }
    if (hovered) {
        queueRoundedRectClipped(state, rect, paletteColor(theme.ui.surfaceControlHover()), theme.scaledUi(KEY_TIP_RADIUS_UI), clip);
    }
    const glyph_size = theme.scaledUi(CLOSE_GLYPH_UI);
    const glyph_w = text_measure.textWidth(.icon, glyph_size, NF_COD_CLOSE);
    const color = if (hovered)
        theme.COLOR_WHITE
    else if (emphasized)
        theme.COLOR_TEXT_MUTED
    else
        theme.withAlpha(theme.COLOR_TEXT_SUBTLE, 175);
    state.palette_overlay_batch.roleText(state.allocator, .{
        .x = rect.x + (rect.w - glyph_w) * 0.5,
        .y = rect.y + (rect.h - glyph_size * 1.3) * 0.5,
        .w = glyph_w,
        .h = glyph_size * 1.3,
    }, NF_COD_CLOSE, paletteColor(color), glyph_size, .icon, null, clip) catch {};
}

/// Truncates `label` with a trailing ellipsis so it fits `max_w` using
/// Palette text metrics for the tab font, cutting only at UTF-8 codepoint
/// boundaries.
pub fn truncatedLabel(buffer: *[LABEL_BUFFER_LEN]u8, label: []const u8, max_w: f32, font_size: f32) []const u8 {
    return ellipsize(buffer, label, max_w, font_size, .ui);
}

/// The rail's shared ellipsizer (tab labels, sidebar row titles): the
/// longest prefix of `label` that fits `max_w` in `role` with a trailing
/// "…", written into `buffer`. Never cuts inside a multi-byte codepoint
/// (a cut through "—" rendered as "�"), including when `label` is longer
/// than `buffer`. Returns `label` unchanged when it already fits.
pub fn ellipsize(buffer: []u8, label: []const u8, max_w: f32, font_size: f32, role: palette.FontRole) []const u8 {
    const ellipsis = "\u{2026}";
    if (buffer.len < ellipsis.len) return "";
    const bounded = utf8Prefix(label, buffer.len - ellipsis.len);
    if (bounded.len == label.len and text_measure.textWidth(role, font_size, label) <= max_w) return label;
    const ellipsis_w = text_measure.textWidth(role, font_size, ellipsis);
    var end: usize = 0;
    var fit_end: usize = 0;
    while (end < bounded.len) {
        const next = nextCodepointEnd(bounded, end);
        if (text_measure.textPrefixWidth(role, bounded, font_size, next) + ellipsis_w > max_w) break;
        fit_end = next;
        end = next;
    }
    // Never leave a dangling separator before the ellipsis ("Stream A …").
    const kept = std.mem.trimEnd(u8, bounded[0..fit_end], " \t");
    @memcpy(buffer[0..kept.len], kept);
    @memcpy(buffer[kept.len .. kept.len + ellipsis.len], ellipsis);
    return buffer[0 .. kept.len + ellipsis.len];
}

/// Longest prefix of `text` within `max_bytes` that ends on a UTF-8
/// codepoint boundary.
pub fn utf8Prefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var end = max_bytes;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// End of the codepoint starting at `start`; a malformed or truncated
/// sequence advances one byte so the walk always terminates.
fn nextCodepointEnd(text: []const u8, start: usize) usize {
    const cp_len = std.unicode.utf8ByteSequenceLength(text[start]) catch return start + 1;
    if (start + cp_len > text.len) return start + 1;
    return start + cp_len;
}

test "truncation never splits a multi-byte codepoint" {
    // "—" is three bytes (E2 80 94); every byte cut inside it backs off to
    // the space before it.
    const title = "UI fix R3 Stream A — polish";
    const dash = comptime std.mem.indexOf(u8, title, "—").?;
    try std.testing.expectEqualStrings("UI fix R3 Stream A ", utf8Prefix(title, dash + 1));
    try std.testing.expectEqualStrings("UI fix R3 Stream A ", utf8Prefix(title, dash + 2));
    try std.testing.expectEqualStrings("UI fix R3 Stream A —", utf8Prefix(title, dash + 3));
    try std.testing.expectEqualStrings(title, utf8Prefix(title, title.len));
    // A label longer than the buffer, with the buffer edge inside "—":
    // the result is valid UTF-8 and ends in the ellipsis.
    var small: [dash + 1 + 3]u8 = undefined;
    const fitted = ellipsize(&small, title, 10_000.0, 12.0, .ui);
    try std.testing.expect(std.unicode.utf8ValidateSlice(fitted));
    try std.testing.expectEqualStrings("UI fix R3 Stream A\u{2026}", fitted);
    // Width-limited cuts are valid UTF-8 at every width.
    var buf: [LABEL_BUFFER_LEN]u8 = undefined;
    var w: f32 = 0.0;
    while (w < 400.0) : (w += 3.0) {
        try std.testing.expect(std.unicode.utf8ValidateSlice(ellipsize(&buf, title, w, 12.0, .ui)));
    }
    try std.testing.expectEqualStrings(title, ellipsize(&buf, title, 10_000.0, 12.0, .ui));
    // A truncated lead byte advances one byte instead of overrunning.
    try std.testing.expectEqual(@as(usize, 1), nextCodepointEnd("\xE2\x80", 0));
}

/// Routes a strip click: a tab focuses its preferred pane through the same
/// path as a sidebar pane row (which also reveals it in the scrolling
/// strip); the "+" tab opens a new chat exactly like the sidebar "+".
pub fn handlePaletteMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool) bool {
    if (!takesInput(state) or !rectContains(strip_rect, x, y)) return false;
    if (!down) return true;
    clearKeyboardFocus(state);
    if (hitAt(x, y)) |hit| activateHit(state, hit);
    return true;
}

/// Right-click on a tab (or its X) opens that tabspace's menu: start a chat
/// or terminal inside it, or close it. Right-clicks elsewhere on the strip
/// are absorbed.
pub fn handlePaletteSecondaryMouseButton(state: *runtime.AppState, x: f32, y: f32) bool {
    if (!isVisible(state) or !rectContains(strip_rect, x, y)) return false;
    const hit = hitAt(x, y) orelse return true;
    if (hit.kind != .tab and hit.kind != .close_tab) return true;
    clearKeyboardFocus(state);
    openTabMenu(state, hit, x, y, false);
    return true;
}

fn openTabMenu(state: *runtime.AppState, hit: StripHit, x: f32, y: f32, keyboard: bool) void {
    const tab_id = if (hit.tab_id != 0) hit.tab_id else hit.pane_id;
    const tab_rect = if (hit.kind == .tab) hit.rect else tabRectFor(hit) orelse hit.rect;
    const bounds: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = @max(state.companion_controller.frame_width, strip_rect.x + strip_rect.w), .h = @max(state.companion_controller.frame_height, strip_rect.h) };
    sidebar.openWorkspaceTabMenu(state, hit.project_index, tab_id, tab_rect, x, y, bounds, keyboard);
}

/// The tab hit enclosing a close-X hit.
fn tabRectFor(close_hit: StripHit) ?palette.Rect {
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .tab and hit.tab_id == close_hit.tab_id) return hit.rect;
    }
    return null;
}

pub fn activateHit(state: *runtime.AppState, hit: StripHit) void {
    switch (hit.kind) {
        .sidebar_toggle => state.toggleSidebarHidden(),
        .workspace_switcher => state.openWorkspaceSwitcher(),
        .tab => {
            if (hit.project_index < state.project_controller.projects.items.len) {
                state.focusWorkspaceOpenPaneFromSidebar(hit.project_index, hit.pane_id);
            }
        },
        .companion_tab => {
            if (state.companionMainViewActive()) {
                state.toggleCompanion();
            } else switch (state.companion_roster.sidebarAction()) {
                .open_empty_create => companion_ui.openNewCompanion(state),
                else => state.openCompanion(),
            }
        },
        .add_tab => {
            if (hit.project_index < state.project_controller.projects.items.len) {
                state.addWorkspaceTab(hit.project_index, null);
            }
        },
        .add_terminal => {
            if (hit.project_index < state.project_controller.projects.items.len) {
                _ = state.openTerminalPaneForProjectIndex(hit.project_index);
            }
        },
        .search => state.openCommandPalette(null),
        .needs_you => if (needs_you_view.isOpen()) needs_you_view.close(state) else needs_you_view.openNeedsYouList(state),
        .update_pill => {
            const notice = settings_controller.updateShellNotice(state);
            switch (notice.kind) {
                .ready, .failed => settings_controller.installAvailableUpdate(state),
                .ready_to_restart => settings_controller.restartForInstalledUpdate(state),
                .running => settings_controller.openSettingsToCategory(state, .app),
                .hidden => {},
            }
        },
        .update_dismiss => {
            const notice = settings_controller.updateShellNotice(state);
            if (notice.kind == .running) {
                if (notice.can_cancel) settings_controller.cancelSelfUpdate(state);
            } else {
                settings_controller.dismissUpdateNotice(state);
            }
        },
        .insights => state.toggleInsights(),
        .settings => state.openSettingsModal(),
        .side_panel_toggle => state.toggleSidePanel(),
        .close_tab => {
            if (hit.project_index < state.project_controller.projects.items.len) {
                _ = state.closeWorkspaceTab(hit.project_index, if (hit.tab_id != 0) hit.tab_id else hit.pane_id);
            }
        },
        .scroll_left, .scroll_right => {
            scroll_x = pagedScroll(scroll_x, max_scroll_x, page_w, hit.kind == .scroll_right);
            state.markDirty();
        },
    }
}

/// Tracks tab hover so the strip repaints only when the hovered tab changes.
pub fn handlePaletteMouseMotion(state: *runtime.AppState, x: f32, y: f32) void {
    const next = if (takesInput(state)) hitSlotAt(x, y) else null;
    if (next == hovered_hit) return;
    hovered_hit = next;
    state.markDirty();
}

pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    if (hitSlotAt(x, y) != null) return .pointer;
    return null;
}

fn hitSlotAt(x: f32, y: f32) ?usize {
    for (strip_hits[0..strip_hit_count], 0..) |hit, slot| {
        if (rectContains(hit.rect, x, y)) return slot;
    }
    return null;
}

fn hitAt(x: f32, y: f32) ?StripHit {
    const slot = hitSlotAt(x, y) orelse return null;
    return strip_hits[slot];
}

fn addHit(rect: palette.Rect, kind: HitKind, project_index: usize, pane_id: runtime.WorkspacePaneId) void {
    addTabHit(rect, kind, project_index, 0, pane_id, "");
}

fn addTabHit(
    rect: palette.Rect,
    kind: HitKind,
    project_index: usize,
    tab_id: runtime.workspace_tabs.WorkspaceTabId,
    pane_id: runtime.WorkspacePaneId,
    accessible_name: []const u8,
) void {
    if (strip_hit_count >= strip_hits.len) return;
    strip_hits[strip_hit_count] = .{
        .rect = rect,
        .kind = kind,
        .project_index = project_index,
        .pane_id = pane_id,
        .tab_id = tab_id,
        .accessible_name = accessible_name,
    };
    strip_hit_count += 1;
}

fn rectContains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn queueRect(state: *runtime.AppState, rect: palette.Rect, color: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, rect, color) catch |err| {
        runtime.log.warn("failed to queue workspace strip rect: {s}", .{@errorName(err)});
    };
}

fn queueRoundedRectClipped(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, color, radius, clip) catch |err| {
        runtime.log.warn("failed to queue workspace strip tab: {s}", .{@errorName(err)});
    };
}

fn queueBorderClipped(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32, width: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.rectBorderClipped(state.allocator, rect, color, radius, width, clip) catch |err| {
        runtime.log.warn("failed to queue workspace strip border: {s}", .{@errorName(err)});
    };
}

/// Centers a single line inside a tab: horizontally from the measured
/// width, vertically by offsetting the text line box within the tab height.
fn queueCenteredText(state: *runtime.AppState, tab: palette.Rect, value: []const u8, text_w: f32, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    const line_h = font_size * LINE_HEIGHT_FACTOR;
    const text_x = tab.x + @max((tab.w - text_w) * 0.5, 0.0);
    const text_y = tab.y + @max((tab.h - line_h) * 0.5, 0.0);
    queueText(state, .{ .x = text_x, .y = text_y, .w = @max(tab.x + tab.w - text_x, 0.0), .h = line_h }, value, color, font_size, clip);
}

fn queueText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    const stable_value = state.palette_frame_text_arena.allocator().dupe(u8, value) catch |err| {
        runtime.log.warn("failed to retain workspace strip text: {s}", .{@errorName(err)});
        return;
    };
    // Explicit .ui role so tabs use the same face as the sidebar/rail text
    // instead of the batch default.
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
        runtime.log.warn("failed to queue workspace strip text: {s}", .{@errorName(err)});
    };
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn fullTestState(allocator: std.mem.Allocator, storage: *storage_mod.Storage) !runtime.AppState {
    var state = try runtime.AppState.init(allocator, storage, app_config.AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    errdefer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    state.lifecycle.clearDirty();
    var project = try runtime.Project.init(allocator, "tabs", "Tabs", "/tmp/tabs", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    state.project_controller.selected_index = 0;
    return state;
}

test "sidebar toggle counts only reviewable chats in scope and keeps focused completions" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try fullTestState(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    state.sidebar_collapsed = true;

    state.window_input_focus = true;
    const thread = &state.project_controller.projects.items[0].threads.items[0];
    thread.committed = true;
    try std.testing.expect(state.isChatThreadFocused(0, 0));
    state.noteChatCompletion(0, 0, thread, false);
    try std.testing.expect(!thread.completion_pending);
    try std.testing.expectEqual(1, hiddenReviewCount(&state));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "other", "Other", "/tmp/other", 0));
    state.noteSidebarReview(1, 0, 20);
    state.sidebar_all_workspaces = true;
    try std.testing.expectEqual(2, hiddenReviewCount(&state));
    state.sidebar_all_workspaces = false;
    try std.testing.expectEqual(1, hiddenReviewCount(&state));
    state.markSidebarReviewed(0, 0, state.sidebarReviewAt(0, 0));
    try std.testing.expectEqual(0, hiddenReviewCount(&state));
}

test "workspace strip tabs follow tiles: a split tile is one tab and activation focuses its pane" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try fullTestState(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    state.sidebar_collapsed = true;

    const first_pane_id = state.project_controller.projects.items[0].workspace_layout.focused_pane_id orelse return error.TestExpectedEqual;
    // Header-menu split welds the new pane into the first tab.
    try std.testing.expect(state.splitCurrentProjectWorkspacePaneTiledWithChatPlacement(first_pane_id, .vertical, true));
    var layout = &state.project_controller.projects.items[0].workspace_layout;
    const tiled_pane_id = layout.focused_pane_id orelse return error.TestExpectedEqual;
    var tab_buffer: [16]runtime.WorkspaceTab = undefined;
    var tabs = runtime.workspace_tabs.collect(layout, &tab_buffer);
    try std.testing.expectEqual(@as(usize, 1), tabs.len);
    try std.testing.expectEqual(@as(usize, 2), tabs[0].pane_count);
    try std.testing.expectEqual(@as(?runtime.WorkspaceTabId, tabs[0].id), runtime.workspace_tabs.focusedTabId(layout));

    // The "+" tab opens a new chat (the default `workspace_new_tab_pane`) as its own tab, in the same workspace.
    try std.testing.expectEqual(app_config.WorkspaceSplitDefaultPane.chat, state.app_config.workspace_new_tab_pane);
    activateHit(&state, .{ .rect = .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 }, .kind = .add_tab, .project_index = 0, .pane_id = 0 });
    layout = &state.project_controller.projects.items[0].workspace_layout;
    tabs = runtime.workspace_tabs.collect(layout, &tab_buffer);
    try std.testing.expectEqual(@as(usize, 2), tabs.len);
    try std.testing.expectEqual(@as(usize, 1), tabs[1].pane_count);
    try std.testing.expectEqual(@as(?runtime.WorkspaceTabId, tabs[1].id), runtime.workspace_tabs.focusedTabId(layout));
    try std.testing.expectEqual(@as(usize, 1), state.project_controller.projects.items.len);
    try std.testing.expect(state.sidebar_collapsed);

    // Activating the first tab returns focus to its preferred pane.
    activateHit(&state, .{ .rect = .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 }, .kind = .tab, .project_index = 0, .pane_id = tabs[0].preferred_pane_id });
    layout = &state.project_controller.projects.items[0].workspace_layout;
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, tabs[0].preferred_pane_id), layout.focused_pane_id);
    try std.testing.expect(layout.panesShareScrollGroup(first_pane_id, tiled_pane_id));
    try std.testing.expectEqual(@as(?runtime.WorkspaceTabId, tabs[0].id), runtime.workspace_tabs.focusedTabId(layout));

    // Like Herdr, "+" appends at the end of the strip even when the focused
    // tab is not the last one, instead of opening beside the focused pane.
    const second_tab_id = tabs[1].id;
    activateHit(&state, .{ .rect = .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 }, .kind = .add_tab, .project_index = 0, .pane_id = 0 });
    layout = &state.project_controller.projects.items[0].workspace_layout;
    tabs = runtime.workspace_tabs.collect(layout, &tab_buffer);
    try std.testing.expectEqual(@as(usize, 3), tabs.len);
    try std.testing.expectEqual(second_tab_id, tabs[1].id);
    try std.testing.expectEqual(@as(?runtime.WorkspaceTabId, tabs[2].id), runtime.workspace_tabs.focusedTabId(layout));
    // Tab labels resolve through the pane title (both tiled panes are chats).
    var term_title_buf: sidebar.TerminalTitleBuffer = undefined;
    try std.testing.expect(tabLabel(&state, 0, tabs[0], &term_title_buf).len > 0);
}

test "context-workspace rule excludes Companions workspace from strip, Active, Open, Files, and Changes" {
    const composer_mentions = @import("../state/composer_mentions.zig");
    const file_viewer_controller = @import("../state/file_viewer_controller.zig");
    const workspace_changes_controller = @import("../state/workspace_changes_controller.zig");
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
        composer_mentions.setNeedsListOpen(false);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_real", "verde", "/tmp/verde", 0));
    state.companion_roster = .{ .loaded = true, .count = 1 };
    state.companion_roster.entries[0].id.set("cmp_j");
    state.companion_roster.entries[0].name.set("Juniper");
    state.companion_roster.entries[0].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    state.companion_controller.identity.name.set("Juniper");

    // In companion main view, context workspace resolves to ws_real (index 1), never verde-companions (index 0).
    state.project_controller.selected_index = 0;
    state.companion_view_return_id.set("ws_real");
    try std.testing.expect(state.companionMainViewActive());
    try std.testing.expectEqual(@as(?usize, 1), state.contextWorkspaceIndex());
    // Files and Changes resolve against ws_real, never verde-companions.
    try std.testing.expectEqual(file_viewer_controller.RootsStatus.loading, file_viewer_controller.fileViewerRootsState(&state).status);
    workspace_changes_controller.refreshWorkspaceChanges(&state, 0);
    if (state.workspace_changes.workspace_id) |ws_id| {
        try std.testing.expectEqualStrings("ws_real", ws_id);
    }
    // Needs-you overlay clears workspace pane selection so only Needs you highlights.
    state.project_controller.selected_index = 1;
    const real_pane = state.project_controller.projects.items[1].workspace_layout.focused_pane_id orelse return error.TestExpectedEqual;
    try std.testing.expect(state.sidebarPaneSelected(1, real_pane));
    composer_mentions.setNeedsListOpen(true);
    try std.testing.expect(!state.sidebarPaneSelected(1, real_pane));
    composer_mentions.setNeedsListOpen(false);

    // Hidden sidebar strip in companion view renders a pinned companion tab plus real workspace tabs and "+".
    state.project_controller.selected_index = 0;
    state.sidebar_hidden = true;
    render(&state, .{ .x = 0.0, .y = 0.0, .w = 960.0, .h = 32.0 });
    var saw_companion_tab = false;
    var saw_real_tab = false;
    var saw_real_add = false;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .companion_tab) saw_companion_tab = true;
        if (hit.kind == .tab) {
            try std.testing.expectEqual(@as(usize, 1), hit.project_index);
            saw_real_tab = true;
        }
        if (hit.kind == .add_tab) {
            try std.testing.expectEqual(@as(usize, 1), hit.project_index);
            saw_real_add = true;
        }
    }
    try std.testing.expect(saw_companion_tab);
    try std.testing.expect(saw_real_tab);
    try std.testing.expect(saw_real_add);
}

test "top navigation bar is default with sidebar closed, handles narrow overflow, and supports Shift+F6 keyboard focus" {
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
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    // Primary Herdr-style top navigation by default with sidebar closed.
    try std.testing.expectEqual(app_config.WorkspaceTabsMode.always, state.app_config.workspace_tabs);
    try std.testing.expect(state.isSidebarHidden());
    try std.testing.expect(isVisible(&state));
    // Companion lives in the top bar instead of floating a corner bubble over composers.
    try std.testing.expect(!companion_ui.floatingDockVisible(&state));

    // Populate Companion + a real workspace with 6 tabs to exercise narrow-window overflow.
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_real", "Workspace A", "/tmp/workspace-a", 0));
    state.companion_roster = .{ .loaded = true, .count = 1 };
    state.companion_roster.entries[0].id.set("cmp_j");
    state.companion_roster.entries[0].name.set("Juniper");
    state.companion_roster.entries[0].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    state.companion_controller.identity.name.set("Juniper");
    state.project_controller.selected_index = 1;
    state.project_controller.projects.items[1].threads.items[0].committed = true;
    for (0..5) |_| {
        state.createThreadForProject(1);
        const idx = state.project_controller.projects.items[1].threads.items.len - 1;
        state.project_controller.projects.items[1].threads.items[idx].committed = true;
    }
    state.selectThreadForProject(1, 0);
    render(&state, .{ .x = 0.0, .y = 0.0, .w = 760.0, .h = height() });
    try std.testing.expect(workspaceSwitcherAnchor().w >= theme.scaledUi(70.0));
    var saw_switcher = false;
    var saw_add_chat = false;
    var saw_add_term = false;
    var saw_search = false;
    var saw_companion = false;
    var saw_insights = false;
    var saw_settings = false;
    var saw_inspector = false;
    var saw_overflow = false;
    for (strip_hits[0..strip_hit_count]) |hit| {
        try std.testing.expect(hit.rect.x >= 0.0 and hit.rect.x + hit.rect.w <= 760.5);
        if (hit.rect.w > 0.0 and hit.rect.h > 0.0) {
            try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5));
        }
        switch (hit.kind) {
            .workspace_switcher => saw_switcher = true,
            .add_tab => saw_add_chat = true,
            .add_terminal => saw_add_term = true,
            .search => saw_search = true,
            .companion_tab => saw_companion = true,
            .insights => saw_insights = true,
            .settings => saw_settings = true,
            .side_panel_toggle => saw_inspector = true,
            .scroll_left, .scroll_right => saw_overflow = true,
            else => {},
        }
    }
    try std.testing.expect(saw_switcher and saw_add_chat and saw_add_term and saw_search and saw_companion and saw_insights and saw_settings and saw_inspector);
    try std.testing.expect(saw_overflow);

    // The gauge opens Machines & Usage while the sidebar is hidden, and closes it.
    for ([_]bool{ true, false }) |open| {
        for (strip_hits[0..strip_hit_count]) |hit| if (hit.kind == .insights) {
            _ = activateHit(&state, hit);
            break;
        };
        try std.testing.expectEqual(open, state.insights.open);
    }

    // Shift+F6 enters top-bar keyboard focus when sidebar is closed; Right/Tab walk controls; Enter activates.
    var enter_key = palette.event.KeyEvent{ .key = .f6, .down = true, .mod = .{ .shift = true } };
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &enter_key));
    try std.testing.expect(hasKeyboardFocus());
    var right_key = palette.event.KeyEvent{ .key = .right, .down = true };
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &right_key));
    var esc_key = palette.event.KeyEvent{ .key = .escape, .down = true };
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &esc_key));
    try std.testing.expect(!hasKeyboardFocus());
}

test "tabspace close control: accessible name, keyboard/pointer close, active/inactive/last tab focus, preserves work and sidebar pins" {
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
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_close", "Workspace A", "/tmp/ws-close", 0));
    state.project_controller.selected_index = 0;

    // Tab 0 ("Alpha Work"): committed, has message history, AND pinned in sidebar.
    {
        const t0 = &state.project_controller.projects.items[0].threads.items[0];
        try t0.setTitleText(allocator, "Alpha Work");
        t0.committed = true;
        try t0.messages.append(allocator, .{
            .role = .user,
            .author = try allocator.dupeSentinel(u8, "You", 0),
            .body = try allocator.dupeSentinel(u8, "Preserve this Alpha work", 0),
        });
    }
    const alpha_id = try allocator.dupe(u8, state.project_controller.projects.items[0].threads.items[0].local_thread_id);
    defer allocator.free(alpha_id);
    state.setSidebarThreadPinned("ws_close", alpha_id, true);

    // Tab 1 ("Beta Split"): multi-pane split tabspace with committed chat work.
    state.createThreadForProject(0);
    {
        const t1 = &state.project_controller.projects.items[0].threads.items[1];
        try t1.setTitleText(allocator, "Beta Split");
        t1.committed = true;
        try t1.messages.append(allocator, .{
            .role = .user,
            .author = try allocator.dupeSentinel(u8, "You", 0),
            .body = try allocator.dupeSentinel(u8, "Preserve this Beta work", 0),
        });
    }
    const beta_pane_id = state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?;
    try std.testing.expect(state.splitWorkspacePaneWithChatPlacement(0, beta_pane_id, .horizontal, true));
    const beta_split_pane_id = state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?;
    try std.testing.expect(state.project_controller.projects.items[0].workspace_layout.joinPaneToScrollGroup(beta_pane_id, beta_split_pane_id));
    // Re-focus primary pane of Beta Split so its title is "Beta Split".
    _ = state.focusWorkspacePane(0, beta_pane_id);

    // Tab 2 ("Gamma Task"): committed chat work.
    state.createThreadForProject(0);
    const gamma_thread_idx = state.project_controller.projects.items[0].threads.items.len - 1;
    {
        const tg = &state.project_controller.projects.items[0].threads.items[gamma_thread_idx];
        try tg.setTitleText(allocator, "Gamma Task");
        tg.committed = true;
        try tg.messages.append(allocator, .{
            .role = .user,
            .author = try allocator.dupeSentinel(u8, "You", 0),
            .body = try allocator.dupeSentinel(u8, "Preserve this Gamma work", 0),
        });
    }
    const gamma_pane_id = state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?;

    // 1. Discoverable X close control with accessible name and pointer cursor in BOTH sidebar-closed and sidebar-open states.
    for ([_]bool{ true, false }) |sidebar_hidden| {
        state.setSidebarHidden(sidebar_hidden);
        render(&state, .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() });
        var saw_alpha_close = false;
        var saw_beta_close = false;
        var saw_gamma_close = false;
        for (strip_hits[0..strip_hit_count]) |hit| {
            if (hit.kind != .close_tab) continue;
            try std.testing.expect(hit.rect.w > 0.0 and hit.rect.h > 0.0);
            try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5));
            if (std.mem.eql(u8, hit.accessible_name, "Close Alpha Work")) saw_alpha_close = true;
            if (std.mem.eql(u8, hit.accessible_name, "Close Beta Split")) saw_beta_close = true;
            if (std.mem.eql(u8, hit.accessible_name, "Close Gamma Task")) saw_gamma_close = true;
        }
        try std.testing.expect(saw_alpha_close and saw_beta_close and saw_gamma_close);
    }

    // 2. Close INACTIVE tab ("Alpha Work") via pointer click: active tab stays "Gamma Task", work & sidebar pin preserved!
    var alpha_close_rect: ?palette.Rect = null;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .close_tab and std.mem.eql(u8, hit.accessible_name, "Close Alpha Work")) {
            alpha_close_rect = hit.rect;
            break;
        }
    }
    try std.testing.expect(alpha_close_rect != null);
    try std.testing.expect(handlePaletteMouseButton(&state, alpha_close_rect.?.x + alpha_close_rect.?.w * 0.5, alpha_close_rect.?.y + alpha_close_rect.?.h * 0.5, true));
    try std.testing.expectEqual(gamma_pane_id, state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?);
    try std.testing.expect(state.isSidebarThreadPinned("ws_close", alpha_id));
    // Verify Alpha Work's underlying thread & message history remain intact and pinned in sidebar.
    var alpha_found = false;
    for (state.project_controller.projects.items[0].threads.items) |*th| {
        if (std.mem.eql(u8, th.local_thread_id, alpha_id)) {
            alpha_found = true;
            try std.testing.expectEqual(@as(usize, 1), th.messages.items.len);
        }
    }
    try std.testing.expect(alpha_found);
    var act_buf: [64]sidebar.ActivityRow = undefined;
    const pinned_after = sidebar.collectActivityRows(&state, true, &act_buf).pinned;
    try std.testing.expectEqual(@as(usize, 1), pinned_after.len);

    // 3. Close ACTIVE multi-pane split tabspace ("Beta Split") via keyboard (with sidebar OPEN, Alt+F6 -> Right/Tab -> Enter on .close_tab):
    _ = state.focusWorkspacePane(0, beta_pane_id);
    state.setSidebarHidden(false);
    render(&state, .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() });
    var alt_f6 = palette.event.KeyEvent{ .key = .f6, .down = true, .mod = .{ .alt = true } };
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &alt_f6));
    var reached_beta_close = false;
    var step: usize = 0;
    while (step < 16) : (step += 1) {
        if (keyboard_focus) |fk| {
            if (fk.kind == .close_tab and fk.pane_id == beta_pane_id) {
                reached_beta_close = true;
                break;
            }
        }
        var tab_key = palette.event.KeyEvent{ .key = .tab, .down = true };
        try std.testing.expect(handleKeyboardFocusKeyDown(&state, &tab_key));
    }
    try std.testing.expect(reached_beta_close);
    var enter_key2 = palette.event.KeyEvent{ .key = .@"return", .down = true };
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &enter_key2));
    // Whole split tabspace (both panes) closed; adjacent "Gamma Task" is now focused!
    try std.testing.expectEqual(@as(usize, 1), state.project_controller.projects.items[0].workspace_layout.panes.items.len);
    try std.testing.expectEqual(gamma_pane_id, state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?);
    try std.testing.expect(keyboard_focus != null and keyboard_focus.?.kind == .tab and keyboard_focus.?.pane_id == gamma_pane_id);

    // 4. Close the LAST tabspace ("Gamma Task") via keyboard Delete: 0 open tabs, focus cleared cleanly on pane, keyboard focus lands on "+" (add_tab), history still preserved!
    render(&state, .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() });
    var del_key = palette.event.KeyEvent{ .key = .delete, .down = true };
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &del_key));
    try std.testing.expectEqual(@as(usize, 0), state.project_controller.projects.items[0].workspace_layout.panes.items.len);
    try std.testing.expectEqual(@as(?runtime.WorkspacePaneId, null), state.project_controller.projects.items[0].workspace_layout.focused_pane_id);
    try std.testing.expect(!state.composer_controller.focused);
    try std.testing.expect(!state.terminal_controller.focused);
    try std.testing.expect(keyboard_focus != null and keyboard_focus.?.kind == .add_tab);
    // Underlying committed work & sidebar pin remain preserved after closing every open tabspace.
    try std.testing.expect(state.project_controller.projects.items[0].threads.items.len >= 3);
    try std.testing.expect(state.isSidebarThreadPinned("ws_close", alpha_id));
}

test "workspace selection scopes top tabspaces: A->B->A restores tab order and selection, closing in B never affects A" {
    const allocator = std.testing.allocator;
    const command_palette_ui = @import("command_palette.zig");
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
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_a", "Workspace A", "/tmp/ws-a", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_b", "Workspace B", "/tmp/ws-b", 0));
    state.project_controller.selected_index = 0;

    // Populate Workspace A with 3 tabs in exact order [A1, A2, A3] and select A2; pin A1.
    {
        const a0 = &state.project_controller.projects.items[0].threads.items[0];
        try a0.setTitleText(allocator, "A1 Plan");
        a0.committed = true;
    }
    const a1_pane = state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?;
    const a1_thread_id = try allocator.dupe(u8, state.project_controller.projects.items[0].threads.items[0].local_thread_id);
    defer allocator.free(a1_thread_id);
    state.setSidebarThreadPinned("ws_a", a1_thread_id, true);

    state.createThreadForProject(0);
    {
        const a1 = &state.project_controller.projects.items[0].threads.items[1];
        try a1.setTitleText(allocator, "A2 Build");
        a1.committed = true;
    }
    const a2_pane = state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?;

    state.createThreadForProject(0);
    {
        const a2 = &state.project_controller.projects.items[0].threads.items[2];
        try a2.setTitleText(allocator, "A3 Verify");
        a2.committed = true;
    }
    const a3_pane = state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?;
    _ = state.focusWorkspacePane(0, a2_pane);

    // Populate Workspace B with 2 tabs in exact order [B1, B2] and select B1.
    _ = state.selectProjectAtIndex(1);
    {
        const b0 = &state.project_controller.projects.items[1].threads.items[0];
        try b0.setTitleText(allocator, "B1 Audit");
        b0.committed = true;
    }
    const b1_pane = state.project_controller.projects.items[1].workspace_layout.focused_pane_id.?;
    state.createThreadForProject(1);
    {
        const b1 = &state.project_controller.projects.items[1].threads.items[1];
        try b1.setTitleText(allocator, "B2 Ship");
        b1.committed = true;
    }
    const b2_pane = state.project_controller.projects.items[1].workspace_layout.focused_pane_id.?;
    _ = state.focusWorkspacePane(1, b1_pane);

    // Return to Workspace A before testing A->B->A across both sidebar-closed and sidebar-open states.
    _ = state.selectProjectAtIndex(0);

    const expectTabOrder = struct {
        fn check(expected_project: usize, expected_panes: []const runtime.WorkspacePaneId) !void {
            var count: usize = 0;
            for (strip_hits[0..strip_hit_count]) |hit| {
                if (hit.kind != .tab) continue;
                try std.testing.expectEqual(expected_project, hit.project_index);
                try std.testing.expect(count < expected_panes.len);
                try std.testing.expectEqual(expected_panes[count], hit.pane_id);
                count += 1;
            }
            try std.testing.expectEqual(expected_panes.len, count);
        }
    }.check;

    for ([_]bool{ true, false }) |sidebar_hidden| {
        state.setSidebarHidden(sidebar_hidden);
        state.sidebar_all_workspaces = !sidebar_hidden;

        // Ensure Workspace B has both tabs [B1, B2] with B1 focused at start of each pass.
        if (state.project_controller.projects.items[1].workspace_layout.panes.items.len == 0) {
            state.selectThreadForProject(1, 0);
            state.createThreadForProject(1);
            _ = state.focusWorkspacePane(1, state.project_controller.projects.items[1].workspace_layout.panes.items[0].id);
            _ = state.selectProjectAtIndex(0);
        }
        const expected_b_count = state.project_controller.projects.items[1].workspace_layout.panes.items.len;
        const expected_b_focus = state.project_controller.projects.items[1].workspace_layout.focused_pane_id.?;

        // 1. On Workspace A: top strip shows ONLY A's exact tab order [A1, A2, A3] with A2 selected.
        render(&state, .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() });
        try expectTabOrder(0, &.{ a1_pane, a2_pane, a3_pane });
        try std.testing.expectEqual(a2_pane, state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?);

        // 2. Switch A -> B via actual workspace switcher filter & selection.
        state.openWorkspaceSwitcher();
        command_palette_ui.render(&state, 1280.0, 800.0);
        try std.testing.expect(state.selectProjectScoped(1));
        state.closeCommandPalette();
        if (!sidebar_hidden) state.sidebar_all_workspaces = true;

        render(&state, .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() });
        if (expected_b_count == 2 and expected_b_focus == b1_pane) {
            try expectTabOrder(1, &.{ b1_pane, b2_pane });
        }
        try std.testing.expectEqual(expected_b_focus, state.project_controller.projects.items[1].workspace_layout.focused_pane_id.?);

        // 3. Close a tab in B via actual top-strip X close click; verify A is completely unaffected!
        var b_close_rect: ?palette.Rect = null;
        for (strip_hits[0..strip_hit_count]) |hit| {
            if (hit.kind == .close_tab and hit.project_index == 1) {
                b_close_rect = hit.rect;
                break;
            }
        }
        try std.testing.expect(b_close_rect != null);
        try std.testing.expect(handlePaletteMouseButton(&state, b_close_rect.?.x + b_close_rect.?.w * 0.5, b_close_rect.?.y + b_close_rect.?.h * 0.5, true));
        try std.testing.expectEqual(expected_b_count - 1, state.project_controller.projects.items[1].workspace_layout.panes.items.len);

        // 4. Switch B -> A: Workspace A restores exact tab order [A1, A2, A3], selected tab A2, and sidebar pin A1!
        try std.testing.expect(state.selectProjectScoped(0));
        if (!sidebar_hidden) state.sidebar_all_workspaces = true;
        render(&state, .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() });
        try expectTabOrder(0, &.{ a1_pane, a2_pane, a3_pane });
        try std.testing.expectEqual(a2_pane, state.project_controller.projects.items[0].workspace_layout.focused_pane_id.?);
        try std.testing.expect(state.isSidebarThreadPinned("ws_a", a1_thread_id));
    }
}

// The rail shares this module's test registration (desktop_test_root.zig
// imports the strip, not the sidebar), so its inline tests run too.
test {
    _ = sidebar;
}

test "top-bar companion button follows the sidebar's selected companion and tabs clear an open sidebar column" {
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
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }

    // No roster yet: the local identity, then a generic name.
    state.companion_controller.identity.name.set("");
    try std.testing.expectEqualStrings("Companion", selectedCompanion(&state).name);
    state.companion_controller.identity.name.set("Juniper");
    try std.testing.expectEqualStrings("Juniper", selectedCompanion(&state).name);

    // With a roster, the sidebar's selected entry wins (name and look).
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_real", "Workspace A", "/tmp/workspace-a", 0));
    state.companion_roster = .{ .loaded = true, .count = 2, .active_index = 1 };
    state.companion_roster.entries[0].id.set("cmp_j");
    state.companion_roster.entries[0].name.set("Juniper");
    state.companion_roster.entries[0].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    state.companion_roster.entries[1].id.set("cmp_m");
    state.companion_roster.entries[1].name.set("Moss");
    state.companion_roster.entries[1].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    const selected = selectedCompanion(&state);
    try std.testing.expectEqualStrings("Moss", selected.name);
    try std.testing.expect(std.meta.eql(companion_ui.sidebarCompanion(&state, 1).appearance, selected.appearance));

    // When Companion Main View displays Juniper's thread, the top-bar button
    // follows the displayed companion even if active_index had not reconciled yet.
    const juniper_tid = state.project_controller.projects.items[0].threads.items[0].local_thread_id;
    state.companion_roster.entries[0].thread_id.set(juniper_tid);
    state.project_controller.selected_index = 0;
    try std.testing.expectEqualStrings("Juniper", selectedCompanion(&state).name);
    state.companion_roster.entries[0].thread_id.set("");

    state.project_controller.selected_index = 1;
    state.project_controller.projects.items[1].threads.items[0].committed = true;
    state.createThreadForProject(1);
    state.selectThreadForProject(1, 0);
    const strip: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() };

    render(&state, strip);
    var closed_toggle: palette.Rect = .{};
    var closed_first_tab_x: f32 = std.math.floatMax(f32);
    for (strip_hits[0..strip_hit_count]) |hit| switch (hit.kind) {
        .sidebar_toggle => closed_toggle = hit.rect,
        .tab => closed_first_tab_x = @min(closed_first_tab_x, hit.rect.x),
        else => {},
    };

    // Open sidebar column 300px wide: leading controls stay put, tabs start
    // on the pane column.
    const sidebar_right: f32 = 300.0;
    renderBesideSidebar(&state, strip, sidebar_right);
    var saw_tab = false;
    for (strip_hits[0..strip_hit_count]) |hit| switch (hit.kind) {
        .sidebar_toggle => try std.testing.expect(std.meta.eql(closed_toggle, hit.rect)),
        .tab, .close_tab, .add_tab, .add_terminal => {
            saw_tab = saw_tab or hit.kind == .tab;
            try std.testing.expect(hit.rect.x >= sidebar_right);
        },
        else => {},
    };
    try std.testing.expect(saw_tab);
    try std.testing.expect(closed_first_tab_x < sidebar_right);

    // A sidebar too narrow for the leading controls keeps the closed layout.
    renderBesideSidebar(&state, strip, 120.0);
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .tab) try std.testing.expect(hit.rect.x >= closed_first_tab_x - 0.5);
    }
}

test "top-bar workspace switcher pill shows All workspaces when open sidebar is in all-workspaces scope" {
    const allocator = std.testing.allocator;
    const workspace_identity = @import("workspace_identity.zig");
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
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }

    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_alpha", "Alpha", "/tmp/alpha", 0));
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "ws_beta", "Beta", "/tmp/beta", 0));
    state.project_controller.selected_index = 0;

    const switcherHasText = struct {
        fn check(s: *const runtime.AppState, needle: []const u8) bool {
            const anchor = workspaceSwitcherAnchor();
            for (s.palette_overlay_batch.commands.items) |command| {
                if (command.kind != .text) continue;
                const cx = command.rect.x + command.rect.w * 0.5;
                const cy = command.rect.y + command.rect.h * 0.5;
                if (!rectContains(anchor, cx, cy)) continue;
                if (std.mem.eql(u8, command.text, needle)) return true;
            }
            return false;
        }
    }.check;

    const strip: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() };

    // Sidebar open + All workspaces scope: pill shows "All workspaces" and its grid glyph.
    state.setSidebarHidden(false);
    state.showAllWorkspacesInSidebar();
    state.palette_overlay_batch.clear();
    render(&state, strip);
    try std.testing.expect(switcherHasText(&state, "All workspaces"));
    try std.testing.expect(switcherHasText(&state, workspace_identity.ALL_WORKSPACES_GLYPH));
    try std.testing.expect(!switcherHasText(&state, "Alpha"));

    // Selecting a specific workspace scopes the pill to that workspace.
    try std.testing.expect(state.selectProjectScoped(1));
    state.palette_overlay_batch.clear();
    render(&state, strip);
    try std.testing.expect(switcherHasText(&state, "Beta"));
    try std.testing.expect(!switcherHasText(&state, "All workspaces"));
    try std.testing.expect(!switcherHasText(&state, workspace_identity.ALL_WORKSPACES_GLYPH));

    // Switching back to All workspaces restores the label and glyph while keeping Beta's tabs.
    state.showAllWorkspacesInSidebar();
    state.palette_overlay_batch.clear();
    render(&state, strip);
    try std.testing.expect(switcherHasText(&state, "All workspaces"));
    try std.testing.expect(switcherHasText(&state, workspace_identity.ALL_WORKSPACES_GLYPH));
    try std.testing.expect(!switcherHasText(&state, "Beta"));
    var saw_beta_tab = false;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .tab and hit.project_index == 1) saw_beta_tab = true;
    }
    try std.testing.expect(saw_beta_tab);

    // Closing the sidebar switches the pill back to naming the active workspace whose tabs are shown.
    state.setSidebarHidden(true);
    state.palette_overlay_batch.clear();
    render(&state, strip);
    try std.testing.expect(switcherHasText(&state, "Beta"));
    try std.testing.expect(!switcherHasText(&state, "All workspaces"));
}

test "quiet update pill dismisses until next version and hides cancel during exchange" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try fullTestState(allocator, &storage);
    defer {
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    state.settings_controller.persist_to_disk = false;
    state.settings_controller.update_eligibility = .self_updatable;
    state.settings_controller.update.status = .update_available;
    state.settings_controller.update.release = .{
        .tag = try std.heap.page_allocator.dupe(u8, "v9.9.0"),
        .version = try std.heap.page_allocator.dupe(u8, "9.9.0"),
        .name = try std.heap.page_allocator.dupe(u8, "v9.9.0"),
        .notes = try std.heap.page_allocator.dupe(u8, "Test"),
        .page_url = try std.heap.page_allocator.dupe(u8, "https://example.com"),
        .asset_name = try std.heap.page_allocator.dupe(u8, "verde-v9.9.0-linux-x86_64.tar.gz"),
        .asset_url = try std.heap.page_allocator.dupe(u8, "https://example.com/a.tar.gz"),
        .checksums_url = try std.heap.page_allocator.dupe(u8, "https://example.com/SHA256SUMS.txt"),
    };

    const strip: palette.Rect = .{ .x = 0.0, .y = 0.0, .w = 1280.0, .h = height() };
    render(&state, strip);

    var saw_pill = false;
    var saw_dismiss = false;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .update_pill) {
            saw_pill = true;
            try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5));
        }
        if (hit.kind == .update_dismiss) saw_dismiss = true;
    }
    try std.testing.expect(saw_pill and saw_dismiss);
    try std.testing.expect(!hasKeyboardFocus());

    // Dismissing keeps it hidden for 9.9.0.
    settings_controller.dismissUpdateNotice(&state);
    render(&state, strip);
    for (strip_hits[0..strip_hit_count]) |hit| {
        try std.testing.expect(hit.kind != .update_pill and hit.kind != .update_dismiss);
    }

    // A newer version (9.10.0) re-shows the quiet pill.
    std.heap.page_allocator.free(state.settings_controller.update.release.?.version);
    state.settings_controller.update.release.?.version = try std.heap.page_allocator.dupe(u8, "9.10.0");
    render(&state, strip);
    saw_pill = false;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .update_pill) saw_pill = true;
    }
    try std.testing.expect(saw_pill);

    // During `.exchanging`, Cancel/dismiss disappears.
    state.settings_controller.update.self_update.phase = .exchanging;
    render(&state, strip);
    saw_pill = false;
    saw_dismiss = false;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .update_pill) saw_pill = true;
        if (hit.kind == .update_dismiss) saw_dismiss = true;
    }
    try std.testing.expect(saw_pill and !saw_dismiss);

    // When active work defers auto-restart, the pill stays "Restart to update" without dismiss.
    var label_buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("Restart to update", updatePillLabel(&label_buf, .{ .kind = .ready, .version = "9.10.0" }));
    state.settings_controller.update.self_update.phase = .ready_to_restart;
    try std.testing.expect(!settings_controller.hasActiveWorkBlockingAutoRestart(&state));
    if (state.project_controller.projects.items.len > 0 and state.project_controller.projects.items[0].threads.items.len > 0) {
        state.project_controller.projects.items[0].threads.items[0].send_state.status = .pending;
        try std.testing.expect(settings_controller.hasActiveWorkBlockingAutoRestart(&state));
        settings_controller.pollUpdateCheck(&state);
        try std.testing.expect(state.settings_controller.update_waiting_for_user_restart);
        try std.testing.expect(!state.settings_controller.update_exit_requested);
        state.project_controller.projects.items[0].threads.items[0].send_state.status = .idle;
    } else {
        state.settings_controller.update_waiting_for_user_restart = true;
    }
    render(&state, strip);
    saw_pill = false;
    saw_dismiss = false;
    for (strip_hits[0..strip_hit_count]) |hit| {
        if (hit.kind == .update_pill) saw_pill = true;
        if (hit.kind == .update_dismiss) saw_dismiss = true;
    }
    try std.testing.expect(saw_pill and !saw_dismiss);
    try std.testing.expectEqualStrings("Restart to update", updatePillLabel(&label_buf, settings_controller.updateShellNotice(&state)));
    // Clicking "Restart to update" explicitly requests exit + relaunch.
    settings_controller.restartForInstalledUpdate(&state);
    try std.testing.expect(!state.settings_controller.update_waiting_for_user_restart);
    try std.testing.expect(state.settings_controller.update_relaunch_pending);
    try std.testing.expect(state.settings_controller.update_exit_requested);
    state.settings_controller.update_relaunch_pending = false;
    state.settings_controller.update_exit_requested = false;
    state.settings_controller.update.self_update.phase = .idle;

    // Saved startup failure surfaces its exact message.
    state.settings_controller.update.self_update.setSavedStartupFailure("The update could not be installed. Your previous version was restored.");
    const failed_notice = settings_controller.updateShellNotice(&state);
    try std.testing.expectEqual(settings_controller.UpdateShellNoticeKind.failed, failed_notice.kind);
    try std.testing.expectEqualStrings("The update could not be installed. Your previous version was restored.", failed_notice.failure_text);
    state.settings_controller.update.self_update.resetIdle();

    // If the new Verde executable cannot be started, spawnRelaunchIfRequested returns false
    // so main.zig keeps the old Verde window open instead of exiting into nothing.
    if (@import("builtin").os.tag == .linux) {
        state.settings_controller.update_relaunch_pending = true;
        const missing_bin = "/nonexistent-verde-relaunch-path/verde";
        @memcpy(state.settings_controller.update.self_update.relaunch_path_buf[0..missing_bin.len], missing_bin);
        state.settings_controller.update.self_update.relaunch_path_len = missing_bin.len;
        try std.testing.expect(!settings_controller.spawnRelaunchIfRequested(&state));
        try std.testing.expectEqual(@import("../app/update_installer.zig").Phase.failed, state.settings_controller.update.self_update.snapshot().phase);
        state.settings_controller.update.self_update.resetIdle();
    }
}

test "R4: update restart waits for active provider setup engine" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try fullTestState(allocator, &storage);
    defer {
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    state.settings_controller.persist_to_disk = false;
    state.settings_controller.update.self_update.phase = .ready_to_restart;

    // Non-terminal provider setup engine must block auto-restart.
    state.settings_controller.provider_setup.engine_active = true;
    state.settings_controller.provider_setup.engine_snapshot.phase = .installing;
    try std.testing.expect(settings_controller.hasActiveWorkBlockingAutoRestart(&state));
    settings_controller.pollUpdateCheck(&state);
    try std.testing.expect(state.settings_controller.update_waiting_for_user_restart);
    try std.testing.expect(!state.settings_controller.update_exit_requested);

    // Once the engine reaches a terminal phase, it no longer blocks.
    state.settings_controller.provider_setup.engine_snapshot.phase = .ready;
    try std.testing.expect(!settings_controller.hasActiveWorkBlockingAutoRestart(&state));
    state.settings_controller.provider_setup.engine_active = false;
    state.settings_controller.update.self_update.phase = .idle;
    state.settings_controller.update_waiting_for_user_restart = false;
}

test "the Needs-you button is always reachable, with companions off and without the top bar" {
    const allocator = std.testing.allocator;
    theme.applyTheme(1.0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = false }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        needs_you_view.close(&state);
        clearKeyboardFocus(&state);
        state.lifecycle.clearDirty();
        state.deinit();
    }
    const Find = struct {
        fn button() ?StripHit {
            var found: ?StripHit = null;
            for (strip_hits[0..strip_hit_count]) |hit| if (hit.kind == .needs_you) {
                if (found != null) return null;
                found = hit;
            };
            return found;
        }
    };
    for ([_]f32{ 420, 760, 1600 }) |width| {
        state.palette_overlay_batch.clear();
        render(&state, .{ .x = 0, .y = 0, .w = width, .h = height() });
        const hit = Find.button() orelse return error.TestExpectedEqual;
        try std.testing.expect(hit.rect.x >= 0 and hit.rect.x + hit.rect.w <= width);
        try std.testing.expectEqualStrings("Needs you", hit.accessible_name);
        try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(hit.rect.x + 4, hit.rect.y + 4));
    }
    // A question counts with companions off, and doesn't move the button.
    const before = Find.button().?.rect;
    const card: @import("../state/questions.zig").Card = .{ .id = "q", .thread_id = "t", .workspace_id = "w", .turn_id = "u", .title = "Q", .status = .open, .questions = &.{} };
    try state.questions.installTestCards("t", &.{card});
    render(&state, .{ .x = 0, .y = 0, .w = 1600, .h = height() });
    try std.testing.expectEqualStrings("Needs you · 1 waiting", Find.button().?.accessible_name);
    try std.testing.expectEqual(before, Find.button().?.rect);
    // A click opens the list and a second one closes it.
    try std.testing.expect(handlePaletteMouseButton(&state, before.x + 4, before.y + 4, true));
    try std.testing.expect(needs_you_view.isOpen());
    try std.testing.expect(handlePaletteMouseButton(&state, before.x + 4, before.y + 4, true));
    try std.testing.expect(!needs_you_view.isOpen());

    // Without the top bar the button floats under the pane's header row.
    state.app_config.workspace_tabs = .disabled;
    state.sidebar_hidden = true;
    const area: palette.Rect = .{ .x = 0, .y = 0, .w = 500, .h = 400 };
    for (0..2) |_| {
        _ = splitWorkspaceRect(&state, area);
        const rect = renderNeedsYouOverlay(&state, area, 40).?;
        try std.testing.expect(rect.y >= 40 and rect.x + rect.w <= 500);
        try std.testing.expectEqual(@as(usize, 1), strip_hit_count);
    }
    // Clicks beside it still reach the panes.
    try std.testing.expect(!handlePaletteMouseButton(&state, 100, 200, true));
    // Shift+F6 reaches it; the ring survives the next frame; Enter opens the list.
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &.{ .key = .f6, .down = true, .mod = .{ .shift = true } }));
    _ = splitWorkspaceRect(&state, area);
    _ = renderNeedsYouOverlay(&state, area, 40);
    try std.testing.expect(hasKeyboardFocus());
    try std.testing.expect(handleKeyboardFocusKeyDown(&state, &.{ .key = .@"return", .down = true }));
    try std.testing.expect(needs_you_view.isOpen());
    _ = splitWorkspaceRect(&state, area);
    try std.testing.expect(renderNeedsYouOverlay(&state, area, 40) == null);
    // An open sidebar carries the row instead.
    needs_you_view.close(&state);
    try std.testing.expect(needsYouFloats(&state));
    state.setSidebarHidden(false);
    try std.testing.expect(!needsYouFloats(&state));
}
