//! Right side panel of the workspace: one per tab, with a Browser view (the
//! tab's docked browser), an Agents view (linked chats of the tab's chat), a
//! Changes view (uncommitted git changes) and a Files view (workspace file
//! explorer). Files opened from Changes or Files dock here as file tabs
//! after the view tabs, each with an x; the header's pop-out moves the shown
//! one into a workspace tab. State lives in `WorkspaceLayout.side_panels`;
//! actions in `state/side_panel_controller.zig`.
//!
//! This file owns the chrome (divider, resize grip, view and file tabs,
//! actions) and routes body input to the selected view. Changes and Files
//! implement the hook contract documented in `side_panel_changes.zig`; a
//! docked file routes to `file_viewer.zig`. Clicking their body gives the
//! panel keyboard focus until another surface takes it.

const std = @import("std");
const text_edit_mod = @import("text_edit.zig");
const host = @import("host.zig");
const palette = @import("palette");
const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const tooltip = @import("tooltip.zig");
const browser_panel = @import("browser.zig");
const chat_panel = @import("chat_panel.zig");
const companion = @import("companion.zig");
const companion_controller = @import("../state/companion_controller.zig");
const workspace_changes_ctrl = @import("../state/workspace_changes_controller.zig");
const workspace_panes = @import("workspace_panes.zig");
const changes_view = @import("side_panel_changes.zig");
const files_view = @import("side_panel_files.zig");
const file_viewer = @import("file_viewer.zig");
const file_icons = @import("file_icons.zig");
const keybinds = @import("../app/keybinds.zig");
const workspace_layout = @import("../state/workspace_layout.zig");

const SidePanelView = workspace_layout.SidePanelView;
const WorkspacePaneId = workspace_layout.WorkspacePaneId;

const HEADER_H_UI: f32 = theme.ui.HEADER_H;
const HEADER_PAD_X_UI: f32 = 10.0;
const VIEW_TAB_W_UI: f32 = theme.ui.CONTROL_MD;
const VIEW_TAB_GAP_UI: f32 = theme.ui.SPACE_XS;
const VIEW_TAB_H_UI: f32 = theme.ui.CONTROL_MD;
const VIEW_TAB_RADIUS_UI: f32 = theme.ui.RADIUS_SM;
const LABEL_FONT_UI: f32 = theme.ui.FONT_BODY;
const ICON_BUTTON_UI: f32 = theme.ui.CONTROL_MD;
const ICON_FONT_UI: f32 = 15.0;
/// Pointer slop either side of the panel's left edge for resizing.
const RESIZE_GRIP_UI: f32 = 4.0;
/// Below these widths the panel stays hidden (its open state is kept).
const MIN_PANEL_W_UI: f32 = 280.0;
const MIN_CONTENT_W_UI: f32 = 360.0;
/// Below 1000px workspace width, present the open inspector as an elevated
/// right-aligned overlay drawer with a dismissible scrim so the chat reading
/// column keeps full comfortable width instead of squeezing.
const SLIDE_OVER_THRESHOLD_W_UI: f32 = 1000.0;
const SLIDE_OVER_MAX_W_UI: f32 = 400.0;
const EMPTY_BUTTON_W_UI: f32 = 150.0;
const EMPTY_BUTTON_H_UI: f32 = theme.ui.CONTROL_LG;
/// Docked file tabs: natural width is capped, and they shrink to the
/// minimum before older ones scroll out of the header.
const FILE_TAB_MAX_W_UI: f32 = 180.0;
const FILE_TAB_MIN_W_UI: f32 = 84.0;
const FILE_TAB_PAD_X_UI: f32 = 8.0;
const FILE_TAB_ICON_UI: f32 = 13.0;
const FILE_TAB_CLOSE_UI: f32 = 18.0;
const FILE_TAB_CLOSE_FONT_UI: f32 = 12.0;

const NF_COD_CLOSE = "\u{EA76}";
const NF_COD_LINK_EXTERNAL = "\u{EB14}";
const NF_COD_GLOBE = "\u{EB01}";
const NF_COD_HUBOT = "\u{EB08}";
const NF_COD_SOURCE_CONTROL = "\u{EA68}";
const NF_COD_FOLDER = "\u{EA83}";

/// View tabs in header order (labelled to match companion mode).
const VIEW_TABS = [_]struct { view: SidePanelView, label: []const u8, hint: []const u8, glyph: []const u8 }{
    .{ .view = .changes, .label = "Changes", .hint = "Changes · Ctrl+F6 for panel controls", .glyph = NF_COD_SOURCE_CONTROL },
    .{ .view = .files, .label = "Files", .hint = "Files · Ctrl+F6 for panel controls", .glyph = NF_COD_FOLDER },
    .{ .view = .browser, .label = "Browser", .hint = "Browser · Ctrl+F6 for panel controls", .glyph = NF_COD_GLOBE },
    .{ .view = .agents, .label = "Agents", .hint = "Agents · Ctrl+F6 for panel controls", .glyph = NF_COD_HUBOT },
};

const TabBadgeTone = enum { warning, neutral };

pub const HitKind = enum { view_tab, companion_tab, companion_more, companion_menu_item, file_tab, file_close, pop_out, close, open_browser };

const CompanionPrimaryTab = struct {
    tab: companion_controller.FullTab,
    label: []const u8,
};

/// Labeled primary tabs in companion mode (replacing the 12-icon wrapping grid).
const COMPANION_PRIMARY_TABS = [_]CompanionPrimaryTab{
    .{ .tab = .needs_you, .label = "Needs you" },
    .{ .tab = .crew, .label = "Crew" },
    .{ .tab = .routines, .label = "Routines" },
    .{ .tab = .memory, .label = "Memory" },
    .{ .tab = .skills, .label = "Skills" },
};

const CompanionMenuItem = union(enum) {
    companion: struct { tab: companion_controller.FullTab, label: []const u8 },
    workspace: struct { view: SidePanelView, label: []const u8 },
};

/// Secondary companion tabs + workspace-scoped tools under "More ▾".
const COMPANION_MORE_ITEMS = [_]CompanionMenuItem{
    .{ .companion = .{ .tab = .activity, .label = "Activity" } },
    .{ .companion = .{ .tab = .files, .label = "Files" } },
    .{ .companion = .{ .tab = .rules, .label = "Rules" } },
    .{ .companion = .{ .tab = .decisions, .label = "Decisions" } },
    .{ .workspace = .{ .view = .changes, .label = "Changes" } },
    .{ .workspace = .{ .view = .files, .label = "Files" } },
    .{ .workspace = .{ .view = .browser, .label = "Browser" } },
};

fn isTab(kind: HitKind) bool {
    return kind == .view_tab or kind == .companion_tab or kind == .companion_more;
}

const Hit = struct { rect: palette.Rect, kind: HitKind, view: SidePanelView = .browser, companion_tab: companion_controller.FullTab = .needs_you, action_index: usize = 0, pane_id: WorkspacePaneId = 0 };

const HeaderKey = struct {
    kind: HitKind,
    view: SidePanelView,
    pane_id: WorkspacePaneId,
    companion_tab: companion_controller.FullTab,
    action_index: usize,

    fn fromHit(hit: Hit) HeaderKey {
        return .{ .kind = hit.kind, .view = hit.view, .pane_id = hit.pane_id, .companion_tab = hit.companion_tab, .action_index = hit.action_index };
    }
};
const HeaderFocus = struct { key: HeaderKey, project: usize, tab: WorkspacePaneId };
var header_focus: ?HeaderFocus = null;

var hits: [64]Hit = undefined;
var hit_count: usize = 0;
var panel_rect: ?palette.Rect = null;
var grip_rect: palette.Rect = .{};
var header_rect: palette.Rect = .{};
var workspace_rect: palette.Rect = .{};
var body_rect: palette.Rect = .{};
var body_view: ?SidePanelView = null;
/// Docked file drawn in the body when `body_view` is `.file`.
var body_file_pane: WorkspacePaneId = 0;
var resizing: bool = false;
/// The panel body owns the keyboard. Only honoured while no composer,
/// terminal or browser has focus, so any surface taking focus wins.
var body_focused: bool = false;
/// A press began in a Changes/Files body; its motion and release follow it.
var body_drag: bool = false;
/// Companion mode "More ▾" overflow dropdown open state and keyboard selection.
var companion_more_open: bool = false;
var companion_more_selected: usize = 0;
var companion_more_menu_rect: palette.Rect = .{};
var companion_primary_shown: usize = COMPANION_PRIMARY_TABS.len;
/// True when the panel is presented as a dismissible slide-over drawer (<560px).
var slide_over_active: bool = false;

pub const Split = struct {
    content: palette.Rect,
    panel: ?palette.Rect,
    slide_over: bool = false,
};

/// Carves the focused tab's panel off the right of the workspace rect.
/// Below `SLIDE_OVER_THRESHOLD_W_UI` (1000px), presents the open panel as a
/// right-aligned slide-over drawer with a backdrop scrim over full-width
/// content so the chat column stays readable at narrow widths.
pub fn split(state: *runtime.AppState, rect: palette.Rect) Split {
    const none: Split = .{ .content = rect, .panel = null };
    const panel = state.currentSidePanel() orelse return none;
    if (!panel.open) return none;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    const min_panel = theme.scaledUi(MIN_PANEL_W_UI);
    const min_content = theme.scaledUi(MIN_CONTENT_W_UI);
    if (rect.w < theme.scaledUi(SLIDE_OVER_THRESHOLD_W_UI)) {
        const max_drawer = @min(theme.scaledUi(SLIDE_OVER_MAX_W_UI), @max(rect.w - theme.scaledUi(48.0), rect.w * 0.85));
        const min_drawer = @min(min_panel, max_drawer);
        const preferred = @max(rect.w * layout.side_panel_ratio, @min(theme.scaledUi(340.0), max_drawer));
        const drawer_w = @round(theme.clampf(preferred, min_drawer, max_drawer));
        if (drawer_w <= 0.0) return none;
        return .{
            .content = rect,
            .panel = .{ .x = @round(rect.x + rect.w - drawer_w), .y = rect.y, .w = drawer_w, .h = rect.h },
            .slide_over = true,
        };
    }
    const desired = rect.w * layout.side_panel_ratio;
    const width = if (rect.w < min_panel + min_content)
        rect.w * 0.5
    else
        theme.clampf(desired, min_panel, rect.w - min_content);
    // Snap the shared edge once so content and panel neither gap nor overlap.
    const edge = @round(rect.x + rect.w - width);
    return .{
        .content = .{ .x = rect.x, .y = rect.y, .w = edge - rect.x, .h = rect.h },
        .panel = .{ .x = edge, .y = rect.y, .w = rect.x + rect.w - edge, .h = rect.h },
        .slide_over = false,
    };
}

pub fn resetHitCache() void {
    companion.inspector_body = .{};
    companion.main_header_rect = .{};
    companion.main_header_right_reserve = 0.0;
    hit_count = 0;
    panel_rect = null;
    body_view = null;
    companion_more_menu_rect = .{};
    slide_over_active = false;
}

/// Z-index for the narrow (<560px) slide-over drawer above workspace headers,
/// composers, and the center companion header (COMPANION_Z = 1550).
pub const SLIDE_OVER_Z: i32 = 1552;
/// Z-index for the companion "More ▾" dropdown above both the drawer and body.
const MORE_MENU_Z: i32 = 1558;

pub fn isSlideOverActive() bool {
    return slide_over_active;
}

/// Renders the panel. Returns true when the browser view drew the live page
/// (the frame's browser presentation then belongs to the panel).
pub fn render(state: *runtime.AppState, workspace: palette.Rect, rect: palette.Rect) bool {
    // Region: side panel = optional slide-over scrim, left divider, header (tabs + actions), body.
    workspace_rect = workspace;
    panel_rect = rect;
    const panel = state.currentSidePanel() orelse return false;
    slide_over_active = workspace.w < theme.scaledUi(SLIDE_OVER_THRESHOLD_W_UI);
    const prev_slide_z: ?i32 = if (slide_over_active) state.palette_overlay_batch.setZIndex(SLIDE_OVER_Z) else null;
    defer if (prev_slide_z) |z| state.palette_overlay_batch.restoreZIndex(z);
    if (slide_over_active) {
        const scrim_w = @max(rect.x - workspace.x, 0.0);
        if (scrim_w > 0.0) {
            queueRect(state, .{ .x = workspace.x, .y = workspace.y, .w = scrim_w, .h = workspace.h }, paletteColor(theme.scrim(0.36)));
            const shadow_w = @min(theme.scaledUi(10.0), scrim_w);
            queueRect(state, .{ .x = rect.x - shadow_w, .y = workspace.y, .w = shadow_w, .h = workspace.h }, paletteColor(theme.scrim(0.14)));
        }
    }
    const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
    queueRect(state, rect, paletteColor(theme.COLOR_PANEL));
    queueRect(state, .{ .x = rect.x, .y = rect.y, .w = stroke, .h = rect.h }, paletteColor(theme.borderMuted()));
    // The grip sits on the panel side of the divider so it never steals
    // the neighbouring pane's edge (its scrollbar lives there).
    grip_rect = if (slide_over_active) .{} else .{
        .x = rect.x - stroke,
        .y = rect.y,
        .w = theme.scaledUi(RESIZE_GRIP_UI) * 2.0,
        .h = rect.h,
    };

    // A `.file` view whose docked file is gone shows the list it came from.
    const file_pane = state.sidePanelFilePaneId();
    const view: SidePanelView = if (panel.view == .file and file_pane == null) panel.return_view else panel.view;
    const header_h = inspectorHeaderHeight(state, rect);
    header_rect = .{ .x = rect.x + stroke, .y = rect.y, .w = rect.w - stroke, .h = header_h };
    renderHeader(state, header_rect, view, file_pane);
    queueRect(state, .{ .x = header_rect.x, .y = rect.y + header_h, .w = header_rect.w, .h = stroke }, paletteColor(theme.borderMuted()));

    // Only reserve the floating bubble safe area when the bubble is actually visible.
    const bottom_safe_area: f32 = if (companion.floatingDockVisible(state)) @round(60.0 * theme.displayScaleFactor()) else 0.0;
    var body = panelBodyRect(rect, header_h, stroke, bottom_safe_area);
    body_rect = body;
    body_view = view;
    if (state.companionMainViewActive()) switch (state.companion_controller.inspector_page) {
        .companion, .chat_actions => {
            if (state.companion_controller.inspector_page == .chat_actions) {
                state.companion_controller.inspector_page = .companion;
            }
            if (state.companion_controller.full_tab == .settings) {
                state.companion_controller.full_tab = .needs_you;
            }
            body_view = null;
            companion.inspector_body = body;
            if (companion_more_open) renderCompanionMoreMenu(state, rect, view);
            return false;
        },
        .workspace => {
            // Workspace-scoped Files/Changes/Browser in companion mode: show
            // an explicit scope bar naming the real context workspace.
            const scope_h = @round(theme.scaledUi(theme.ui.SCOPE_BAR_H));
            const scope_bar: palette.Rect = .{ .x = body.x, .y = body.y, .w = body.w, .h = scope_h };
            renderWorkspaceScopeBar(state, scope_bar);
            body.y += scope_h + stroke;
            body.h = @max(body.h - scope_h - stroke, 0.0);
            body_rect = body;
        },
    };
    const rendered_browser = switch (view) {
        .agents => blk: {
            chat_panel.renderLinkedChatsPanel(state, body, state.sidePanelChatPaneId());
            break :blk false;
        },
        .changes => blk: {
            changes_view.resetHitCache();
            changes_view.render(state, body, bodyHasKeyboard(state));
            break :blk false;
        },
        .files => blk: {
            files_view.resetHitCache();
            files_view.render(state, body, bodyHasKeyboard(state));
            break :blk false;
        },
        .file => blk: {
            body_file_pane = file_pane orelse break :blk false;
            file_viewer.renderDockedPane(state, body_file_pane, body);
            break :blk false;
        },
        .browser => blk: {
            const pane_id = state.sidePanelBrowserPaneId() orelse {
                renderBrowserEmpty(state, body);
                break :blk false;
            };
            if (!state.claimBrowserPanePresentation(pane_id)) {
                browser_panel.renderPendingPresentation(state, body);
                break :blk false;
            }
            browser_panel.renderDockAtWithReserve(state, body, 0.0);
            break :blk true;
        },
    };
    if (state.companionMainViewActive() and companion_more_open) {
        renderCompanionMoreMenu(state, rect, view);
    }
    return rendered_browser;
}

fn panelBodyRect(rect: palette.Rect, header_h: f32, stroke: f32, bottom_safe_area: f32) palette.Rect {
    return .{
        .x = rect.x + stroke,
        .y = rect.y + header_h + stroke,
        .w = @max(rect.w - stroke, 0.0),
        .h = @max(rect.h - header_h - stroke - bottom_safe_area, 0.0),
    };
}

test "side panel viewport reserves launcher safe area and clamps small panels" {
    const rect = palette.Rect{ .x = 900, .y = 40, .w = 400, .h = 760 };
    const full = panelBodyRect(rect, 36, 1, 0);
    const safe = panelBodyRect(rect, 36, 1, 60);
    try std.testing.expectEqual(full.x, safe.x);
    try std.testing.expectEqual(full.y, safe.y);
    try std.testing.expectEqual(full.w, safe.w);
    try std.testing.expectEqual(@as(f32, 60), full.h - safe.h);
    try std.testing.expectEqual(rect.y + rect.h - 60, safe.y + safe.h);
    const tiny = panelBodyRect(.{ .w = 0, .h = 40 }, 36, 1, 60);
    try std.testing.expectEqual(@as(f32, 0), tiny.w);
    try std.testing.expectEqual(@as(f32, 0), tiny.h);
}

fn changesFileCount(state: *const runtime.AppState) usize {
    const result = state.workspace_changes.result() orelse return 0;
    return workspace_changes_ctrl.totals(result, .{}).files;
}

fn renderHeader(state: *runtime.AppState, rect: palette.Rect, view: SidePanelView, file_pane: ?WorkspacePaneId) void {
    if (state.companionMainViewActive()) {
        renderCompanionHeader(state, rect, view, file_pane);
        return;
    }
    const pad = theme.scaledUi(HEADER_PAD_X_UI);
    const tab_h = theme.scaledUi(VIEW_TAB_H_UI);
    const row_h = @min(@round(theme.scaledUi(HEADER_H_UI)), rect.h);
    const tab_y = rect.y + (row_h - tab_h) * 0.5;
    const button = theme.scaledUi(ICON_BUTTON_UI);
    var file_buffer: [64]WorkspacePaneId = undefined;
    const files = dockedFiles(state, &file_buffer);

    // Actions hug the right edge: close, then "move to own tab".
    var right = rect.x + rect.w - pad;
    const close_rect = snap(.{ .x = right - button, .y = rect.y + (row_h - button) * 0.5, .w = button, .h = button });
    renderIconButton(state, close_rect, NF_COD_CLOSE, rect);
    addHit(.{ .rect = close_rect, .kind = .close });
    tooltip.queueAvoiding(state, close_rect, "Close side panel", &.{rect});
    right = close_rect.x - theme.scaledUi(4.0);
    if ((view == .browser and state.sidePanelBrowserPaneId() != null) or view == .file) {
        const pop_rect = snap(.{ .x = right - button, .y = close_rect.y, .w = button, .h = button });
        renderIconButton(state, pop_rect, NF_COD_LINK_EXTERNAL, rect);
        addHit(.{ .rect = pop_rect, .kind = .pop_out });
        tooltip.queueAvoiding(state, pop_rect, "Move to own tab", &.{rect});
        right = pop_rect.x - theme.scaledUi(4.0);
    }

    // Unified labelled inspector tabs matching companion mode:
    // Changes [N] · Files · Browser · Agents, adapting padding cleanly at narrow widths.
    const font = theme.scaledUi(theme.ui.FONT_META);
    const changes_count = changesFileCount(state);
    const avail = @max(right - (rect.x + pad) - theme.scaledUi(4.0), 0.0);
    var tab_pad = theme.scaledUi(8.0);
    var gap = theme.scaledUi(4.0);
    var widths: [VIEW_TABS.len]f32 = undefined;
    var badges: [VIEW_TABS.len]usize = undefined;
    var total_w: f32 = 0.0;
    for (VIEW_TABS, 0..) |entry, idx| {
        const badge: usize = if (entry.view == .changes) changes_count else 0;
        badges[idx] = badge;
        const badge_extra: f32 = if (badge > 0) theme.scaledUi(20.0) else 0.0;
        widths[idx] = @round(runtime.paletteUiTextPrefixWidth(entry.label, font, entry.label.len) + tab_pad * 2.0 + badge_extra);
        total_w += widths[idx];
    }
    total_w += gap * @as(f32, @floatFromInt(VIEW_TABS.len - 1));
    if (total_w > avail and avail > 0.0) {
        tab_pad = theme.scaledUi(5.5);
        gap = theme.scaledUi(2.0);
        total_w = 0.0;
        for (VIEW_TABS, 0..) |entry, idx| {
            const badge_extra: f32 = if (badges[idx] > 0) theme.scaledUi(18.0) else 0.0;
            widths[idx] = @round(runtime.paletteUiTextPrefixWidth(entry.label, font, entry.label.len) + tab_pad * 2.0 + badge_extra);
            total_w += widths[idx];
        }
        total_w += gap * @as(f32, @floatFromInt(VIEW_TABS.len - 1));
    }
    if (total_w > avail and avail > 0.0) {
        const gaps_total = gap * @as(f32, @floatFromInt(VIEW_TABS.len - 1));
        const scale = @max((avail - gaps_total) / @max(total_w - gaps_total, 1.0), 0.25);
        for (&widths) |*w| w.* = @floor(w.* * scale);
    }

    var x = rect.x + pad;
    for (VIEW_TABS, 0..) |entry, idx| {
        const remaining = @max(right - theme.scaledUi(2.0) - x, 0.0);
        const tab_w = @min(widths[idx], remaining);
        if (tab_w <= 0.0) break;
        const tab = snap(.{ .x = x, .y = tab_y, .w = tab_w, .h = tab_h });
        renderLabeledTabWithPad(state, .{ .rect = tab, .kind = .view_tab, .view = entry.view }, entry.label, badges[idx], .neutral, tab_pad, view, rect);
        tooltip.queueAvoiding(state, tab, entry.hint, &.{rect});
        x = tab.x + tab.w + gap;
    }

    if (files.len > 0) {
        const strip = palette.Rect{ .x = rect.x + pad, .y = rect.y + rect.h - row_h, .w = @max(rect.w - pad * 2.0, 0.0), .h = row_h };
        renderFileTabs(state, strip, strip.y + (row_h - tab_h) * 0.5, tab_h, files, if (view == .file) file_pane else null);
    }
    if (headerFocusHit(state)) |hit| {
        state.palette_overlay_batch.panel(state.allocator, hit.rect, .{ .a = 0 }, paletteColor(theme.ui.focusRingColor()), theme.scaledUi(VIEW_TAB_RADIUS_UI), theme.ui.focusRingWidth()) catch {};
    }
}

/// Compact scope header rendered above Files/Changes/Browser in companion mode.
fn renderWorkspaceScopeBar(state: *runtime.AppState, bar: palette.Rect) void {
    const stroke = theme.ui.hairlineWidth();
    queueRect(state, bar, paletteColor(theme.mix(theme.ui.surfaceChrome(), theme.ui.surfaceCanvas(), 0.35)));
    queueRect(state, .{ .x = bar.x, .y = @round(bar.y + bar.h), .w = bar.w, .h = stroke }, paletteColor(theme.ui.dividerColor()));
    const font = theme.scaledUi(theme.ui.FONT_META);
    const pad = theme.scaledUi(10.0);
    const label = if (state.contextWorkspaceIndex()) |ws_index| blk: {
        const ws = &state.project_controller.projects.items[ws_index];
        break :blk std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "Workspace \u{00B7} {s}", .{ws.label}) catch ws.label;
    } else "No workspace open";
    const line_h = font * 1.35;
    queueText(state, .{
        .x = bar.x + pad,
        .y = bar.y + (bar.h - line_h) * 0.5,
        .w = @max(bar.w - pad * 2.0, 0.0),
        .h = line_h,
    }, label, paletteColor(theme.COLOR_TEXT_MUTED), font, bar);
}

fn inspectorHeaderHeight(state: *runtime.AppState, rect: palette.Rect) f32 {
    _ = rect;
    var buffer: [64]WorkspacePaneId = undefined;
    const rows: usize = 1 + @as(usize, if (dockedFiles(state, &buffer).len > 0) 1 else 0);
    return @round(@as(f32, @floatFromInt(rows)) * theme.scaledUi(HEADER_H_UI));
}

fn companionMoreActiveLabel(state: *const runtime.AppState, view: SidePanelView) ?[]const u8 {
    if (!state.companionMainViewActive()) return null;
    if (state.companion_controller.inspector_page == .workspace) {
        return switch (view) {
            .changes => "Changes",
            .files, .file => "Files",
            .browser => "Browser",
            .agents => "Crew",
        };
    }
    const hidden_from = @min(companion_primary_shown, COMPANION_PRIMARY_TABS.len);
    for (COMPANION_PRIMARY_TABS[hidden_from..]) |entry| {
        if (state.companion_controller.full_tab == entry.tab) return entry.label;
    }
    return switch (state.companion_controller.full_tab) {
        .activity => "Activity",
        .files => "Files",
        .rules => "Rules",
        .decisions => "Decisions",
        else => null,
    };
}

fn companionMoreOverflowCount() usize {
    return COMPANION_PRIMARY_TABS.len -| @min(companion_primary_shown, COMPANION_PRIMARY_TABS.len);
}

fn companionMoreTotalCount() usize {
    return companionMoreOverflowCount() + COMPANION_MORE_ITEMS.len;
}

fn companionMoreItemAt(index: usize) ?CompanionMenuItem {
    const overflow = companionMoreOverflowCount();
    if (index < overflow) {
        const entry = COMPANION_PRIMARY_TABS[COMPANION_PRIMARY_TABS.len - overflow + index];
        return .{ .companion = .{ .tab = entry.tab, .label = entry.label } };
    }
    const tail = index - overflow;
    if (tail < COMPANION_MORE_ITEMS.len) return COMPANION_MORE_ITEMS[tail];
    return null;
}

fn tabSelected(state: *runtime.AppState, hit: Hit, view: SidePanelView) bool {
    if (!state.companionMainViewActive()) return hit.kind == .view_tab and hit.view == view;
    return switch (hit.kind) {
        .view_tab => state.companion_controller.inspector_page == .workspace and hit.view == view,
        .companion_tab => state.companion_controller.inspector_page == .companion and hit.companion_tab == state.companion_controller.full_tab,
        .companion_more => companionMoreActiveLabel(state, view) != null or companion_more_open,
        else => false,
    };
}

fn renderLabeledTab(state: *runtime.AppState, hit: Hit, label: []const u8, badge_count: usize, view: SidePanelView, clip: palette.Rect) void {
    renderLabeledTabWithPad(state, hit, label, badge_count, .warning, theme.scaledUi(8.0), view, clip);
}

fn renderLabeledTabWithPad(state: *runtime.AppState, hit: Hit, label: []const u8, badge_count: usize, badge_tone: TabBadgeTone, pad_x: f32, view: SidePanelView, clip: palette.Rect) void {
    const selected = tabSelected(state, hit, view);
    const hover = mouseIn(state, hit.rect);
    if (selected) {
        state.palette_overlay_batch.panel(
            state.allocator,
            hit.rect,
            paletteColor(theme.ui.surfaceSelected()),
            paletteColor(theme.ui.borderSelected()),
            theme.scaledUi(VIEW_TAB_RADIUS_UI),
            theme.ui.hairlineWidth(),
        ) catch {};
    } else if (hover) {
        queueRounded(state, hit.rect, paletteColor(theme.ui.surfaceRowHover()), theme.scaledUi(VIEW_TAB_RADIUS_UI), clip);
    }
    const font = theme.scaledUi(theme.ui.FONT_META);
    const line_h = font * 1.3;
    const text_color = if (selected) theme.COLOR_WHITE else if (hover) theme.raise(theme.COLOR_TEXT_MUTED, 0.14) else theme.COLOR_TEXT_MUTED;
    const label_w = runtime.paletteUiTextPrefixWidth(label, font, label.len);
    queueText(state, .{
        .x = hit.rect.x + pad_x,
        .y = hit.rect.y + (hit.rect.h - line_h) * 0.5,
        .w = @min(label_w + 2.0, @max(hit.rect.w - pad_x * 2.0, 0.0)),
        .h = line_h,
    }, label, paletteColor(text_color), font, intersect(hit.rect, clip));
    if (badge_count > 0) {
        var buf: [8]u8 = undefined;
        const text = if (badge_count > 99) "99+" else if (badge_tone == .warning and badge_count > 9) "9+" else std.fmt.bufPrint(&buf, "{d}", .{badge_count}) catch "9+";
        const bfont = theme.scaledUi(10.0);
        const bh = theme.scaledUi(15.0);
        const bw = @max(bh, runtime.paletteUiTextPrefixWidth(text, bfont, text.len) + theme.scaledUi(7.0));
        const bx = hit.rect.x + pad_x + label_w + theme.scaledUi(5.0);
        if (bx + bw <= hit.rect.x + hit.rect.w - theme.scaledUi(3.0)) {
            const brect = snap(.{ .x = bx, .y = hit.rect.y + (hit.rect.h - bh) * 0.5, .w = bw, .h = bh });
            const badge_fill = switch (badge_tone) {
                .warning => theme.warning(),
                .neutral => if (selected) theme.wash(theme.accent(), 42) else theme.ui.surfaceRecessed(),
            };
            const badge_fg = switch (badge_tone) {
                .warning => theme.foregroundOn(theme.warning()),
                .neutral => if (selected) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED,
            };
            queueRounded(state, brect, paletteColor(badge_fill), bh * 0.5, clip);
            const tw = runtime.paletteUiTextPrefixWidth(text, bfont, text.len);
            queueText(state, .{
                .x = brect.x + (brect.w - tw) * 0.5,
                .y = brect.y + (brect.h - bfont * 1.3) * 0.5,
                .w = tw + 1.0,
                .h = bfont * 1.3,
            }, text, paletteColor(badge_fg), bfont, clip);
        }
    }
    addHit(hit);
}

fn renderCompanionHeader(state: *runtime.AppState, rect: palette.Rect, view: SidePanelView, file_pane: ?WorkspacePaneId) void {
    // Region: single-row labeled companion tabs (Needs you, Crew, Routines,
    // Memory, More ▾) + right-aligned Pop-out (when applicable) and Close.
    const pad = theme.scaledUi(HEADER_PAD_X_UI);
    const gap = theme.scaledUi(4.0);
    const tab_h = theme.scaledUi(VIEW_TAB_H_UI);
    const row_h = @min(@round(theme.scaledUi(HEADER_H_UI)), rect.h);
    const tab_y = rect.y + (row_h - tab_h) * 0.5;
    const button = theme.scaledUi(ICON_BUTTON_UI);
    const show_pop = state.companion_controller.inspector_page == .workspace and ((view == .browser and state.sidePanelBrowserPaneId() != null) or view == .file);

    var right = rect.x + rect.w - pad;
    const close_rect = snap(.{ .x = right - button, .y = rect.y + (row_h - button) * 0.5, .w = button, .h = button });
    renderIconButton(state, close_rect, NF_COD_CLOSE, rect);
    addHit(.{ .rect = close_rect, .kind = .close });
    tooltip.queueAvoiding(state, close_rect, "Close inspector", &.{rect});
    right = close_rect.x - gap;
    if (show_pop) {
        const pop_rect = snap(.{ .x = right - button, .y = close_rect.y, .w = button, .h = button });
        renderIconButton(state, pop_rect, NF_COD_LINK_EXTERNAL, rect);
        addHit(.{ .rect = pop_rect, .kind = .pop_out });
        tooltip.queueAvoiding(state, pop_rect, "Move to own tab", &.{rect});
        right = pop_rect.x - gap;
    }

    const font = theme.scaledUi(12.0);
    const tab_pad = theme.scaledUi(8.0);
    const needs_count = companion.fullNeedsYouCount(state);
    // Reserve space for the More ▾ button first so we know which primary tabs
    // fit; any overflowed primary tab moves into More ▾ and keeps its label
    // visible on the dropdown chip while active.
    const reserve_more_label = if (companionMoreActiveLabel(state, view)) |active_more|
        std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s} \u{25BE}", .{active_more}) catch "More \u{25BE}"
    else
        "More \u{25BE}";
    var more_w = @round(runtime.paletteUiTextPrefixWidth(reserve_more_label, font, reserve_more_label.len) + tab_pad * 2.0);
    var tabs_max_right = @max(right - more_w - gap, rect.x + pad);

    var shown_count: usize = 0;
    var probe_x = rect.x + pad;
    for (COMPANION_PRIMARY_TABS) |entry| {
        const badge: usize = if (entry.tab == .needs_you) needs_count else 0;
        const badge_extra: f32 = if (badge > 0) theme.scaledUi(22.0) else 0.0;
        const w = @round(runtime.paletteUiTextPrefixWidth(entry.label, font, entry.label.len) + tab_pad * 2.0 + badge_extra);
        if (probe_x + w > tabs_max_right and probe_x > rect.x + pad) break;
        shown_count += 1;
        probe_x += @min(w, @max(tabs_max_right - probe_x, 0.0)) + gap;
    }
    companion_primary_shown = shown_count;

    const more_label = if (companionMoreActiveLabel(state, view)) |active_more|
        std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s} \u{25BE}", .{active_more}) catch "More \u{25BE}"
    else
        "More \u{25BE}";
    more_w = @round(runtime.paletteUiTextPrefixWidth(more_label, font, more_label.len) + tab_pad * 2.0);
    tabs_max_right = @max(right - more_w - gap, rect.x + pad);

    var x = rect.x + pad;
    shown_count = 0;
    for (COMPANION_PRIMARY_TABS) |entry| {
        const badge: usize = if (entry.tab == .needs_you) needs_count else 0;
        const badge_extra: f32 = if (badge > 0) theme.scaledUi(22.0) else 0.0;
        const w = @round(runtime.paletteUiTextPrefixWidth(entry.label, font, entry.label.len) + tab_pad * 2.0 + badge_extra);
        if (x + w > tabs_max_right and x > rect.x + pad) break;
        const tab_rect = snap(.{ .x = x, .y = tab_y, .w = @min(w, @max(tabs_max_right - x, 0.0)), .h = tab_h });
        if (tab_rect.w > 0.0) {
            renderLabeledTab(state, .{ .rect = tab_rect, .kind = .companion_tab, .companion_tab = entry.tab }, entry.label, badge, view, rect);
            x = tab_rect.x + tab_rect.w + gap;
            shown_count += 1;
        }
    }
    companion_primary_shown = shown_count;
    const more_rect = snap(.{ .x = @min(x, @max(right - more_w, rect.x + pad)), .y = tab_y, .w = @min(more_w, @max(right - x, 0.0)), .h = tab_h });
    if (more_rect.w > 0.0) {
        renderLabeledTab(state, .{ .rect = more_rect, .kind = .companion_more }, more_label, 0, view, rect);
        tooltip.queueAvoiding(state, more_rect, "More companion & workspace views", &.{rect});
    }

    var buffer: [64]WorkspacePaneId = undefined;
    const files = dockedFiles(state, &buffer);
    if (files.len > 0) {
        const strip = palette.Rect{ .x = rect.x + pad, .y = rect.y + rect.h - row_h, .w = @max(rect.w - pad * 2.0, 0.0), .h = row_h };
        renderFileTabs(state, strip, strip.y + (row_h - tab_h) * 0.5, tab_h, files, if (view == .file) file_pane else null);
    }
    if (headerFocusHit(state)) |hit| {
        state.palette_overlay_batch.panel(state.allocator, hit.rect, .{ .a = 0 }, paletteColor(theme.ui.focusRingColor()), theme.scaledUi(VIEW_TAB_RADIUS_UI), theme.ui.focusRingWidth()) catch {};
    }
}

fn renderCompanionMoreMenu(state: *runtime.AppState, panel: palette.Rect, view: SidePanelView) void {
    const prev_z = state.palette_overlay_batch.setZIndex(MORE_MENU_Z);
    defer state.palette_overlay_batch.restoreZIndex(prev_z);
    const pad = theme.scaledUi(6.0);
    const row_h = @round(theme.scaledUi(theme.ui.CONTROL_MD));
    const caption_h = @round(theme.scaledUi(20.0));
    const menu_w = @min(theme.scaledUi(210.0), @max(panel.w - theme.scaledUi(16.0), theme.scaledUi(150.0)));
    const menu_x = @round(@max(panel.x + panel.w - menu_w - theme.scaledUi(10.0), panel.x + theme.scaledUi(8.0)));
    const menu_y = @round(header_rect.y + theme.scaledUi(HEADER_H_UI) + theme.scaledUi(2.0));
    const total_items = companionMoreTotalCount();
    const menu_h = pad * 2.0 + @as(f32, @floatFromInt(total_items)) * row_h + caption_h + theme.scaledUi(6.0);
    const menu_rect = snap(.{ .x = menu_x, .y = menu_y, .w = menu_w, .h = menu_h });
    companion_more_menu_rect = menu_rect;
    const stroke = theme.ui.hairlineWidth();
    queueRect(state, .{ .x = menu_rect.x, .y = menu_rect.y + theme.scaledUi(4.0), .w = menu_rect.w, .h = menu_rect.h }, paletteColor(theme.scrim(0.24)));
    state.palette_overlay_batch.panel(state.allocator, menu_rect, paletteColor(theme.ui.surfaceElevated()), paletteColor(theme.ui.borderSubtle()), theme.scaledUi(theme.ui.RADIUS_MD), stroke) catch {};

    const font = theme.scaledUi(theme.ui.FONT_BODY);
    const cap_font = theme.scaledUi(theme.ui.FONT_MICRO);
    var y = menu_rect.y + pad;
    var drew_ws_caption = false;
    for (0..total_items) |index| {
        const item = companionMoreItemAt(index) orelse continue;
        if (item == .workspace and !drew_ws_caption) {
            drew_ws_caption = true;
            y += theme.scaledUi(4.0);
            queueRect(state, .{ .x = menu_rect.x + pad, .y = y, .w = menu_rect.w - pad * 2.0, .h = stroke }, paletteColor(theme.borderMuted()));
            y += theme.scaledUi(2.0);
            const ws_caption = if (state.contextWorkspaceIndex()) |ws_index| blk: {
                const ws = &state.project_controller.projects.items[ws_index];
                break :blk std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "WORKSPACE \u{00B7} {s}", .{ws.label}) catch "WORKSPACE";
            } else "WORKSPACE (NONE)";
            queueText(state, .{ .x = menu_rect.x + pad + theme.scaledUi(6.0), .y = y + theme.scaledUi(2.0), .w = menu_rect.w - pad * 2.0 - theme.scaledUi(12.0), .h = caption_h }, ws_caption, paletteColor(theme.COLOR_TEXT_SUBTLE), cap_font, menu_rect);
            y += caption_h;
        }
        const row = snap(.{ .x = menu_rect.x + pad, .y = y, .w = menu_rect.w - pad * 2.0, .h = row_h });
        const active = switch (item) {
            .companion => |c| state.companion_controller.inspector_page == .companion and state.companion_controller.full_tab == c.tab,
            .workspace => |w| state.companion_controller.inspector_page == .workspace and (view == w.view or (w.view == .files and view == .file)),
        };
        const hovered = mouseIn(state, row) or (header_focus != null and companion_more_selected == index);
        if (active or hovered) {
            queueRounded(state, row, paletteColor(if (active) theme.wash(theme.accent(), 48) else theme.raise(theme.COLOR_PANEL_ALT, 0.08)), theme.scaledUi(6.0), menu_rect);
        }
        const label = switch (item) {
            .companion => |c| c.label,
            .workspace => |w| w.label,
        };
        queueText(state, .{ .x = row.x + theme.scaledUi(8.0), .y = row.y + (row.h - font * 1.3) * 0.5, .w = row.w - theme.scaledUi(16.0), .h = font * 1.3 }, label, paletteColor(if (active or hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, menu_rect);
        addHit(.{ .rect = row, .kind = .companion_menu_item, .action_index = index });
        y += row_h;
    }
}

/// Docked files of the focused tab, in panel (pane) order.
fn dockedFiles(state: *runtime.AppState, buffer: []WorkspacePaneId) []const WorkspacePaneId {
    const tab_id = state.sidePanelTabId() orelse return buffer[0..0];
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    var count: usize = 0;
    for (layout.panes.items) |pane| {
        if (count >= buffer.len) break;
        if (pane.docked_tab_id != tab_id or pane.ref != .file) continue;
        buffer[count] = pane.id;
        count += 1;
    }
    return buffer[0..count];
}

fn dockedFileName(state: *runtime.AppState, pane_id: WorkspacePaneId) []const u8 {
    const ref = state.filePaneRef(pane_id) orelse return "";
    return std.fs.path.basename(ref.path);
}

/// File tabs share `strip`: natural width up to a cap, shrinking evenly to a
/// minimum; past that only a window around the selected tab is drawn.
fn renderFileTabs(state: *runtime.AppState, strip: palette.Rect, tab_y: f32, tab_h: f32, files: []const WorkspacePaneId, selected: ?WorkspacePaneId) void {
    if (strip.w <= 0.0 or files.len == 0) return;
    const font = theme.scaledUi(LABEL_FONT_UI);
    const icon_font = theme.scaledUi(FILE_TAB_ICON_UI);
    const pad = theme.scaledUi(FILE_TAB_PAD_X_UI);
    const close_size = theme.scaledUi(FILE_TAB_CLOSE_UI);
    const gap = theme.scaledUi(VIEW_TAB_GAP_UI);
    const max_w = theme.scaledUi(FILE_TAB_MAX_W_UI);
    const min_w = @min(theme.scaledUi(FILE_TAB_MIN_W_UI), strip.w);
    const chrome_w = pad + icon_font + theme.scaledUi(6.0) + theme.scaledUi(6.0) + close_size + theme.scaledUi(4.0);

    var natural_total: f32 = 0.0;
    for (files) |pane_id| {
        const name = dockedFileName(state, pane_id);
        natural_total += @min(chrome_w + runtime.paletteUiTextPrefixWidth(name, font, name.len), max_w) + gap;
    }
    const count_f: f32 = @floatFromInt(files.len);
    const shrunk_w = @max((strip.w - gap * count_f) / count_f, min_w);
    const fits = natural_total <= strip.w;
    const visible: usize = if (fits) files.len else @max(@as(usize, @intFromFloat(@floor((strip.w + gap) / (shrunk_w + gap)))), 1);
    var start: usize = 0;
    if (visible < files.len) {
        const selected_index = blk: {
            for (files, 0..) |pane_id, index| if (selected == pane_id) break :blk index;
            break :blk files.len - 1;
        };
        start = @min(selected_index + 1 -| visible, files.len - visible);
    }

    var x = strip.x;
    for (files[start..@min(start + visible, files.len)]) |pane_id| {
        const name = dockedFileName(state, pane_id);
        const natural = @min(chrome_w + runtime.paletteUiTextPrefixWidth(name, font, name.len), max_w);
        const width = if (fits) natural else @min(shrunk_w, natural);
        const tab = snap(.{ .x = x, .y = tab_y, .w = width, .h = tab_h });
        if (tab.x >= strip.x + strip.w) break;
        const clip = intersect(tab, strip);
        const is_selected = selected == pane_id;
        const hovered = mouseIn(state, tab);
        if (is_selected or hovered) {
            const fill = if (is_selected) theme.wash(theme.accent(), 48) else theme.raise(theme.COLOR_PANEL, 0.06);
            queueRounded(state, tab, paletteColor(fill), theme.scaledUi(VIEW_TAB_RADIUS_UI), clip);
        }
        const color = if (is_selected) theme.COLOR_WHITE else if (hovered) theme.raise(theme.COLOR_TEXT_MUTED, 0.12) else theme.COLOR_TEXT_MUTED;

        const icon = file_icons.forFile(name);
        const icon_h = icon_font * 1.3;
        queueIcon(state, .{ .x = tab.x + pad, .y = tab.y + (tab.h - icon_h) * 0.5, .w = icon_font, .h = icon_h }, icon.glyph, paletteColor(theme.legibleOn(icon.color, theme.COLOR_PANEL)), icon_font, clip);

        const close_rect = snap(.{ .x = tab.x + tab.w - theme.scaledUi(4.0) - close_size, .y = tab.y + (tab.h - close_size) * 0.5, .w = close_size, .h = close_size });
        const label_x = tab.x + pad + icon_font + theme.scaledUi(6.0);
        const label_clip = intersect(clip, .{ .x = label_x, .y = tab.y, .w = @max(close_rect.x - theme.scaledUi(4.0) - label_x, 0.0), .h = tab.h });
        const line_h = font * 1.25;
        queueText(state, .{ .x = label_x, .y = tab.y + (tab.h - line_h) * 0.5, .w = runtime.paletteUiTextPrefixWidth(name, font, name.len) + theme.scaledUi(2.0), .h = line_h }, name, paletteColor(color), font, label_clip);

        const close_hovered = mouseIn(state, close_rect);
        if (close_hovered) queueRounded(state, close_rect, paletteColor(theme.raise(theme.COLOR_PANEL, 0.14)), theme.scaledUi(4.0), clip);
        const close_font = theme.scaledUi(FILE_TAB_CLOSE_FONT_UI);
        queueIcon(state, .{
            .x = close_rect.x + (close_rect.w - close_font) * 0.5,
            .y = close_rect.y + (close_rect.h - close_font * 1.3) * 0.5,
            .w = close_font,
            .h = close_font * 1.3,
        }, NF_COD_CLOSE, paletteColor(if (close_hovered) theme.COLOR_WHITE else color), close_font, clip);

        addHit(.{ .rect = clip, .kind = .file_tab, .pane_id = pane_id });
        addHit(.{ .rect = intersect(close_rect, clip), .kind = .file_close, .pane_id = pane_id });
        x = tab.x + tab.w + gap;
    }
}

fn renderIconButton(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8, clip: palette.Rect) void {
    const hovered = mouseIn(state, rect);
    if (hovered) queueRounded(state, rect, paletteColor(theme.raise(theme.COLOR_PANEL, 0.08)), theme.scaledUi(VIEW_TAB_RADIUS_UI), clip);
    const font = theme.scaledUi(ICON_FONT_UI);
    queueIcon(state, .{
        .x = rect.x + (rect.w - font) * 0.5,
        .y = rect.y + (rect.h - font) * 0.5,
        .w = font,
        .h = font,
    }, glyph, paletteColor(if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, clip);
}

fn renderBrowserEmpty(state: *runtime.AppState, rect: palette.Rect) void {
    queueRect(state, rect, paletteColor(theme.ui.surfaceCanvas()));
    const pad = theme.scaledUi(20.0);
    const width = @max(rect.w - pad * 2.0, 0.0);
    if (width <= 0.0) return;
    const title_font = theme.scaledUi(theme.ui.FONT_SECTION);
    const body_font = theme.scaledUi(theme.ui.FONT_META);
    const title = "No preview yet";
    const body = "Agents in this tab open pages here.";
    const title_h = title_font * 1.4;
    const body_h = body_font * 1.4;
    const button_h = theme.scaledUi(EMPTY_BUTTON_H_UI);
    const title_gap = theme.scaledUi(6.0);
    const button_gap = theme.scaledUi(18.0);
    // Centre the title, hint and button as one group in the body.
    const group_h = title_h + title_gap + body_h + button_gap + button_h;
    const y = rect.y + @max((rect.h - group_h) * 0.5, pad);
    const center_x = rect.x + rect.w * 0.5;
    const title_w = @min(runtime.paletteUiTextPrefixWidth(title, title_font, title.len) + theme.scaledUi(2.0), width);
    const body_w = @min(runtime.paletteUiTextPrefixWidth(body, body_font, body.len) + theme.scaledUi(2.0), width);
    queueText(state, .{ .x = @round(center_x - title_w * 0.5), .y = y, .w = title_w, .h = title_h }, title, paletteColor(theme.COLOR_WHITE), title_font, rect);
    queueText(state, .{ .x = @round(center_x - body_w * 0.5), .y = y + title_h + title_gap, .w = body_w, .h = body_h }, body, paletteColor(theme.COLOR_TEXT_MUTED), body_font, rect);
    const button_w = @min(theme.scaledUi(EMPTY_BUTTON_W_UI), width);
    const button = snap(.{
        .x = center_x - button_w * 0.5,
        .y = y + title_h + title_gap + body_h + button_gap,
        .w = button_w,
        .h = button_h,
    });
    const hovered = mouseIn(state, button);
    const fill = theme.ui.primaryButtonFill(hovered);
    state.palette_overlay_batch.panel(
        state.allocator,
        button,
        paletteColor(fill),
        paletteColor(theme.ui.primaryButtonBorder(hovered)),
        theme.scaledUi(theme.ui.RADIUS_SM),
        theme.ui.hairlineWidth(),
    ) catch {};
    const label = "Open browser";
    const label_font = theme.scaledUi(theme.ui.FONT_BODY);
    const label_w = runtime.paletteUiTextPrefixWidth(label, label_font, label.len);
    const line_h = label_font * 1.25;
    queueText(state, .{
        .x = button.x + @max((button.w - label_w) * 0.5, 0.0),
        .y = button.y + (button.h - line_h) * 0.5,
        .w = label_w + theme.scaledUi(2.0),
        .h = line_h,
    }, label, paletteColor(theme.ui.primaryButtonText()), label_font, button);
    addHit(.{ .rect = button, .kind = .open_browser });
}

/// Clear keyboard-only chrome focus when a click or another region takes focus.
pub fn clearHeaderFocus(state: *runtime.AppState) void {
    if (header_focus == null) return;
    header_focus = null;
    state.markDirty();
}

fn headerFocusHit(state: *runtime.AppState) ?Hit {
    const focus = header_focus orelse return null;
    if (panel_rect != null and state.isSidePanelOpen() and
        focus.project == state.project_controller.selected_index and
        focus.tab == state.sidePanelTabId())
    {
        for (hits[0..hit_count]) |hit| {
            if (std.meta.eql(focus.key, HeaderKey.fromHit(hit))) return hit;
        }
    }
    header_focus = null;
    return null;
}

fn focusHeaderHit(state: *runtime.AppState, hit: Hit) void {
    header_focus = .{ .key = HeaderKey.fromHit(hit), .project = state.project_controller.selected_index, .tab = state.sidePanelTabId() orelse return };
    state.markDirty();
}

/// Ctrl+F6 reaches panel chrome from any pane; F6 also works from its body.
/// Tab treats the view tabs as one stop; arrows choose within that group.
/// Unhandled typing returns immediately to its existing input surface.
pub fn handleHeaderKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down) return false;
    if (companion_more_open) {
        const total = companionMoreTotalCount();
        switch (event.key) {
            .escape => {
                companion_more_open = false;
                state.markDirty();
                return true;
            },
            .up => {
                if (total > 0) companion_more_selected = (companion_more_selected + total - 1) % total;
                state.markDirty();
                return true;
            },
            .down => {
                if (total > 0) companion_more_selected = (companion_more_selected + 1) % total;
                state.markDirty();
                return true;
            },
            .@"return", .kp_enter, .space => {
                activateCompanionMoreItem(state, companion_more_selected);
                return true;
            },
            .tab, .left, .right => {
                companion_more_open = false;
                state.markDirty();
            },
            else => {},
        }
    }
    if (slide_over_active and event.key == .escape and !event.mod.primary() and !event.mod.alt) {
        companion_more_open = false;
        clearHeaderFocus(state);
        body_focused = false;
        state.setSidePanelOpen(false);
        return true;
    }
    const current = headerFocusHit(state);
    const enter = event.key == .f6 and !event.mod.shift and !event.mod.alt and
        (event.mod.ctrl or bodyHasKeyboard(state));
    if (panel_rect == null or !state.isSidePanelOpen() or hit_count == 0) {
        clearHeaderFocus(state);
        return false;
    }
    if (enter) {
        if (event.repeat) return true;
        if (current != null) {
            clearHeaderFocus(state);
        } else {
            var fallback: ?Hit = null;
            for (hits[0..hit_count]) |hit| {
                const panel = state.currentSidePanel() orelse return false;
                const active_view = if (panel.view == .file) panel.return_view else panel.view;
                if (fallback == null and isTab(hit.kind)) fallback = hit;
                if (tabSelected(state, hit, active_view)) {
                    focusHeaderHit(state, hit);
                    return true;
                }
            }
            if (fallback) |hit| {
                focusHeaderHit(state, hit);
                return true;
            }
            return false;
        }
        return true;
    }
    const selected = current orelse return false;
    const panel = state.currentSidePanel() orelse return false;
    const active_view = if (panel.view == .file) panel.return_view else panel.view;
    switch (event.key) {
        .lshift, .rshift, .lctrl, .rctrl, .lalt, .ralt, .lgui, .rgui => return true,
        else => {},
    }
    if (event.mod.primary() or event.mod.alt) {
        clearHeaderFocus(state);
        return false;
    }
    switch (event.key) {
        .escape, .f6 => {
            companion_more_open = false;
            clearHeaderFocus(state);
        },
        .@"return", .kp_enter, .space => {
            if (!event.repeat) activate(state, selected);
            if (!state.isSidePanelOpen()) clearHeaderFocus(state);
            state.markDirty();
        },
        .tab, .left, .right, .up, .down, .home, .end => {
            // Single inspector focus loop: Tab forward off the last header stop
            // (or Down from a companion tab) moves smoothly into the companion body.
            if (state.companionMainViewActive() and event.key == .down and isTab(selected.kind) and state.companion_controller.inspector_page == .companion) {
                if (companion.focusInspectorBody(state)) {
                    clearHeaderFocus(state);
                    return true;
                }
            }
            var stops: [hits.len]Hit = undefined;
            var count: usize = 0;
            const arrows_in_group = isTab(selected.kind) and event.key != .tab;
            for (hits[0..hit_count]) |hit| {
                if (hit.kind == .open_browser or hit.kind == .companion_menu_item) continue;
                if (arrows_in_group) {
                    if (!isTab(hit.kind)) continue;
                } else if (isTab(hit.kind) and !std.meta.eql(HeaderKey.fromHit(hit), HeaderKey.fromHit(if (isTab(selected.kind)) selected else blk: {
                    for (hits[0..hit_count]) |candidate| if (tabSelected(state, candidate, active_view)) break :blk candidate;
                    break :blk hit;
                }))) continue;
                stops[count] = hit;
                count += 1;
            }
            if (count == 0) {
                clearHeaderFocus(state);
                return false;
            }
            std.mem.sort(Hit, stops[0..count], state.companionMainViewActive(), struct {
                fn less(wrapped: bool, a: Hit, b: Hit) bool {
                    if (wrapped and @abs(a.rect.y - b.rect.y) > theme.scaledUi(HEADER_H_UI) * 0.5) return a.rect.y < b.rect.y;
                    return a.rect.x < b.rect.x;
                }
            }.less);
            var index: usize = 0;
            for (stops[0..count], 0..) |hit, i| {
                if (std.meta.eql(HeaderKey.fromHit(hit), HeaderKey.fromHit(selected))) {
                    index = i;
                    break;
                }
            }
            const backwards = event.key == .left or event.key == .up or (event.key == .tab and event.mod.shift);
            if (event.key == .tab and !backwards and index + 1 == count and state.companionMainViewActive() and state.companion_controller.inspector_page == .companion) {
                if (companion.focusInspectorBody(state)) {
                    clearHeaderFocus(state);
                    return true;
                }
            }
            const next = if (event.key == .home) 0 else if (event.key == .end) count - 1 else (index + (if (backwards) count - 1 else 1)) % count;
            focusHeaderHit(state, stops[next]);
        },
        else => {
            clearHeaderFocus(state);
            return false;
        },
    }
    return true;
}

/// The More menu is open: it takes every press, on a row or to close.
pub fn companionMoreMenuOpen(state: *const runtime.AppState) bool {
    return companion_more_open and panel_rect != null and state.companionMainViewActive();
}

/// Clicks on the panel: chrome and resize grip first, then the selected
/// view's body. Browser page input routes through the browser's own handler
/// below; every other body click is swallowed so it never reaches panes.
pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool, clicks: u8) bool {
    if (!down) {
        if (resizing) {
            resizing = false;
            return true;
        }
        if (body_drag) {
            body_drag = false;
            _ = dispatchBodyMouseButton(state, x, y, false, clicks);
            return true;
        }
        // A pane drag released over the panel still belongs to the panes.
        return false;
    }
    const rect = panel_rect orelse {
        body_focused = false;
        return false;
    };
    if (!rectContains(rect, x, y) and !rectContains(grip_rect, x, y)) {
        if (companion_more_open) {
            companion_more_open = false;
            state.markDirty();
            return true;
        }
        if (slide_over_active and rectContains(workspace_rect, x, y)) {
            body_focused = false;
            state.setSidePanelOpen(false);
            return true;
        }
        body_focused = false;
        return false;
    }
    if (companion_more_open) {
        if (hitAt(x, y)) |hit| if (hit.kind == .companion_menu_item) {
            activate(state, hit);
            return true;
        };
        companion_more_open = false;
        state.markDirty();
        if (hitAt(x, y)) |hit| if (hit.kind == .companion_more) return true;
        if (rectContains(companion_more_menu_rect, x, y)) return true;
    }
    if (rectContains(grip_rect, x, y)) {
        resizing = true;
        return true;
    }
    if (hitAt(x, y)) |hit| {
        activate(state, hit);
        return true;
    }
    if (rectContains(header_rect, x, y)) return true;
    const view = body_view orelse {
        // Companion fields, menus and transcript actions retain their owners.
        if (state.companionMainViewActive()) return chat_panel.handleWorkspaceHeaderPaletteMouseButton(state, x, y, true) or workspace_panes.handlePaneChromeMouseButton(state, x, y, 1, true);
        return true;
    };
    switch (view) {
        .browser => {
            body_focused = false;
            return false;
        },
        .agents => {
            body_focused = false;
            _ = chat_panel.handleLinkedChatsMouseButton(state, x, y, true);
            return true;
        },
        .changes, .files, .file => {
            focusBody(state);
            body_drag = true;
            _ = dispatchBodyMouseButton(state, x, y, true, clicks);
            return true;
        },
    }
}

/// Right-click in the Files view: the explorer's file menu.
pub fn handleSecondaryMouseButton(state: *runtime.AppState, x: f32, y: f32) bool {
    const view = body_view orelse return false;
    if (view != .files or !rectContains(body_rect, x, y)) return false;
    focusBody(state);
    return files_view.handleSecondaryMouseButton(state, x, y);
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    if (resizing) {
        const ratio = (workspace_rect.x + workspace_rect.w - x) / @max(workspace_rect.w, 1.0);
        state.setSidePanelRatio(ratio);
        return true;
    }
    const view = body_view orelse return false;
    if (!body_drag and !rectContains(body_rect, x, y)) return false;
    return switch (view) {
        .changes => changes_view.handleMouseMotion(state, x, y),
        .files => files_view.handleMouseMotion(state, x, y),
        .file => file_viewer.handleMouseMotion(state, x, y),
        .browser, .agents => false,
    };
}

/// Wheel over a Changes/Files body scrolls that view and never the panes.
pub fn handleWheel(state: *runtime.AppState, x: f32, y: f32, wheel_y: f32) bool {
    const view = body_view orelse return false;
    if (panel_rect == null or !rectContains(body_rect, x, y)) return false;
    switch (view) {
        .changes => _ = changes_view.handleWheel(state, x, y, wheel_y),
        .files => _ = files_view.handleWheel(state, x, y, wheel_y),
        .file => _ = file_viewer.handleWheel(state, body_file_pane, x, y, 0.0, wheel_y),
        .browser, .agents => return false,
    }
    return true;
}

/// Keys while the panel body owns the keyboard. Escape hands focus back;
/// the close-pane shortcut closes the panel instead of the focused pane.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent, action: ?keybinds.NativeKeyboardAction) bool {
    if (!bodyHasKeyboard(state)) return false;
    const view = body_view orelse return false;
    const handled = switch (view) {
        .changes => changes_view.handleKey(state, event),
        .files => files_view.handleKey(state, event),
        .file => file_viewer.handlePaneKeyDown(state, body_file_pane, event),
        .browser, .agents => false,
    };
    if (handled) return true;
    if (event.key == .escape) {
        body_focused = false;
        state.markDirty();
        return true;
    }
    if (action) |resolved| {
        if (resolved == .workspace_close or resolved == .workspace_close_current) {
            // A docked file closes its own tab; other views close the panel.
            if (view == .file) {
                state.closeSidePanelFile(body_file_pane);
                return true;
            }
            body_focused = false;
            state.setSidePanelOpen(false);
            return true;
        }
    }
    return false;
}

pub fn handleTextInput(state: *runtime.AppState, text: []const u8) bool {
    if (!bodyHasKeyboard(state)) return false;
    const view = body_view orelse return false;
    return switch (view) {
        .changes => changes_view.handleTextInput(state, text),
        .files => files_view.handleTextInput(state, text),
        .browser, .agents, .file => false,
    };
}

/// Whether a text field in the focused panel body needs SDL text input.
pub fn wantsTextInput(state: *runtime.AppState) bool {
    if (!bodyHasKeyboard(state)) return false;
    const view = body_view orelse return false;
    return switch (view) {
        .changes => changes_view.wantsTextInput(state),
        .files => files_view.wantsTextInput(state),
        .browser, .agents, .file => false,
    };
}

pub fn isResizing() bool {
    return resizing;
}

pub fn systemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    const rect = panel_rect orelse return null;
    if (resizing or rectContains(grip_rect, x, y)) return .ew_resize;
    if (hitAt(x, y) != null) return .pointer;
    if (!rectContains(rect, x, y) or !rectContains(body_rect, x, y)) return null;
    const view = body_view orelse return null;
    return switch (view) {
        .changes => changes_view.systemCursorAt(state, x, y),
        .files => files_view.systemCursorAt(state, x, y),
        .file => file_viewer.systemCursorAt(x, y),
        .browser, .agents => null,
    };
}

/// True while the panel body, not a pane, receives keyboard input.
pub fn bodyHasKeyboard(state: *runtime.AppState) bool {
    if (!body_focused or panel_rect == null) return false;
    if (state.composer_controller.focused or state.terminal_controller.focused) return false;
    if (state.browser_controller.address_focused or state.isBrowserPaneFocused()) return false;
    return true;
}

fn focusBody(state: *runtime.AppState) void {
    state.blurPaletteComposer();
    state.terminal_controller.focused = false;
    state.browser_controller.address_focused = false;
    state.unfocusBrowserPane();
    body_focused = true;
    state.markDirty();
}

fn dispatchBodyMouseButton(state: *runtime.AppState, x: f32, y: f32, down: bool, clicks: u8) bool {
    const view = body_view orelse return false;
    return switch (view) {
        .changes => changes_view.handleMouseButton(state, x, y, down, clicks),
        .files => files_view.handleMouseButton(state, x, y, down, clicks),
        .file => if (down)
            file_viewer.handleMouseDown(state, body_file_pane, x, y, isShiftDown())
        else
            file_viewer.handleMouseUp(state),
        .browser, .agents => false,
    };
}

/// Whether the point lies on the panel, so pane routing can skip it.
pub fn containsPoint(x: f32, y: f32) bool {
    const rect = panel_rect orelse return false;
    return rectContains(rect, x, y);
}

fn closeCompanionMenu(state: *runtime.AppState) void {
    if (state.companion_controller.menu == .create) state.remote_companion_sync.cancelCreateSheet(state);
    state.companion_controller.closeMenu();
}

fn activateCompanionMoreItem(state: *runtime.AppState, index: usize) void {
    companion_more_open = false;
    const item = companionMoreItemAt(index) orelse return;
    switch (item) {
        .companion => |c| {
            closeCompanionMenu(state);
            state.companion_controller.inspector_page = .companion;
            state.companion_controller.full_tab = c.tab;
            state.requestCompanionReads();
            state.markDirty();
        },
        .workspace => |w| {
            closeCompanionMenu(state);
            state.companion_controller.inspector_page = .workspace;
            state.setSidePanelView(w.view);
            state.markDirty();
        },
    }
}

fn activate(state: *runtime.AppState, hit: Hit) void {
    switch (hit.kind) {
        .view_tab => {
            companion_more_open = false;
            if (state.companionMainViewActive()) closeCompanionMenu(state);
            state.setSidePanelView(hit.view);
        },
        .companion_tab => {
            companion_more_open = false;
            closeCompanionMenu(state);
            state.companion_controller.inspector_page = .companion;
            state.companion_controller.full_tab = hit.companion_tab;
            state.requestCompanionReads();
            state.markDirty();
        },
        .companion_more => {
            companion_more_open = !companion_more_open;
            companion_more_selected = 0;
            state.markDirty();
        },
        .companion_menu_item => activateCompanionMoreItem(state, hit.action_index),
        .file_tab => state.showSidePanelFile(hit.pane_id),
        .file_close => state.closeSidePanelFile(hit.pane_id),
        .close => {
            companion_more_open = false;
            state.setSidePanelOpen(false);
        },
        .pop_out => if (body_view != null and body_view.? == .file)
            state.moveSidePanelFileToOwnTab(body_file_pane)
        else if (state.sidePanelBrowserPaneId()) |pane_id|
            state.moveBrowserToOwnTab(pane_id),
        .open_browser => state.openSidePanelBrowser(),
    }
}

fn hitAt(x: f32, y: f32) ?Hit {
    var index = hit_count;
    while (index > 0) {
        index -= 1;
        if (rectContains(hits[index].rect, x, y)) return hits[index];
    }
    return null;
}

fn addHit(hit: Hit) void {
    if (hit_count >= hits.len) return;
    hits[hit_count] = hit;
    hit_count += 1;
}

fn mouseIn(state: *runtime.AppState, rect: palette.Rect) bool {
    return rectContains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
}

fn rectContains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h;
}

fn isShiftDown() bool {
    return host.modState().shift;
}

fn intersect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(x1 - x0, 0.0), .h = @max(y1 - y0, 0.0) };
}

fn snap(rect: palette.Rect) palette.Rect {
    const x0 = @round(rect.x);
    const y0 = @round(rect.y);
    return .{ .x = x0, .y = y0, .w = @round(rect.x + rect.w) - x0, .h = @round(rect.y + rect.h) - y0 };
}

fn stableText(state: *runtime.AppState, value: []const u8) []const u8 {
    return state.palette_frame_text_arena.allocator().dupe(u8, value) catch "";
}

fn queueRect(state: *runtime.AppState, rect: palette.Rect, color: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, rect, color) catch {};
}

fn queueRounded(state: *runtime.AppState, rect: palette.Rect, color: palette.Color, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, color, radius, clip) catch {};
}

fn queueText(state: *runtime.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roleText(state.allocator, rect, stableText(state, value), color, font_size, .ui, null, clip) catch {};
}

fn queueIcon(state: *runtime.AppState, rect: palette.Rect, glyph: []const u8, color: palette.Color, font_size: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roleText(state.allocator, rect, stableText(state, glyph), color, font_size, .icon, null, clip) catch {};
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

test "side panel header keeps icon targets stable and releases keyboard ownership" {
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
        clearHeaderFocus(&state);
        resetHitCache();
        body_focused = false;
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, "panel-header", "Header", "/tmp/header", 0));
    state.project_controller.selected_index = 0;
    state.setSidePanelView(.agents);
    state.terminal_controller.focused = true;
    state.transcript_controller.palette_mouse_in_workspace = false;
    for ([_]f32{ 300, 480, 800 }) |width| {
        resetHitCache();
        const rect = palette.Rect{ .x = 900, .y = 20, .w = theme.scaledUi(width), .h = theme.scaledUi(HEADER_H_UI) };
        panel_rect = rect;
        const start = state.palette_overlay_batch.commands.items.len;
        renderHeader(&state, rect, .agents, null);
        var tabs: usize = 0;
        for (hits[0..hit_count]) |hit| {
            if (hit.kind != .view_tab) continue;
            try std.testing.expectEqual(VIEW_TABS[tabs].view, hit.view);
            try std.testing.expect(hit.rect.w > 20.0);
            try std.testing.expect(hit.rect.x + hit.rect.w <= rect.x + rect.w - theme.scaledUi(ICON_BUTTON_UI) - theme.scaledUi(HEADER_PAD_X_UI));
            tabs += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), tabs);
        var labels: usize = 0;
        var close_icons: usize = 0;
        for (state.palette_overlay_batch.commands.items[start..]) |command| {
            if (command.kind != .text) continue;
            if (command.font_role == .ui) {
                try std.testing.expectEqualStrings(VIEW_TABS[labels].label, command.text);
                labels += 1;
            } else if (command.font_role == .icon) {
                close_icons += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 4), labels);
        try std.testing.expectEqual(@as(usize, 1), close_icons); // Close button.
    }
    // Verify narrow (<1000px) uses slide-over overlay drawer and wide (>=1000px) docks.
    state.setSidePanelOpen(true);
    try std.testing.expect(split(&state, .{ .x = 0, .y = 0, .w = 760, .h = 760 }).slide_over);
    try std.testing.expect(split(&state, .{ .x = 0, .y = 0, .w = 960, .h = 760 }).slide_over);
    try std.testing.expect(!split(&state, .{ .x = 0, .y = 0, .w = 1280, .h = 760 }).slide_over);
    const enter = palette.event.KeyEvent{ .key = .f6, .mod = .{ .ctrl = true } };
    try std.testing.expect(!handleHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(handleHeaderKeyDown(&state, &enter));
    try std.testing.expectEqual(SidePanelView.agents, header_focus.?.key.view);
    // A separate Shift press must preserve focus before Shift+Tab.
    try std.testing.expect(handleHeaderKeyDown(&state, &.{ .key = .lshift, .mod = .{ .shift = true } }));
    try std.testing.expect(handleHeaderKeyDown(&state, &.{ .key = .tab, .mod = .{ .shift = true } }));
    try std.testing.expectEqual(HitKind.close, header_focus.?.key.kind);
    try std.testing.expect(handleHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expectEqual(SidePanelView.agents, header_focus.?.key.view);
    try std.testing.expect(handleHeaderKeyDown(&state, &.{ .key = .right }));
    try std.testing.expectEqual(SidePanelView.changes, header_focus.?.key.view);
    try std.testing.expect(handleHeaderKeyDown(&state, &.{ .key = .@"return" }));
    try std.testing.expectEqual(SidePanelView.changes, state.currentSidePanel().?.view);
    try std.testing.expect(handleHeaderKeyDown(&state, &.{ .key = .right }));
    try std.testing.expect(handleHeaderKeyDown(&state, &.{ .key = .space }));
    try std.testing.expectEqual(SidePanelView.files, state.currentSidePanel().?.view);
    try std.testing.expect(handleHeaderKeyDown(&state, &.{ .key = .escape }));
    try std.testing.expect(header_focus == null);
    try std.testing.expect(state.terminal_controller.focused);
    try std.testing.expect(!handleHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(handleHeaderKeyDown(&state, &enter));
    try std.testing.expect(!handleHeaderKeyDown(&state, &.{ .key = .character, .codepoint = 'x' }));
    try std.testing.expect(header_focus == null);
    try std.testing.expect(handleHeaderKeyDown(&state, &enter));
    state.setSidePanelOpen(false); // Stale, still-painted hit regions cannot capture keys.
    try std.testing.expect(!handleHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(!handleHeaderKeyDown(&state, &enter));
    state.setSidePanelOpen(true);
    try std.testing.expect(handleHeaderKeyDown(&state, &enter));
    clearHeaderFocus(&state); // Mirror primary mouse-down routing.
    try std.testing.expect(!handleHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(handleHeaderKeyDown(&state, &enter));
    resetHitCache(); // Panel stopped painting after a tab/workspace transition.
    try std.testing.expect(!handleHeaderKeyDown(&state, &.{ .key = .escape }));
    try std.testing.expect(!handleHeaderKeyDown(&state, &.{ .key = .tab }));
    try std.testing.expect(!handleHeaderKeyDown(&state, &enter));
}

const InspectorFixture = struct {
    tmp: std.testing.TmpDir,
    storage: *@import("../state/storage.zig").Storage,
    state: *runtime.AppState,

    fn init() !InspectorFixture {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &path_buffer);
        const storage = try allocator.create(@import("../state/storage.zig").Storage);
        errdefer allocator.destroy(storage);
        storage.* = try @import("../state/storage.zig").Storage.initWithPrefPath(allocator, path_buffer[0..len]);
        errdefer storage.deinit();
        const state = try allocator.create(runtime.AppState);
        errdefer allocator.destroy(state);
        state.* = try runtime.AppState.init(allocator, storage, .{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
        errdefer state.deinit();
        for (state.project_controller.projects.items) |*project| project.deinit(allocator);
        state.project_controller.projects.clearRetainingCapacity();
        for ([_][]const u8{ "verde-companions", "workspace-a", "workspace-b" }, [_][]const u8{ "Companions", "Workspace A", "Workspace B" }) |id, label| {
            try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, id, label, path_buffer[0..len], 0));
        }
        for (state.project_controller.projects.items, [_][]const u8{ "Juniper", "Agent chat A", "Agent chat B" }) |*project, title| {
            try project.threads.items[0].setTitleText(allocator, title);
            project.threads.items[0].committed = true;
        }
        state.project_controller.selected_index = 1;
        state.companion_roster = .{ .loaded = true, .count = 1 };
        const entry = &state.companion_roster.entries[0];
        entry.id.set("companion-fixture");
        entry.name.set("Juniper");
        entry.home_workspace_id.set("verde-companions");
        entry.thread_id.set(state.project_controller.projects.items[0].threads.items[0].local_thread_id);
        state.project_controller.projects.items[0].setCompanionExtraIds(&.{entry.thread_id.slice()});
        state.companion_controller.identity.name.set("Juniper");
        state.companion_controller.identity.count = 1;
        state.companion_sync.list_wanted = false;
        state.companion_sync.last_list_started_ms = std.math.maxInt(i64);
        try state.appendProjectedMessageToThread(&state.project_controller.projects.items[0].threads.items[0], .user, "You", "Keep the conversation readable and all tools easy to find.", null, &.{});
        try state.appendProjectedMessageToThread(&state.project_controller.projects.items[0].threads.items[0], .assistant, "Juniper", "Your conversation stays here. Companion pages, browser, changes, files and chat actions share the inspector.", null, &.{});
        return .{ .tmp = tmp, .storage = storage, .state = state };
    }

    fn deinit(self: *InspectorFixture) void {
        clearHeaderFocus(self.state);
        resetHitCache();
        body_focused = false;
        self.state.lifecycle.clearDirty();
        self.state.deinit();
        std.testing.allocator.destroy(self.state);
        self.storage.deinit();
        std.testing.allocator.destroy(self.storage);
        self.tmp.cleanup();
    }

    fn frame(self: *InspectorFixture, width: f32, height: f32) void {
        self.state.palette_overlay_batch.clear();
        self.state.palette_frame_text.clearRetainingCapacity();
        _ = self.state.palette_frame_text_arena.reset(.retain_capacity);
        @import("layout.zig").renderRoot(self.state, width, height);
    }
};

test "companion inspector selection follows sidebar avatar notification and return flows" {
    var fixture = try InspectorFixture.init();
    defer fixture.deinit();
    const state = fixture.state;
    const a = state.project_controller.projects.items[1].workspace_layout.focused_pane_id.?;
    const b = state.project_controller.projects.items[2].workspace_layout.focused_pane_id.?;
    try std.testing.expect(state.sidebarPaneSelected(1, a));
    // Sidebar entry uses the full-view route.
    companion.openFullView(state, 0, null);
    try std.testing.expect(state.companionMainViewActive());
    try std.testing.expectEqual(@as(usize, 1), state.sidebarProjectIndex());
    try std.testing.expect(!state.sidebarPaneSelected(1, a));
    try std.testing.expect(!state.sidebarPaneSelected(2, b));
    state.closeCompanion();
    try std.testing.expect(state.sidebarPaneSelected(1, a));
    // Switch agents, then open via the dock/avatar route.
    state.selectThreadForProject(2, 0);
    state.openCompanion();
    try std.testing.expect(state.companionMainViewActive());
    state.toggleCompanion();
    try std.testing.expect(state.sidebarPaneSelected(2, b));
    try std.testing.expect(!state.sidebarPaneSelected(1, a));
    // Attention/notification navigation addresses the same full-view route.
    state.selectThreadForProject(0, 0);
    try std.testing.expect(state.companionMainViewActive());
    state.closeCompanion();
    try std.testing.expect(state.sidebarPaneSelected(2, b));
    state.selectThreadForProject(1, 0);
    try std.testing.expect(state.sidebarPaneSelected(1, a));
}

test "companion inspector tab model keeps every destination and keyboard target" {
    var fixture = try InspectorFixture.init();
    defer fixture.deinit();
    const state = fixture.state;
    companion.openFullView(state, 0, null);
    state.setSidePanelOpen(true);
    defer theme.applyTheme(1);
    for ([_]f32{ 1, 1.25 }) |scale| {
        theme.applyTheme(scale);
        for ([_]f32{ 280, 400, 700 }) |width| {
            resetHitCache();
            companion_more_open = false;
            const rect: palette.Rect = .{ .x = 20, .y = 20, .w = width * scale, .h = theme.ui.HEADER_H * scale };
            panel_rect = rect;
            renderHeader(state, rect, .agents, null);
            var count: usize = 0;
            var saw_more = false;
            for (hits[0..hit_count]) |hit| {
                if (!isTab(hit.kind)) continue;
                count += 1;
                if (hit.kind == .companion_more) saw_more = true;
                try std.testing.expect(hit.rect.x >= rect.x and hit.rect.x + hit.rect.w <= rect.x + rect.w);
                try std.testing.expect(hit.rect.y >= rect.y and hit.rect.y + hit.rect.h <= rect.y + rect.h);
                try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(state, hit.rect.x + 2, hit.rect.y + 2));
            }
            try std.testing.expect(count >= 2);
            try std.testing.expect(saw_more);
            try std.testing.expectEqual(@as(f32, 0), companion.paneTopReserve(state, rect));
            try std.testing.expectEqual(@as(f32, 0), companion.paneReserve(state, rect));
            var enter: palette.event.KeyEvent = .{ .key = .f6, .mod = .{ .ctrl = true } };
            clearHeaderFocus(state);
            try std.testing.expect(handleHeaderKeyDown(state, &enter));
            var right: palette.event.KeyEvent = .{ .key = .right };
            var activate_key: palette.event.KeyEvent = .{ .key = .@"return" };
            for (0..count) |_| {
                try std.testing.expect(handleHeaderKeyDown(state, &right));
                const focused = headerFocusHit(state).?;
                try std.testing.expect(isTab(focused.kind));
                try std.testing.expect(handleHeaderKeyDown(state, &activate_key));
                try std.testing.expect(tabSelected(state, focused, state.currentSidePanel().?.view));
            }
        }
    }
    theme.applyTheme(1);
    companion_primary_shown = COMPANION_PRIMARY_TABS.len;
    // Overflow menu exposes Activity, Files, Rules, Decisions, and workspace-scoped Changes/Files/Browser.
    companion_more_open = false;
    activateCompanionMoreItem(state, 3); // Decisions
    try std.testing.expectEqual(companion_controller.FullTab.decisions, state.companion_controller.full_tab);
    try std.testing.expectEqualStrings("Decisions", companionMoreActiveLabel(state, .agents).?);
    activateCompanionMoreItem(state, 4); // Changes
    try std.testing.expectEqual(companion_controller.InspectorPage.workspace, state.companion_controller.inspector_page);
    try std.testing.expectEqual(SidePanelView.changes, state.currentSidePanel().?.view);
    try std.testing.expectEqualStrings("Changes", companionMoreActiveLabel(state, .changes).?);
    activateCompanionMoreItem(state, 5); // Files
    try std.testing.expectEqual(SidePanelView.files, state.currentSidePanel().?.view);
    try std.testing.expectEqualStrings("Files", companionMoreActiveLabel(state, .files).?);
    activateCompanionMoreItem(state, 6); // Browser
    try std.testing.expectEqual(SidePanelView.browser, state.currentSidePanel().?.view);
    try std.testing.expectEqualStrings("Browser", companionMoreActiveLabel(state, .browser).?);
    // Narrow < 560px workspace opens the inspector as a dismissible slide-over drawer.
    state.setSidePanelOpen(true);
    const narrow = split(state, .{ .x = 0, .y = 0, .w = 480, .h = 700 });
    try std.testing.expect(narrow.panel != null);
    try std.testing.expect(narrow.slide_over);
    try std.testing.expectEqual(@as(f32, 480), narrow.content.w);
    // Regular chat view keeps its 4 workspace view tabs unchanged.
    clearHeaderFocus(state);
    state.setSidePanelOpen(false);
    companion.openFullView(state, 0, .rules);
    try std.testing.expect(state.currentSidePanel().?.open);
    try std.testing.expectEqual(companion_controller.InspectorPage.companion, state.companion_controller.inspector_page);
    try std.testing.expectEqual(companion_controller.FullTab.rules, state.companion_controller.full_tab);
    state.project_controller.selected_index = 1;
    resetHitCache();
    renderHeader(state, .{ .w = 400, .h = 36 }, .agents, null);
    var regular_tabs: usize = 0;
    for (hits[0..hit_count]) |hit| if (isTab(hit.kind)) {
        regular_tabs += 1;
    };
    try std.testing.expectEqual(@as(usize, VIEW_TABS.len), regular_tabs);
}

// Opt-in native GPU snapshots of isolated fixtures; no app window or Live
// interaction is needed. The same font collection measures and draws text.
test "companion inspector visual fixtures wide narrow collapsed and chat actions" {
    const destination = std.c.getenv("VERDE_INSPECTOR_VISUAL_DIR") orelse return;
    const allocator = std.heap.page_allocator;
    const gfx = try palette.Graphics.init(allocator, null, .{ .fonts = .{
        .ui = .{ .memory = @embedFile("../assets/fonts/NotoSans-Regular.ttf") },
        .bold = .{ .memory = @embedFile("../assets/fonts/NotoSans-Bold.ttf") },
        .prose = .{ .memory = @embedFile("../assets/fonts/NotoSans-Regular.ttf") },
        .mono = .{ .memory = @embedFile("../assets/fonts/JetBrainsMonoNerdFont-Regular.ttf") },
        .icon = .{ .memory = @embedFile("../assets/fonts/SymbolsNerdFontMono-Regular.ttf") },
        .icon_fallback = .{ .memory = @embedFile("../assets/fonts/Codicon.ttf") },
        .symbols = .{ .memory = @embedFile("../assets/fonts/NotoSansSymbols2-Regular.ttf") },
        .symbols_alt = .{ .memory = @embedFile("../assets/fonts/NotoSansSymbols-Regular.ttf") },
    }, .font_options = .{ .io = std.testing.io } });
    defer gfx.deinit();
    @import("text_measure.zig").configure(gfx.fonts);
    defer @import("text_measure.zig").clear();
    var fixture = try InspectorFixture.init();
    defer fixture.deinit();
    const state = fixture.state;
    companion.openFullView(state, 0, .needs_you);
    defer theme.applyTheme(1);
    const scenarios = [_]struct { name: []const u8, w: u32, h: u32, open: bool, page: companion_controller.InspectorPage, scale: f32 = 1, agent: bool = false }{
        .{ .name = "after-wide-companion", .w = 1600, .h = 960, .open = true, .page = .companion },
        .{ .name = "after-wide-workspace-changes", .w = 1600, .h = 960, .open = true, .page = .workspace },
        .{ .name = "after-narrow-slideover", .w = 720, .h = 760, .open = true, .page = .companion },
        .{ .name = "after-narrow-collapsed", .w = 1000, .h = 760, .open = false, .page = .companion },
        .{ .name = "after-wide-fractional", .w = 1800, .h = 1100, .open = true, .page = .companion, .scale = 1.25 },
        .{ .name = "after-short-expanded", .w = 1100, .h = 600, .open = true, .page = .companion },
        .{ .name = "after-agent-return", .w = 1600, .h = 960, .open = false, .page = .workspace, .agent = true },
    };
    for (scenarios) |scenario| {
        theme.applyTheme(scenario.scale);
        if (scenario.agent) state.closeCompanion();
        state.setSidePanelOpen(scenario.open);
        state.companion_controller.inspector_page = scenario.page;
        fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
        // Exactly one inspector owns the space; no companion header band.
        try std.testing.expectEqual(@as(f32, 0), companion.paneTopReserve(state, .{ .w = @floatFromInt(scenario.w), .h = @floatFromInt(scenario.h) }));
        var offscreen = try palette.gpu.Offscreen.init(gfx.renderer, scenario.w, scenario.h);
        defer offscreen.deinit();
        const bg = theme.background();
        _ = try offscreen.render(&state.palette_overlay_batch, .{ .clear = paletteColor(bg) });
        const pixels = try allocator.alloc(u8, @as(usize, scenario.w) * scenario.h * 4);
        defer allocator.free(pixels);
        try offscreen.readRgba(pixels);
        const png = try palette.image_codec.encodeRgba(allocator, pixels, scenario.w, scenario.h, .{});
        defer allocator.free(png);
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}.png", .{ std.mem.span(destination), scenario.name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = png });
    }
}

test "desktop visual cohesion fixtures: ordinary, inspector, settings, companion, wide and narrow" {
    const destination = std.c.getenv("VERDE_COHESION_VISUAL_DIR") orelse return;
    const allocator = std.heap.page_allocator;
    const gfx = try palette.Graphics.init(allocator, null, .{ .fonts = .{
        .ui = .{ .memory = @embedFile("../assets/fonts/NotoSans-Regular.ttf") },
        .bold = .{ .memory = @embedFile("../assets/fonts/NotoSans-Bold.ttf") },
        .prose = .{ .memory = @embedFile("../assets/fonts/NotoSans-Regular.ttf") },
        .mono = .{ .memory = @embedFile("../assets/fonts/JetBrainsMonoNerdFont-Regular.ttf") },
        .icon = .{ .memory = @embedFile("../assets/fonts/SymbolsNerdFontMono-Regular.ttf") },
        .icon_fallback = .{ .memory = @embedFile("../assets/fonts/Codicon.ttf") },
        .symbols = .{ .memory = @embedFile("../assets/fonts/NotoSansSymbols2-Regular.ttf") },
        .symbols_alt = .{ .memory = @embedFile("../assets/fonts/NotoSansSymbols-Regular.ttf") },
    }, .font_options = .{ .io = std.testing.io } });
    defer gfx.deinit();
    @import("text_measure.zig").configure(gfx.fonts);
    defer @import("text_measure.zig").clear();
    var fixture = try InspectorFixture.init();
    defer fixture.deinit();
    const state = fixture.state;
    // Populate ordinary Workspace A with a realistic multi-turn chat so
    // non-companion workflows show transcript, tool rows, header, strip, and composer.
    const ws_a_thread = &state.project_controller.projects.items[1].threads.items[0];
    try state.appendProjectedMessageToThread(ws_a_thread, .user, "You", "Align panel headers, surfaces, borders, and controls across the desktop app.", null, &.{});
    try state.appendProjectedMessageToThread(ws_a_thread, .system, "Read · theme.zig", "packages/desktop/src/ui/theme.zig (lines 1-160)", null, &.{});
    try state.appendProjectedMessageToThread(ws_a_thread, .assistant, "Claude", "## Visual cohesion plan\n\nUnify header baselines, surface hierarchy, dividers, and focus rings across every pane.\n\n```zig\npub const HEADER_H_UI: f32 = 40.0;\n```", null, &.{});
    try state.project_controller.projects.items[1].threads.items[0].setTitleText(std.testing.allocator, "Desktop visual cohesion");
    // Ensure Workspace A has a second tab so the workspace strip shows active + inactive tabs.
    state.createThreadForProject(1);
    if (state.project_controller.projects.items[1].threads.items.len > 1) {
        try state.project_controller.projects.items[1].threads.items[1].setTitleText(std.testing.allocator, "API refactor");
        state.project_controller.projects.items[1].threads.items[1].committed = true;
    }
    state.selectThreadForProject(1, 0);

    defer theme.applyTheme(1);
    const ScenarioKind = enum { ordinary_files, ordinary_changes, ordinary_browser, companion_needs, settings_modal, new_workspace_dialog, command_palette, narrow_ordinary, narrow_companion, fractional_ordinary };
    const scenarios = [_]struct { name: []const u8, w: u32, h: u32, scale: f32 = 1.0, kind: ScenarioKind }{
        .{ .name = "wide-ordinary-chat-files", .w = 1600, .h = 960, .kind = .ordinary_files },
        .{ .name = "wide-ordinary-chat-changes", .w = 1600, .h = 960, .kind = .ordinary_changes },
        .{ .name = "wide-ordinary-chat-browser", .w = 1600, .h = 960, .kind = .ordinary_browser },
        .{ .name = "wide-companion-inspector", .w = 1600, .h = 960, .kind = .companion_needs },
        .{ .name = "wide-settings-modal", .w = 1600, .h = 960, .kind = .settings_modal },
        .{ .name = "wide-new-workspace-dialog", .w = 1600, .h = 960, .kind = .new_workspace_dialog },
        .{ .name = "wide-command-palette", .w = 1600, .h = 960, .kind = .command_palette },
        .{ .name = "fractional-ordinary-chat", .w = 1600, .h = 960, .scale = 1.25, .kind = .fractional_ordinary },
        .{ .name = "narrow-ordinary-chat", .w = 960, .h = 760, .kind = .narrow_ordinary },
        .{ .name = "narrow-companion-slideover", .w = 760, .h = 760, .kind = .narrow_companion },
    };
    for (scenarios) |scenario| {
        theme.applyTheme(scenario.scale);
        state.cancelSettingsModal();
        state.settings_controller.modal_visible = false;
        state.settings_controller.modal_closing = false;
        state.settings_controller.modal_anim_progress = 0.0;
        state.closeCommandPalette();
        state.closeCompanion();
        state.project_controller.show_creator = false;
        state.setSidebarCollapsed(false);
        state.setSidebarHidden(false);
        state.app_config.workspace_tabs = .always;
        state.selectThreadForProject(1, 0);
        switch (scenario.kind) {
            .ordinary_files => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.files);
            },
            .ordinary_changes => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.changes);
            },
            .ordinary_browser => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.browser);
            },
            .companion_needs => {
                state.app_config.workspace_tabs = .automatic;
                companion.openFullView(state, 0, .needs_you);
                state.setSidePanelOpen(true);
                state.companion_controller.inspector_page = .companion;
            },
            .settings_modal => {
                state.setSidePanelOpen(false);
                state.openSettingsModal();
                state.settings_controller.modal_anim_progress = 1.0;
            },
            .new_workspace_dialog => {
                state.setSidePanelOpen(false);
                state.project_controller.show_creator = true;
            },
            .command_palette => {
                state.setSidePanelOpen(false);
                state.openCommandPalette(null);
            },
            .narrow_ordinary => {
                state.setSidebarHidden(true);
                state.app_config.workspace_tabs = .automatic;
                state.setSidePanelOpen(false);
            },
            .narrow_companion => {
                state.app_config.workspace_tabs = .automatic;
                companion.openFullView(state, 0, .needs_you);
                state.setSidePanelOpen(true);
                state.companion_controller.inspector_page = .companion;
            },
            .fractional_ordinary => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.files);
            },
        }
        // Warm up composer layout geometry before capturing the settled frame.
        fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
        fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
        var offscreen = try palette.gpu.Offscreen.init(gfx.renderer, scenario.w, scenario.h);
        defer offscreen.deinit();
        const bg = theme.background();
        _ = try offscreen.render(&state.palette_overlay_batch, .{ .clear = paletteColor(bg) });
        const pixels = try allocator.alloc(u8, @as(usize, scenario.w) * scenario.h * 4);
        defer allocator.free(pixels);
        try offscreen.readRgba(pixels);
        const png = try palette.image_codec.encodeRgba(allocator, pixels, scenario.w, scenario.h, .{});
        defer allocator.free(png);
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}.png", .{ std.mem.span(destination), scenario.name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = png });
    }
}

test "desktop populated visual review fixtures: dark, light, narrow, fractional across primary journeys" {
    const destination = std.c.getenv("VERDE_REVIEW_V2_DIR") orelse return;
    const allocator = std.heap.page_allocator;
    const changes_ctrl = @import("../state/workspace_changes_controller.zig");
    const file_explorer = @import("../state/file_explorer.zig");
    const gfx = try palette.Graphics.init(allocator, null, .{ .fonts = .{
        .ui = .{ .memory = @embedFile("../assets/fonts/NotoSans-Regular.ttf") },
        .bold = .{ .memory = @embedFile("../assets/fonts/NotoSans-Bold.ttf") },
        .prose = .{ .memory = @embedFile("../assets/fonts/NotoSans-Regular.ttf") },
        .mono = .{ .memory = @embedFile("../assets/fonts/JetBrainsMonoNerdFont-Regular.ttf") },
        .icon = .{ .memory = @embedFile("../assets/fonts/SymbolsNerdFontMono-Regular.ttf") },
        .icon_fallback = .{ .memory = @embedFile("../assets/fonts/Codicon.ttf") },
        .symbols = .{ .memory = @embedFile("../assets/fonts/NotoSansSymbols2-Regular.ttf") },
        .symbols_alt = .{ .memory = @embedFile("../assets/fonts/NotoSansSymbols-Regular.ttf") },
    }, .font_options = .{ .io = std.testing.io } });
    defer gfx.deinit();
    @import("text_measure.zig").configure(gfx.fonts);
    defer @import("text_measure.zig").clear();
    var fixture = try InspectorFixture.init();
    defer fixture.deinit();
    const state = fixture.state;

    // 1. Populate dense ordinary workspace ("Workspace A") with multi-turn transcript,
    // tool calls, markdown, fenced code, streaming reply, and sibling threads in varied states.
    const ws_a = &state.project_controller.projects.items[1];
    const primary_thread = &ws_a.threads.items[0];
    try primary_thread.setTitleText(std.testing.allocator, "Fix Unconfirmed Steer Cards");
    try state.appendProjectedMessageToThread(primary_thread, .user, "You", "Walk the desktop UI end to end, tighten hierarchy and readability, and fix the narrow floating companion dock overlap over the Local picker.", null, &.{});
    try state.appendProjectedMessageToThread(primary_thread, .system, "Read · theme.zig", "packages/desktop/src/ui/theme.zig (lines 705-885)", null, &.{});
    try state.appendProjectedMessageToThread(primary_thread, .system, "Read · chat_panel.zig", "packages/desktop/src/ui/chat_panel.zig (lines 710-1040, 4050-4340)", null, &.{});
    try state.appendProjectedMessageToThread(primary_thread, .system, "Bash · zig build test", "311 passed; 0 skipped; 0 failed (ReleaseSafe, native_webview)", null, &.{});
    try state.appendProjectedMessageToThread(primary_thread, .assistant, "Claude", "## Desktop review findings\n\n- **Hierarchy**: Align header chrome, card elevation, and text contrast across dark and light palettes.\n- **Density**: Keep tool output compact while giving long Markdown answers comfortable measure and breathing room.\n- **Overlap**: Clear the collapsed companion dock from the composer `Local` selector at `960px` width.\n\n```zig\npub fn paneHeaderHeight(rect: palette.Rect) f32 {\n    _ = rect;\n    return @round(theme.scaledUi(theme.ui.HEADER_H));\n}\n```", null, &.{});
    try state.appendProjectedMessageToThread(primary_thread, .user, "You", "Also check Verde Light contrast on secondary controls, active tabs, and diff rows.", null, &.{});
    try state.appendProjectedMessageToThread(primary_thread, .assistant, "Claude", "Checking Verde Light surface contrast across sidebar, composer, Files, Changes, and Companion Needs you now…", null, &.{});

    // Sibling threads showing Draft, Working, and Done states in sidebar + workspace strip.
    state.createThreadForProject(1);
    if (ws_a.threads.items.len > 1) {
        try ws_a.threads.items[1].setTitleText(std.testing.allocator, "API refactor & streaming");
        ws_a.threads.items[1].committed = true;
        ws_a.threads.items[1].setDraft("Finish migrating remote host retry backoff before release");
        ws_a.threads.items[1].send_state.status = .pending;
        ws_a.threads.items[1].send_state.started_at_ms = @import("platform_runtime").unixTimestampMs() - 135_000;
    }
    state.createThreadForProject(1);
    if (ws_a.threads.items.len > 2) {
        try ws_a.threads.items[2].setTitleText(std.testing.allocator, "Review Light theme contrast");
        ws_a.threads.items[2].committed = true;
        ws_a.threads.items[2].completion_pending = true;
    }
    state.selectThreadForProject(1, 0);

    // 2. Populate Companion ("Juniper") with realistic Needs you cards & Crew entries.
    state.companion_controller.card_count = 2;
    state.companion_controller.cards[0] = .{
        .kind = .approval,
        .id = .{},
        .companion_id = .{},
        .title = .{},
        .summary = .{},
    };
    state.companion_controller.cards[0].id.set("card-approval-1");
    state.companion_controller.cards[0].companion_id.set("companion-fixture");
    state.companion_controller.cards[0].title.set("Approve shell command");
    state.companion_controller.cards[0].summary.set("git push origin release/v0.14 --tags && mise run verify-install");
    state.companion_controller.cards[0].ref2.set(primary_thread.local_thread_id);
    state.companion_controller.cards[0].turn_id.set("turn-approval-1");
    state.companion_controller.cards[0].call_id.set("call-approval-1");

    state.companion_controller.cards[1] = .{ .kind = .blocked };
    state.companion_controller.cards[1].id.set("card-blocked-1");
    state.companion_controller.cards[1].companion_id.set("companion-fixture");
    state.companion_controller.cards[1].title.set("Release build failed");
    state.companion_controller.cards[1].summary.set("Android signing keystore expired on CI runner; update credentials or retry locally.");
    state.companion_controller.cards[1].ref2.set(ws_a.threads.items[1].local_thread_id);
    state.companion_controller.needs_approval = true;
    state.companion_roster.entries[0].needs_you = 2;

    // 3. Populate Workspace A Changes inspector with realistic repo + diff stats + filter chips.
    const changes_json = try std.fmt.allocPrint(
        allocator,
        "{{\"workspace_id\":\"{s}\",\"revision\":4,\"repos\":[{{\"root\":\"/home/volt/development/verde_workspace/verde\",\"name\":\"verde\",\"branch\":\"master\",\"default_branch\":\"master\",\"is_default_branch\":true,\"files\":[{{\"path\":\"packages/desktop/src/ui/theme.zig\",\"status\":\"modified\",\"ownership\":\"mine\",\"owners\":[{{\"local_thread_id\":\"{s}\",\"title\":\"Fix Unconfirmed Steer Cards\"}}],\"additions\":84,\"deletions\":12}},{{\"path\":\"packages/desktop/src/ui/chat_panel.zig\",\"status\":\"modified\",\"ownership\":\"mine\",\"owners\":[{{\"local_thread_id\":\"{s}\",\"title\":\"Fix Unconfirmed Steer Cards\"}}],\"additions\":42,\"deletions\":19}},{{\"path\":\"packages/desktop/src/ui/side_panel.zig\",\"status\":\"modified\",\"ownership\":\"mine\",\"owners\":[{{\"local_thread_id\":\"{s}\",\"title\":\"Fix Unconfirmed Steer Cards\"}}],\"additions\":36,\"deletions\":8}},{{\"path\":\"packages/desktop/src/ui/sidebar.zig\",\"status\":\"modified\",\"ownership\":\"unassigned\",\"additions\":27,\"deletions\":11}},{{\"path\":\"packages/desktop/src/ui/companion.zig\",\"status\":\"modified\",\"ownership\":\"unassigned\",\"additions\":18,\"deletions\":9}},{{\"path\":\"docs/desktop-visual-review.md\",\"status\":\"added\",\"untracked\":true,\"ownership\":\"unassigned\",\"additions\":114,\"deletions\":0}}]}}]}}",
        .{ ws_a.id, primary_thread.local_thread_id, primary_thread.local_thread_id, primary_thread.local_thread_id },
    );
    defer allocator.free(changes_json);
    const parsed_changes = try std.json.parseFromSlice(changes_ctrl.WorkspaceResult, std.heap.page_allocator, changes_json, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    state.workspace_changes.workspace_id = try std.heap.page_allocator.dupe(u8, ws_a.id);
    state.workspace_changes.data = parsed_changes;
    state.workspace_changes.chips = try changes_ctrl.collectChips(std.heap.page_allocator, parsed_changes.value);
    state.workspace_changes.data_serial = 1;
    state.workspace_changes.loading = false;
    state.workspace_changes.shown = true;

    // 4. Populate Workspace A Files explorer with realistic expanded roots & entries.
    {
        var roots_entry = @import("../state/file_viewer_controller.zig").RootsEntry{
            .workspace_id = try std.heap.page_allocator.dupe(u8, ws_a.id),
            .status = .ready,
        };
        const root_alloc = roots_entry.arena.allocator();
        const roots_slice = try root_alloc.alloc(file_explorer.Root, 1);
        roots_slice[0] = .{
            .id = try root_alloc.dupe(u8, "home"),
            .name = try root_alloc.dupe(u8, "verde_workspace"),
            .path = try root_alloc.dupe(u8, "/home/volt/development/verde_workspace"),
        };
        roots_entry.roots = roots_slice;
        try state.file_viewer.roots.append(std.heap.page_allocator, roots_entry);

        const explorer = try file_explorer.Explorer.create(ws_a.id);
        try state.file_viewer.explorers.append(std.heap.page_allocator, explorer);
        explorer.initialized = true;
        var root_key: std.ArrayList(u8) = .empty;
        defer root_key.deinit(allocator);
        try file_explorer.makeKey(&root_key, "home", "");
        try explorer.setExpanded(root_key.items, true);
        var root_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const ra = root_arena.allocator();
        const root_entries = try ra.alloc(file_explorer.Entry, 6);
        root_entries[0] = .{ .name = try ra.dupe(u8, "packages"), .path = try ra.dupe(u8, "packages"), .kind = .directory };
        root_entries[1] = .{ .name = try ra.dupe(u8, "docs"), .path = try ra.dupe(u8, "docs"), .kind = .directory };
        root_entries[2] = .{ .name = try ra.dupe(u8, "AGENTS.md"), .path = try ra.dupe(u8, "AGENTS.md"), .kind = .file, .size = 4820 };
        root_entries[3] = .{ .name = try ra.dupe(u8, "build.zig"), .path = try ra.dupe(u8, "build.zig"), .kind = .file, .size = 9140 };
        root_entries[4] = .{ .name = try ra.dupe(u8, "mise.toml"), .path = try ra.dupe(u8, "mise.toml"), .kind = .file, .size = 2210 };
        root_entries[5] = .{ .name = try ra.dupe(u8, ".zig-cache"), .path = try ra.dupe(u8, ".zig-cache"), .kind = .directory, .ignored = true };
        try explorer.applyListing(root_key.items, &root_arena, root_entries, false, std.math.maxInt(i64) - 10_000);

        var pkg_key: std.ArrayList(u8) = .empty;
        defer pkg_key.deinit(allocator);
        try file_explorer.makeKey(&pkg_key, "home", "packages");
        try explorer.setExpanded(pkg_key.items, true);
        var pkg_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const pa = pkg_arena.allocator();
        const pkg_entries = try pa.alloc(file_explorer.Entry, 4);
        pkg_entries[0] = .{ .name = try pa.dupe(u8, "desktop"), .path = try pa.dupe(u8, "packages/desktop"), .kind = .directory };
        pkg_entries[1] = .{ .name = try pa.dupe(u8, "palette"), .path = try pa.dupe(u8, "packages/palette"), .kind = .directory };
        pkg_entries[2] = .{ .name = try pa.dupe(u8, "daemon"), .path = try pa.dupe(u8, "packages/daemon"), .kind = .directory };
        pkg_entries[3] = .{ .name = try pa.dupe(u8, "client_core"), .path = try pa.dupe(u8, "packages/client_core"), .kind = .directory };
        try explorer.applyListing(pkg_key.items, &pkg_arena, pkg_entries, false, std.math.maxInt(i64) - 10_000);
        try explorer.flatten(state.fileViewerRoots());
    }

    defer {
        theme.applyConfigTheme(allocator, .{ .source = .verde_dark });
        theme.applyTheme(1.0);
    }
    const ScenarioKind = enum {
        dark_chat_changes,
        light_chat_files,
        light_chat_changes,
        dark_companion_needs,
        light_companion_needs,
        dark_companion_ws_changes,
        dark_settings,
        light_settings,
        dark_palette,
        light_palette,
        fractional_dark_chat_changes,
        narrow_dark_ordinary,
        narrow_dark_companion_slideover,
    };
    const scenarios = [_]struct {
        name: []const u8,
        w: u32,
        h: u32,
        scale: f32 = 1.0,
        theme_source: theme.ThemeSource = .verde_dark,
        kind: ScenarioKind,
    }{
        .{ .name = "01-wide-dark-chat-changes", .w = 1600, .h = 960, .kind = .dark_chat_changes },
        .{ .name = "02-wide-light-chat-files", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .light_chat_files },
        .{ .name = "03-wide-light-chat-changes", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .light_chat_changes },
        .{ .name = "04-wide-dark-companion-needs", .w = 1600, .h = 960, .kind = .dark_companion_needs },
        .{ .name = "05-wide-light-companion-needs", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .light_companion_needs },
        .{ .name = "06-wide-dark-companion-workspace-changes", .w = 1600, .h = 960, .kind = .dark_companion_ws_changes },
        .{ .name = "07-wide-dark-settings", .w = 1600, .h = 960, .kind = .dark_settings },
        .{ .name = "08-wide-light-settings", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .light_settings },
        .{ .name = "09-wide-dark-command-palette", .w = 1600, .h = 960, .kind = .dark_palette },
        .{ .name = "10-wide-light-command-palette", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .light_palette },
        .{ .name = "11-fractional-125-dark-chat-changes", .w = 1600, .h = 960, .scale = 1.25, .kind = .fractional_dark_chat_changes },
        .{ .name = "12-narrow-dark-ordinary-overlap", .w = 960, .h = 760, .kind = .narrow_dark_ordinary },
        .{ .name = "13-narrow-dark-companion-slideover", .w = 760, .h = 760, .kind = .narrow_dark_companion_slideover },
    };
    for (scenarios) |scenario| {
        theme.applyConfigTheme(allocator, .{ .source = scenario.theme_source });
        theme.applyTheme(scenario.scale);
        state.cancelSettingsModal();
        state.settings_controller.modal_visible = false;
        state.settings_controller.modal_closing = false;
        state.settings_controller.modal_anim_progress = 0.0;
        state.closeCommandPalette();
        state.closeCompanion();
        state.project_controller.show_creator = false;
        state.setSidebarCollapsed(false);
        state.setSidebarHidden(false);
        state.app_config.workspace_tabs = .always;
        state.selectThreadForProject(1, 0);
        switch (scenario.kind) {
            .dark_chat_changes, .light_chat_changes, .fractional_dark_chat_changes => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.changes);
            },
            .light_chat_files => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.files);
            },
            .dark_companion_needs, .light_companion_needs => {
                state.app_config.workspace_tabs = .automatic;
                companion.openFullView(state, 0, .needs_you);
                state.setSidePanelOpen(true);
                state.companion_controller.inspector_page = .companion;
            },
            .dark_companion_ws_changes => {
                state.app_config.workspace_tabs = .automatic;
                companion.openFullView(state, 0, .needs_you);
                state.setSidePanelOpen(true);
                state.companion_controller.inspector_page = .workspace;
                state.setSidePanelView(.changes);
            },
            .dark_settings, .light_settings => {
                state.setSidePanelOpen(false);
                state.openSettingsModal();
                state.settings_controller.modal_anim_progress = 1.0;
            },
            .dark_palette, .light_palette => {
                state.setSidePanelOpen(false);
                state.openCommandPalette(null);
            },
            .narrow_dark_ordinary => {
                state.setSidebarHidden(true);
                state.app_config.workspace_tabs = .automatic;
                state.setSidePanelOpen(false);
            },
            .narrow_dark_companion_slideover => {
                state.app_config.workspace_tabs = .automatic;
                companion.openFullView(state, 0, .needs_you);
                state.setSidePanelOpen(true);
                state.companion_controller.inspector_page = .companion;
            },
        }
        fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
        fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
        var offscreen = try palette.gpu.Offscreen.init(gfx.renderer, scenario.w, scenario.h);
        defer offscreen.deinit();
        const bg = theme.background();
        _ = try offscreen.render(&state.palette_overlay_batch, .{ .clear = paletteColor(bg) });
        const pixels = try allocator.alloc(u8, @as(usize, scenario.w) * scenario.h * 4);
        defer allocator.free(pixels);
        try offscreen.readRgba(pixels);
        const png = try palette.image_codec.encodeRgba(allocator, pixels, scenario.w, scenario.h, .{});
        defer allocator.free(png);
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}.png", .{ std.mem.span(destination), scenario.name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = png });
    }
}

test "floating companion dock never overlaps composer runtime pill at narrow widths" {
    var fixture = try InspectorFixture.init();
    defer fixture.deinit();
    const state = fixture.state;
    defer theme.applyTheme(1.0);
    theme.applyTheme(1.0);
    state.setSidebarHidden(true);
    state.setSidePanelOpen(false);
    state.closeCompanion();
    state.selectThreadForProject(1, 0);
    // In default top-bar navigation mode, Companion lives cleanly in the top
    // bar so no floating corner bubble overlaps the composer.
    try std.testing.expect(!companion.floatingDockVisible(state));
    // Even when workspace_tabs is explicitly disabled (fallback floating dock),
    // the composer's trailing runtime pill stays cleanly clear of the dock.
    state.app_config.workspace_tabs = .disabled;
    for ([_]f32{ 960.0, 760.0 }) |width| {
        fixture.frame(width, 760.0);
        fixture.frame(width, 760.0);
        const dock = companion.occupiedRect(state, width, 760.0).?;
        const runtime_rect = state.composer_controller.composer.runtimeRect();
        try std.testing.expect(runtime_rect.w > 20.0);
        try std.testing.expect(runtime_rect.x + runtime_rect.w <= dock.x - 4.0);
        // Directory pill must never mislabel an ordinary workspace as "Companions".
        try std.testing.expect(!std.mem.eql(u8, state.composer_controller.composer.directory_label_buffer.items, "Companions"));
    }
}

test "desktop top-bar default workflow captures: wide, light, switcher, companion, overflow, narrow, fractional" {
    const destination = std.c.getenv("VERDE_TOPNAV_VISUAL_DIR") orelse return;
    const allocator = std.heap.page_allocator;
    const changes_ctrl = @import("../state/workspace_changes_controller.zig");
    const file_explorer = @import("../state/file_explorer.zig");
    const gfx = try palette.Graphics.init(allocator, null, .{ .fonts = .{
        .ui = .{ .memory = @embedFile("../assets/fonts/NotoSans-Regular.ttf") },
        .bold = .{ .memory = @embedFile("../assets/fonts/NotoSans-Bold.ttf") },
        .prose = .{ .memory = @embedFile("../assets/fonts/NotoSans-Regular.ttf") },
        .mono = .{ .memory = @embedFile("../assets/fonts/JetBrainsMonoNerdFont-Regular.ttf") },
        .icon = .{ .memory = @embedFile("../assets/fonts/SymbolsNerdFontMono-Regular.ttf") },
        .icon_fallback = .{ .memory = @embedFile("../assets/fonts/Codicon.ttf") },
        .symbols = .{ .memory = @embedFile("../assets/fonts/NotoSansSymbols2-Regular.ttf") },
        .symbols_alt = .{ .memory = @embedFile("../assets/fonts/NotoSansSymbols-Regular.ttf") },
    }, .font_options = .{ .io = std.testing.io } });
    defer gfx.deinit();
    @import("text_measure.zig").configure(gfx.fonts);
    defer @import("text_measure.zig").clear();
    var fixture = try InspectorFixture.init();
    defer fixture.deinit();
    const state = fixture.state;
    // The real Verde mark, as the app uploads it (the fixture skips textures).
    {
        const logo = try @import("../media/stb_image.zig").loadFromMemory(@import("../state.zig").VERDE_LOGO_BYTES);
        defer logo.deinit();
        const logo_id: u32 = 0x7E_0001;
        try gfx.uploadTexture(logo_id, @intCast(logo.width), @intCast(logo.height), .rgba8, logo.pixels[0 .. @as(usize, @intCast(logo.width)) * @as(usize, @intCast(logo.height)) * 4]);
        state.logo_texture = .{ .texture_id = logo_id, .width = logo.width, .height = logo.height, .valid = true, .backend = .external };
    }

    // Populate Workspace A with realistic everyday chat, sibling tabs (working, done, draft),
    // populated Changes, populated Files, and Companion Needs-you cards.
    const ws_a = &state.project_controller.projects.items[1];
    const primary_thread = &ws_a.threads.items[0];
    try primary_thread.setTitleText(std.testing.allocator, "Fix Unconfirmed Steer Cards");
    try state.appendProjectedMessageToThread(primary_thread, .user, "You", "Move primary Herdr-style navigation across the top bar by default so core switching works cleanly with the sidebar closed.", null, &.{});
    try state.appendProjectedMessageToThread(primary_thread, .system, "Shell", "zig build test --release=safe\n314 passed; 0 skipped; 0 failed (ReleaseSafe, native_webview)", null, &.{});
    try state.appendProjectedMessageToThread(primary_thread, .assistant, "Claude", "## Top-bar navigation ready\n\n- **Workspace switching**: `[Workspace A ▾]` in the top bar opens the switcher popover directly beneath it (`Alt+1..9`).\n- **Herdr tabs & overflow**: Active tabs, draft cues, `+` chat, and `>_` terminal stay reachable at wide and narrow widths.\n- **Companion & utilities**: Search, `Juniper` (with Needs-you count), Settings, and Right Inspector sit in one calm top strip.\n\n```zig\npub const STRIP_H: f32 = 38.0;\n```", null, &.{});

    state.createThreadForProject(1);
    if (ws_a.threads.items.len > 1) {
        try ws_a.threads.items[1].setTitleText(std.testing.allocator, "API refactor & streaming");
        ws_a.threads.items[1].committed = true;
        ws_a.threads.items[1].setDraft("Finish migrating remote host retry backoff before release");
        ws_a.threads.items[1].send_state.status = .pending;
        ws_a.threads.items[1].send_state.started_at_ms = @import("platform_runtime").unixTimestampMs() - 135_000;
    }
    state.createThreadForProject(1);
    if (ws_a.threads.items.len > 2) {
        try ws_a.threads.items[2].setTitleText(std.testing.allocator, "Review Light theme contrast");
        ws_a.threads.items[2].committed = true;
        ws_a.threads.items[2].completion_pending = true;
    }
    state.selectThreadForProject(1, 0);

    // Companion Needs-you cards.
    state.companion_controller.card_count = 2;
    state.companion_controller.cards[0] = .{ .kind = .approval };
    state.companion_controller.cards[0].id.set("card-approval-1");
    state.companion_controller.cards[0].companion_id.set("companion-fixture");
    state.companion_controller.cards[0].title.set("Approve shell command");
    state.companion_controller.cards[0].summary.set("git push origin release/v0.14 --tags && mise run verify-install");
    state.companion_controller.cards[0].ref2.set(ws_a.threads.items[0].local_thread_id);
    state.companion_controller.cards[0].turn_id.set("turn-approval-1");
    state.companion_controller.cards[0].call_id.set("call-approval-1");

    state.companion_controller.cards[1] = .{ .kind = .blocked };
    state.companion_controller.cards[1].id.set("card-blocked-1");
    state.companion_controller.cards[1].companion_id.set("companion-fixture");
    state.companion_controller.cards[1].title.set("Release build failed");
    state.companion_controller.cards[1].summary.set("Android signing keystore expired on CI runner; update credentials or retry locally.");
    state.companion_controller.cards[1].ref2.set(ws_a.threads.items[1].local_thread_id);
    state.companion_controller.needs_approval = true;
    state.companion_roster.entries[0].needs_you = 2;

    // Populated Changes.
    const changes_json = try std.fmt.allocPrint(
        allocator,
        "{{\"workspace_id\":\"{s}\",\"revision\":4,\"repos\":[{{\"root\":\"/home/volt/development/verde_workspace/verde\",\"name\":\"verde\",\"branch\":\"master\",\"default_branch\":\"master\",\"is_default_branch\":true,\"files\":[{{\"path\":\"packages/desktop/src/ui/workspace_strip.zig\",\"status\":\"modified\",\"ownership\":\"mine\",\"owners\":[{{\"local_thread_id\":\"{s}\",\"title\":\"Fix Unconfirmed Steer Cards\"}}],\"additions\":248,\"deletions\":42}},{{\"path\":\"packages/desktop/src/ui/command_palette.zig\",\"status\":\"modified\",\"ownership\":\"mine\",\"owners\":[{{\"local_thread_id\":\"{s}\",\"title\":\"Fix Unconfirmed Steer Cards\"}}],\"additions\":18,\"deletions\":4}},{{\"path\":\"packages/desktop/src/ui/theme.zig\",\"status\":\"modified\",\"ownership\":\"unassigned\",\"additions\":4,\"deletions\":2}},{{\"path\":\"packages/desktop/src/app/config.zig\",\"status\":\"modified\",\"ownership\":\"unassigned\",\"additions\":2,\"deletions\":2}}]}}]}}",
        .{ ws_a.id, ws_a.threads.items[0].local_thread_id, ws_a.threads.items[0].local_thread_id },
    );
    defer allocator.free(changes_json);
    const parsed_changes = try std.json.parseFromSlice(changes_ctrl.WorkspaceResult, std.heap.page_allocator, changes_json, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    state.workspace_changes.workspace_id = try std.heap.page_allocator.dupe(u8, ws_a.id);
    state.workspace_changes.data = parsed_changes;
    state.workspace_changes.chips = try changes_ctrl.collectChips(std.heap.page_allocator, parsed_changes.value);
    state.workspace_changes.data_serial = 1;
    state.workspace_changes.loading = false;
    state.workspace_changes.shown = true;

    // Populated Files.
    {
        var roots_entry = @import("../state/file_viewer_controller.zig").RootsEntry{
            .workspace_id = try std.heap.page_allocator.dupe(u8, ws_a.id),
            .status = .ready,
        };
        const root_alloc = roots_entry.arena.allocator();
        const roots_slice = try root_alloc.alloc(file_explorer.Root, 1);
        roots_slice[0] = .{
            .id = try root_alloc.dupe(u8, "home"),
            .name = try root_alloc.dupe(u8, "verde_workspace"),
            .path = try root_alloc.dupe(u8, "/home/volt/development/verde_workspace"),
        };
        roots_entry.roots = roots_slice;
        try state.file_viewer.roots.append(std.heap.page_allocator, roots_entry);

        const explorer = try file_explorer.Explorer.create(ws_a.id);
        try state.file_viewer.explorers.append(std.heap.page_allocator, explorer);
        explorer.initialized = true;
        var root_key: std.ArrayList(u8) = .empty;
        defer root_key.deinit(allocator);
        try file_explorer.makeKey(&root_key, "home", "");
        try explorer.setExpanded(root_key.items, true);
        var root_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const ra = root_arena.allocator();
        const root_entries = try ra.alloc(file_explorer.Entry, 5);
        root_entries[0] = .{ .name = try ra.dupe(u8, "packages"), .path = try ra.dupe(u8, "packages"), .kind = .directory };
        root_entries[1] = .{ .name = try ra.dupe(u8, "docs"), .path = try ra.dupe(u8, "docs"), .kind = .directory };
        root_entries[2] = .{ .name = try ra.dupe(u8, "AGENTS.md"), .path = try ra.dupe(u8, "AGENTS.md"), .kind = .file, .size = 4820 };
        root_entries[3] = .{ .name = try ra.dupe(u8, "build.zig"), .path = try ra.dupe(u8, "build.zig"), .kind = .file, .size = 9140 };
        root_entries[4] = .{ .name = try ra.dupe(u8, "mise.toml"), .path = try ra.dupe(u8, "mise.toml"), .kind = .file, .size = 2210 };
        try explorer.applyListing(root_key.items, &root_arena, root_entries, false, std.math.maxInt(i64) - 10_000);
        try explorer.flatten(state.fileViewerRoots());
    }

    // Pin the completed thread ("Review Light theme contrast") so open-sidebar
    // captures show Pinned completed work + Active in-flight work + Done (collapsed/expanded).
    state.setSidebarThreadPinned(ws_a.id, ws_a.threads.items[2].local_thread_id, true);

    defer {
        @import("workspace_strip.zig").setKeyboardFocusForTest(null);
        @import("sidebar.zig").setChatDragForTest(state, null, 0, 0);
        @import("sidebar.zig").setDoneSectionExpanded(false);
        theme.applyConfigTheme(allocator, .{ .source = .verde_dark });
        theme.applyTheme(1.0);
        theme.setFontSize(theme.DEFAULT_FONT_SIZE);
    }

    const ScenarioKind = enum {
        wide_dark_closed,
        wide_dark_open_done_collapsed,
        wide_dark_open_done_expanded,
        wide_light_closed_files,
        wide_light_open_done_collapsed,
        wide_dark_switcher,
        wide_dark_companion,
        wide_light_companion,
        fractional_dark_open,
        narrow_960_overflow,
        narrow_760_companion_slideover,
        narrow_760_light_companion_slideover,
        busy_dark_open,
        busy_light_open,
        wide_dark_font26,
        narrow_960_changes_drawer,
        auto_open,
        always_open_companion,
        auto_open_companion,
        always_open_1280_overflow,
        always_open_960_overflow,
        always_open_toggle_focus,
        always_drag_chat_onto_tab,
        always_few_tabs_new_tab_label,
        file_split_beside_chat,
        file_editing_unsaved,
        file_close_prompt,
        file_conflict,
        file_split_below,
        tab_context_menu,
        file_open_menu,
        file_editing_light,
        sidebar_companions_two,
        sidebar_short_lists,
    };
    const scenarios = [_]struct {
        name: []const u8,
        w: u32,
        h: u32,
        scale: f32 = 1.0,
        font_size: f32 = theme.DEFAULT_FONT_SIZE,
        theme_source: theme.ThemeSource = .verde_dark,
        kind: ScenarioKind,
    }{
        .{ .name = "01-wide-dark-sidebar-closed", .w = 1600, .h = 960, .kind = .wide_dark_closed },
        .{ .name = "02-wide-dark-sidebar-open-done-collapsed", .w = 1600, .h = 960, .kind = .wide_dark_open_done_collapsed },
        .{ .name = "03-wide-dark-sidebar-open-done-expanded", .w = 1600, .h = 960, .kind = .wide_dark_open_done_expanded },
        .{ .name = "04-wide-light-sidebar-closed", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .wide_light_closed_files },
        .{ .name = "05-wide-light-sidebar-open-done-collapsed", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .wide_light_open_done_collapsed },
        .{ .name = "06-wide-dark-workspace-switcher", .w = 1600, .h = 960, .kind = .wide_dark_switcher },
        .{ .name = "07-wide-dark-companion-needs", .w = 1600, .h = 960, .kind = .wide_dark_companion },
        .{ .name = "08-wide-light-companion-needs", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .wide_light_companion },
        .{ .name = "09-fractional-125-dark-sidebar-open", .w = 1600, .h = 960, .scale = 1.25, .kind = .fractional_dark_open },
        .{ .name = "10-narrow-960-dark-overflow", .w = 960, .h = 760, .kind = .narrow_960_overflow },
        .{ .name = "11-narrow-760-dark-companion-slideover", .w = 760, .h = 760, .kind = .narrow_760_companion_slideover },
        .{ .name = "12-narrow-760-light-companion-slideover", .w = 760, .h = 760, .theme_source = .verde_light, .kind = .narrow_760_light_companion_slideover },
        .{ .name = "13-busy-dark-sidebar-open", .w = 1600, .h = 960, .kind = .busy_dark_open },
        .{ .name = "14-busy-light-sidebar-open", .w = 1600, .h = 960, .theme_source = .verde_light, .kind = .busy_light_open },
        .{ .name = "15-wide-dark-font26-changes", .w = 1600, .h = 960, .font_size = 26.0, .kind = .wide_dark_font26 },
        .{ .name = "16-narrow-960-dark-changes-drawer", .w = 960, .h = 760, .kind = .narrow_960_changes_drawer },
        // Tabs Auto vs Always with the sidebar open: the rail must sit at the
        // same left inset and the toggle must rest neutral in both modes.
        .{ .name = "17-auto-sidebar-open", .w = 1600, .h = 960, .kind = .auto_open },
        .{ .name = "18-always-sidebar-open-companion", .w = 1600, .h = 960, .kind = .always_open_companion },
        .{ .name = "19-auto-sidebar-open-companion", .w = 1600, .h = 960, .kind = .auto_open_companion },
        .{ .name = "20-always-1280-sidebar-open-overflow", .w = 1280, .h = 800, .kind = .always_open_1280_overflow },
        .{ .name = "21-always-960-sidebar-open-overflow", .w = 960, .h = 760, .kind = .always_open_960_overflow },
        .{ .name = "22-always-sidebar-open-toggle-keyboard-focus", .w = 1280, .h = 800, .kind = .always_open_toggle_focus },
        .{ .name = "23-always-drag-chat-onto-tab", .w = 1600, .h = 960, .kind = .always_drag_chat_onto_tab },
        .{ .name = "24-always-few-tabs-new-tab-label", .w = 1600, .h = 960, .kind = .always_few_tabs_new_tab_label },
        .{ .name = "25-file-split-beside-chat-preview", .w = 1600, .h = 960, .kind = .file_split_beside_chat },
        .{ .name = "26-file-editing-unsaved", .w = 1600, .h = 960, .kind = .file_editing_unsaved },
        .{ .name = "27-file-close-prompt", .w = 1600, .h = 960, .kind = .file_close_prompt },
        .{ .name = "28-file-save-conflict", .w = 1600, .h = 960, .kind = .file_conflict },
        .{ .name = "29-file-split-below-in-tab", .w = 1600, .h = 960, .kind = .file_split_below },
        .{ .name = "30-tab-context-menu", .w = 1600, .h = 960, .kind = .tab_context_menu },
        .{ .name = "31-explorer-file-open-menu", .w = 1600, .h = 960, .kind = .file_open_menu },
        .{ .name = "32-light-file-editing-1280", .w = 1280, .h = 800, .theme_source = .verde_light, .kind = .file_editing_light },
        .{ .name = "33-sidebar-companions-two", .w = 1600, .h = 960, .kind = .sidebar_companions_two },
        .{ .name = "34-short-window-lists-scroll-independently", .w = 1280, .h = 560, .kind = .sidebar_short_lists },
    };
    const viewer_ctrl = @import("../state/file_viewer_controller.zig");
    viewer_ctrl.test_hold_requests = true;
    defer {
        @import("sidebar.zig").resetListScrollForTest();
        viewer_ctrl.test_hold_requests = false;
        viewer_ctrl.testResetRequests();
        state.closeSidebarContextMenu();
    }
    const editor_path = "/home/volt/development/verde_workspace/verde/packages/desktop/src/state/file_editor.zig";
    const build_path = "/home/volt/development/verde_workspace/verde/packages/desktop/src/state/workspace_tabs.zig";
    const fixture_sha: [64]u8 = @splat('e');
    var editor_pane: ?runtime.WorkspacePaneId = null;
    var added_overflow_tabs = false;
    var added_busy_sessions = false;
    for (scenarios) |scenario| {
        theme.applyConfigTheme(allocator, .{ .source = scenario.theme_source });
        theme.applyTheme(scenario.scale);
        theme.setFontSize(scenario.font_size);
        state.cancelSettingsModal();
        state.settings_controller.modal_visible = false;
        state.settings_controller.modal_closing = false;
        state.settings_controller.modal_anim_progress = 0.0;
        state.closeCommandPalette();
        state.closeCompanion();
        state.project_controller.show_creator = false;
        state.app_config.workspace_tabs = .always;
        state.app_config.reduced_motion.chrome = true;
        const sidebar_open = switch (scenario.kind) {
            .wide_dark_open_done_collapsed, .wide_dark_open_done_expanded, .wide_light_open_done_collapsed, .fractional_dark_open, .busy_dark_open, .busy_light_open => true,
            .auto_open, .always_open_companion, .auto_open_companion, .always_open_1280_overflow, .always_open_960_overflow, .always_open_toggle_focus, .always_drag_chat_onto_tab, .always_few_tabs_new_tab_label => true,
            .file_split_beside_chat, .file_editing_unsaved, .file_close_prompt, .file_conflict, .file_split_below, .tab_context_menu, .file_open_menu, .file_editing_light, .sidebar_companions_two, .sidebar_short_lists => true,
            else => false,
        };
        if (scenario.kind == .auto_open or scenario.kind == .auto_open_companion) state.app_config.workspace_tabs = .automatic;
        state.setSidebarHidden(!sidebar_open);
        @import("sidebar.zig").setDoneSectionExpanded(scenario.kind == .wide_dark_open_done_expanded or scenario.kind == .sidebar_short_lists);
        @import("layout.zig").snapSidebarAnimationForTest();
        state.selectThreadForProject(1, 0);
        if (scenario.kind == .narrow_960_overflow and !added_overflow_tabs) {
            added_overflow_tabs = true;
            for ([_][]const u8{ "Daemon lease queue", "Settings modal contrast", "Remote host reconnect", "Mobile sync polish" }) |extra_title| {
                state.createThreadForProject(1);
                const idx = state.project_controller.projects.items[1].threads.items.len - 1;
                try state.project_controller.projects.items[1].threads.items[idx].setTitleText(std.testing.allocator, extra_title);
                state.project_controller.projects.items[1].threads.items[idx].committed = true;
            }
            state.selectThreadForProject(1, 0);
        }
        if ((scenario.kind == .busy_dark_open or scenario.kind == .busy_light_open) and !added_busy_sessions) {
            added_busy_sessions = true;
            const now_ms = @import("platform_runtime").unixTimestampMs();
            // Activate 3 additional working chats in Workspace A + 2 in Workspace B for a 6-active busy sidebar.
            for ([_]struct { idx: usize, ago_ms: i64 }{
                .{ .idx = 3, .ago_ms = 48_000 },
                .{ .idx = 4, .ago_ms = 245_000 },
                .{ .idx = 5, .ago_ms = 760_000 },
            }) |entry| {
                if (entry.idx < state.project_controller.projects.items[1].threads.items.len) {
                    state.project_controller.projects.items[1].threads.items[entry.idx].send_state.status = .pending;
                    state.project_controller.projects.items[1].threads.items[entry.idx].send_state.started_at_ms = now_ms - entry.ago_ms;
                }
            }
            for ([_]struct { title: []const u8, ago_ms: i64 }{
                .{ .title = "iOS TestFlight archive", .ago_ms = 92_000 },
                .{ .title = "Android keystore rotation", .ago_ms = 410_000 },
            }) |b_task| {
                const ti = try state.project_controller.projects.items[2].addThread(std.testing.allocator);
                try state.project_controller.projects.items[2].threads.items[ti].setTitleText(std.testing.allocator, b_task.title);
                state.project_controller.projects.items[2].threads.items[ti].committed = true;
                state.project_controller.projects.items[2].threads.items[ti].send_state.status = .pending;
                state.project_controller.projects.items[2].threads.items[ti].send_state.started_at_ms = now_ms - b_task.ago_ms;
            }
            state.selectThreadForProject(1, 0);
        }
        switch (scenario.kind) {
            .wide_dark_closed, .wide_dark_open_done_collapsed, .wide_dark_open_done_expanded, .fractional_dark_open, .busy_dark_open, .busy_light_open, .wide_dark_font26, .narrow_960_changes_drawer => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.changes);
            },
            .wide_light_closed_files, .wide_light_open_done_collapsed => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.files);
            },
            .wide_dark_switcher => {
                state.setSidePanelOpen(true);
                state.setSidePanelView(.changes);
                fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
                state.openWorkspaceSwitcher();
            },
            .wide_dark_companion, .wide_light_companion, .narrow_760_companion_slideover, .narrow_760_light_companion_slideover => {
                companion.openFullView(state, 0, .needs_you);
                state.setSidePanelOpen(true);
                state.companion_controller.inspector_page = .companion;
            },
            .narrow_960_overflow => {
                state.setSidePanelOpen(false);
            },
            .auto_open, .always_open_1280_overflow, .always_open_960_overflow => {
                state.setSidePanelOpen(false);
            },
            .always_open_companion, .auto_open_companion => {
                companion.openFullView(state, 0, .needs_you);
                state.setSidePanelOpen(false);
            },
            .always_open_toggle_focus => {
                state.setSidePanelOpen(false);
                fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
                @import("workspace_strip.zig").setKeyboardFocusForTest(.sidebar_toggle);
            },
            .always_drag_chat_onto_tab => {
                @import("workspace_strip.zig").setKeyboardFocusForTest(null);
                state.setSidePanelOpen(false);
                fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
                // Hold "Review Light theme contrast" over the second tab.
                var seen: usize = 0;
                for (@import("workspace_strip.zig").hitSliceForTest()) |hit| {
                    if (hit.kind != .tab) continue;
                    seen += 1;
                    if (seen < 2) continue;
                    @import("sidebar.zig").setChatDragForTest(state, .{ .project_index = 1, .thread_index = 2 }, hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5);
                    break;
                }
            },
            .always_few_tabs_new_tab_label => {
                @import("sidebar.zig").setChatDragForTest(state, null, 0, 0);
                state.setSidePanelOpen(false);
                state.selectThreadForProject(2, 0);
            },
            .file_split_beside_chat => {
                // An explorer click: the file opens beside the chat, in the
                // active tabspace, as a read-only preview.
                state.setSidePanelOpen(true);
                state.setSidePanelView(.files);
                state.openFileInViewer(editor_path);
                editor_pane = state.project_controller.projects.items[1].workspace_layout.filePaneIdForPath(editor_path);
                fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
                try viewer_ctrl.testFinishRead(state, editor_pane.?, @embedFile("../state/file_editor.zig"), &fixture_sha);
            },
            .file_editing_unsaved => {
                state.setSidePanelOpen(false);
                _ = state.focusCurrentProjectWorkspacePane(editor_pane.?);
                _ = state.beginFileViewerEdit(editor_pane.?);
                const buffer = state.fileViewerDocument(editor_pane.?).?.edit.?;
                buffer.moveCaretToLine(57);
                buffer.field.moveTo(text_edit_mod.lineEnd(buffer.text(), buffer.field.cursor), false);
                _ = try buffer.insert(" // next: smarter coalescing", 0);
                // A selected word two lines down.
                buffer.moveCaretToLine(59);
                const start = buffer.field.cursor + 4;
                buffer.field.anchor = start;
                buffer.field.cursor = start + 8;
            },
            .file_close_prompt => {
                _ = state.closeCurrentProjectWorkspacePane(editor_pane.?);
            },
            .file_conflict => {
                state.answerFileViewerPrompt(editor_pane.?, .cancel);
                state.saveFileViewerDocument(editor_pane.?);
                try viewer_ctrl.testFinishWrite(state, editor_pane.?, "conflict", "");
            },
            .file_split_below => {
                state.answerFileViewerPrompt(editor_pane.?, .reload);
                _ = state.focusCurrentProjectWorkspacePane(editor_pane.?);
                state.openFileInViewerWith(build_path, .split_down);
                const pane = state.project_controller.projects.items[1].workspace_layout.filePaneIdForPath(build_path).?;
                fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
                try viewer_ctrl.testFinishRead(state, pane, @embedFile("../state/workspace_tabs.zig"), &fixture_sha);
            },
            .tab_context_menu => {
                fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
                var seen: usize = 0;
                for (@import("workspace_strip.zig").hitSliceForTest()) |hit| {
                    if (hit.kind != .tab) continue;
                    seen += 1;
                    if (seen < 2) continue;
                    _ = @import("workspace_strip.zig").handlePaletteSecondaryMouseButton(state, hit.rect.x + hit.rect.w * 0.4, hit.rect.y + hit.rect.h * 0.6);
                    break;
                }
            },
            .file_open_menu => {
                state.closeSidebarContextMenu();
                state.setSidePanelOpen(true);
                state.setSidePanelView(.files);
                fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
                const row = @import("side_panel_files.zig").entryRowRectForTest(state, "build.zig") orelse palette.Rect{ .x = 1300, .y = 200, .w = 280, .h = 28 };
                @import("sidebar.zig").openFileMenu(state, "/home/volt/development/verde_workspace/build.zig", row, row.x + 60, row.y + row.h * 0.5, .{ .x = 0, .y = 0, .w = @floatFromInt(scenario.w), .h = @floatFromInt(scenario.h) }, false);
            },
            .file_editing_light => {
                state.closeSidebarContextMenu();
                state.setSidePanelOpen(false);
                _ = state.focusCurrentProjectWorkspacePane(editor_pane.?);
                _ = state.beginFileViewerEdit(editor_pane.?);
                const buffer = state.fileViewerDocument(editor_pane.?).?.edit.?;
                buffer.moveCaretToLine(30);
                _ = try buffer.insert("// light theme check\n", 0);
                buffer.field.anchor = buffer.field.cursor;
                buffer.field.cursor = text_edit_mod.lineEnd(buffer.text(), buffer.field.cursor);
            },
            .sidebar_companions_two => {
                // Two companions: the caption reads "Companions (2)", flush
                // with the "Pinned" / "Active" captions (no leading glyph).
                state.companion_roster.count = 2;
                const second = &state.companion_roster.entries[1];
                second.id.set("companion-fern");
                second.name.set("Fern");
                second.home_workspace_id.set("verde-companions");
            },
            .sidebar_short_lists => {
                // A short window: Active and Done both overflow and scroll on
                // their own; Active is scrolled one step, Done is not.
                fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
                const body = @import("sidebar.zig").listBodyForTest(.active);
                _ = @import("sidebar.zig").handlePaletteWheel(body.x + body.w * 0.5, body.y + body.h * 0.5, -1.0);
            },
        }
        fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
        fixture.frame(@floatFromInt(scenario.w), @floatFromInt(scenario.h));
        var offscreen = try palette.gpu.Offscreen.init(gfx.renderer, scenario.w, scenario.h);
        defer offscreen.deinit();
        const bg = theme.background();
        _ = try offscreen.render(&state.palette_overlay_batch, .{ .clear = paletteColor(bg) });
        const pixels = try allocator.alloc(u8, @as(usize, scenario.w) * scenario.h * 4);
        defer allocator.free(pixels);
        try offscreen.readRgba(pixels);
        const png = try palette.image_codec.encodeRgba(allocator, pixels, scenario.w, scenario.h, .{});
        defer allocator.free(png);
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}.png", .{ std.mem.span(destination), scenario.name });
        defer allocator.free(path);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = png });
    }
}
