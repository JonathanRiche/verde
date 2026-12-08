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
const host = @import("host.zig");
const palette = @import("palette");
const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const tooltip = @import("tooltip.zig");
const browser_panel = @import("browser.zig");
const chat_panel = @import("chat_panel.zig");
const companion = @import("companion.zig");
const companion_controller = @import("../state/companion_controller.zig");
const workspace_panes = @import("workspace_panes.zig");
const changes_view = @import("side_panel_changes.zig");
const files_view = @import("side_panel_files.zig");
const file_viewer = @import("file_viewer.zig");
const file_icons = @import("file_icons.zig");
const keybinds = @import("../app/keybinds.zig");
const workspace_layout = @import("../state/workspace_layout.zig");

const SidePanelView = workspace_layout.SidePanelView;
const WorkspacePaneId = workspace_layout.WorkspacePaneId;

const HEADER_H_UI: f32 = 36.0;
const HEADER_PAD_X_UI: f32 = 10.0;
const VIEW_TAB_W_UI: f32 = 30.0;
const VIEW_TAB_GAP_UI: f32 = 2.0;
const VIEW_TAB_H_UI: f32 = 26.0;
const VIEW_TAB_RADIUS_UI: f32 = 6.0;
const LABEL_FONT_UI: f32 = 13.0;
const ICON_BUTTON_UI: f32 = 30.0;
const ICON_FONT_UI: f32 = 15.0;
/// Pointer slop either side of the panel's left edge for resizing.
const RESIZE_GRIP_UI: f32 = 4.0;
/// Below these widths the panel stays hidden (its open state is kept).
const MIN_PANEL_W_UI: f32 = 280.0;
const MIN_CONTENT_W_UI: f32 = 360.0;
const EMPTY_BUTTON_W_UI: f32 = 150.0;
const EMPTY_BUTTON_H_UI: f32 = 34.0;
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

/// View tabs in header order.
const VIEW_TABS = [_]struct { view: SidePanelView, hint: []const u8, glyph: []const u8 }{
    .{ .view = .browser, .hint = "Browser · Ctrl+F6 for panel controls", .glyph = NF_COD_GLOBE },
    .{ .view = .agents, .hint = "Agents · Ctrl+F6 for panel controls", .glyph = NF_COD_HUBOT },
    .{ .view = .changes, .hint = "Changes · Ctrl+F6 for panel controls", .glyph = NF_COD_SOURCE_CONTROL },
    .{ .view = .files, .hint = "Files · Ctrl+F6 for panel controls", .glyph = NF_COD_FOLDER },
};

pub const HitKind = enum { view_tab, companion_tab, chat_actions, chat_action, pane_actions, file_tab, file_close, pop_out, close, open_browser };

const COMPANION_TABS = [_]struct { tab: companion_controller.FullTab, label: []const u8, glyph: []const u8 }{
    .{ .tab = .needs_you, .label = "Needs you", .glyph = "\u{EA6C}" },
    .{ .tab = .activity, .label = "Activity", .glyph = "\u{EA7E}" },
    .{ .tab = .crew, .label = "Crew · all workspaces and history", .glyph = "\u{EA82}" },
    .{ .tab = .routines, .label = "Routines", .glyph = "\u{EBB2}" },
    .{ .tab = .memory, .label = "Memory", .glyph = "\u{EAA4}" },
    .{ .tab = .rules, .label = "Rules", .glyph = "\u{EB12}" },
    .{ .tab = .settings, .label = "Companion settings and menus", .glyph = "\u{EB51}" },
};
const INSPECTOR_TAB_COUNT = VIEW_TABS.len + COMPANION_TABS.len + 1;

fn isTab(kind: HitKind) bool {
    return kind == .view_tab or kind == .companion_tab or kind == .chat_actions;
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

pub const Split = struct {
    content: palette.Rect,
    panel: ?palette.Rect,
};

/// Carves the focused tab's panel off the right of the workspace rect.
pub fn split(state: *runtime.AppState, rect: palette.Rect) Split {
    const none: Split = .{ .content = rect, .panel = null };
    const panel = state.currentSidePanel() orelse return none;
    if (!panel.open) return none;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    const min_panel = theme.scaledUi(MIN_PANEL_W_UI);
    const min_content = theme.scaledUi(MIN_CONTENT_W_UI);
    // Narrow windows split evenly rather than hiding an open panel, so the
    // toggle never looks dead; only truly tiny windows hide it.
    if (rect.w < min_panel * 2.0) return none;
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
    };
}

pub fn resetHitCache() void {
    companion.inspector_body = .{};
    hit_count = 0;
    panel_rect = null;
    body_view = null;
}

/// Renders the panel. Returns true when the browser view drew the live page
/// (the frame's browser presentation then belongs to the panel).
pub fn render(state: *runtime.AppState, workspace: palette.Rect, rect: palette.Rect) bool {
    // Region: side panel = left divider, header (view tabs + actions), body.
    workspace_rect = workspace;
    panel_rect = rect;
    const panel = state.currentSidePanel() orelse return false;
    const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
    queueRect(state, rect, paletteColor(theme.COLOR_PANEL));
    queueRect(state, .{ .x = rect.x, .y = rect.y, .w = stroke, .h = rect.h }, paletteColor(theme.borderMuted()));
    // The grip sits on the panel side of the divider so it never steals
    // the neighbouring pane's edge (its scrollbar lives there).
    grip_rect = .{
        .x = rect.x - stroke,
        .y = rect.y,
        .w = theme.scaledUi(RESIZE_GRIP_UI) * 2.0,
        .h = rect.h,
    };

    // A `.file` view whose docked file is gone shows the list it came from.
    const file_pane = state.sidePanelFilePaneId();
    const view: SidePanelView = if (panel.view == .file and file_pane == null) panel.return_view else panel.view;
    const header_h = if (state.companionMainViewActive()) inspectorHeaderHeight(state, rect) else @round(theme.scaledUi(HEADER_H_UI));
    header_rect = .{ .x = rect.x + stroke, .y = rect.y, .w = rect.w - stroke, .h = header_h };
    renderHeader(state, header_rect, view, file_pane);
    queueRect(state, .{ .x = header_rect.x, .y = rect.y + header_h, .w = header_rect.w, .h = stroke }, paletteColor(theme.borderMuted()));

    // The launcher is 44 display units plus its edge inset and shadow.
    // Shorten the actual viewport (and hits), so the final row can scroll
    // completely above it in every panel view, including native web content.
    const bottom_safe_area: f32 = if (state.isCompanionEnabled()) @round(60.0 * theme.displayScaleFactor()) else 0.0;
    const body = panelBodyRect(rect, header_h, stroke, bottom_safe_area);
    body_rect = body;
    body_view = view;
    if (state.companionMainViewActive()) switch (state.companion_controller.inspector_page) {
        .companion => {
            body_view = null;
            companion.inspector_body = body;
            return false;
        },
        .chat_actions => {
            body_view = null;
            const action_header: palette.Rect = .{ .x = body.x, .y = body.y, .w = body.w, .h = theme.scaledUi(56) };
            for (chat_panel.renderInspectorActions(state, action_header), 0..) |target, action_index| {
                if (target.w > 0 and target.h > 0) addHit(.{ .rect = target, .kind = .chat_action, .action_index = action_index });
            }
            const pane_action: palette.Rect = .{ .x = body.x + theme.scaledUi(16), .y = body.y + theme.scaledUi(72), .w = @max(body.w - theme.scaledUi(32), 0), .h = theme.scaledUi(36) };
            queueRounded(state, pane_action, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(6), body);
            state.palette_overlay_batch.roleText(state.allocator, .{ .x = pane_action.x + theme.scaledUi(12), .y = pane_action.y + theme.scaledUi(8), .w = @max(pane_action.w - theme.scaledUi(24), 0), .h = theme.scaledUi(20) }, "Split, move, zoom or close…", paletteColor(theme.COLOR_WHITE), theme.scaledUi(13), .ui, null, body) catch {};
            addHit(.{ .rect = pane_action, .kind = .pane_actions });
            // Body controls paint after the header; their focus ring must too.
            if (headerFocusHit(state)) |hit| if (hit.kind == .chat_action or hit.kind == .pane_actions) {
                state.palette_overlay_batch.panel(state.allocator, hit.rect, .{ .a = 0 }, paletteColor(theme.accent()), theme.scaledUi(VIEW_TAB_RADIUS_UI), @max(@round(theme.scaledUi(1)), 1)) catch {};
            };
            return false;
        },
        .workspace => {},
    };
    switch (view) {
        .agents => {
            chat_panel.renderLinkedChatsPanel(state, body, state.sidePanelChatPaneId());
            return false;
        },
        .changes => {
            changes_view.resetHitCache();
            changes_view.render(state, body, bodyHasKeyboard(state));
            return false;
        },
        .files => {
            files_view.resetHitCache();
            files_view.render(state, body, bodyHasKeyboard(state));
            return false;
        },
        .file => {
            body_file_pane = file_pane orelse return false;
            file_viewer.renderDockedPane(state, body_file_pane, body);
            return false;
        },
        .browser => {
            const pane_id = state.sidePanelBrowserPaneId() orelse {
                renderBrowserEmpty(state, body);
                return false;
            };
            if (!state.claimBrowserPanePresentation(pane_id)) {
                browser_panel.renderPendingPresentation(state, body);
                return false;
            }
            browser_panel.renderDockAtWithReserve(state, body, 0.0);
            return true;
        },
    }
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

fn renderHeader(state: *runtime.AppState, rect: palette.Rect, view: SidePanelView, file_pane: ?WorkspacePaneId) void {
    if (state.companionMainViewActive()) {
        renderCompanionHeader(state, rect, view, file_pane);
        return;
    }
    const pad = theme.scaledUi(HEADER_PAD_X_UI);
    const icon_font = theme.scaledUi(ICON_FONT_UI);
    const tab_h = theme.scaledUi(VIEW_TAB_H_UI);
    const tab_y = rect.y + (rect.h - tab_h) * 0.5;
    const gap = theme.scaledUi(VIEW_TAB_GAP_UI);
    var file_buffer: [64]WorkspacePaneId = undefined;
    const files = dockedFiles(state, &file_buffer);

    // Stable icon tabs leave docked file names room without changing targets.
    var x = rect.x + pad;
    for (VIEW_TABS) |entry| {
        const tab = snap(.{ .x = x, .y = tab_y, .w = theme.scaledUi(VIEW_TAB_W_UI), .h = tab_h });
        const selected = entry.view == view;
        const hovered = mouseIn(state, tab);
        if (selected or hovered) {
            const fill = if (selected) theme.wash(theme.accent(), 48) else theme.raise(theme.COLOR_PANEL, 0.06);
            queueRounded(state, tab, paletteColor(fill), theme.scaledUi(VIEW_TAB_RADIUS_UI), rect);
        }
        const color = if (selected) theme.COLOR_WHITE else if (hovered) theme.raise(theme.COLOR_TEXT_MUTED, 0.12) else theme.COLOR_TEXT_MUTED;
        queueIcon(state, .{
            .x = tab.x + (tab.w - icon_font) * 0.5,
            .y = tab.y + (tab.h - icon_font) * 0.5,
            .w = icon_font,
            .h = icon_font,
        }, entry.glyph, paletteColor(color), icon_font, rect);
        tooltip.queueAvoiding(state, tab, entry.hint, &.{rect});
        addHit(.{ .rect = tab, .kind = .view_tab, .view = entry.view });
        x = tab.x + tab.w + gap;
    }

    // Actions hug the right edge: close, then "move to own tab".
    const button = theme.scaledUi(ICON_BUTTON_UI);
    var right = rect.x + rect.w - pad;
    const close_rect = snap(.{ .x = right - button, .y = rect.y + (rect.h - button) * 0.5, .w = button, .h = button });
    renderIconButton(state, close_rect, NF_COD_CLOSE, rect);
    addHit(.{ .rect = close_rect, .kind = .close });
    tooltip.queueAvoiding(state, close_rect, "Close side panel", &.{rect});
    right = close_rect.x - theme.scaledUi(4.0);
    if ((view == .browser and state.sidePanelBrowserPaneId() != null) or view == .file) {
        const pop_rect = snap(.{ .x = right - button, .y = close_rect.y, .w = button, .h = button });
        renderIconButton(state, pop_rect, NF_COD_LINK_EXTERNAL, rect);
        addHit(.{ .rect = pop_rect, .kind = .pop_out });
        tooltip.queueAvoiding(state, pop_rect, "Move to own tab", &.{rect});
    }

    if (files.len > 0) {
        const divider_h = tab_h * 0.6;
        const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
        queueRect(state, snap(.{ .x = x + gap, .y = rect.y + (rect.h - divider_h) * 0.5, .w = stroke, .h = divider_h }), paletteColor(theme.borderMuted()));
        const strip: palette.Rect = .{ .x = x + gap * 2.0 + stroke, .y = rect.y, .w = @max(close_rect.x - button - theme.scaledUi(8.0) - (x + gap * 2.0 + stroke), 0.0), .h = rect.h };
        renderFileTabs(state, strip, tab_y, tab_h, files, if (view == .file) file_pane else null);
    }
    if (headerFocusHit(state)) |hit| {
        state.palette_overlay_batch.panel(state.allocator, hit.rect, .{ .a = 0 }, paletteColor(theme.accent()), theme.scaledUi(VIEW_TAB_RADIUS_UI), @max(@round(theme.scaledUi(1)), 1)) catch {};
    }
}

/// The companion and workspace destinations share one wrapping icon grid.
/// Reserve the rightmost column for Close / Pop out, at every window width.
fn inspectorColumns(width: f32) usize {
    const available = @max(width - theme.scaledUi(HEADER_PAD_X_UI * 2 + ICON_BUTTON_UI + VIEW_TAB_GAP_UI), theme.scaledUi(VIEW_TAB_W_UI + VIEW_TAB_GAP_UI));
    return @max(1, @as(usize, @intFromFloat(@floor(available / theme.scaledUi(VIEW_TAB_W_UI + VIEW_TAB_GAP_UI)))));
}

fn inspectorTabRect(rect: palette.Rect, index: usize) palette.Rect {
    const columns = inspectorColumns(rect.w);
    return snap(.{ .x = rect.x + theme.scaledUi(HEADER_PAD_X_UI) + @as(f32, @floatFromInt(index % columns)) * theme.scaledUi(VIEW_TAB_W_UI + VIEW_TAB_GAP_UI), .y = rect.y + @as(f32, @floatFromInt(index / columns)) * theme.scaledUi(HEADER_H_UI) + theme.scaledUi(5), .w = theme.scaledUi(VIEW_TAB_W_UI), .h = theme.scaledUi(VIEW_TAB_H_UI) });
}

fn inspectorHeaderHeight(state: *runtime.AppState, rect: palette.Rect) f32 {
    const columns = inspectorColumns(rect.w);
    const rows = (INSPECTOR_TAB_COUNT + columns - 1) / columns;
    var buffer: [64]WorkspacePaneId = undefined;
    return @as(f32, @floatFromInt(rows + @as(usize, if (dockedFiles(state, &buffer).len > 0) 1 else 0))) * theme.scaledUi(HEADER_H_UI);
}

fn tabSelected(state: *runtime.AppState, hit: Hit, view: SidePanelView) bool {
    if (!state.companionMainViewActive()) return hit.kind == .view_tab and hit.view == view;
    return switch (hit.kind) {
        .view_tab => state.companion_controller.inspector_page == .workspace and hit.view == view,
        .companion_tab => state.companion_controller.inspector_page == .companion and hit.companion_tab == state.companion_controller.full_tab,
        .chat_actions => state.companion_controller.inspector_page == .chat_actions,
        else => false,
    };
}

fn inspectorIcon(state: *runtime.AppState, hit: Hit, glyph: []const u8, label: []const u8, view: SidePanelView, clip: palette.Rect) void {
    const selected = tabSelected(state, hit, view);
    const hover = mouseIn(state, hit.rect);
    if (selected or hover) queueRounded(state, hit.rect, paletteColor(if (selected) theme.wash(theme.accent(), 48) else theme.raise(theme.COLOR_PANEL, 0.06)), theme.scaledUi(VIEW_TAB_RADIUS_UI), clip);
    const font = theme.scaledUi(ICON_FONT_UI);
    queueIcon(state, .{ .x = hit.rect.x + (hit.rect.w - font) * 0.5, .y = hit.rect.y + (hit.rect.h - font) * 0.5, .w = font, .h = font }, glyph, paletteColor(if (selected or hover) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, clip);
    tooltip.queueAvoiding(state, hit.rect, label, &.{clip});
    addHit(hit);
}

fn renderCompanionHeader(state: *runtime.AppState, rect: palette.Rect, view: SidePanelView, file_pane: ?WorkspacePaneId) void {
    // Region: one icon tab grid for companion, workspace tools and chat actions.
    var index: usize = 0;
    for (COMPANION_TABS) |entry| {
        inspectorIcon(state, .{ .rect = inspectorTabRect(rect, index), .kind = .companion_tab, .companion_tab = entry.tab }, entry.glyph, entry.label, view, rect);
        if (entry.tab == .needs_you and companion.fullNeedsYouCount(state) > 0) {
            const target = inspectorTabRect(rect, index);
            const dot = theme.scaledUi(5);
            queueRounded(state, .{ .x = target.x + target.w - dot, .y = target.y, .w = dot, .h = dot }, paletteColor(theme.warning()), dot * 0.5, rect);
        }
        index += 1;
    }
    for (VIEW_TABS) |entry| {
        inspectorIcon(state, .{ .rect = inspectorTabRect(rect, index), .kind = .view_tab, .view = entry.view }, entry.glyph, if (entry.view == .agents) "Linked chats · this conversation" else entry.hint, view, rect);
        index += 1;
    }
    inspectorIcon(state, .{ .rect = inspectorTabRect(rect, index), .kind = .chat_actions }, "\u{EA7C}", "Chat actions · open in editor, folder and pane actions", view, rect);
    const button = theme.scaledUi(ICON_BUTTON_UI);
    const close_rect = snap(.{ .x = rect.x + rect.w - theme.scaledUi(HEADER_PAD_X_UI) - button, .y = rect.y + theme.scaledUi(3), .w = button, .h = button });
    renderIconButton(state, close_rect, NF_COD_CLOSE, rect);
    addHit(.{ .rect = close_rect, .kind = .close });
    tooltip.queueAvoiding(state, close_rect, "Close inspector", &.{rect});
    if ((view == .browser and state.sidePanelBrowserPaneId() != null) or view == .file) {
        const pop = palette.Rect{ .x = close_rect.x, .y = close_rect.y + theme.scaledUi(HEADER_H_UI), .w = button, .h = button };
        renderIconButton(state, pop, NF_COD_LINK_EXTERNAL, rect);
        addHit(.{ .rect = pop, .kind = .pop_out });
        tooltip.queueAvoiding(state, pop, "Move to own tab", &.{rect});
    }
    var buffer: [64]WorkspacePaneId = undefined;
    const files = dockedFiles(state, &buffer);
    if (files.len > 0) {
        const strip = palette.Rect{ .x = rect.x + theme.scaledUi(HEADER_PAD_X_UI), .y = rect.y + rect.h - theme.scaledUi(HEADER_H_UI), .w = @max(rect.w - theme.scaledUi(HEADER_PAD_X_UI * 2), 0), .h = theme.scaledUi(HEADER_H_UI) };
        renderFileTabs(state, strip, strip.y + theme.scaledUi(5), theme.scaledUi(VIEW_TAB_H_UI), files, if (view == .file) file_pane else null);
    }
    // Body actions are registered after this strip and draw their own ring.
    const body_focus = if (header_focus) |focus| focus.key.kind == .chat_action or focus.key.kind == .pane_actions else false;
    if (!body_focus) if (headerFocusHit(state)) |hit| state.palette_overlay_batch.panel(state.allocator, hit.rect, .{ .a = 0 }, paletteColor(theme.accent()), theme.scaledUi(VIEW_TAB_RADIUS_UI), @max(@round(theme.scaledUi(1)), 1)) catch {};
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
    queueRect(state, rect, paletteColor(theme.background()));
    const pad = theme.scaledUi(20.0);
    const width = @max(rect.w - pad * 2.0, 0.0);
    if (width <= 0.0) return;
    const title_font = theme.scaledUi(14.0);
    const body_font = theme.scaledUi(12.0);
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
    const fill = if (mouseIn(state, button)) theme.raise(theme.accent(), 0.08) else theme.accent();
    queueRounded(state, button, paletteColor(fill), theme.scaledUi(8.0), rect);
    const label = "Open browser";
    const label_w = runtime.paletteUiTextPrefixWidth(label, body_font * 1.08, label.len);
    const line_h = body_font * 1.08 * 1.25;
    queueText(state, .{
        .x = button.x + @max((button.w - label_w) * 0.5, 0.0),
        .y = button.y + (button.h - line_h) * 0.5,
        .w = label_w + theme.scaledUi(2.0),
        .h = line_h,
    }, label, paletteColor(theme.foregroundOn(fill)), body_font * 1.08, button);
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
            for (hits[0..hit_count]) |hit| {
                const panel = state.currentSidePanel() orelse return false;
                const active_view = if (panel.view == .file) panel.return_view else panel.view;
                if (tabSelected(state, hit, active_view)) {
                    focusHeaderHit(state, hit);
                    return true;
                }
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
        .escape, .f6 => clearHeaderFocus(state),
        .@"return", .kp_enter, .space => {
            if (!event.repeat) activate(state, selected);
            if (!state.isSidePanelOpen()) clearHeaderFocus(state);
            state.markDirty();
        },
        .tab, .left, .right, .up, .down, .home, .end => {
            var stops: [hits.len]Hit = undefined;
            var count: usize = 0;
            const arrows_in_group = isTab(selected.kind) and event.key != .tab;
            for (hits[0..hit_count]) |hit| {
                if (hit.kind == .open_browser) continue;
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
        body_focused = false;
        return false;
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

fn activate(state: *runtime.AppState, hit: Hit) void {
    switch (hit.kind) {
        .view_tab => {
            if (state.companionMainViewActive()) state.companion_controller.closeMenu();
            state.setSidePanelView(hit.view);
        },
        .companion_tab => {
            state.companion_controller.closeMenu();
            state.companion_controller.inspector_page = .companion;
            state.companion_controller.full_tab = hit.companion_tab;
            state.requestCompanionReads();
            state.markDirty();
        },
        .chat_actions => {
            state.companion_controller.closeMenu();
            state.companion_controller.inspector_page = .chat_actions;
            state.markDirty();
        },
        .chat_action => {
            clearHeaderFocus(state);
            _ = chat_panel.handleWorkspaceHeaderPaletteMouseButton(state, hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5, true);
        },
        .pane_actions => {
            clearHeaderFocus(state);
            workspace_panes.openInspectorPaneMenu(state, hit.rect);
        },
        .file_tab => state.showSidePanelFile(hit.pane_id),
        .file_close => state.closeSidePanelFile(hit.pane_id),
        .close => state.setSidePanelOpen(false),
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
            try std.testing.expectApproxEqAbs(theme.scaledUi(VIEW_TAB_W_UI), hit.rect.w, 1);
            try std.testing.expect(hit.rect.x + hit.rect.w < rect.x + rect.w - theme.scaledUi(ICON_BUTTON_UI));
            tabs += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), tabs);
        var icons: usize = 0;
        for (state.palette_overlay_batch.commands.items[start..]) |command| {
            if (command.kind != .text) continue;
            try std.testing.expectEqual(palette.FontRole.icon, command.font_role.?);
            if (icons < VIEW_TABS.len) try std.testing.expectEqualStrings(VIEW_TABS[icons].glyph, command.text);
            icons += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), icons); // Four views and Close.
    }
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
            const rect: palette.Rect = .{ .x = 20, .y = 20, .w = width * scale, .h = 150 * scale };
            panel_rect = rect;
            renderHeader(state, rect, .agents, null);
            var count: usize = 0;
            for (hits[0..hit_count]) |hit| {
                if (!isTab(hit.kind)) continue;
                count += 1;
                try std.testing.expect(hit.rect.x >= rect.x and hit.rect.x + hit.rect.w <= rect.x + rect.w);
                try std.testing.expect(hit.rect.y >= rect.y and hit.rect.y + hit.rect.h <= rect.y + rect.h);
                try std.testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(state, hit.rect.x + 2, hit.rect.y + 2));
            }
            try std.testing.expectEqual(@as(usize, INSPECTOR_TAB_COUNT), count);
            try std.testing.expectEqual(@as(f32, 0), companion.paneTopReserve(state, rect));
            try std.testing.expectEqual(@as(f32, 0), companion.paneReserve(state, rect));
            var enter: palette.event.KeyEvent = .{ .key = .f6, .mod = .{ .ctrl = true } };
            clearHeaderFocus(state);
            try std.testing.expect(handleHeaderKeyDown(state, &enter));
            var right: palette.event.KeyEvent = .{ .key = .right };
            var activate_key: palette.event.KeyEvent = .{ .key = .@"return" };
            for (0..INSPECTOR_TAB_COUNT) |_| {
                try std.testing.expect(handleHeaderKeyDown(state, &right));
                const focused = headerFocusHit(state).?;
                try std.testing.expect(isTab(focused.kind));
                try std.testing.expect(handleHeaderKeyDown(state, &activate_key));
                try std.testing.expect(tabSelected(state, focused, state.currentSidePanel().?.view));
            }
        }
    }
    theme.applyTheme(1);
    state.companion_controller.inspector_page = .chat_actions;
    fixture.frame(1600, 960);
    var action_count: usize = 0;
    for (hits[0..hit_count], 0..) |hit, index| {
        if (hit.kind != .chat_action and hit.kind != .pane_actions) continue;
        action_count += 1;
        for (hits[index + 1 .. hit_count]) |later| try std.testing.expect(!std.meta.eql(HeaderKey.fromHit(hit), HeaderKey.fromHit(later)));
        focusHeaderHit(state, hit);
        fixture.frame(1600, 960);
        const focused = headerFocusHit(state).?;
        try std.testing.expectEqual(HeaderKey.fromHit(hit), HeaderKey.fromHit(focused));
        // The final command on the control is its transparent focus ring.
        var last_on_control: ?palette.draw.Command = null;
        for (state.palette_overlay_batch.commands.items) |command| {
            if (std.meta.eql(command.rect, focused.rect)) last_on_control = command;
        }
        try std.testing.expect(last_on_control != null);
        try std.testing.expectEqual(@as(f32, 0), last_on_control.?.color.a);
    }
    try std.testing.expect(action_count >= 3); // Open, Open with, pane actions.
    for (hits[0..hit_count]) |hit| if (hit.kind == .pane_actions) {
        focusHeaderHit(state, hit);
        break;
    };
    var activate_action: palette.event.KeyEvent = .{ .key = .@"return" };
    try std.testing.expect(handleHeaderKeyDown(state, &activate_action));
    try std.testing.expect(header_focus == null); // The menu owns subsequent keys.
    var escape_action: palette.event.KeyEvent = .{ .key = .escape };
    try std.testing.expect(workspace_panes.handleMenuKeyDown(state, &escape_action));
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
        .{ .name = "after-wide-actions", .w = 1600, .h = 960, .open = true, .page = .chat_actions },
        .{ .name = "after-narrow-expanded", .w = 1000, .h = 760, .open = true, .page = .companion },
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
