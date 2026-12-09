//! Palette-only terminal dock shell.

const std = @import("std");
const ghostty_vt = @import("../terminal/engine.zig");
const palette = @import("palette");
const host = @import("host.zig");

const app_state = @import("../state.zig");
const colors = @import("colors.zig");
const context_menu = @import("context_menu.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");
const terminal = @import("../terminal/terminal.zig");
const runtime_log = @import("../runtime/log.zig");
const platform_runtime = @import("platform_runtime");

const log = std.log.scoped(.terminal_panel);

const MAX_PANE_HITS = 64;
const MAX_TAB_HITS = 32;
const TERMINAL_CONTEXT_MENU_WIDTH: f32 = 220.0;
const TERMINAL_SCROLLBAR_MIN_THUMB_CSS: f32 = 28.0;
const TERMINAL_SCROLLBAR_TRACK_WIDTH_CSS: f32 = 3.0;
const TERMINAL_SCROLLBAR_EDGE_PAD_CSS: f32 = 2.0;
const TERMINAL_SCROLLBAR_VERTICAL_PAD_CSS: f32 = 4.0;
const MAX_TERMINAL_LINK_BYTES: usize = 2048;
/// How long after the last local input the desktop still counts as the
/// actively-used client for PTY size re-assertion. Long enough to cover
/// reading pauses at the desk, short enough that stepping away hands size
/// ownership to a web/mobile client within one think-break.
const TERMINAL_SIZE_REASSERT_INPUT_WINDOW_MS: i64 = 30_000;
const MAX_TERMINAL_IMAGE_TEXTURES: usize = 128;

const TerminalContextMenuKind = enum {
    pane,
    tab,
};

const TerminalContextMenuAction = enum {
    copy_selection,
    copy_link,
    new_tab,
    new_claude_tab,
    new_opencode_tab,
    new_codex_tab,
    new_cursor_tab,
    new_custom_tab,
    rename_tab,
    close_tab,
    split_up,
    split_down,
    split_left,
    split_right,
    zoom_pane,
    close_pane,
};

const TerminalGlyphKind = enum {
    text,
    icon,
    powerline,
};

const BoxLineStyle = enum(u2) {
    none,
    light,
    heavy,
    double,
};

const BoxLines = packed struct(u8) {
    up: BoxLineStyle = .none,
    right: BoxLineStyle = .none,
    down: BoxLineStyle = .none,
    left: BoxLineStyle = .none,
};

const CachedDrawCommand = union(enum) {
    rect: struct {
        rect: palette.Rect,
        color: palette.Color,
        clip: ?palette.Rect = null,
    },
    border: struct {
        rect: palette.Rect,
        color: palette.Color,
        radius: f32,
        width: f32,
        clip: ?palette.Rect = null,
    },
    triangle: struct {
        p0: palette.draw.Vec2,
        p1: palette.draw.Vec2,
        p2: palette.draw.Vec2,
        color: palette.Color,
        clip: ?palette.Rect = null,
    },
    terminal_text: struct {
        rect: palette.Rect,
        value: []const u8,
        color: palette.Color,
        font_size: f32,
        clip: ?palette.Rect = null,
        glyph_kind: TerminalGlyphKind,
    },
};

const TerminalRowDrawCache = struct {
    active: bool = false,
    origin: palette.Rect = .{},
    arena: ?std.heap.ArenaAllocator = null,
    commands: std.ArrayList(CachedDrawCommand) = .empty,

    fn beginRebuild(self: *TerminalRowDrawCache, allocator: std.mem.Allocator, origin: palette.Rect) void {
        self.active = true;
        self.origin = origin;
        if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(allocator);
        _ = self.arena.?.reset(.retain_capacity);
        self.commands.clearRetainingCapacity();
    }

    fn append(self: *TerminalRowDrawCache, allocator: std.mem.Allocator, command: CachedDrawCommand) void {
        self.commands.append(allocator, command) catch {
            self.active = false;
        };
    }

    fn stableText(self: *TerminalRowDrawCache, value: []const u8) []const u8 {
        if (self.arena) |*arena| {
            return arena.allocator().dupe(u8, value) catch "";
        }
        return "";
    }
};

const TerminalPaneDrawCache = struct {
    active: bool = false,
    dock_id: u32 = 0,
    pane_id: u32 = 0,
    rect: palette.Rect = .{},
    rows: u16 = 0,
    cols: u16 = 0,
    font_scale: f32 = 0.0,
    screen: @TypeOf(ghostty_vt.RenderState.empty.screen) = .primary,
    // Cache cursor state so pure moves and visual-style changes force a
    // rebuild even if the dirty flag doesn't propagate. Otherwise the
    // previous frame's cursor can linger over the old cell or keep its shape.
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    cursor_visible: bool = false,
    cursor_visual_style: @TypeOf(ghostty_vt.RenderState.empty.cursor.visual_style) = .block,
    row_start: usize = 0,
    visible_rows: usize = 0,
    selection_dynamic: bool = false,
    row_caches: std.ArrayList(TerminalRowDrawCache) = .empty,

    fn matches(self: *const TerminalPaneDrawCache, dock_id: u32, pane_id: u32) bool {
        return self.active and self.dock_id == dock_id and self.pane_id == pane_id;
    }

    fn geometryValidFor(self: *const TerminalPaneDrawCache, render_state: *const ghostty_vt.RenderState, rect: palette.Rect, font_scale: f32, row_start: usize, visible_rows: usize, selection_dynamic: bool) bool {
        return self.active and
            rectSizeEql(self.rect, rect) and
            self.rows == render_state.rows and
            self.cols == render_state.cols and
            self.font_scale == font_scale and
            self.screen == render_state.screen and
            self.row_start == row_start and
            self.visible_rows == visible_rows and
            self.selection_dynamic == selection_dynamic;
    }

    fn cursorStateChanged(self: *const TerminalPaneDrawCache, render_state: *const ghostty_vt.RenderState) bool {
        const cursor_x: u16 = if (render_state.cursor.viewport) |cursor| @intCast(cursor.x) else 0;
        const cursor_y: u16 = if (render_state.cursor.viewport) |cursor| @intCast(cursor.y) else 0;
        return self.cursor_x != cursor_x or
            self.cursor_y != cursor_y or
            self.cursor_visible != render_state.cursor.visible or
            self.cursor_visual_style != render_state.cursor.visual_style;
    }

    fn prepareRows(self: *TerminalPaneDrawCache, allocator: std.mem.Allocator, visible_rows: usize, reset_all: bool) bool {
        const old_len = self.row_caches.items.len;
        if (old_len < visible_rows) {
            self.row_caches.resize(allocator, visible_rows) catch {
                self.active = false;
                return false;
            };
            for (self.row_caches.items[old_len..]) |*row_cache| row_cache.* = .{};
        }
        if (reset_all) {
            for (self.row_caches.items[0..visible_rows]) |*row_cache| row_cache.active = false;
        }
        return true;
    }

    fn noteRendered(self: *TerminalPaneDrawCache, dock_id: u32, pane_id: u32, render_state: *const ghostty_vt.RenderState, rect: palette.Rect, font_scale: f32, row_start: usize, visible_rows: usize, selection_dynamic: bool) void {
        self.active = true;
        self.dock_id = dock_id;
        self.pane_id = pane_id;
        self.rect = rect;
        self.rows = render_state.rows;
        self.cols = render_state.cols;
        self.font_scale = font_scale;
        self.screen = render_state.screen;
        self.cursor_x = if (render_state.cursor.viewport) |c| @intCast(c.x) else 0;
        self.cursor_y = if (render_state.cursor.viewport) |c| @intCast(c.y) else 0;
        self.cursor_visible = render_state.cursor.visible;
        self.cursor_visual_style = render_state.cursor.visual_style;
        self.row_start = row_start;
        self.visible_rows = visible_rows;
        self.selection_dynamic = selection_dynamic;
    }
};

const MAX_TERMINAL_PANE_DRAW_CACHES = 96;

const TerminalDrawCache = struct {
    entries: [MAX_TERMINAL_PANE_DRAW_CACHES]TerminalPaneDrawCache = @as([MAX_TERMINAL_PANE_DRAW_CACHES]TerminalPaneDrawCache, @splat(.{})),
    next_recycle: usize = 0,

    fn entryFor(self: *TerminalDrawCache, dock_id: u32, pane_id: u32) *TerminalPaneDrawCache {
        for (&self.entries) |*entry| {
            if (entry.matches(dock_id, pane_id)) return entry;
        }
        for (&self.entries) |*entry| {
            if (!entry.active) return entry;
        }
        const entry = &self.entries[self.next_recycle];
        self.next_recycle = (self.next_recycle + 1) % self.entries.len;
        entry.active = false;
        return entry;
    }
};

const TerminalImageTexture = struct {
    active: bool = false,
    terminal_id: usize = 0,
    image_id: u32 = 0,
    texture_id: u32 = 0,
};

const TerminalImageTextureCache = struct {
    entries: [MAX_TERMINAL_IMAGE_TEXTURES]TerminalImageTexture = @as([MAX_TERMINAL_IMAGE_TEXTURES]TerminalImageTexture, @splat(.{})),
    next_recycle: usize = 0,

    fn find(self: *TerminalImageTextureCache, terminal_id: usize, image_id: u32) ?u32 {
        for (&self.entries) |*entry| {
            if (entry.active and entry.terminal_id == terminal_id and entry.image_id == image_id) {
                return entry.texture_id;
            }
        }
        return null;
    }

    fn invalidateTerminal(self: *TerminalImageTextureCache, state: *app_state.AppState, terminal_id: usize) void {
        for (&self.entries) |*entry| {
            if (!entry.active or entry.terminal_id != terminal_id) continue;
            state.releaseTexture(entry.texture_id);
            entry.* = .{};
        }
    }

    fn store(self: *TerminalImageTextureCache, state: *app_state.AppState, entry: TerminalImageTexture) void {
        for (&self.entries) |*candidate| {
            if (!candidate.active) {
                candidate.* = entry;
                return;
            }
        }
        const candidate = &self.entries[self.next_recycle];
        self.next_recycle = (self.next_recycle + 1) % self.entries.len;
        state.releaseTexture(candidate.texture_id);
        candidate.* = entry;
    }
};

const PaneHit = struct {
    dock_id: u32 = 0,
    pane_id: u32 = 0,
    rect: palette.Rect = .{},
};

const TerminalCellCoord = struct {
    x: usize = 0,
    y: usize = 0,
};

const TerminalSelection = struct {
    active: bool = false,
    dragging: bool = false,
    moved: bool = false,
    dock_id: u32 = 0,
    pane_id: u32 = 0,
    start_x: f32 = 0.0,
    start_y: f32 = 0.0,
    /// Rows are absolute scrollback rows (viewport row + scrollbar offset),
    /// so the highlight stays on its text when the viewport scrolls.
    anchor: TerminalCellCoord = .{},
    focus: TerminalCellCoord = .{},
};

/// Multi-click detection for the setup terminal, whose dialog forwards no
/// click count. Same interval/radius as Palette's own click counter.
const ClickCounter = struct {
    const INTERVAL_MS: i64 = 500;
    const RADIUS: f32 = 6.0;

    last_ms: i64 = 0,
    last_x: f32 = 0.0,
    last_y: f32 = 0.0,
    last_button: u8 = 0,
    count: u8 = 0,

    fn press(self: *ClickCounter, button: u8, now_ms: i64, x: f32, y: f32) u8 {
        const near = @abs(x - self.last_x) <= RADIUS and @abs(y - self.last_y) <= RADIUS;
        if (self.count > 0 and button == self.last_button and now_ms - self.last_ms <= INTERVAL_MS and near) {
            self.count +|= 1;
        } else {
            self.count = 1;
        }
        self.last_ms = now_ms;
        self.last_x = x;
        self.last_y = y;
        self.last_button = button;
        return self.count;
    }
};

const PendingLinkClick = struct {
    active: bool = false,
    dock_id: u32 = 0,
    pane_id: u32 = 0,
    start_x: f32 = 0.0,
    start_y: f32 = 0.0,
    coord: TerminalCellCoord = .{},
    href_len: usize = 0,
    href: [MAX_TERMINAL_LINK_BYTES]u8 = undefined,

    fn value(self: *const PendingLinkClick) []const u8 {
        return self.href[0..self.href_len];
    }
};

const TerminalUrlCellRanges = struct {
    count: usize = 0,
    ranges: [32]struct { start: usize, end: usize } = undefined,

    fn add(self: *TerminalUrlCellRanges, start: usize, end: usize) void {
        if (self.count >= self.ranges.len or end < start) return;
        self.ranges[self.count] = .{ .start = start, .end = end };
        self.count += 1;
    }

    fn covers(self: *const TerminalUrlCellRanges, column: usize) bool {
        for (self.ranges[0..self.count]) |range| {
            if (column >= range.start and column <= range.end) return true;
        }
        return false;
    }
};

const TabHit = struct {
    dock_id: u32 = 0,
    index: usize = 0,
    rect: palette.Rect = .{},
};

const PaneHitTarget = struct {
    dock_id: u32,
    pane_id: u32,
    rect: palette.Rect = .{},
};

const TabHitTarget = struct {
    dock_id: u32,
    index: usize,
};

const ContextMenuHit = struct {
    action: TerminalContextMenuAction = .new_tab,
    rect: palette.Rect = .{},
    enabled: bool = false,
};

const TerminalHitCache = struct {
    pane_count: usize = 0,
    panes: [MAX_PANE_HITS]PaneHit = @as([MAX_PANE_HITS]PaneHit, @splat(.{})),
    tab_count: usize = 0,
    tabs: [MAX_TAB_HITS]TabHit = @as([MAX_TAB_HITS]TabHit, @splat(.{})),
    menu_open: bool = false,
    menu_focus_action: ?TerminalContextMenuAction = null,
    menu_kind: TerminalContextMenuKind = .pane,
    menu_pane_id: u32 = 0,
    menu_tab_index: usize = 0,
    menu_anchor: palette.Rect = .{},
    menu_panel: palette.Rect = .{},
    menu_count: usize = 0,
    menu_hits: [14]ContextMenuHit = @as([14]ContextMenuHit, @splat(.{})),
    menu_dock_id: u32 = 0,
    /// Link under the right-click that opened the pane menu ("Copy link").
    menu_link_len: usize = 0,
    menu_link: [MAX_TERMINAL_LINK_BYTES]u8 = undefined,
    dock_id: u32 = 0,
};

var hit_cache: TerminalHitCache = .{};
/// Dock id of the provider dialog's setup terminal, which belongs to no
/// workspace. Its pane hits are recorded under this id and only reached
/// through the `handleStandalone*` entry points (the dialog sits above the
/// workspace panes those hits would otherwise compete with).
pub const STANDALONE_DOCK_ID: u32 = app_state.provider_setup.SETUP_DOCK_ID;
/// While set, pane hit-testing only sees this dock's panes.
var pane_filter: ?u32 = null;
/// Set by the workspace pane layout while a tiled pane's rect is easing
/// (item 6) so the PTY is resized once at the settled size, not per frame.
pub var defer_resize_for_motion: bool = false;
var selection_state: TerminalSelection = .{};
var pending_link_click: PendingLinkClick = .{};
var standalone_clicks: ClickCounter = .{};
var draw_cache: TerminalDrawCache = .{};
var image_texture_cache: TerminalImageTextureCache = .{};
var active_capture: ?*TerminalRowDrawCache = null;
var terminal_layout_log_enabled: ?bool = null;

pub fn renderDock(state: *app_state.AppState, width: f32, height: f32) void {
    renderDockAt(state, .{ .x = 0.0, .y = 0.0, .w = width, .h = height });
}

pub fn renderDockAt(state: *app_state.AppState, rect: palette.Rect) void {
    resetHitCache();
    renderDockAtForDock(state, rect, 0);
}

pub fn paneHeaderHeight(rect: palette.Rect) f32 {
    return @import("chat_panel.zig").paneHeaderHeight(rect);
}

pub fn renderDockAtForDock(state: *app_state.AppState, rect: palette.Rect, dock_id: u32) void {
    renderDockAtForDockWithReserve(state, rect, dock_id, 0.0);
}

pub fn renderDockAtForDockWithReserve(state: *app_state.AppState, rect: palette.Rect, dock_id: u32, _: f32) void {
    renderDockAtForDockWithin(state, rect, dock_id, 0.0, rect);
}

pub fn renderDockAtForDockWithin(state: *app_state.AppState, rect: palette.Rect, dock_id: u32, _: f32, viewport_clip: palette.Rect) void {
    // Terminal dock. The viewport clip lets scrolling workspaces cull cached
    // cell commands before they enter the frame batch.
    if (state.project_controller.projects.items.len == 0) return;
    hit_cache.dock_id = dock_id;
    var dock = state.currentProjectTerminalDockMutable(dock_id) orelse return;
    // No dock-level pre-resize: renderPane below resizes each pane against
    // its real (inset) grid rect. Pre-resizing here with the full dock rect
    // computes a different column count than the per-pane call, so on every
    // frame the active pane oscillated between two col counts and ghostty
    // reflowed back and forth — visible as terminal-pane jitter while typing.
    const dock_bg = if (dock.activeRenderState()) |render_state| rgbPaletteColor(render_state.colors.background, 1.0) else paletteColor(theme.background());
    queueRounded(state, rect, dock_bg, 0.0);

    if (dock.activeTab()) |tab| {
        renderPaneNode(state, dock, tab.root, rect, viewport_clip);
    } else {
        renderStatus(state, rect, "Starting shell...");
    }
    if (hit_cache.menu_open and hit_cache.menu_dock_id == dock_id) {
        renderContextMenu(state, dock, rect);
    }
    if (dock.takeFocusRequest()) {
        state.requestTerminalDockFocus(dock_id);
    }
}

/// Draws the provider dialog's setup terminal (no workspace) into `rect`.
/// Its panes are hit-tested under `STANDALONE_DOCK_ID`, so the dialog can
/// forward clicks, drags, links, wheel, and copy through the same pane
/// handlers workspace terminals use.
pub fn renderStandaloneDock(state: *app_state.AppState, rect: palette.Rect, dock: *terminal.Dock) void {
    const previous_dock_id = hit_cache.dock_id;
    defer hit_cache.dock_id = previous_dock_id;
    hit_cache.dock_id = STANDALONE_DOCK_ID;
    const dock_bg = if (dock.activeRenderState()) |render_state| rgbPaletteColor(render_state.colors.background, 1.0) else paletteColor(theme.background());
    queueRounded(state, rect, dock_bg, theme.scaledUi(8.0));
    if (dock.activeTab()) |tab| {
        renderPaneNode(state, dock, tab.root, rect, rect);
    } else {
        renderStatus(state, rect, "Starting...");
    }
    if (hit_cache.menu_open and hit_cache.menu_dock_id == STANDALONE_DOCK_ID) {
        renderContextMenu(state, dock, rect);
    }
}

/// Pointer button over the setup terminal; false when (x, y) misses it and
/// no drag or menu of its own is in progress.
pub fn handleStandaloneMouseButton(state: *app_state.AppState, x: f32, y: f32, button: u8, down: bool) bool {
    const menu_open = hit_cache.menu_open and hit_cache.menu_dock_id == STANDALONE_DOCK_ID;
    const dragging = selection_state.dragging and selection_state.dock_id == STANDALONE_DOCK_ID;
    const link = pending_link_click.active and pending_link_click.dock_id == STANDALONE_DOCK_ID;
    if (!menu_open and !dragging and !link and standalonePaneAt(x, y) == null) {
        // A click elsewhere in the dialog drops the terminal selection.
        if (down and selectionAffectsDock(STANDALONE_DOCK_ID)) clearSelection();
        return false;
    }
    pane_filter = STANDALONE_DOCK_ID;
    defer pane_filter = null;
    const clicks: u8 = if (down) standalone_clicks.press(button, platform_runtime.unixTimestampMs(), x, y) else 1;
    _ = handleMouseButtonInPanes(state, x, y, button, down, clicks);
    return true;
}

/// Pointer motion for the setup terminal (mouse-aware TUIs, selection drag).
pub fn handleStandaloneMouseMotion(state: *app_state.AppState, x: f32, y: f32, buttons: palette.event.ButtonState) bool {
    const dragging = selection_state.dragging and selection_state.dock_id == STANDALONE_DOCK_ID;
    if (!dragging and standalonePaneAt(x, y) == null) return false;
    pane_filter = STANDALONE_DOCK_ID;
    defer pane_filter = null;
    _ = handlePaletteMouseMotion(state, x, y, buttons);
    return true;
}

/// Wheel scrollback for the setup terminal.
pub fn handleStandaloneWheel(state: *app_state.AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (standalonePaneAt(x, y) == null) return false;
    pane_filter = STANDALONE_DOCK_ID;
    defer pane_filter = null;
    _ = handleWheelInPanes(state, x, y, wheel_y);
    return true;
}

/// Cursor over the setup terminal: the TUI's pointer request (links), else
/// the I-beam over selectable output. Null when (x, y) misses it.
pub fn standaloneCursorAt(state: *const app_state.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (hit_cache.menu_open and hit_cache.menu_dock_id == STANDALONE_DOCK_ID and rectContains(hit_cache.menu_panel, x, y)) return .pointer;
    const target = standalonePaneAt(x, y) orelse return null;
    const dock = dockConst(state, target.dock_id) orelse return null;
    if (dock.mouseShapeForPane(target.pane_id)) |shape| if (shape == .pointer) return .pointer;
    return .text;
}

/// Forgets the setup terminal's selection, menu, and pending link click
/// when the dialog leaves its terminal view.
pub fn resetStandaloneInput() void {
    if (selectionAffectsDock(STANDALONE_DOCK_ID) or selection_state.dock_id == STANDALONE_DOCK_ID) clearSelection();
    if (hit_cache.menu_dock_id == STANDALONE_DOCK_ID) hit_cache.menu_open = false;
    if (pending_link_click.dock_id == STANDALONE_DOCK_ID) pending_link_click = .{};
    standalone_clicks = .{};
}

fn standalonePaneAt(x: f32, y: f32) ?PaneHitTarget {
    var i: usize = 0;
    while (i < hit_cache.pane_count) : (i += 1) {
        const hit = hit_cache.panes[i];
        if (hit.dock_id == STANDALONE_DOCK_ID and rectContains(hit.rect, x, y)) return .{ .dock_id = hit.dock_id, .pane_id = hit.pane_id, .rect = hit.rect };
    }
    return null;
}

fn selectionAffectsDock(dock_id: u32) bool {
    return selection_state.active and selection_state.dock_id == dock_id;
}

/// The setup terminal resolves through the dialog that owns it; every
/// other id is a dock of the current workspace.
fn dockMutable(state: *app_state.AppState, dock_id: u32) ?*terminal.Dock {
    if (dock_id == STANDALONE_DOCK_ID) return state.settings_controller.provider_setup.dock;
    return state.currentProjectTerminalDockMutable(dock_id);
}

fn dockConst(state: *const app_state.AppState, dock_id: u32) ?*const terminal.Dock {
    if (dock_id == STANDALONE_DOCK_ID) return state.settings_controller.provider_setup.dock;
    return state.currentProjectTerminalDock(dock_id);
}

pub fn menuOpen() bool {
    // A dock that stopped rendering may retain its request flag until the
    // next pointer event. Only painted menu rows may capture keyboard input.
    return hit_cache.menu_open and hit_cache.menu_count > 0;
}

/// Pending requests also participate in sibling-menu dismissal before paint.
pub fn menuRequested() bool {
    return hit_cache.menu_open;
}

pub fn standaloneMenuOpen() bool {
    return menuOpen() and hit_cache.menu_dock_id == STANDALONE_DOCK_ID;
}

pub fn workspaceMenuOpen() bool {
    return menuOpen() and hit_cache.menu_dock_id != STANDALONE_DOCK_ID;
}

pub fn closeMenu() void {
    hit_cache.menu_open = false;
    hit_cache.menu_focus_action = null;
}

/// Setup auth input belongs to onboarding. Navigation operates its context
/// menu; typing/paste dismisses the menu and continues to the setup terminal.
pub fn handleStandaloneMenuKeyDown(state: *app_state.AppState, event: *const palette.event.KeyEvent) bool {
    if (!standaloneMenuOpen()) return false;
    switch (event.key) {
        .escape, .tab, .up, .down, .home, .end, .@"return", .space => return handlePaletteKeyDown(state, event),
        else => {
            closeMenu();
            return false;
        },
    }
}

pub fn handlePaletteKeyDown(state: *app_state.AppState, event: *const palette.event.KeyEvent) bool {
    if (menuOpen()) {
        defer state.markDirty();
        if (!event.down) return true;
        switch (event.key) {
            .escape, .tab => closeMenu(),
            .up, .down, .home, .end => {
                var rows: [14]TerminalContextMenuAction = undefined;
                var count: usize = 0;
                var selected: ?usize = null;
                for (hit_cache.menu_hits[0..hit_cache.menu_count]) |hit| {
                    if (!hit.enabled) continue;
                    if (hit_cache.menu_focus_action == hit.action) selected = count;
                    rows[count] = hit.action;
                    count += 1;
                }
                if (count > 0) {
                    const index = switch (event.key) {
                        .home => 0,
                        .end => count - 1,
                        .up => if (selected) |i| (i + count - 1) % count else count - 1,
                        else => if (selected) |i| (i + 1) % count else 0,
                    };
                    hit_cache.menu_focus_action = rows[index];
                }
            },
            .@"return", .space => {
                if (hit_cache.menu_focus_action) |action| {
                    if (dockMutable(state, hit_cache.menu_dock_id)) |dock| performContextMenuAction(state, dock, action);
                    closeMenu();
                }
            },
            else => {},
        }
        return true;
    }
    if (!terminalCopyShortcut(event) or !selection_state.active) return false;
    return copySelectionToClipboard(state);
}

pub fn handlePaletteMouseMotion(state: *app_state.AppState, x: f32, y: f32, buttons: palette.event.ButtonState) bool {
    if (pending_link_click.active and selectionDragDistanceExceededFrom(pending_link_click.start_x, pending_link_click.start_y, x, y)) {
        // A press on a link that turns into a drag selects text from the
        // press point instead of opening the link.
        const click = pending_link_click;
        pending_link_click = .{};
        if (buttons.left) beginSelectionDragFromLink(state, click);
    }
    if (routeTerminalMouseMotion(state, x, y, buttons)) return true;
    if (!selection_state.dragging) return false;
    updateSelectionFocus(state, x, y) orelse return true;
    selection_state.moved = true;
    if (!selection_state.active and selectionDragDistanceExceeded(x, y)) {
        selection_state.active = true;
    }
    return true;
}

const RelaunchHit = struct {
    dock_id: u32 = 0,
    rect: palette.Rect = .{},
};

var relaunch_hits: [MAX_PANE_HITS]RelaunchHit = undefined;
var relaunch_hit_count: usize = 0;

fn relaunchHitAt(x: f32, y: f32) ?RelaunchHit {
    var i = relaunch_hit_count;
    while (i > 0) {
        i -= 1;
        if (rectContains(relaunch_hits[i].rect, x, y)) return relaunch_hits[i];
    }
    return null;
}

pub fn mouseShapeAtPoint(state: *const app_state.AppState, x: f32, y: f32) ?ghostty_vt.MouseShape {
    if (relaunchHitAt(x, y) != null) return .pointer;
    const target = paneAtPoint(x, y) orelse return null;
    const dock = dockConst(state, target.dock_id) orelse return null;
    return dock.mouseShapeForPane(target.pane_id);
}

fn routeTerminalMouseMotion(state: *app_state.AppState, x: f32, y: f32, buttons: palette.event.ButtonState) bool {
    const target = paneAtPoint(x, y) orelse return false;
    var dock = dockMutable(state, target.dock_id) orelse return false;
    return dock.handleMouseMotion(
        target.pane_id,
        terminalPressedMouseButton(buttons),
        x - target.rect.x,
        y - target.rect.y,
        target.rect.w,
        target.rect.h,
    );
}

fn terminalPressedMouseButton(buttons: palette.event.ButtonState) ?u8 {
    if (buttons.left) return 1;
    if (buttons.middle) return 2;
    if (buttons.right) return 3;
    if (buttons.back) return 4;
    if (buttons.forward) return 5;
    return null;
}

pub fn handlePaletteMouseButton(state: *app_state.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (state.project_controller.projects.items.len == 0) return false;
    return handleMouseButtonInPanes(state, x, y, button, down, clicks);
}

fn handleMouseButtonInPanes(state: *app_state.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (button == 1 and !down and pending_link_click.active) return finishPendingLinkClick(state, x, y);
    if (button == 1 and hit_cache.menu_open) {
        if (!down) return true;
        const dock = dockMutable(state, hit_cache.menu_dock_id) orelse {
            closeMenu();
            return false;
        };
        var i: usize = 0;
        while (i < hit_cache.menu_count) : (i += 1) {
            const hit = hit_cache.menu_hits[i];
            if (!hit.enabled or !rectContains(hit.rect, x, y)) continue;
            performContextMenuAction(state, dock, hit.action);
            hit_cache.menu_open = false;
            return true;
        }
        if (!rectContains(hit_cache.menu_panel, x, y)) {
            hit_cache.menu_open = false;
            return true;
        }
        return true;
    }
    if (button == 1 and down) {
        if (relaunchHitAt(x, y)) |hit| {
            state.restartTerminalDockForWorkspace(state.project_controller.selected_index, hit.dock_id) catch {
                state.setSidebarNotice("Could not relaunch terminal.");
            };
            state.noteInteraction();
            return true;
        }
    }
    if (button == 3 and rightClickSelectedPane(state, x, y, down)) return true;
    if (routeTerminalMouseButton(state, x, y, button, down)) return true;
    if (button == 1 and selection_state.dragging) {
        if (!down) {
            _ = updateSelectionFocus(state, x, y);
            selection_state.dragging = false;
            if (!selection_state.moved) selection_state.active = false;
            return true;
        }
    }
    if (!down) return false;

    if (button == 1) {
        if (tabAtPoint(x, y)) |target| {
            hit_cache.dock_id = target.dock_id;
            var dock = dockMutable(state, target.dock_id) orelse return false;
            dock.selectTab(target.index);
            focusTerminal(state);
            if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
            hit_cache.menu_open = false;
            return true;
        }
        // Double-click selects a word, triple-click the (soft-wrapped) line.
        if (clicks >= 2 and selectWordOrLineAt(state, x, y, clicks)) return true;
        if (beginPendingLinkClick(state, x, y)) return true;
        // Try to begin a selection candidate first — it requires both a pane
        // hit AND a valid cell at the click, so clicks in the inset/padding
        // zone fall through to the focus-only branch below.
        if (beginSelectionCandidate(state, x, y)) return true;
        if (paneAtPoint(x, y)) |target| {
            hit_cache.dock_id = target.dock_id;
            var dock = dockMutable(state, target.dock_id) orelse return false;
            dock.focusPane(target.pane_id);
            focusTerminal(state);
            clearSelection();
            if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
            hit_cache.menu_open = false;
            return true;
        }
        return false;
    }

    if (button == 3) {
        if (tabAtPoint(x, y)) |target| {
            hit_cache.dock_id = target.dock_id;
            var dock = dockMutable(state, target.dock_id) orelse return false;
            dock.selectTab(target.index);
            focusTerminal(state);
            openContextMenu(.tab, target.index, 0, x, y);
            if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
            return true;
        }
        if (paneAtPoint(x, y)) |target| {
            hit_cache.dock_id = target.dock_id;
            var dock = dockMutable(state, target.dock_id) orelse return false;
            dock.focusPane(target.pane_id);
            if (workspacePaneIdForDock(state, target.dock_id)) |workspace_pane_id| {
                _ = state.focusCurrentProjectWorkspacePane(workspace_pane_id);
            }
            focusTerminal(state);
            if (!selectionAffectsPane(target.dock_id, target.pane_id)) clearSelection();
            openPaneContextMenu(state, target, x, y);
            if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
            return true;
        }
    }
    return false;
}

fn routeTerminalMouseButton(state: *app_state.AppState, x: f32, y: f32, button: u8, down: bool) bool {
    const target = paneAtPoint(x, y) orelse return false;
    hit_cache.dock_id = target.dock_id;
    var dock = dockMutable(state, target.dock_id) orelse return false;
    dock.focusPane(target.pane_id);
    if (workspacePaneIdForDock(state, target.dock_id)) |workspace_pane_id| {
        _ = state.focusCurrentProjectWorkspacePane(workspace_pane_id);
    }
    focusTerminal(state);
    if (!dock.handleMouseButton(target.pane_id, button, down, x - target.rect.x, y - target.rect.y, target.rect.w, target.rect.h)) {
        return false;
    }
    clearSelection();
    hit_cache.menu_open = false;
    if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
    return true;
}

fn rightClickSelectedPane(state: *app_state.AppState, x: f32, y: f32, down: bool) bool {
    const target = paneAtPoint(x, y) orelse return false;
    if (!selectionAffectsPane(target.dock_id, target.pane_id)) return false;
    if (!down) return true;
    hit_cache.dock_id = target.dock_id;
    var dock = dockMutable(state, target.dock_id) orelse return false;
    dock.focusPane(target.pane_id);
    if (workspacePaneIdForDock(state, target.dock_id)) |workspace_pane_id| {
        _ = state.focusCurrentProjectWorkspacePane(workspace_pane_id);
    }
    focusTerminal(state);
    openPaneContextMenu(state, target, x, y);
    if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
    return true;
}

pub fn handlePaletteWheel(state: *app_state.AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (wheel_y == 0.0 or state.project_controller.projects.items.len == 0) return false;
    return handleWheelInPanes(state, x, y, wheel_y);
}

fn handleWheelInPanes(state: *app_state.AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (wheel_y == 0.0) return false;
    if (paneAtPoint(x, y)) |target| {
        hit_cache.dock_id = target.dock_id;
        var dock = dockMutable(state, target.dock_id) orelse return false;
        dock.focusPane(target.pane_id);
        focusTerminal(state);
        hit_cache.menu_open = false;
        _ = dock.handleWheel(state.allocator, target.pane_id, wheel_y, x - target.rect.x, y - target.rect.y, target.rect.w, target.rect.h);
        if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
        return true;
    }
    return false;
}

fn renderTabs(state: *app_state.AppState, dock: anytype, header: palette.Rect) void {
    const tab_h = theme.scaledUi(theme.ui.CONTROL_SM);
    const font = theme.scaledUi(theme.ui.FONT_META);
    const radius = theme.scaledUi(theme.ui.RADIUS_SM);
    var x = header.x + theme.scaledUi(92.0);
    for (dock.tabs.items, 0..) |_, index| {
        var title_buf: [96]u8 = undefined;
        const label = dock.tabTitle(index, &title_buf);
        const measured = text_measure.textWidth(.ui, font, label);
        const tab_w = theme.clampf(measured + theme.scaledUi(20.0), theme.scaledUi(72.0), theme.scaledUi(180.0));
        const tab_rect = theme.ui.snapEdges(palette.Rect{ .x = x, .y = header.y + (header.h - tab_h) * 0.5, .w = tab_w, .h = tab_h });
        appendTabHit(index, tab_rect);
        const active = index == dock.active_tab_index;
        if (active) {
            state.palette_overlay_batch.panel(
                state.allocator,
                tab_rect,
                paletteColor(theme.ui.surfaceSelected()),
                paletteColor(theme.ui.borderSelected()),
                radius,
                theme.ui.hairlineWidth(),
            ) catch {};
        }
        const text_h = font * 1.25;
        queueText(state, .{ .x = tab_rect.x + theme.scaledUi(10.0), .y = tab_rect.y + (tab_rect.h - text_h) * 0.5, .w = tab_rect.w - theme.scaledUi(20.0), .h = text_h }, label, paletteColor(if (active) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), font, tab_rect);
        x += tab_w + theme.scaledUi(6.0);
        if (x > header.x + header.w - theme.scaledUi(80.0)) break;
    }
}

fn renderPaneNode(state: *app_state.AppState, dock: anytype, node: anytype, rect: palette.Rect, viewport_clip: palette.Rect) void {
    switch (node.*) {
        .leaf => |leaf| renderPane(state, dock, leaf.id, rect, viewport_clip),
        .split => |split| {
            const divider = theme.ui.hairlineWidth();
            if (split.axis == .vertical) {
                const split_x = @round(rect.x + rect.w * split.ratio);
                renderPaneNode(state, dock, split.first, .{ .x = rect.x, .y = rect.y, .w = split_x - rect.x, .h = rect.h }, viewport_clip);
                renderPaneNode(state, dock, split.second, .{ .x = split_x, .y = rect.y, .w = rect.x + rect.w - split_x, .h = rect.h }, viewport_clip);
                queueRect(state, .{ .x = split_x, .y = rect.y, .w = divider, .h = rect.h }, paletteColor(theme.ui.dividerColor()));
            } else {
                const split_y = @round(rect.y + rect.h * split.ratio);
                renderPaneNode(state, dock, split.first, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = split_y - rect.y }, viewport_clip);
                renderPaneNode(state, dock, split.second, .{ .x = rect.x, .y = split_y, .w = rect.w, .h = rect.y + rect.h - split_y }, viewport_clip);
                queueRect(state, .{ .x = rect.x, .y = split_y, .w = rect.w, .h = divider }, paletteColor(theme.ui.dividerColor()));
            }
        },
    }
}

fn renderPane(state: *app_state.AppState, dock: anytype, pane_id: u32, rect: palette.Rect, viewport_clip: palette.Rect) void {
    // `rect` is the full pane bounds; `grid_rect` is inset on all sides so
    // cell output gets breathing room without pulling the focus border or
    // mouse hit envelope inward (the focus border should hug the dock edge
    // for outermost panes, not float at the inset).
    const inset = terminalPaneHorizontalInset();
    const grid_rect = palette.Rect{
        .x = rect.x + inset,
        .y = rect.y + inset,
        .w = @max(rect.w - inset * 2.0, 1.0),
        .h = @max(rect.h - inset * 2.0, 1.0),
    };
    appendPaneHit(pane_id, grid_rect);
    // A failed resize must be visible in diagnostics: the session's cell
    // counts are updated before the fallible daemon/model steps, so a single
    // failure makes later frames see "no size change" and never retry,
    // leaving the PTY/model at the wrong size.
    if (!defer_resize_for_motion) {
        dock.resizePaneToFit(state.allocator, pane_id, grid_rect.w, grid_rect.h) catch |err| {
            runtime_log.diagnostic("terminal resizePaneToFit failed pane={d} err={s}", .{ pane_id, @errorName(err) });
        };
    }
    // Another client (the web app) may have resized the shared daemon PTY.
    // Re-assert this client's grid only when the window is focused AND the
    // user recently interacted with it — tmux `window-size latest` semantics.
    // Focus alone is not enough: a desktop left focused-but-idle would
    // otherwise win the PTY size back every poll from a phone/browser client
    // the user is actively using (size tug-of-war). Web behaves symmetrically
    // by re-sending its size only on its own focus/layout events.
    if (state.window_input_focus and
        platform_runtime.unixTimestampMs() - state.last_user_input_ms < TERMINAL_SIZE_REASSERT_INPUT_WINDOW_MS)
    {
        dock.reassertPaneDaemonSize(state.allocator, pane_id) catch |err| {
            runtime_log.diagnostic("terminal size reassert failed pane={d} err={s}", .{ pane_id, @errorName(err) });
        };
    }
    const render_state = dock.renderStateForPane(pane_id) orelse {
        var status_buf: [192]u8 = undefined;
        queueRect(state, rect, paletteColor(theme.background()));
        renderStatus(state, rect, dock.statusText(&status_buf));
        return;
    };
    renderViewport(state, pane_id, render_state, dock.terminalForPane(pane_id), grid_rect, dock.font_scale, viewport_clip, paneScrollRow(dock, pane_id));
    if (dock.scrollbarForPane(pane_id)) |scrollbar| {
        renderTerminalScrollbar(state, rect, grid_rect, scrollbar);
    }
    dock.markPaneRendered(pane_id);
    // Exited/stopped workspace terminal: show an in-pane recovery bar with a
    // direct Relaunch button instead of leaving a dead pane with no cue.
    if (hit_cache.dock_id != STANDALONE_DOCK_ID) {
        if (dock.findPaneByIdConst(pane_id)) |pane| {
            if (pane.session) |session| {
                if (!session.isRunning()) {
                    var exit_buf: [192]u8 = undefined;
                    renderExitedBanner(state, rect, viewport_clip, session.statusText(&exit_buf));
                }
            }
        }
    }
    // Workspace panes own the outer focus/status frame. Internal terminal
    // splits retain an indicator without duplicating that frame.
    if (dock.activePaneConst()) |active| {
        if (active.id == pane_id and state.terminal_controller.focused and !std.meta.eql(rect, viewport_clip)) {
            queueRect(state, .{ .x = rect.x, .y = rect.y, .w = @max(@round(theme.scaledUi(1.0)), 1.0), .h = rect.h }, paletteColor(theme.accent()));
        }
    }
}

fn renderViewport(state: *app_state.AppState, pane_id: u32, render_state: *const ghostty_vt.RenderState, terminal_model: ?*ghostty_vt.Terminal, rect: palette.Rect, font_scale: f32, viewport_clip: palette.Rect, scroll_row: usize) void {
    if (render_state.rows == 0 or render_state.cols == 0) return;
    if (terminal_model) |model| {
        if (model.screens.active.kitty_images.dirty) {
            image_texture_cache.invalidateTerminal(state, @intFromPtr(model));
        }
    }
    const dock_id = hit_cache.dock_id;
    const cache = draw_cache.entryFor(dock_id, pane_id);
    const selection_dynamic = selectionAffectsPane(dock_id, pane_id);
    const cols_f = @as(f32, @floatFromInt(render_state.cols));
    const rows_f = @as(f32, @floatFromInt(render_state.rows));
    const cell_w = terminalRenderCellSize(terminal.CELL_PIXEL_WIDTH, font_scale);
    const cell_h = terminalRenderCellSize(terminal.CELL_PIXEL_HEIGHT, font_scale);
    const grid_rect = palette.Rect{
        .x = rect.x,
        .y = rect.y,
        .w = @min(cell_w * cols_f, rect.w),
        .h = @min(cell_h * rows_f, rect.h),
    };
    logTerminalViewport("rebuild", dock_id, pane_id, rect, render_state, font_scale);
    const font_size = terminalFontSizeForCell(cell_w, cell_h);
    const text_y_offset = @max((cell_h - font_size) * 0.34, 0.0);

    const row_data = render_state.row_data.slice();
    const row_cells = row_data.items(.cells);
    const row_selections = row_data.items(.selection);
    const row_dirties = row_data.items(.dirty);
    const visible_rows = @min(row_cells.len, @as(usize, @intFromFloat(@ceil(rect.h / cell_h))));
    const visible_cols = @min(@as(usize, render_state.cols), @as(usize, @intFromFloat(@ceil(rect.w / cell_w))));
    const row_start = visibleRowStart(render_state, visible_rows);
    const geometry_valid = cache.geometryValidFor(render_state, rect, font_scale, row_start, visible_rows, selection_dynamic);
    const cursor_y: u16 = if (render_state.cursor.viewport) |cursor| @intCast(cursor.y) else 0;
    const cursor_changed = !geometry_valid or cache.cursorStateChanged(render_state);
    const cache_ready = cache.prepareRows(state.allocator, visible_rows, !geometry_valid);
    const rebuild_all = !cache_ready or
        !geometry_valid or
        render_state.dirty == .full or
        selection_dynamic or
        drawCacheBypassEnabled();

    // Terminal viewport background. Rows below are independently cached so a
    // one-line TUI update does not rebuild every visible terminal cell.
    queueRect(state, rect, rgbPaletteColor(render_state.colors.background, 1.0));

    for (0..visible_rows) |visual_y| {
        const model_y = row_start + visual_y;
        const row_y = grid_rect.y + @as(f32, @floatFromInt(visual_y)) * cell_h;
        if (row_y >= rect.y + rect.h) break;
        const cursor_row_changed = cursor_changed and
            ((cache.cursor_visible and cache.cursor_y == model_y) or
                (render_state.cursor.visible and cursor_y == model_y));
        const row_cache = if (cache_ready) &cache.row_caches.items[visual_y] else null;
        const rebuild_row = terminalRowNeedsRebuild(
            rebuild_all,
            row_cache != null and row_cache.?.active,
            render_state.dirty == .partial and row_dirties[model_y],
            cursor_row_changed,
        );
        if (!rebuild_row) {
            replayCachedRow(state, row_cache.?, rect, viewport_clip);
            continue;
        }

        if (row_cache) |cached_row| {
            cached_row.beginRebuild(state.allocator, rect);
            active_capture = cached_row;
        }
        renderViewportRow(
            state,
            pane_id,
            render_state,
            rect,
            grid_rect,
            row_cells[model_y],
            row_selections[model_y],
            model_y,
            scroll_row,
            visual_y,
            visible_cols,
            cell_w,
            cell_h,
            font_size,
            text_y_offset,
        );
        active_capture = null;
    }
    if (cache_ready) {
        cache.noteRendered(dock_id, pane_id, render_state, rect, font_scale, row_start, visible_rows, selection_dynamic);
    }
    if (terminal_model) |model| {
        renderTerminalImages(state, model, grid_rect, rect, cell_w, cell_h);
        model.screens.active.kitty_images.dirty = false;
    }
}

fn terminalRowNeedsRebuild(rebuild_all: bool, cache_active: bool, row_dirty: bool, cursor_row_changed: bool) bool {
    return rebuild_all or !cache_active or row_dirty or cursor_row_changed;
}

fn renderViewportRow(
    state: *app_state.AppState,
    pane_id: u32,
    render_state: *const ghostty_vt.RenderState,
    rect: palette.Rect,
    grid_rect: palette.Rect,
    cells: anytype,
    selection: anytype,
    model_y: usize,
    scroll_row: usize,
    visual_y: usize,
    visible_cols: usize,
    cell_w: f32,
    cell_h: f32,
    font_size: f32,
    text_y_offset: f32,
) void {
    // One terminal grid row. Only dirty/cursor-affected rows reach this path.
    const cells_slice = cells.slice();
    const raw_cells = cells_slice.items(.raw);
    const row_styles = cells_slice.items(.style);
    const row_graphemes = cells_slice.items(.grapheme);
    const url_ranges = terminalUrlCellRanges(state.allocator, cells) catch TerminalUrlCellRanges{};
    const row_visible_cols = @min(raw_cells.len, visible_cols);
    for (raw_cells[0..row_visible_cols], 0..) |raw_cell, x| {
        const span = @as(f32, @floatFromInt(cellWidthCells(raw_cell)));
        const cell_rect = terminalCellRect(grid_rect, cell_w, cell_h, x, visual_y, span);
        if (cell_rect.x >= rect.x + rect.w) break;
        var draw_cursor_overlay = false;
        // Bar, underline, and hollow cursors must be the final cell command so
        // explicit TUI backgrounds and glyphs cannot paint over them.
        defer if (draw_cursor_overlay) drawCursor(state, render_state, cell_rect, rect);
        const cell_style = styleForCell(raw_cell, row_styles, x);
        var bg = cell_style.bg(&raw_cell, &render_state.colors.palette) orelse render_state.colors.background;
        var fg = cell_style.fg(.{ .default = render_state.colors.foreground, .palette = &render_state.colors.palette, .bold = .bright });
        if (cell_style.flags.inverse) {
            const swap = bg;
            bg = fg;
            fg = swap;
        }
        if (selection) |range| {
            if (x >= range[0] and x <= range[1]) bg = blendRgb(bg, render_state.colors.foreground, 0.22);
        }
        if (selectionCoversCell(hit_cache.dock_id, pane_id, x, model_y + scroll_row)) {
            bg = blendRgb(bg, render_state.colors.foreground, 0.32);
        }
        if (render_state.cursor.viewport) |cursor| {
            if (cursor.x == x and cursor.y == model_y and render_state.cursor.visible) {
                if (render_state.cursor.visual_style == .block) {
                    const cursor_fill = render_state.colors.cursor orelse render_state.colors.foreground;
                    bg = blendRgb(bg, cursor_fill, 0.62);
                    fg = render_state.colors.background;
                } else {
                    draw_cursor_overlay = true;
                }
            }
        }
        if (!rgbEql(bg, render_state.colors.background) or rawCellNeedsFill(raw_cell)) {
            queueClippedRect(state, cell_rect, rgbPaletteColor(bg, 1.0), rect);
        }
        if (!raw_cell.hasText() or raw_cell.wide == .spacer_tail) continue;
        if (raw_cell.codepoint() == ghostty_vt.kitty.graphics.unicode.placeholder) continue;
        var text_buf: [128]u8 = undefined;
        const text = cellText(raw_cell, graphemesForCell(raw_cell, row_graphemes, x), &text_buf) orelse continue;
        const glyph_kind = terminalGlyphKind(raw_cell.codepoint());
        if (glyph_kind == .powerline) {
            queuePowerlineGlyph(state, cell_rect, raw_cell.codepoint(), rgbPaletteColor(fg, foregroundAlpha(cell_style)), rect);
            continue;
        }
        if (queueTerminalCellGeometry(state, cell_rect, raw_cell.codepoint(), rgbPaletteColor(fg, foregroundAlpha(cell_style)), rect)) continue;
        const glyph_y_offset = text_y_offset - cell_h * glyphBaselineLiftFraction(raw_cell.codepoint());
        const text_rect = terminalTextRect(cell_rect, glyph_y_offset, glyph_kind);
        const draw_font_size = terminalTextFontSize(font_size, glyph_kind);
        queueTerminalText(state, text_rect, text, rgbPaletteColor(fg, foregroundAlpha(cell_style)), draw_font_size, intersectRect(if (glyph_kind != .text or glyphNeedsRelaxedClip(raw_cell.codepoint())) rect else cell_rect, rect), glyph_kind);
        if (url_ranges.covers(x)) drawTerminalLinkUnderline(state, cell_rect, rgbPaletteColor(fg, foregroundAlpha(cell_style)), rect);
    }
}

fn renderStatus(state: *app_state.AppState, rect: palette.Rect, label: []const u8) void {
    queueText(state, .{
        .x = rect.x + theme.scaledUi(16.0),
        .y = rect.y + theme.scaledUi(18.0),
        .w = rect.w - theme.scaledUi(32.0),
        .h = theme.scaledUi(24.0),
    }, label, paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(14.0), rect);
}

fn replayCachedRow(state: *app_state.AppState, cache: *const TerminalRowDrawCache, rect: palette.Rect, viewport_clip: palette.Rect) void {
    const offset: palette.draw.Vec2 = .{
        .x = rect.x - cache.origin.x,
        .y = rect.y - cache.origin.y,
    };
    for (cache.commands.items) |command| {
        const translated = translatedCachedDrawCommand(command, offset);
        if (!cachedDrawCommandIntersects(translated, viewport_clip)) continue;
        switch (translated) {
            .rect => |cmd| queueClippedRect(state, cmd.rect, cmd.color, cmd.clip),
            .border => |cmd| queueClippedBorder(state, cmd.rect, cmd.color, cmd.radius, cmd.width, cmd.clip),
            .triangle => |cmd| queueTriangle(state, cmd.p0, cmd.p1, cmd.p2, cmd.color, cmd.clip),
            .terminal_text => |cmd| queueTerminalText(state, cmd.rect, cmd.value, cmd.color, cmd.font_size, cmd.clip, cmd.glyph_kind),
        }
    }
}

fn cachedDrawCommandIntersects(command: CachedDrawCommand, viewport_clip: palette.Rect) bool {
    const bounds: palette.Rect = switch (command) {
        .rect => |cmd| cmd.rect,
        .border => |cmd| cmd.rect,
        .triangle => |cmd| triangleBounds(cmd.p0, cmd.p1, cmd.p2),
        .terminal_text => |cmd| cmd.rect,
    };
    const command_clip: ?palette.Rect = switch (command) {
        .rect => |cmd| cmd.clip,
        .border => |cmd| cmd.clip,
        .triangle => |cmd| cmd.clip,
        .terminal_text => |cmd| cmd.clip,
    };
    const visible = intersectRect(bounds, viewport_clip) orelse return false;
    return if (command_clip) |clip| intersectRect(visible, clip) != null else true;
}

fn triangleBounds(p0: palette.draw.Vec2, p1: palette.draw.Vec2, p2: palette.draw.Vec2) palette.Rect {
    const x0 = @min(p0.x, @min(p1.x, p2.x));
    const y0 = @min(p0.y, @min(p1.y, p2.y));
    const x1 = @max(p0.x, @max(p1.x, p2.x));
    const y1 = @max(p0.y, @max(p1.y, p2.y));
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

fn translatedCachedDrawCommand(command: CachedDrawCommand, offset: palette.draw.Vec2) CachedDrawCommand {
    return switch (command) {
        .rect => |cmd| .{ .rect = .{
            .rect = translatedRect(cmd.rect, offset),
            .color = cmd.color,
            .clip = translatedOptionalRect(cmd.clip, offset),
        } },
        .border => |cmd| .{ .border = .{
            .rect = translatedRect(cmd.rect, offset),
            .color = cmd.color,
            .radius = cmd.radius,
            .width = cmd.width,
            .clip = translatedOptionalRect(cmd.clip, offset),
        } },
        .triangle => |cmd| .{ .triangle = .{
            .p0 = translatedPoint(cmd.p0, offset),
            .p1 = translatedPoint(cmd.p1, offset),
            .p2 = translatedPoint(cmd.p2, offset),
            .color = cmd.color,
            .clip = translatedOptionalRect(cmd.clip, offset),
        } },
        .terminal_text => |cmd| .{ .terminal_text = .{
            .rect = translatedRect(cmd.rect, offset),
            .value = cmd.value,
            .color = cmd.color,
            .font_size = cmd.font_size,
            .clip = translatedOptionalRect(cmd.clip, offset),
            .glyph_kind = cmd.glyph_kind,
        } },
    };
}

fn translatedRect(rect: palette.Rect, offset: palette.draw.Vec2) palette.Rect {
    return .{ .x = rect.x + offset.x, .y = rect.y + offset.y, .w = rect.w, .h = rect.h };
}

fn translatedOptionalRect(rect: ?palette.Rect, offset: palette.draw.Vec2) ?palette.Rect {
    return translatedRect(rect orelse return null, offset);
}

fn translatedPoint(point: palette.draw.Vec2, offset: palette.draw.Vec2) palette.draw.Vec2 {
    return .{ .x = point.x + offset.x, .y = point.y + offset.y };
}

/// Renders Kitty image placements stored by Ghostty VT into the terminal grid.
fn renderTerminalImages(state: *app_state.AppState, model: *const ghostty_vt.Terminal, grid_rect: palette.Rect, clip: palette.Rect, cell_w: f32, cell_h: f32) void {
    const storage = &model.screens.active.kitty_images;
    if (storage.images.count() == 0 or storage.placements.count() == 0) return;
    const model_cell_w = model.width_px / @max(model.cols, 1);
    const model_cell_h = model.height_px / @max(model.rows, 1);
    if (model_cell_w == 0 or model_cell_h == 0) return;
    const scale_x = cell_w / @as(f32, @floatFromInt(model_cell_w));
    const scale_y = cell_h / @as(f32, @floatFromInt(model_cell_h));

    renderPinnedTerminalImages(state, model, storage, grid_rect, clip, scale_x, scale_y);

    const top = model.screens.active.pages.getTopLeft(.viewport);
    const bottom = model.screens.active.pages.getBottomRight(.viewport) orelse return;
    var iterator = ghostty_vt.kitty.graphics.unicode.placementIterator(top, bottom);
    while (iterator.next()) |virtual_placement| {
        var image = storage.imageById(virtual_placement.image_id) orelse continue;
        const placement = virtual_placement.renderPlacement(storage, &image, model_cell_w, model_cell_h) catch continue;
        if (placement.dest_width == 0 or placement.dest_height == 0) continue;
        const viewport = model.screens.active.pages.pointFromPin(.viewport, placement.top_left) orelse continue;
        const texture_id = ensureTerminalImageTexture(state, model, &image) orelse continue;
        const dest: palette.Rect = .{
            .x = grid_rect.x + @as(f32, @floatFromInt(viewport.viewport.x)) * cell_w + @as(f32, @floatFromInt(placement.offset_x)) * scale_x,
            .y = grid_rect.y + @as(f32, @floatFromInt(viewport.viewport.y)) * cell_h + @as(f32, @floatFromInt(placement.offset_y)) * scale_y,
            .w = @as(f32, @floatFromInt(placement.dest_width)) * scale_x,
            .h = @as(f32, @floatFromInt(placement.dest_height)) * scale_y,
        };
        queueTerminalImage(state, dest, texture_id, terminalImageUv(&image, placement.source_x, placement.source_y, placement.source_width, placement.source_height), clip);
    }
}

/// Renders non-virtual Kitty placements anchored directly to terminal pins.
fn renderPinnedTerminalImages(state: *app_state.AppState, model: *const ghostty_vt.Terminal, storage: *const ghostty_vt.kitty.graphics.ImageStorage, grid_rect: palette.Rect, clip: palette.Rect, scale_x: f32, scale_y: f32) void {
    var iterator = storage.placements.iterator();
    while (iterator.next()) |entry| {
        const placement = entry.value_ptr;
        const pin = switch (placement.location) {
            .pin => |value| value,
            .virtual => continue,
        };
        var image = storage.imageById(entry.key_ptr.image_id) orelse continue;
        const viewport = model.screens.active.pages.pointFromPin(.viewport, pin.*) orelse continue;
        const size = placement.pixelSize(image, model);
        if (size.width == 0 or size.height == 0) continue;
        const texture_id = ensureTerminalImageTexture(state, model, &image) orelse continue;
        const source_x = @min(placement.source_x, image.width);
        const source_y = @min(placement.source_y, image.height);
        const source_width = @min(if (placement.source_width > 0) placement.source_width else image.width, image.width - source_x);
        const source_height = @min(if (placement.source_height > 0) placement.source_height else image.height, image.height - source_y);
        const dest: palette.Rect = .{
            .x = grid_rect.x + @as(f32, @floatFromInt(viewport.viewport.x)) * (scale_x * @as(f32, @floatFromInt(model.width_px / @max(model.cols, 1)))) + @as(f32, @floatFromInt(placement.x_offset)) * scale_x,
            .y = grid_rect.y + @as(f32, @floatFromInt(viewport.viewport.y)) * (scale_y * @as(f32, @floatFromInt(model.height_px / @max(model.rows, 1)))) + @as(f32, @floatFromInt(placement.y_offset)) * scale_y,
            .w = @as(f32, @floatFromInt(size.width)) * scale_x,
            .h = @as(f32, @floatFromInt(size.height)) * scale_y,
        };
        queueTerminalImage(state, dest, texture_id, terminalImageUv(&image, source_x, source_y, source_width, source_height), clip);
    }
}

fn terminalImageUv(image: *const ghostty_vt.kitty.graphics.Image, x: u32, y: u32, width: u32, height: u32) palette.Rect {
    const image_w: f32 = @floatFromInt(@max(image.width, 1));
    const image_h: f32 = @floatFromInt(@max(image.height, 1));
    return .{
        .x = @as(f32, @floatFromInt(x)) / image_w,
        .y = @as(f32, @floatFromInt(y)) / image_h,
        .w = @as(f32, @floatFromInt(width)) / image_w,
        .h = @as(f32, @floatFromInt(height)) / image_h,
    };
}

fn ensureTerminalImageTexture(state: *app_state.AppState, model: *const ghostty_vt.Terminal, image: *const ghostty_vt.kitty.graphics.Image) ?u32 {
    const terminal_id = @intFromPtr(model);
    if (image_texture_cache.find(terminal_id, image.id)) |texture_id| return texture_id;
    const rgba = terminalImageRgba(state.allocator, image) orelse return null;
    defer if (rgba.owned) state.allocator.free(rgba.pixels);
    const texture = state.uploadRgbaTexture(image.width, image.height, rgba.pixels) orelse {
        runtime_log.diagnostic("terminal image texture upload failed image={d} format={s} size={d}x{d} bytes={d}", .{ image.id, @tagName(image.format), image.width, image.height, rgba.pixels.len });
        return null;
    };
    image_texture_cache.store(state, .{
        .active = true,
        .terminal_id = terminal_id,
        .image_id = image.id,
        .texture_id = texture.texture_id,
    });
    return texture.texture_id;
}

const TerminalRgbaPixels = struct {
    pixels: []const u8,
    owned: bool,
};

fn terminalImageRgba(allocator: std.mem.Allocator, image: *const ghostty_vt.kitty.graphics.Image) ?TerminalRgbaPixels {
    const pixel_count = std.math.mul(usize, image.width, image.height) catch return null;
    const rgba_len = std.math.mul(usize, pixel_count, 4) catch return null;
    // Image.Data is a union at the pin: a still-pending transmission has no
    // bytes yet and cannot be rendered this frame.
    const data = image.data.bytes() orelse return null;
    if (image.format == .rgba) {
        if (data.len != rgba_len) return null;
        return .{ .pixels = data, .owned = false };
    }
    const source_bpp: usize = switch (image.format) {
        .rgb => 3,
        .gray_alpha => 2,
        .gray => 1,
        .rgba => unreachable,
        .png => return null,
    };
    const source_len = std.math.mul(usize, pixel_count, source_bpp) catch return null;
    if (data.len != source_len) return null;
    const pixels = allocator.alloc(u8, rgba_len) catch return null;
    for (0..pixel_count) |index| {
        const src = index * source_bpp;
        const dst = index * 4;
        switch (image.format) {
            .rgb => {
                pixels[dst] = data[src];
                pixels[dst + 1] = data[src + 1];
                pixels[dst + 2] = data[src + 2];
                pixels[dst + 3] = 255;
            },
            .gray_alpha => {
                @memset(pixels[dst .. dst + 3], data[src]);
                pixels[dst + 3] = data[src + 1];
            },
            .gray => {
                @memset(pixels[dst .. dst + 3], data[src]);
                pixels[dst + 3] = 255;
            },
            .rgba, .png => unreachable,
        }
    }
    return .{ .pixels = pixels, .owned = true };
}

fn selectionAffectsPane(dock_id: u32, pane_id: u32) bool {
    return selection_state.active and selection_state.dock_id == dock_id and selection_state.pane_id == pane_id;
}

fn visibleRowStart(render_state: *const ghostty_vt.RenderState, visible_rows: usize) usize {
    if (render_state.screen != .alternate) return 0;
    if (visible_rows >= render_state.rows) return 0;
    return @as(usize, render_state.rows) - visible_rows;
}

/// Renders the terminal scrollback position indicator along the pane edge.
fn renderTerminalScrollbar(state: *app_state.AppState, pane_rect: palette.Rect, grid_rect: palette.Rect, scrollbar: terminal.TerminalScrollbar) void {
    if (scrollbar.len == 0 or scrollbar.total <= scrollbar.len) return;
    const pad_y = theme.scaledUi(TERMINAL_SCROLLBAR_VERTICAL_PAD_CSS);
    if (grid_rect.h <= pad_y * 2.0 + theme.scaledUi(TERMINAL_SCROLLBAR_MIN_THUMB_CSS)) return;

    const track_w = theme.scaledUi(TERMINAL_SCROLLBAR_TRACK_WIDTH_CSS);
    const edge_pad = theme.scaledUi(TERMINAL_SCROLLBAR_EDGE_PAD_CSS);
    const track: palette.Rect = .{
        .x = pane_rect.x + pane_rect.w - edge_pad - track_w,
        .y = grid_rect.y + pad_y,
        .w = track_w,
        .h = grid_rect.h - pad_y * 2.0,
    };

    const total_f: f32 = @floatFromInt(scrollbar.total);
    const len_f: f32 = @floatFromInt(scrollbar.len);
    const scrollable_rows = scrollbar.total - scrollbar.len;
    const offset_f: f32 = @floatFromInt(@min(scrollbar.offset, scrollable_rows));
    const scrollable_f: f32 = @floatFromInt(scrollable_rows);
    const thumb_h = @min(track.h, @max(theme.scaledUi(TERMINAL_SCROLLBAR_MIN_THUMB_CSS), track.h * (len_f / total_f)));
    const thumb_y = track.y + (track.h - thumb_h) * (offset_f / scrollable_f);

    queueRounded(state, track, paletteColor(theme.withAlpha(theme.COLOR_PANEL_MUTED, 140)), theme.scaledUi(2.0));
    const hovered = state.transcript_controller.palette_mouse_in_workspace and rectContains(track, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    queueRounded(state, .{ .x = track.x, .y = thumb_y, .w = track.w, .h = thumb_h }, paletteColor(theme.withAlpha(if (hovered) theme.COLOR_TEXT_SUBTLE else theme.borderMuted(), if (hovered) 220 else 128)), theme.scaledUi(2.0));
}

fn renderContextMenu(state: *app_state.AppState, dock: anytype, dock_rect: palette.Rect) void {
    if (!hit_cache.menu_open) return;
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    const mouse_ok = state.transcript_controller.palette_mouse_in_workspace;

    var actions: [14]TerminalContextMenuAction = undefined;
    var labels: [14][]const u8 = undefined;
    var enabled: [14]bool = undefined;
    var count: usize = 0;
    //NOTE: DIsabled for now b/c we dont to tradional tabs
    // actions[count] = .new_tab;
    // labels[count] = "New Tab";
    // enabled[count] = true;
    // count += 1;
    //NOTE: Didabling rihgt click agents since users is already in terminal
    // actions[count] = .new_claude_tab;
    // labels[count] = "New Claude Tab";
    // enabled[count] = true;
    // count += 1;
    // actions[count] = .new_opencode_tab;
    // labels[count] = "New OpenCode Tab";
    // enabled[count] = true;
    // count += 1;
    // actions[count] = .new_codex_tab;
    // labels[count] = "New Codex Tab";
    // enabled[count] = true;
    // count += 1;
    // actions[count] = .new_cursor_tab;
    // labels[count] = "New Cursor Tab";
    // enabled[count] = true;
    // count += 1;
    if (hit_cache.menu_dock_id == STANDALONE_DOCK_ID) {
        // The setup terminal is one command, not a workspace pane: only Copy.
        actions[count] = .copy_selection;
        labels[count] = "Copy";
        enabled[count] = selectionAffectsPane(hit_cache.menu_dock_id, hit_cache.menu_pane_id);
        count += 1;
        if (hit_cache.menu_kind == .pane and hit_cache.menu_link_len > 0) {
            actions[count] = .copy_link;
            labels[count] = "Copy link";
            enabled[count] = true;
            count += 1;
        }
    } else if (state.hasCustomTerminalLaunchProfile()) {
        actions[count] = .new_custom_tab;
        labels[count] = state.customTerminalLaunchProfileLabel();
        enabled[count] = true;
        count += 1;
    }
    if (hit_cache.menu_dock_id == STANDALONE_DOCK_ID) {
        // Copy only (above).
    } else if (hit_cache.menu_kind == .tab) {
        actions[count] = .rename_tab;
        labels[count] = "Rename tab";
        enabled[count] = true;
        count += 1;
        actions[count] = .close_tab;
        labels[count] = "Close tab";
        enabled[count] = dock.tabs.items.len > 1;
        count += 1;
    } else {
        const workspace_pane_id = workspacePaneIdForDock(state, hit_cache.menu_dock_id);
        const has_workspace_pane = workspace_pane_id != null;
        if (selectionAffectsPane(hit_cache.menu_dock_id, hit_cache.menu_pane_id)) {
            actions[count] = .copy_selection;
            labels[count] = "Copy";
            enabled[count] = true;
            count += 1;
        }
        if (hit_cache.menu_link_len > 0) {
            actions[count] = .copy_link;
            labels[count] = "Copy link";
            enabled[count] = true;
            count += 1;
        }
        actions[count] = .zoom_pane;
        labels[count] = if (workspace_pane_id) |pane_id|
            if (state.isCurrentProjectWorkspacePaneMaximized(pane_id)) "Unzoom pane" else "Zoom pane"
        else
            "Zoom pane";
        enabled[count] = if (workspace_pane_id) |pane_id| state.canToggleCurrentProjectWorkspacePaneMaximized(pane_id) else false;
        count += 1;
        actions[count] = .split_up;
        labels[count] = "Split above";
        enabled[count] = has_workspace_pane;
        count += 1;
        actions[count] = .split_down;
        labels[count] = "Split below";
        enabled[count] = has_workspace_pane;
        count += 1;
        actions[count] = .split_left;
        labels[count] = "Split left";
        enabled[count] = has_workspace_pane;
        count += 1;
        actions[count] = .split_right;
        labels[count] = "Split right";
        enabled[count] = has_workspace_pane;
        count += 1;
        actions[count] = .close_pane;
        labels[count] = "Close pane";
        enabled[count] = has_workspace_pane;
        count += 1;
    }

    const menu_w = theme.scaledUi(TERMINAL_CONTEXT_MENU_WIDTH);
    const pad = theme.scaledUi(context_menu.PAD_UI);
    const row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const separator_h = theme.scaledUi(context_menu.SEPARATOR_HEIGHT_UI);
    var separator_count: usize = 0;
    for (0..count) |index| {
        if (terminalMenuStartsGroup(actions[0..count], index)) separator_count += 1;
    }
    const menu_h = pad * 2.0 + row_h * @as(f32, @floatFromInt(count)) + separator_h * @as(f32, @floatFromInt(separator_count));
    var menu_x = hit_cache.menu_anchor.x;
    var menu_y = hit_cache.menu_anchor.y;
    if (menu_x + menu_w > dock_rect.x + dock_rect.w) menu_x = dock_rect.x + dock_rect.w - menu_w - theme.scaledUi(4.0);
    if (menu_y + menu_h > dock_rect.y + dock_rect.h) menu_y = dock_rect.y + dock_rect.h - menu_h - theme.scaledUi(4.0);

    menu_x = @max(dock_rect.x + theme.scaledUi(4.0), menu_x);
    menu_y = @max(dock_rect.y + theme.scaledUi(4.0), menu_y);
    hit_cache.menu_panel = context_menu.queuePanel(state, .{ .x = menu_x, .y = menu_y, .w = menu_w, .h = menu_h });

    hit_cache.menu_count = count;
    var i: usize = 0;
    var y = hit_cache.menu_panel.y + pad;
    while (i < count) : (i += 1) {
        if (terminalMenuStartsGroup(actions[0..count], i)) {
            context_menu.queueSeparator(state, hit_cache.menu_panel.x + pad, y, hit_cache.menu_panel.w - pad * 2.0);
            y += separator_h;
        }
        const row = palette.Rect{ .x = hit_cache.menu_panel.x + pad, .y = y, .w = hit_cache.menu_panel.w - pad * 2.0, .h = row_h };
        hit_cache.menu_hits[i] = .{ .action = actions[i], .rect = row, .enabled = enabled[i] };
        const keyboard_focused = hit_cache.menu_focus_action == actions[i];
        const hovered = keyboard_focused or (mouse_ok and enabled[i] and rectContains(row, mx, my));
        context_menu.queueRowState(state, row, hovered, keyboard_focused);
        const text_color = context_menu.actionColor(enabled[i], actions[i] == .close_pane or actions[i] == .close_tab);
        const glyph: []const u8 = switch (actions[i]) {
            .copy_selection, .copy_link => "\u{EBCC}",
            .close_pane, .close_tab => "\u{EA76}",
            .zoom_pane => "\u{F0616}",
            .split_up, .split_down => "\u{EB57}",
            .split_left, .split_right => "\u{EB56}",
            .rename_tab => "\u{EA73}",
            else => "\u{EA85}",
        };
        context_menu.queueIcon(state, row, glyph, text_color, hit_cache.menu_panel);
        context_menu.queueLabel(state, row, labels[i], text_color, theme.scaledUi(context_menu.CHECK_SLOT_UI), 0.0, hit_cache.menu_panel);
        y += row_h;
    }
}

fn terminalMenuStartsGroup(actions: []const TerminalContextMenuAction, index: usize) bool {
    if (index == 0) return false;
    return switch (actions[index]) {
        .zoom_pane, .split_up, .close_pane, .close_tab => true,
        else => false,
    };
}

fn performContextMenuAction(state: *app_state.AppState, dock: anytype, action: TerminalContextMenuAction) void {
    const focus_menu_dock_after = switch (action) {
        .split_up, .split_down, .split_left, .split_right, .zoom_pane, .close_pane => false,
        else => true,
    };
    const uses_workspace_pane_action = switch (action) {
        .split_up, .split_down, .split_left, .split_right, .zoom_pane, .close_pane => true,
        else => false,
    };
    switch (action) {
        .copy_selection => _ = copySelectionToClipboard(state),
        .copy_link => copyMenuLinkToClipboard(state),
        .new_tab => _ = state.createCurrentProjectTerminalTab(hit_cache.menu_dock_id, .{}),
        .new_claude_tab => _ = state.createCurrentProjectTerminalTab(hit_cache.menu_dock_id, .{ .kind = .claude, .label = "Claude" }),
        .new_opencode_tab => _ = state.createCurrentProjectTerminalTab(hit_cache.menu_dock_id, .{ .kind = .opencode, .label = "OpenCode" }),
        .new_codex_tab => _ = state.createCurrentProjectTerminalTab(hit_cache.menu_dock_id, .{ .kind = .codex, .label = "Codex" }),
        .new_cursor_tab => _ = state.createCurrentProjectTerminalTab(hit_cache.menu_dock_id, .{ .kind = .cursor, .label = "Cursor" }),
        .new_custom_tab => if (state.firstCustomTerminalLaunchProfile()) |profile| {
            _ = state.createCurrentProjectTerminalTab(hit_cache.menu_dock_id, profile);
        },
        .rename_tab => if (dock.activeTab()) |tab| dock.beginRenameTab(tab.id),
        .close_tab => dock.closeTab(state.allocator, hit_cache.menu_tab_index) catch |err| app_state.log.warn("failed to close terminal tab: {s}", .{@errorName(err)}),
        .split_up => if (workspacePaneIdForDock(state, hit_cache.menu_dock_id)) |pane_id| {
            _ = state.splitCurrentProjectWorkspacePaneTiledWithTerminalPlacement(pane_id, .horizontal, false);
        },
        .split_down => if (workspacePaneIdForDock(state, hit_cache.menu_dock_id)) |pane_id| {
            _ = state.splitCurrentProjectWorkspacePaneTiledWithTerminalPlacement(pane_id, .horizontal, true);
        },
        .split_left => if (workspacePaneIdForDock(state, hit_cache.menu_dock_id)) |pane_id| {
            _ = state.splitCurrentProjectWorkspacePaneTiledWithTerminalPlacement(pane_id, .vertical, false);
        },
        .split_right => if (workspacePaneIdForDock(state, hit_cache.menu_dock_id)) |pane_id| {
            _ = state.splitCurrentProjectWorkspacePaneTiledWithTerminalPlacement(pane_id, .vertical, true);
        },
        .zoom_pane => if (workspacePaneIdForDock(state, hit_cache.menu_dock_id)) |pane_id| {
            _ = state.toggleCurrentProjectWorkspacePaneMaximized(pane_id);
        },
        .close_pane => if (workspacePaneIdForDock(state, hit_cache.menu_dock_id)) |pane_id| {
            _ = state.closeCurrentProjectWorkspacePane(pane_id);
        },
    }
    if (focus_menu_dock_after) focusTerminal(state);
    if (!uses_workspace_pane_action and dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
}

fn workspacePaneIdForDock(state: *const app_state.AppState, dock_id: u32) ?app_state.WorkspacePaneId {
    if (state.project_controller.projects.items.len == 0) return null;
    const layout = &state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout;
    for (layout.panes.items) |pane| {
        switch (pane.ref) {
            .terminal => |ref| if (ref.dock_id == dock_id) return pane.id,
            else => {},
        }
    }
    return null;
}

fn focusTerminal(state: *app_state.AppState) void {
    const dock_id = if (hit_cache.menu_open) hit_cache.menu_dock_id else hit_cache.dock_id;
    // The dialog routes keys to its setup terminal itself; workspace focus
    // must stay where it was for when the dialog closes.
    if (dock_id == STANDALONE_DOCK_ID) return;
    state.requestTerminalDockFocus(dock_id);
}

fn markCurrentWorkspaceDirty(state: *app_state.AppState) void {
    if (state.project_controller.projects.items.len == 0) return;
    state.markWorkspaceDirty(state.project_controller.selected_index);
}

fn beginPendingLinkClick(state: *app_state.AppState, x: f32, y: f32) bool {
    const target = paneAtPoint(x, y) orelse return false;
    hit_cache.dock_id = target.dock_id;
    const dock = dockConst(state, target.dock_id) orelse return false;
    // Full-screen TUIs that requested mouse input own plain clicks; do not
    // steal those events for link opening.
    if (dock.paneWantsMouseInput(target.pane_id)) return false;
    const coord = cellAtPoint(state, target, x, y) orelse return false;
    const href = linkAtCell(state.allocator, dock, target.pane_id, coord) catch |err| {
        log.warn("failed to hit-test terminal link: {s}", .{@errorName(err)});
        return false;
    } orelse return false;
    defer state.allocator.free(href);
    if (href.len == 0 or href.len > pending_link_click.href.len) return false;

    var mutable_dock = dockMutable(state, target.dock_id) orelse return false;
    mutable_dock.focusPane(target.pane_id);
    if (workspacePaneIdForDock(state, target.dock_id)) |workspace_pane_id| {
        _ = state.focusCurrentProjectWorkspacePane(workspace_pane_id);
    }
    focusTerminal(state);
    clearSelection();
    pending_link_click = .{
        .active = true,
        .dock_id = target.dock_id,
        .pane_id = target.pane_id,
        .start_x = x,
        .start_y = y,
        .coord = coord,
        .href_len = href.len,
    };
    @memcpy(pending_link_click.href[0..href.len], href);
    hit_cache.menu_open = false;
    if (mutable_dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
    return true;
}

fn finishPendingLinkClick(state: *app_state.AppState, x: f32, y: f32) bool {
    const click = pending_link_click;
    pending_link_click = .{};
    if (selectionDragDistanceExceededFrom(click.start_x, click.start_y, x, y)) return true;
    const target = paneAtPoint(x, y) orelse return true;
    if (target.dock_id != click.dock_id or target.pane_id != click.pane_id) return true;
    const coord = cellAtPoint(state, target, x, y) orelse return true;
    if (coord.x != click.coord.x or coord.y != click.coord.y) return true;

    // Sign-in URLs from the setup terminal open in the system browser,
    // which also works before a workspace (and its browser pane) exists.
    if (click.dock_id == STANDALONE_DOCK_ID) {
        state.openWebLinkWithTarget(click.value(), .system_browser);
    } else {
        state.openConfiguredTerminalWebLink(click.value());
    }
    return true;
}

fn linkAtCell(allocator: std.mem.Allocator, dock: *const terminal.Dock, pane_id: u32, coord: TerminalCellCoord) !?[]u8 {
    const render_state = dock.renderStateForPane(pane_id) orelse return null;
    const row_data = render_state.row_data.slice();
    const row_cells = row_data.items(.cells);
    const row_raws = row_data.items(.raw);
    if (coord.y >= row_cells.len) return null;

    // A long URL (a sign-in link) soft-wraps across rows; hit-test the whole
    // logical line so a click on any of its rows opens the full URL. Columns
    // are numbered across the joined rows.
    var first = coord.y;
    while (first > 0 and row_raws[first - 1].wrap) first -= 1;
    var last = coord.y;
    while (last + 1 < row_cells.len and row_raws[last].wrap) last += 1;

    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(allocator);
    var byte_cols: std.ArrayList(usize) = .empty;
    defer byte_cols.deinit(allocator);
    const cols: usize = render_state.cols;
    var y = first;
    while (y <= last) : (y += 1) {
        const start = byte_cols.items.len;
        try appendTerminalRowText(allocator, row_cells[y], &row_text, &byte_cols);
        for (byte_cols.items[start..]) |*col| col.* += (y - first) * cols;
    }
    return urlAtRowColumn(allocator, row_text.items, byte_cols.items, (coord.y - first) * cols + coord.x);
}

fn appendTerminalRowText(
    allocator: std.mem.Allocator,
    row: anytype,
    output: *std.ArrayList(u8),
    byte_cols: *std.ArrayList(usize),
) !void {
    const cells_slice = row.slice();
    const raw_cells = cells_slice.items(.raw);
    const row_graphemes = cells_slice.items(.grapheme);
    for (raw_cells, 0..) |raw_cell, x| {
        if (raw_cell.wide == .spacer_tail) continue;
        var text_buf: [128]u8 = undefined;
        const text = if (raw_cell.hasText())
            cellText(raw_cell, graphemesForCell(raw_cell, row_graphemes, x), &text_buf) orelse " "
        else
            " ";
        try output.appendSlice(allocator, text);
        for (0..text.len) |_| try byte_cols.append(allocator, x);
    }
}

fn terminalUrlCellRanges(allocator: std.mem.Allocator, row: anytype) !TerminalUrlCellRanges {
    var row_text: std.ArrayList(u8) = .empty;
    defer row_text.deinit(allocator);
    var byte_cols: std.ArrayList(usize) = .empty;
    defer byte_cols.deinit(allocator);
    try appendTerminalRowText(allocator, row, &row_text, &byte_cols);

    var result: TerminalUrlCellRanges = .{};
    var index: usize = 0;
    while (index < row_text.items.len) {
        const start = nextUrlStart(row_text.items, index) orelse break;
        var end = start;
        while (end < row_text.items.len and isUrlBodyByte(row_text.items[end])) : (end += 1) {}
        end = trimUrlEnd(row_text.items, start, end);
        if (urlByteRangeColumns(byte_cols.items, start, end)) |cols| {
            result.add(cols.start, cols.end);
        }
        index = @max(end, start + 1);
    }
    return result;
}

fn urlAtRowColumn(allocator: std.mem.Allocator, row_text: []const u8, byte_cols: []const usize, column: usize) !?[]u8 {
    if (row_text.len == 0 or row_text.len != byte_cols.len) return null;
    var index: usize = 0;
    while (index < row_text.len) {
        const start = nextUrlStart(row_text, index) orelse return null;
        var end = start;
        while (end < row_text.len and isUrlBodyByte(row_text[end])) : (end += 1) {}
        end = trimUrlEnd(row_text, start, end);
        if (end > start and columnWithinByteRange(byte_cols, start, end, column)) {
            return try allocator.dupe(u8, row_text[start..end]);
        }
        index = @max(end, start + 1);
    }
    return null;
}

fn nextUrlStart(text: []const u8, start: usize) ?usize {
    const schemes = [_][]const u8{ "https://", "http://", "file://" };
    var best: ?usize = null;
    for (schemes) |scheme| {
        if (std.mem.indexOfPos(u8, text, start, scheme)) |found| {
            if (best == null or found < best.?) best = found;
        }
    }
    return best;
}

fn isUrlBodyByte(byte: u8) bool {
    return switch (byte) {
        0...32, '"', '\'', '<', '>', '`' => false,
        else => true,
    };
}

fn trimUrlEnd(text: []const u8, start: usize, end: usize) usize {
    var result = end;
    while (result > start) {
        switch (text[result - 1]) {
            '.', ',', ';', ':', '!', '?', ')', ']', '}' => result -= 1,
            else => break,
        }
    }
    return result;
}

fn columnWithinByteRange(byte_cols: []const usize, start: usize, end: usize, column: usize) bool {
    if (start >= end or end > byte_cols.len) return false;
    for (byte_cols[start..end]) |byte_col| {
        if (byte_col == column) return true;
    }
    return false;
}

fn urlByteRangeColumns(byte_cols: []const usize, start: usize, end: usize) ?struct { start: usize, end: usize } {
    if (start >= end or end > byte_cols.len) return null;
    var min_col: usize = std.math.maxInt(usize);
    var max_col: usize = 0;
    for (byte_cols[start..end]) |byte_col| {
        min_col = @min(min_col, byte_col);
        max_col = @max(max_col, byte_col);
    }
    if (min_col == std.math.maxInt(usize)) return null;
    return .{ .start = min_col, .end = max_col };
}

fn beginSelectionCandidate(state: *app_state.AppState, x: f32, y: f32) bool {
    const target = paneAtPoint(x, y) orelse return false;
    const coord = selectionCellAtPoint(state, target, x, y) orelse return false;
    hit_cache.dock_id = target.dock_id;
    var dock = dockMutable(state, target.dock_id) orelse return false;
    dock.focusPane(target.pane_id);
    focusTerminal(state);
    selection_state = .{
        .active = false,
        .dragging = true,
        .moved = false,
        .dock_id = target.dock_id,
        .pane_id = target.pane_id,
        .start_x = x,
        .start_y = y,
        .anchor = coord,
        .focus = coord,
    };
    hit_cache.menu_open = false;
    if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
    return true;
}

fn selectionDragDistanceExceeded(x: f32, y: f32) bool {
    return selectionDragDistanceExceededFrom(selection_state.start_x, selection_state.start_y, x, y);
}

fn selectionDragDistanceExceededFrom(start_x: f32, start_y: f32, x: f32, y: f32) bool {
    const dx = x - start_x;
    const dy = y - start_y;
    return dx * dx + dy * dy >= 16.0;
}

fn updateSelectionFocus(state: *app_state.AppState, x: f32, y: f32) ?void {
    const target = PaneHitTarget{ .dock_id = selection_state.dock_id, .pane_id = selection_state.pane_id };
    selection_state.focus = selectionCellAtPoint(state, target, x, y) orelse return null;
}

/// The cell under (x, y) in absolute scrollback rows, for selection.
fn selectionCellAtPoint(state: *app_state.AppState, target: PaneHitTarget, x: f32, y: f32) ?TerminalCellCoord {
    const coord = cellAtPoint(state, target, x, y) orelse return null;
    const dock = dockMutable(state, target.dock_id) orelse return null;
    return .{ .x = coord.x, .y = coord.y + paneScrollRow(dock, target.pane_id) };
}

/// Scrollback rows above the viewport; adds to viewport rows to make them
/// absolute.
fn paneScrollRow(dock: *terminal.Dock, pane_id: u32) usize {
    const scrollbar = dock.scrollbarForPane(pane_id) orelse return 0;
    return scrollbar.offset;
}

/// Turns a press on a link that became a drag into a text selection anchored
/// at the press cell.
fn beginSelectionDragFromLink(state: *app_state.AppState, click: PendingLinkClick) void {
    const dock = dockMutable(state, click.dock_id) orelse return;
    const scroll_row = paneScrollRow(dock, click.pane_id);
    const anchor: TerminalCellCoord = .{ .x = click.coord.x, .y = click.coord.y + scroll_row };
    selection_state = .{
        .active = true,
        .dragging = true,
        .moved = true,
        .dock_id = click.dock_id,
        .pane_id = click.pane_id,
        .start_x = click.start_x,
        .start_y = click.start_y,
        .anchor = anchor,
        .focus = anchor,
    };
}

/// Double-click selects the word under the pointer, triple-click its whole
/// soft-wrapped line. False when the press is not over a terminal cell.
fn selectWordOrLineAt(state: *app_state.AppState, x: f32, y: f32, clicks: u8) bool {
    const target = paneAtPoint(x, y) orelse return false;
    const coord = cellAtPoint(state, target, x, y) orelse return false;
    var dock = dockMutable(state, target.dock_id) orelse return false;
    const render_state = dock.renderStateForPane(target.pane_id) orelse return false;
    const row_data = render_state.row_data.slice();
    const range = (if (clicks >= 3)
        terminalLineRange(row_data.items(.raw), row_data.items(.cells), coord)
    else
        terminalWordRange(row_data.items(.cells), coord)) orelse return false;
    const scroll_row = paneScrollRow(dock, target.pane_id);
    hit_cache.dock_id = target.dock_id;
    dock.focusPane(target.pane_id);
    focusTerminal(state);
    pending_link_click = .{};
    selection_state = .{
        .active = true,
        .dragging = false,
        .moved = true,
        .dock_id = target.dock_id,
        .pane_id = target.pane_id,
        .start_x = x,
        .start_y = y,
        .anchor = .{ .x = range.start.x, .y = range.start.y + scroll_row },
        .focus = .{ .x = range.end.x, .y = range.end.y + scroll_row },
    };
    hit_cache.menu_open = false;
    if (dock.consumeWorkspaceChange()) markCurrentWorkspaceDirty(state);
    return true;
}

const TerminalCellRange = struct {
    start: TerminalCellCoord,
    end: TerminalCellCoord,
};

/// Word chars: anything printable except whitespace and the delimiters
/// terminals conventionally stop a word at (quotes, brackets, pipes, commas).
fn isTerminalWordCell(raw_cell: ghostty_vt.Cell) bool {
    if (raw_cell.wide == .spacer_tail) return true;
    if (!raw_cell.hasText()) return false;
    return switch (raw_cell.codepoint()) {
        ' ', '\t', '"', '\'', '`', '|', '(', ')', '[', ']', '{', '}', '<', '>', ',', ';', 0x2502 => false,
        else => true,
    };
}

fn terminalWordRange(row_cells: anytype, coord: TerminalCellCoord) ?TerminalCellRange {
    if (coord.y >= row_cells.len) return null;
    const raw_cells = row_cells[coord.y].slice().items(.raw);
    if (raw_cells.len == 0) return null;
    const col = @min(coord.x, raw_cells.len - 1);
    var start = col;
    var end = col;
    // A delimiter or blank selects just itself.
    if (isTerminalWordCell(raw_cells[col])) {
        while (start > 0 and isTerminalWordCell(raw_cells[start - 1])) start -= 1;
        while (end + 1 < raw_cells.len and isTerminalWordCell(raw_cells[end + 1])) end += 1;
        // A leading spacer tail belongs to the wide char before the word.
        while (start < end and raw_cells[start].wide == .spacer_tail) start += 1;
    }
    return .{ .start = .{ .x = start, .y = coord.y }, .end = .{ .x = end, .y = coord.y } };
}

fn terminalLineRange(row_raws: anytype, row_cells: anytype, coord: TerminalCellCoord) ?TerminalCellRange {
    if (coord.y >= row_cells.len) return null;
    var first = coord.y;
    while (first > 0 and row_raws[first - 1].wrap) first -= 1;
    var last = coord.y;
    while (last + 1 < row_cells.len and row_raws[last].wrap) last += 1;
    const last_cols = row_cells[last].slice().items(.raw).len;
    return .{ .start = .{ .x = 0, .y = first }, .end = .{ .x = if (last_cols > 0) last_cols - 1 else 0, .y = last } };
}

fn clearSelection() void {
    selection_state = .{};
}

fn cellAtPoint(state: *app_state.AppState, target: PaneHitTarget, x: f32, y: f32) ?TerminalCellCoord {
    const rect = paneRect(target.dock_id, target.pane_id) orelse return null;
    const dock = dockConst(state, target.dock_id) orelse return null;
    const render_state = dock.renderStateForPane(target.pane_id) orelse return null;
    if (render_state.cols == 0 or render_state.rows == 0) return null;
    const cell_w = terminalRenderCellSize(terminal.CELL_PIXEL_WIDTH, dock.font_scale);
    const cell_h = terminalRenderCellSize(terminal.CELL_PIXEL_HEIGHT, dock.font_scale);
    const visible_rows = @min(@as(usize, render_state.rows), @as(usize, @intFromFloat(@ceil(rect.h / cell_h))));
    const row_start = visibleRowStart(render_state, visible_rows);
    const clamped_x = theme.clampf(x, rect.x, rect.x + rect.w - 1.0);
    const clamped_y = theme.clampf(y, rect.y, rect.y + rect.h - 1.0);
    const cell_x = theme.clampf(@floor((clamped_x - rect.x) / cell_w), 0.0, @as(f32, @floatFromInt(render_state.cols - 1)));
    const visual_y = theme.clampf(@floor((clamped_y - rect.y) / cell_h), 0.0, @as(f32, @floatFromInt(@max(visible_rows, 1) - 1)));
    return .{ .x = @intFromFloat(cell_x), .y = row_start + @as(usize, @intFromFloat(visual_y)) };
}

fn paneRect(dock_id: u32, pane_id: u32) ?palette.Rect {
    var i: usize = 0;
    while (i < hit_cache.pane_count) : (i += 1) {
        const hit = hit_cache.panes[i];
        if (hit.dock_id == dock_id and hit.pane_id == pane_id) return hit.rect;
    }
    return null;
}

fn selectionCoversCell(dock_id: u32, pane_id: u32, x: usize, y: usize) bool {
    if (!selection_state.active or selection_state.dock_id != dock_id or selection_state.pane_id != pane_id) return false;
    const start = selectionStart();
    const end = selectionEnd();
    if (y < start.y or y > end.y) return false;
    if (start.y == end.y) return x >= start.x and x <= end.x;
    if (y == start.y) return x >= start.x;
    if (y == end.y) return x <= end.x;
    return true;
}

fn selectionStart() TerminalCellCoord {
    return if (coordLessThan(selection_state.focus, selection_state.anchor)) selection_state.focus else selection_state.anchor;
}

fn selectionEnd() TerminalCellCoord {
    return if (coordLessThan(selection_state.focus, selection_state.anchor)) selection_state.anchor else selection_state.focus;
}

fn coordLessThan(a: TerminalCellCoord, b: TerminalCellCoord) bool {
    return a.y < b.y or (a.y == b.y and a.x < b.x);
}

fn copySelectionToClipboard(state: *app_state.AppState) bool {
    const dock = dockMutable(state, selection_state.dock_id) orelse return true;
    const render_state = dock.renderStateForPane(selection_state.pane_id) orelse return true;
    const scroll_row = paneScrollRow(dock, selection_state.pane_id);
    const text = selectedRenderStateText(state.allocator, render_state, scroll_row) catch |err| {
        app_state.log.warn("failed to build terminal selection clipboard text: {s}", .{@errorName(err)});
        return true;
    };
    defer state.allocator.free(text);
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return true;

    const clipboard_text = state.allocator.dupeSentinel(u8, text, 0) catch return true;
    defer state.allocator.free(clipboard_text);
    host.setClipboardText(clipboard_text) catch |err| {
        app_state.log.warn("failed to set terminal selection clipboard text: {s}", .{@errorName(err)});
    };
    return true;
}

/// Text of the selection's visible part. Selection rows are absolute; the
/// render state holds only the viewport (`scroll_row` is its first row), so
/// rows scrolled out of view are clipped.
fn selectedRenderStateText(allocator: std.mem.Allocator, render_state: *const ghostty_vt.RenderState, scroll_row: usize) ![]u8 {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    const row_data = render_state.row_data.slice();
    const row_cells = row_data.items(.cells);
    const range = viewportSelectionRange(selectionStart(), selectionEnd(), scroll_row, row_cells.len) orelse
        return output.toOwnedSlice(allocator);
    const start = range.start;
    const end = range.end;
    var y = start.y;
    while (y <= end.y and y < row_cells.len) : (y += 1) {
        const cells_slice = row_cells[y].slice();
        const raw_cells = cells_slice.items(.raw);
        if (raw_cells.len == 0) continue;
        const row_graphemes = cells_slice.items(.grapheme);
        const row_start = if (y == start.y) start.x else 0;
        const row_end = if (y == end.y) @min(end.x, raw_cells.len - 1) else raw_cells.len - 1;

        var row: std.ArrayList(u8) = .empty;
        defer row.deinit(allocator);

        var x = row_start;
        while (x <= row_end and x < raw_cells.len) : (x += 1) {
            const raw_cell = raw_cells[x];
            if (raw_cell.wide == .spacer_tail) continue;
            if (!raw_cell.hasText()) {
                try row.append(allocator, ' ');
                continue;
            }

            var text_buf: [128]u8 = undefined;
            const text = cellText(raw_cell, graphemesForCell(raw_cell, row_graphemes, x), &text_buf) orelse " ";
            try row.appendSlice(allocator, text);
            if (raw_cell.wide == .wide and x < row_end) try row.append(allocator, ' ');
        }

        // A soft-wrapped row continues on the next one: keep it joined so a
        // copied wrapped URL or command stays one line.
        const wrapped = row_data.items(.raw)[y].wrap and y < end.y;
        try output.appendSlice(allocator, if (wrapped) row.items else std.mem.trimEnd(u8, row.items, " \t"));
        if (y < end.y and !wrapped) try output.append(allocator, '\n');
    }

    return output.toOwnedSlice(allocator);
}

/// Clips an absolute-row selection to the viewport rows the render state
/// holds; null when none of it is visible.
fn viewportSelectionRange(start: TerminalCellCoord, end: TerminalCellCoord, scroll_row: usize, viewport_rows: usize) ?TerminalCellRange {
    if (viewport_rows == 0 or end.y < scroll_row or start.y >= scroll_row + viewport_rows) return null;
    const clipped_start: TerminalCellCoord = if (start.y < scroll_row) .{ .x = 0, .y = 0 } else .{ .x = start.x, .y = start.y - scroll_row };
    const clipped_end: TerminalCellCoord = if (end.y >= scroll_row + viewport_rows)
        .{ .x = std.math.maxInt(usize), .y = viewport_rows - 1 }
    else
        .{ .x = end.x, .y = end.y - scroll_row };
    return .{ .start = clipped_start, .end = clipped_end };
}

/// Opens the pane menu and remembers the link under the pointer, if any,
/// for its "Copy link" row.
fn openPaneContextMenu(state: *app_state.AppState, target: PaneHitTarget, x: f32, y: f32) void {
    openContextMenu(.pane, 0, target.pane_id, x, y);
    hit_cache.menu_link_len = 0;
    const dock = dockConst(state, target.dock_id) orelse return;
    const coord = cellAtPoint(state, target, x, y) orelse return;
    const href = linkAtCell(state.allocator, dock, target.pane_id, coord) catch return orelse return;
    defer state.allocator.free(href);
    if (href.len == 0 or href.len > hit_cache.menu_link.len) return;
    @memcpy(hit_cache.menu_link[0..href.len], href);
    hit_cache.menu_link_len = href.len;
}

fn copyMenuLinkToClipboard(state: *app_state.AppState) void {
    if (hit_cache.menu_link_len == 0) return;
    const text = state.allocator.dupeSentinel(u8, hit_cache.menu_link[0..hit_cache.menu_link_len], 0) catch return;
    defer state.allocator.free(text);
    host.setClipboardText(text) catch |err| {
        app_state.log.warn("failed to copy terminal link: {s}", .{@errorName(err)});
    };
}

fn openContextMenu(kind: TerminalContextMenuKind, tab_index: usize, pane_id: u32, x: f32, y: f32) void {
    hit_cache.menu_open = true;
    hit_cache.menu_focus_action = null;
    hit_cache.menu_link_len = 0;
    hit_cache.menu_kind = kind;
    hit_cache.menu_dock_id = hit_cache.dock_id;
    hit_cache.menu_tab_index = tab_index;
    hit_cache.menu_pane_id = pane_id;
    hit_cache.menu_anchor = .{ .x = x, .y = y, .w = 1.0, .h = 1.0 };
}

fn renderExitedBanner(state: *app_state.AppState, pane_rect: palette.Rect, clip: palette.Rect, message: []const u8) void {
    const pad = theme.scaledUi(10.0);
    const bar_h = theme.scaledUi(38.0);
    if (pane_rect.w < theme.scaledUi(160.0) or pane_rect.h < bar_h + pad) return;
    const bar: palette.Rect = .{
        .x = @round(pane_rect.x + pad),
        .y = @round(pane_rect.y + pane_rect.h - bar_h - pad),
        .w = @round(pane_rect.w - pad * 2.0),
        .h = @round(bar_h),
    };
    const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
    state.palette_overlay_batch.panel(state.allocator, bar, paletteColor(theme.COLOR_PANEL_ALT), paletteColor(theme.warning()), theme.scaledUi(8.0), stroke) catch {};
    const font = theme.scaledUi(12.5);
    const btn_label = "Relaunch";
    const btn_h = theme.scaledUi(26.0);
    const btn_w = theme.scaledUi(84.0);
    const btn_rect: palette.Rect = .{
        .x = @round(bar.x + bar.w - theme.scaledUi(8.0) - btn_w),
        .y = @round(bar.y + (bar.h - btn_h) * 0.5),
        .w = @round(btn_w),
        .h = @round(btn_h),
    };
    const hovered = rectContains(btn_rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    const fill = if (hovered) theme.raise(theme.accent(), 0.08) else theme.accent();
    queueRounded(state, btn_rect, paletteColor(fill), theme.scaledUi(6.0));
    const btn_text_w = app_state.paletteUiTextPrefixWidth(btn_label, font, btn_label.len);
    queueText(state, .{
        .x = btn_rect.x + @max((btn_rect.w - btn_text_w) * 0.5, 0.0),
        .y = btn_rect.y + (btn_rect.h - font * 1.3) * 0.5,
        .w = @min(btn_text_w + 1.0, btn_rect.w),
        .h = font * 1.3,
    }, btn_label, paletteColor(theme.foregroundOn(fill)), font, clip);
    if (relaunch_hit_count < relaunch_hits.len) {
        relaunch_hits[relaunch_hit_count] = .{ .dock_id = hit_cache.dock_id, .rect = btn_rect };
        relaunch_hit_count += 1;
    }
    const text_x = bar.x + theme.scaledUi(12.0);
    const text_w = @max(btn_rect.x - theme.scaledUi(10.0) - text_x, 0.0);
    queueText(state, .{
        .x = text_x,
        .y = bar.y + (bar.h - font * 1.35) * 0.5,
        .w = text_w,
        .h = font * 1.35,
    }, message, paletteColor(theme.COLOR_WHITE), font, clip);
}

pub fn resetHitCache() void {
    hit_cache.pane_count = 0;
    hit_cache.tab_count = 0;
    hit_cache.menu_count = 0;
    relaunch_hit_count = 0;
}

fn appendPaneHit(pane_id: u32, rect: palette.Rect) void {
    if (hit_cache.pane_count >= MAX_PANE_HITS) return;
    hit_cache.panes[hit_cache.pane_count] = .{ .dock_id = hit_cache.dock_id, .pane_id = pane_id, .rect = rect };
    hit_cache.pane_count += 1;
}

fn appendTabHit(index: usize, rect: palette.Rect) void {
    if (hit_cache.tab_count >= MAX_TAB_HITS) return;
    hit_cache.tabs[hit_cache.tab_count] = .{ .dock_id = hit_cache.dock_id, .index = index, .rect = rect };
    hit_cache.tab_count += 1;
}

fn paneAtPoint(x: f32, y: f32) ?PaneHitTarget {
    var i: usize = 0;
    while (i < hit_cache.pane_count) : (i += 1) {
        const hit = hit_cache.panes[i];
        // The setup terminal is reachable only through its own entry points.
        if ((pane_filter orelse hit.dock_id) != hit.dock_id) continue;
        if (pane_filter == null and hit.dock_id == STANDALONE_DOCK_ID) continue;
        if (rectContains(hit.rect, x, y)) return .{ .dock_id = hit.dock_id, .pane_id = hit.pane_id, .rect = hit.rect };
    }
    return null;
}

fn tabAtPoint(x: f32, y: f32) ?TabHitTarget {
    var i: usize = 0;
    while (i < hit_cache.tab_count) : (i += 1) {
        const hit = hit_cache.tabs[i];
        if (rectContains(hit.rect, x, y)) return .{ .dock_id = hit.dock_id, .index = hit.index };
    }
    return null;
}

fn rectContains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and x <= rect.x + rect.w and y >= rect.y and y <= rect.y + rect.h;
}

fn terminalCopyShortcut(event: *const palette.event.KeyEvent) bool {
    if (!event.down or event.repeat) return false;
    if (event.hidScancode() != .c and event.key != .c) return false;
    if (event.mod.alt) return false;
    const ctrl = event.mod.ctrl;
    const gui = event.mod.super;
    // Ctrl+C, Ctrl+Shift+C, Super+C, Super+Shift+C. Shift is optional so the
    // copy-if-selection behavior reaches handlePaletteKeyDown before the bare
    // Ctrl+C falls through to the terminal as SIGINT.
    return ctrl != gui; // exactly one of ctrl/gui; reject ctrl+gui chord
}

fn drawCursor(state: *app_state.AppState, render_state: *const ghostty_vt.RenderState, rect: palette.Rect, clip: palette.Rect) void {
    const color = rgbPaletteColor(render_state.colors.cursor orelse render_state.colors.foreground, 0.95);
    switch (render_state.cursor.visual_style) {
        .block => queueClippedRect(state, rect, color, clip),
        .block_hollow => queueBorder(state, intersectRect(rect, clip) orelse return, color, 0.0, theme.scaledUi(1.5)),
        .bar => queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = @max(rect.w * 0.12, theme.scaledUi(2.0)), .h = rect.h }, color, clip),
        .underline => queueClippedRect(state, .{ .x = rect.x, .y = rect.y + rect.h - @max(rect.h * 0.1, theme.scaledUi(2.0)), .w = rect.w, .h = @max(rect.h * 0.1, theme.scaledUi(2.0)) }, color, clip),
    }
}

fn drawTerminalLinkUnderline(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, clip: palette.Rect) void {
    const line_h = @max(theme.scaledUi(1.0), 1.0);
    queueClippedRect(state, .{
        .x = rect.x,
        .y = rect.y + rect.h - line_h - @max(theme.scaledUi(1.0), 1.0),
        .w = rect.w,
        .h = line_h,
    }, color, clip);
}

fn rawCellNeedsFill(cell: ghostty_vt.Cell) bool {
    return switch (cell.content_tag) {
        .bg_color_palette, .bg_color_rgb => true,
        else => false,
    };
}

fn cellWidthCells(cell: ghostty_vt.Cell) u2 {
    return switch (cell.wide) {
        .wide => 2,
        else => 1,
    };
}

fn styleForCell(cell: ghostty_vt.Cell, styles: []const ghostty_vt.Style, index: usize) ghostty_vt.Style {
    return switch (cell.content_tag) {
        .bg_color_palette => .{ .bg_color = .{ .palette = cell.content.color_palette.data } },
        .bg_color_rgb => .{ .bg_color = .{ .rgb = .{
            .r = cell.content.color_rgb.r,
            .g = cell.content.color_rgb.g,
            .b = cell.content.color_rgb.b,
        } } },
        else => if (cell.hasStyling()) styles[index] else .{},
    };
}

fn graphemesForCell(cell: ghostty_vt.Cell, graphemes: []const []const u21, index: usize) []const u21 {
    return if (cell.hasGrapheme()) graphemes[index] else &.{};
}

fn cellText(raw_cell: ghostty_vt.Cell, graphemes: []const u21, buffer: []u8) ?[]const u8 {
    if (!raw_cell.hasText()) return null;
    const first_len = std.unicode.utf8CodepointSequenceLength(raw_cell.codepoint()) catch return null;
    if (first_len > buffer.len) return null;
    var index: usize = 0;
    index += std.unicode.utf8Encode(raw_cell.codepoint(), buffer[index..]) catch return null;
    if (raw_cell.hasGrapheme()) {
        for (graphemes) |cp| {
            const cp_len = std.unicode.utf8CodepointSequenceLength(cp) catch break;
            if (cp_len > buffer.len - index) break;
            index += std.unicode.utf8Encode(cp, buffer[index..]) catch break;
        }
    }
    return buffer[0..index];
}

fn glyphNeedsRelaxedClip(cp: u21) bool {
    return switch (cp) {
        // Symbol blocks served by the proportional fallback faces (Noto Sans
        // Symbols / Symbols 2 / Emoji). Their glyphs are designed at
        // proportional metrics — applying a mono-cell scissor crops the top
        // and bottom and produces visibly cut-off renders compared to
        // Ghostty. Granting them the relaxed clip lets each glyph use its
        // natural extent. Bleed into adjacent cells is bounded by the glyph's
        // own design width; in practice TUIs follow these symbols with a
        // space, so any overflow lands harmlessly.
        0x2100...0x214F, // Letterlike Symbols (ℹ etc.)
        0x2300...0x23FF, // Misc Technical (⌘⌥⌫⏵⎿ etc.)
        0x2600...0x26FF, // Misc Symbols (☀☁⚠⚡⚙⚓☃⛅⚑)
        0x2700...0x27BF, // Dingbats (✓✗✨➜➤➔ + numbered ❶➀)
        0x2B00...0x2BFF, // Misc Symbols and Arrows (⮕⭐⬆)
        0xe0a0...0xe0af,
        0xe5fa...0xe7ff,
        0xf000...0xf8ff,
        0xf0000...0xf20ff,
        0x1D400...0x1D7FF, // Mathematical Alphanumeric Symbols (𝒇 etc.)
        => true,
        else => false,
    };
}

/// Codepoints whose glyph likely lives in a *proportional* fallback face
/// (Noto Sans Symbols 2, Noto Emoji). Their baseline sits lower in the em-box
/// than mono glyphs at the same font_size, so without a y-lift they appear to
/// drop below adjacent mono text. Excluded: Nerd Font private-use blocks
/// (mono-style, align natively) AND the numbered-dingbat sub-range
/// U+2776..U+2793 served by *Noto Sans Symbols* (the original, not "2"),
/// whose metrics are closer to mono — applying the lift made them sit too
/// high. Other dingbats in U+2700..U+27BF still need the lift since they
/// come from Symbols 2 or Emoji.
fn glyphBaselineLiftFraction(cp: u21) f32 {
    return switch (cp) {
        // Numbered dingbats render from Noto Sans Symbols (the original).
        // Empirically: 14% too high, 12% still slightly low.
        0x2776...0x2793 => 0.13,
        0x2100...0x214F,
        0x2300...0x23FF,
        0x2600...0x26FF,
        0x2700...0x2775,
        0x2794...0x27BF,
        0x2B00...0x2BFF,
        0x1F300...0x1FAFF, // 4-byte emoji blocks
        => 0.14,
        else => 0.0,
    };
}

fn foregroundAlpha(style: ghostty_vt.Style) f32 {
    return if (style.flags.faint) 0.55 else 1.0;
}

/// When `VERDE_TERMINAL_DISABLE_DRAW_CACHE=1` is set in the host environment,
/// `renderViewport` skips the per-pane draw-command cache and rebuilds every
/// frame. Pure diagnostic — used to bisect rendering bugs between cache
/// invalidation gaps (resize, reflow, font scale) and upstream terminal-model
/// problems.
fn drawCacheBypassEnabled() bool {
    return std.c.getenv("VERDE_TERMINAL_DISABLE_DRAW_CACHE") != null;
}

fn rgbEql(a: ghostty_vt.color.RGB, b: ghostty_vt.color.RGB) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b;
}

fn rectSizeEql(a: palette.Rect, b: palette.Rect) bool {
    return a.w == b.w and a.h == b.h;
}

fn blendRgb(a: ghostty_vt.color.RGB, b: ghostty_vt.color.RGB, amount: f32) ghostty_vt.color.RGB {
    const t = theme.clampf(amount, 0.0, 1.0);
    return .{
        .r = blendChannel(a.r, b.r, t),
        .g = blendChannel(a.g, b.g, t),
        .b = blendChannel(a.b, b.b, t),
    };
}

fn blendChannel(a: u8, b: u8, t: f32) u8 {
    const lhs = @as(f32, @floatFromInt(a));
    const rhs = @as(f32, @floatFromInt(b));
    return @intFromFloat(lhs + (rhs - lhs) * t);
}

fn terminalCellRect(rect: palette.Rect, cell_w: f32, cell_h: f32, x: usize, y: usize, span: f32) palette.Rect {
    const x0 = @round(rect.x + @as(f32, @floatFromInt(x)) * cell_w);
    const x1 = @round(rect.x + (@as(f32, @floatFromInt(x)) + span) * cell_w);
    const y0 = @round(rect.y + @as(f32, @floatFromInt(y)) * cell_h);
    const y1 = @round(rect.y + (@as(f32, @floatFromInt(y)) + 1.0) * cell_h);
    return .{
        .x = x0,
        .y = y0,
        .w = @max(x1 - x0, 1.0),
        .h = @max(y1 - y0, 1.0),
    };
}

fn terminalTextRect(rect: palette.Rect, y_offset: f32, glyph_kind: TerminalGlyphKind) palette.Rect {
    return switch (glyph_kind) {
        .text => .{ .x = rect.x, .y = rect.y + y_offset, .w = rect.w, .h = rect.h },
        .icon => .{
            .x = rect.x - rect.w * 0.04,
            .y = rect.y + y_offset - rect.h * 0.04,
            .w = rect.w * 1.10,
            .h = rect.h * 1.08,
        },
        .powerline => .{
            .x = rect.x - rect.w * 0.16,
            .y = rect.y + y_offset - rect.h * 0.18,
            .w = rect.w * 1.42,
            .h = rect.h * 1.28,
        },
    };
}

fn terminalRenderCellSize(base: u32, font_scale: f32) f32 {
    return @max(@round(@as(f32, @floatFromInt(base)) * font_scale), 1.0);
}

/// Breathing room around each terminal grid. Rendering, PTY sizing, hit
/// testing and selection all use the same inset rect.
fn terminalPaneHorizontalInset() f32 {
    return theme.scaledUi(12.0);
}

fn intersectRect(a: palette.Rect, b: palette.Rect) ?palette.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    const right = @min(a.x + a.w, b.x + b.w);
    const bottom = @min(a.y + a.h, b.y + b.h);
    if (right <= x or bottom <= y) return null;
    return .{
        .x = x,
        .y = y,
        .w = right - x,
        .h = bottom - y,
    };
}

fn terminalLayoutLogEnabled() bool {
    if (terminal_layout_log_enabled) |enabled| return enabled;
    const enabled = if (std.c.getenv("VERDE_TERMINAL_LAYOUT_LOG")) |value_ptr| blk: {
        const value = std.mem.span(value_ptr);
        break :blk value.len > 0 and !std.mem.eql(u8, value, "0");
    } else false;
    terminal_layout_log_enabled = enabled;
    return enabled;
}

fn logTerminalViewport(
    comptime event: []const u8,
    dock_id: u32,
    pane_id: u32,
    rect: palette.Rect,
    render_state: *const ghostty_vt.RenderState,
    font_scale: f32,
) void {
    if (!terminalLayoutLogEnabled()) return;
    const cell_w = terminalRenderCellSize(terminal.CELL_PIXEL_WIDTH, font_scale);
    const cell_h = terminalRenderCellSize(terminal.CELL_PIXEL_HEIGHT, font_scale);
    const grid_w = @min(cell_w * @as(f32, @floatFromInt(render_state.cols)), rect.w);
    const grid_h = @min(cell_h * @as(f32, @floatFromInt(render_state.rows)), rect.h);
    log.info(
        "{s} dock={d} pane={d} rect=({d:.1},{d:.1} {d:.1}x{d:.1}) grid={d:.1}x{d:.1} cells={d}x{d} cell={d:.1}x{d:.1} font_scale={d:.3} dirty={s}",
        .{
            event,
            dock_id,
            pane_id,
            rect.x,
            rect.y,
            rect.w,
            rect.h,
            grid_w,
            grid_h,
            render_state.cols,
            render_state.rows,
            cell_w,
            cell_h,
            font_scale,
            @tagName(render_state.dirty),
        },
    );
}

fn terminalTextFontSize(font_size: f32, glyph_kind: TerminalGlyphKind) f32 {
    return switch (glyph_kind) {
        .text => font_size,
        .icon => font_size * 0.92,
        .powerline => font_size * 1.18,
    };
}

fn terminalFontSizeForCell(cell_w: f32, cell_h: f32) f32 {
    const by_height = cell_h * 0.95;
    const by_width = cell_w * 1.9;
    return theme.clampf(@min(by_height, by_width), 8.0, cell_h * 1.05);
}

fn stableText(state: *app_state.AppState, value: []const u8) []const u8 {
    return state.palette_frame_text_arena.allocator().dupe(u8, value) catch "";
}

fn queueRect(state: *app_state.AppState, rect: palette.Rect, color: palette.Color) void {
    if (active_capture) |cache| {
        cache.append(state.allocator, .{ .rect = .{ .rect = rect, .color = color } });
    }
    state.palette_overlay_batch.rect(state.allocator, rect, color) catch {};
}

fn queueClippedRect(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, clip: ?palette.Rect) void {
    if (clip) |clip_rect| {
        if (active_capture) |cache| {
            cache.append(state.allocator, .{ .rect = .{ .rect = rect, .color = color, .clip = clip_rect } });
        }
        state.palette_overlay_batch.rectClipped(state.allocator, rect, color, clip_rect) catch {};
    } else {
        queueRect(state, rect, color);
    }
}

fn queueTriangle(state: *app_state.AppState, p0: palette.draw.Vec2, p1: palette.draw.Vec2, p2: palette.draw.Vec2, color: palette.Color, clip: ?palette.Rect) void {
    if (active_capture) |cache| {
        cache.append(state.allocator, .{ .triangle = .{ .p0 = p0, .p1 = p1, .p2 = p2, .color = color, .clip = clip } });
    }
    if (clip) |clip_rect| {
        state.palette_overlay_batch.triangleClipped(state.allocator, p0, p1, p2, color, clip_rect) catch {};
    } else {
        state.palette_overlay_batch.triangle(state.allocator, p0, p1, p2, color) catch {};
    }
}

fn queueRounded(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, radius: f32) void {
    state.palette_overlay_batch.roundedRect(state.allocator, rect, color, radius) catch {};
}

fn queueBorder(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, radius: f32, width: f32) void {
    queueClippedBorder(state, rect, color, radius, width, null);
}

fn queueClippedBorder(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, radius: f32, width: f32, clip: ?palette.Rect) void {
    if (active_capture) |cache| {
        cache.append(state.allocator, .{ .border = .{ .rect = rect, .color = color, .radius = radius, .width = width, .clip = clip } });
    }
    if (clip) |clip_rect| {
        state.palette_overlay_batch.rectBorderClipped(state.allocator, rect, color, radius, width, clip_rect) catch {};
    } else {
        state.palette_overlay_batch.rectBorder(state.allocator, rect, color, radius, width) catch {};
    }
}

fn queueText(state: *app_state.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    state.palette_overlay_batch.text(state.allocator, rect, stableText(state, value), color, font_size, clip) catch {};
}

fn queueTerminalText(state: *app_state.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect, glyph_kind: TerminalGlyphKind) void {
    if (active_capture) |cache| {
        cache.append(state.allocator, .{
            .terminal_text = .{
                .rect = rect,
                .value = cache.stableText(value),
                .color = color,
                .font_size = font_size,
                .clip = clip,
                .glyph_kind = glyph_kind,
            },
        });
    }
    const font_role: ?palette.FontRole = switch (glyph_kind) {
        .text => .mono,
        .icon, .powerline => .icon,
    };
    if (glyph_kind == .text) {
        state.palette_overlay_batch.fixedRoleText(
            state.allocator,
            rect,
            stableText(state, value),
            color,
            font_size,
            font_role,
            null,
            clip,
            .{},
            rect.w,
            rect.h,
            false,
        ) catch {};
        return;
    }
    state.palette_overlay_batch.roleText(state.allocator, rect, stableText(state, value), color, font_size, font_role, null, clip) catch {};
}

fn queueTerminalImage(state: *app_state.AppState, rect: palette.Rect, texture_id: u32, uv: palette.Rect, clip: ?palette.Rect) void {
    state.palette_overlay_batch.image(
        state.allocator,
        rect,
        palette.TextureId.init(texture_id),
        uv,
        palette.Color.white,
        clip,
    ) catch {};
}

fn queuePowerlineGlyph(state: *app_state.AppState, rect: palette.Rect, cp: u21, color: palette.Color, clip: ?palette.Rect) void {
    // Overdraw the *base* (wide) edge by a fraction of a pixel to hide the AA
    // seam against the adjacent same-colored segment. The apex stays exactly on
    // the cell boundary: extending it would poke the triangle's color into the
    // next segment, which reads as the segments "bleeding" into each other.
    const bleed = theme.scaledUi(0.2);
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const top = rect.y;
    const bottom = rect.y + rect.h;
    const mid_y = rect.y + rect.h * 0.5;
    switch (cp) {
        0xe0b0, 0xe0b4, 0xe0b8, 0xe0bc, 0xe0c0, 0xe0c4 => queueTriangle(
            state,
            .{ .x = x0 - bleed, .y = top },
            .{ .x = x0 - bleed, .y = bottom },
            .{ .x = x1, .y = mid_y },
            color,
            clip,
        ),
        0xe0b2, 0xe0b6, 0xe0ba, 0xe0be, 0xe0c2, 0xe0c6 => queueTriangle(
            state,
            .{ .x = x1 + bleed, .y = top },
            .{ .x = x1 + bleed, .y = bottom },
            .{ .x = x0, .y = mid_y },
            color,
            clip,
        ),
        else => queueTerminalText(state, terminalTextRect(rect, 0.0, .icon), "?", color, rect.h, clip, .icon),
    }
}

fn queueTerminalCellGeometry(state: *app_state.AppState, rect: palette.Rect, cp: u21, color: palette.Color, clip: ?palette.Rect) bool {
    if (queueBlockElement(state, rect, cp, color, clip)) return true;
    if (queueBoxDrawing(state, rect, cp, color, clip)) return true;
    if (queueBraillePattern(state, rect, cp, color, clip)) return true;
    if (queueMiscSymbol(state, rect, cp, color, clip)) return true;
    return false;
}

fn queueBlockElement(state: *app_state.AppState, rect: palette.Rect, cp: u21, color: palette.Color, clip: ?palette.Rect) bool {
    const eighth = rect.h / 8.0;
    const eighth_w = rect.w / 8.0;
    switch (cp) {
        0x2580 => queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h * 0.5 }, color, clip),
        0x2581...0x2587 => {
            const rows = @as(f32, @floatFromInt(cp - 0x2580));
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y + rect.h - eighth * rows, .w = rect.w, .h = eighth * rows }, color, clip);
        },
        0x2588 => queueClippedRect(state, rect, color, clip),
        0x2589...0x258f => {
            const cols = @as(f32, @floatFromInt(8 - (cp - 0x2588)));
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = eighth_w * cols, .h = rect.h }, color, clip);
        },
        0x2590 => queueClippedRect(state, .{ .x = rect.x + rect.w * 0.5, .y = rect.y, .w = rect.w * 0.5, .h = rect.h }, color, clip),
        0x2594 => queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = @max(eighth, 1.0) }, color, clip),
        0x2595 => queueClippedRect(state, .{ .x = rect.x + rect.w - @max(eighth_w, 1.0), .y = rect.y, .w = @max(eighth_w, 1.0), .h = rect.h }, color, clip),
        0x2596 => queueClippedRect(state, .{ .x = rect.x, .y = rect.y + rect.h * 0.5, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip),
        0x2597 => queueClippedRect(state, .{ .x = rect.x + rect.w * 0.5, .y = rect.y + rect.h * 0.5, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip),
        0x2598 => queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip),
        0x2599 => {
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w * 0.5, .h = rect.h }, color, clip);
            queueClippedRect(state, .{ .x = rect.x + rect.w * 0.5, .y = rect.y + rect.h * 0.5, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip);
        },
        0x259a => {
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip);
            queueClippedRect(state, .{ .x = rect.x + rect.w * 0.5, .y = rect.y + rect.h * 0.5, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip);
        },
        0x259b => {
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h * 0.5 }, color, clip);
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y + rect.h * 0.5, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip);
        },
        0x259c => {
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h * 0.5 }, color, clip);
            queueClippedRect(state, .{ .x = rect.x + rect.w * 0.5, .y = rect.y + rect.h * 0.5, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip);
        },
        0x259d => queueClippedRect(state, .{ .x = rect.x + rect.w * 0.5, .y = rect.y, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip),
        0x259e => {
            queueClippedRect(state, .{ .x = rect.x + rect.w * 0.5, .y = rect.y, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip);
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y + rect.h * 0.5, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip);
        },
        0x259f => {
            queueClippedRect(state, .{ .x = rect.x + rect.w * 0.5, .y = rect.y, .w = rect.w * 0.5, .h = rect.h }, color, clip);
            queueClippedRect(state, .{ .x = rect.x, .y = rect.y + rect.h * 0.5, .w = rect.w * 0.5, .h = rect.h * 0.5 }, color, clip);
        },
        else => return false,
    }
    return true;
}

fn queueBoxDrawing(state: *app_state.AppState, rect: palette.Rect, cp: u21, color: palette.Color, clip: ?palette.Rect) bool {
    if (cp < 0x2500 or cp > 0x257f) return false;
    const light_stroke = @max(@round(@min(rect.w, rect.h) * 0.105), 1.0);
    switch (cp) {
        0x2504 => queueBoxDashes(state, rect, color, clip, true, 3, .light, @max(4.0, light_stroke)),
        0x2505 => queueBoxDashes(state, rect, color, clip, true, 3, .heavy, @max(4.0, light_stroke)),
        0x2506 => queueBoxDashes(state, rect, color, clip, false, 3, .light, @max(4.0, light_stroke)),
        0x2507 => queueBoxDashes(state, rect, color, clip, false, 3, .heavy, @max(4.0, light_stroke)),
        0x2508 => queueBoxDashes(state, rect, color, clip, true, 4, .light, @max(4.0, light_stroke)),
        0x2509 => queueBoxDashes(state, rect, color, clip, true, 4, .heavy, @max(4.0, light_stroke)),
        0x250a => queueBoxDashes(state, rect, color, clip, false, 4, .light, @max(4.0, light_stroke)),
        0x250b => queueBoxDashes(state, rect, color, clip, false, 4, .heavy, @max(4.0, light_stroke)),
        0x254c => queueBoxDashes(state, rect, color, clip, true, 2, .light, light_stroke),
        0x254d => queueBoxDashes(state, rect, color, clip, true, 2, .heavy, light_stroke * 2.0),
        0x254e => queueBoxDashes(state, rect, color, clip, false, 2, .light, light_stroke * 2.0),
        0x254f => queueBoxDashes(state, rect, color, clip, false, 2, .heavy, light_stroke * 2.0),
        0x256d...0x2570 => queueRoundedBoxCorner(state, rect, cp, color, clip, light_stroke),
        0x2571 => queueDiagonalGlyph(state, rect, color, clip, true),
        0x2572 => queueDiagonalGlyph(state, rect, color, clip, false),
        0x2573 => {
            queueDiagonalGlyph(state, rect, color, clip, true);
            queueDiagonalGlyph(state, rect, color, clip, false);
        },
        else => queueBoxLines(state, rect, boxLinesForCodepoint(cp) orelse return false, color, clip, light_stroke),
    }
    return true;
}

fn roundedBoxCornerLines(cp: u21) ?BoxLines {
    return switch (cp) {
        0x256d => .{ .right = .light, .down = .light },
        0x256e => .{ .down = .light, .left = .light },
        0x256f => .{ .up = .light, .left = .light },
        0x2570 => .{ .up = .light, .right = .light },
        else => null,
    };
}

fn boxLinesForCodepoint(cp: u21) ?BoxLines {
    return switch (cp) {
        0x2500 => .{ .left = .light, .right = .light },
        0x2501 => .{ .left = .heavy, .right = .heavy },
        0x2502 => .{ .up = .light, .down = .light },
        0x2503 => .{ .up = .heavy, .down = .heavy },
        0x250c => .{ .down = .light, .right = .light },
        0x250d => .{ .down = .light, .right = .heavy },
        0x250e => .{ .down = .heavy, .right = .light },
        0x250f => .{ .down = .heavy, .right = .heavy },
        0x2510 => .{ .down = .light, .left = .light },
        0x2511 => .{ .down = .light, .left = .heavy },
        0x2512 => .{ .down = .heavy, .left = .light },
        0x2513 => .{ .down = .heavy, .left = .heavy },
        0x2514 => .{ .up = .light, .right = .light },
        0x2515 => .{ .up = .light, .right = .heavy },
        0x2516 => .{ .up = .heavy, .right = .light },
        0x2517 => .{ .up = .heavy, .right = .heavy },
        0x2518 => .{ .up = .light, .left = .light },
        0x2519 => .{ .up = .light, .left = .heavy },
        0x251a => .{ .up = .heavy, .left = .light },
        0x251b => .{ .up = .heavy, .left = .heavy },
        0x251c => .{ .up = .light, .right = .light, .down = .light },
        0x251d => .{ .up = .light, .right = .heavy, .down = .light },
        0x251e => .{ .up = .heavy, .right = .light, .down = .light },
        0x251f => .{ .up = .light, .right = .light, .down = .heavy },
        0x2520 => .{ .up = .heavy, .right = .light, .down = .heavy },
        0x2521 => .{ .up = .heavy, .right = .heavy, .down = .light },
        0x2522 => .{ .up = .light, .right = .heavy, .down = .heavy },
        0x2523 => .{ .up = .heavy, .right = .heavy, .down = .heavy },
        0x2524 => .{ .up = .light, .down = .light, .left = .light },
        0x2525 => .{ .up = .light, .down = .light, .left = .heavy },
        0x2526 => .{ .up = .heavy, .down = .light, .left = .light },
        0x2527 => .{ .up = .light, .down = .heavy, .left = .light },
        0x2528 => .{ .up = .heavy, .down = .heavy, .left = .light },
        0x2529 => .{ .up = .heavy, .down = .light, .left = .heavy },
        0x252a => .{ .up = .light, .down = .heavy, .left = .heavy },
        0x252b => .{ .up = .heavy, .down = .heavy, .left = .heavy },
        0x252c => .{ .right = .light, .down = .light, .left = .light },
        0x252d => .{ .right = .light, .down = .light, .left = .heavy },
        0x252e => .{ .right = .heavy, .down = .light, .left = .light },
        0x252f => .{ .right = .heavy, .down = .light, .left = .heavy },
        0x2530 => .{ .right = .light, .down = .heavy, .left = .light },
        0x2531 => .{ .right = .light, .down = .heavy, .left = .heavy },
        0x2532 => .{ .right = .heavy, .down = .heavy, .left = .light },
        0x2533 => .{ .right = .heavy, .down = .heavy, .left = .heavy },
        0x2534 => .{ .up = .light, .right = .light, .left = .light },
        0x2535 => .{ .up = .light, .right = .light, .left = .heavy },
        0x2536 => .{ .up = .light, .right = .heavy, .left = .light },
        0x2537 => .{ .up = .light, .right = .heavy, .left = .heavy },
        0x2538 => .{ .up = .heavy, .right = .light, .left = .light },
        0x2539 => .{ .up = .heavy, .right = .light, .left = .heavy },
        0x253a => .{ .up = .heavy, .right = .heavy, .left = .light },
        0x253b => .{ .up = .heavy, .right = .heavy, .left = .heavy },
        0x253c => .{ .up = .light, .right = .light, .down = .light, .left = .light },
        0x253d => .{ .up = .light, .right = .light, .down = .light, .left = .heavy },
        0x253e => .{ .up = .light, .right = .heavy, .down = .light, .left = .light },
        0x253f => .{ .up = .light, .right = .heavy, .down = .light, .left = .heavy },
        0x2540 => .{ .up = .heavy, .right = .light, .down = .light, .left = .light },
        0x2541 => .{ .up = .light, .right = .light, .down = .heavy, .left = .light },
        0x2542 => .{ .up = .heavy, .right = .light, .down = .heavy, .left = .light },
        0x2543 => .{ .up = .heavy, .right = .light, .down = .light, .left = .heavy },
        0x2544 => .{ .up = .heavy, .right = .heavy, .down = .light, .left = .light },
        0x2545 => .{ .up = .light, .right = .light, .down = .heavy, .left = .heavy },
        0x2546 => .{ .up = .light, .right = .heavy, .down = .heavy, .left = .light },
        0x2547 => .{ .up = .heavy, .right = .heavy, .down = .light, .left = .heavy },
        0x2548 => .{ .up = .light, .right = .heavy, .down = .heavy, .left = .heavy },
        0x2549 => .{ .up = .heavy, .right = .light, .down = .heavy, .left = .heavy },
        0x254a => .{ .up = .heavy, .right = .heavy, .down = .heavy, .left = .light },
        0x254b => .{ .up = .heavy, .right = .heavy, .down = .heavy, .left = .heavy },
        0x2550 => .{ .right = .double, .left = .double },
        0x2551 => .{ .up = .double, .down = .double },
        0x2552 => .{ .right = .double, .down = .light },
        0x2553 => .{ .right = .light, .down = .double },
        0x2554 => .{ .right = .double, .down = .double },
        0x2555 => .{ .down = .light, .left = .double },
        0x2556 => .{ .down = .double, .left = .light },
        0x2557 => .{ .down = .double, .left = .double },
        0x2558 => .{ .up = .light, .right = .double },
        0x2559 => .{ .up = .double, .right = .light },
        0x255a => .{ .up = .double, .right = .double },
        0x255b => .{ .up = .light, .left = .double },
        0x255c => .{ .up = .double, .left = .light },
        0x255d => .{ .up = .double, .left = .double },
        0x255e => .{ .up = .light, .right = .double, .down = .light },
        0x255f => .{ .up = .double, .right = .light, .down = .double },
        0x2560 => .{ .up = .double, .right = .double, .down = .double },
        0x2561 => .{ .up = .light, .down = .light, .left = .double },
        0x2562 => .{ .up = .double, .down = .double, .left = .light },
        0x2563 => .{ .up = .double, .down = .double, .left = .double },
        0x2564 => .{ .right = .double, .down = .light, .left = .double },
        0x2565 => .{ .right = .light, .down = .double, .left = .light },
        0x2566 => .{ .right = .double, .down = .double, .left = .double },
        0x2567 => .{ .up = .light, .right = .double, .left = .double },
        0x2568 => .{ .up = .double, .right = .light, .left = .light },
        0x2569 => .{ .up = .double, .right = .double, .left = .double },
        0x256a => .{ .up = .light, .right = .double, .down = .light, .left = .double },
        0x256b => .{ .up = .double, .right = .light, .down = .double, .left = .light },
        0x256c => .{ .up = .double, .right = .double, .down = .double, .left = .double },
        0x2574 => .{ .left = .light },
        0x2575 => .{ .up = .light },
        0x2576 => .{ .right = .light },
        0x2577 => .{ .down = .light },
        0x2578 => .{ .left = .heavy },
        0x2579 => .{ .up = .heavy },
        0x257a => .{ .right = .heavy },
        0x257b => .{ .down = .heavy },
        0x257c => .{ .right = .heavy, .left = .light },
        0x257d => .{ .up = .light, .down = .heavy },
        0x257e => .{ .right = .light, .left = .heavy },
        0x257f => .{ .up = .heavy, .down = .light },
        else => null,
    };
}

/// Small set of pairwise non-overlapping rects for one box-drawing cell.
/// `add` subtracts every rect already in the set from the new one and keeps
/// the fragments, so translucent (faint) glyph colors never double-blend where
/// arms would otherwise overlap at the cell center.
const DisjointRects = struct {
    // A cell emits at most 8 arm rects; 4-way subtraction fragments stay well
    // under this bound, and overflow falls back to drawing the overlap.
    const CAPACITY = 32;

    rects: [CAPACITY]palette.Rect = undefined,
    len: usize = 0,

    fn add(self: *DisjointRects, rect: palette.Rect) void {
        if (rect.w <= 0.0 or rect.h <= 0.0) return;
        var pending: [CAPACITY]palette.Rect = undefined;
        var pending_len: usize = 1;
        pending[0] = rect;
        for (self.rects[0..self.len]) |existing| {
            var next: [CAPACITY]palette.Rect = undefined;
            var next_len: usize = 0;
            for (pending[0..pending_len]) |piece| {
                next_len += subtractRect(piece, existing, next[next_len..]);
            }
            pending = next;
            pending_len = next_len;
        }
        for (pending[0..pending_len]) |piece| {
            if (self.len == CAPACITY) return;
            self.rects[self.len] = piece;
            self.len += 1;
        }
    }

    fn flush(self: *const DisjointRects, state: *app_state.AppState, color: palette.Color, clip: ?palette.Rect) void {
        for (self.rects[0..self.len]) |rect| queueClippedRect(state, rect, color, clip);
    }
};

/// Writes `a` minus `b` into `out` as up to four disjoint rects (top, bottom,
/// left, right bands) and returns how many were written. `out` needs room for
/// four entries; if it is shorter the remainder is dropped.
fn subtractRect(a: palette.Rect, b: palette.Rect, out: []palette.Rect) usize {
    const overlap = intersectRect(a, b) orelse {
        if (out.len == 0) return 0;
        out[0] = a;
        return 1;
    };
    var count: usize = 0;
    const a_bottom = a.y + a.h;
    const a_right = a.x + a.w;
    const overlap_bottom = overlap.y + overlap.h;
    const overlap_right = overlap.x + overlap.w;
    if (overlap.y > a.y and count < out.len) {
        out[count] = .{ .x = a.x, .y = a.y, .w = a.w, .h = overlap.y - a.y };
        count += 1;
    }
    if (overlap_bottom < a_bottom and count < out.len) {
        out[count] = .{ .x = a.x, .y = overlap_bottom, .w = a.w, .h = a_bottom - overlap_bottom };
        count += 1;
    }
    if (overlap.x > a.x and count < out.len) {
        out[count] = .{ .x = a.x, .y = overlap.y, .w = overlap.x - a.x, .h = overlap.h };
        count += 1;
    }
    if (overlap_right < a_right and count < out.len) {
        out[count] = .{ .x = overlap_right, .y = overlap.y, .w = a_right - overlap_right, .h = overlap.h };
        count += 1;
    }
    return count;
}

// Box-drawing cells use Ghostty's per-edge join rules so tee and mixed-weight glyphs preserve their direction.
// Every arm rect passes through `DisjointRects` so no pixel is painted twice.
fn queueBoxLines(state: *app_state.AppState, rect: palette.Rect, lines: BoxLines, color: palette.Color, clip: ?palette.Rect, light_stroke: f32) void {
    const heavy_stroke = light_stroke * 2.0;
    // Arms share the cell center; faint glyphs are translucent, so any overlap
    // double-blends into a brighter dot (a dotted look on long `─` rules).
    var arms: DisjointRects = .{};
    defer arms.flush(state, color, clip);
    const h_light_top = rect.y + @floor((rect.h - light_stroke) * 0.5);
    const h_light_bottom = h_light_top + light_stroke;
    const h_heavy_top = rect.y + @floor((rect.h - heavy_stroke) * 0.5);
    const h_heavy_bottom = h_heavy_top + heavy_stroke;
    const h_double_top = h_light_top - light_stroke;
    const h_double_bottom = h_light_bottom + light_stroke;
    const v_light_left = rect.x + @floor((rect.w - light_stroke) * 0.5);
    const v_light_right = v_light_left + light_stroke;
    const v_heavy_left = rect.x + @floor((rect.w - heavy_stroke) * 0.5);
    const v_heavy_right = v_heavy_left + heavy_stroke;
    const v_double_left = v_light_left - light_stroke;
    const v_double_right = v_light_right + light_stroke;

    const up_bottom = if (lines.left == .heavy or lines.right == .heavy)
        h_heavy_bottom
    else if (lines.left != lines.right or lines.down == lines.up)
        if (lines.left == .double or lines.right == .double) h_double_bottom else h_light_bottom
    else if (lines.left == .none and lines.right == .none)
        h_light_bottom
    else
        h_light_top;
    const down_top = if (lines.left == .heavy or lines.right == .heavy)
        h_heavy_top
    else if (lines.left != lines.right or lines.up == lines.down)
        if (lines.left == .double or lines.right == .double) h_double_top else h_light_top
    else if (lines.left == .none and lines.right == .none)
        h_light_top
    else
        h_light_bottom;
    const left_right = if (lines.up == .heavy or lines.down == .heavy)
        v_heavy_right
    else if (lines.up != lines.down or lines.left == lines.right)
        if (lines.up == .double or lines.down == .double) v_double_right else v_light_right
    else if (lines.up == .none and lines.down == .none)
        v_light_right
    else
        v_light_left;
    const right_left = if (lines.up == .heavy or lines.down == .heavy)
        v_heavy_left
    else if (lines.up != lines.down or lines.right == lines.left)
        if (lines.up == .double or lines.down == .double) v_double_left else v_light_left
    else if (lines.up == .none and lines.down == .none)
        v_light_left
    else
        v_light_right;

    switch (lines.up) {
        .none => {},
        .light => arms.add(.{ .x = v_light_left, .y = rect.y, .w = light_stroke, .h = up_bottom - rect.y }),
        .heavy => arms.add(.{ .x = v_heavy_left, .y = rect.y, .w = heavy_stroke, .h = up_bottom - rect.y }),
        .double => {
            const left_bottom = if (lines.left == .double) h_light_top else up_bottom;
            const right_bottom = if (lines.right == .double) h_light_top else up_bottom;
            arms.add(.{ .x = v_double_left, .y = rect.y, .w = light_stroke, .h = left_bottom - rect.y });
            arms.add(.{ .x = v_light_right, .y = rect.y, .w = light_stroke, .h = right_bottom - rect.y });
        },
    }
    switch (lines.right) {
        .none => {},
        .light => arms.add(.{ .x = right_left, .y = h_light_top, .w = rect.x + rect.w - right_left, .h = light_stroke }),
        .heavy => arms.add(.{ .x = right_left, .y = h_heavy_top, .w = rect.x + rect.w - right_left, .h = heavy_stroke }),
        .double => {
            const top_left = if (lines.up == .double) v_light_right else right_left;
            const bottom_left = if (lines.down == .double) v_light_right else right_left;
            arms.add(.{ .x = top_left, .y = h_double_top, .w = rect.x + rect.w - top_left, .h = light_stroke });
            arms.add(.{ .x = bottom_left, .y = h_light_bottom, .w = rect.x + rect.w - bottom_left, .h = light_stroke });
        },
    }
    switch (lines.down) {
        .none => {},
        .light => arms.add(.{ .x = v_light_left, .y = down_top, .w = light_stroke, .h = rect.y + rect.h - down_top }),
        .heavy => arms.add(.{ .x = v_heavy_left, .y = down_top, .w = heavy_stroke, .h = rect.y + rect.h - down_top }),
        .double => {
            const left_top = if (lines.left == .double) h_light_bottom else down_top;
            const right_top = if (lines.right == .double) h_light_bottom else down_top;
            arms.add(.{ .x = v_double_left, .y = left_top, .w = light_stroke, .h = rect.y + rect.h - left_top });
            arms.add(.{ .x = v_light_right, .y = right_top, .w = light_stroke, .h = rect.y + rect.h - right_top });
        },
    }
    switch (lines.left) {
        .none => {},
        .light => arms.add(.{ .x = rect.x, .y = h_light_top, .w = left_right - rect.x, .h = light_stroke }),
        .heavy => arms.add(.{ .x = rect.x, .y = h_heavy_top, .w = left_right - rect.x, .h = heavy_stroke }),
        .double => {
            const top_right = if (lines.up == .double) v_light_left else left_right;
            const bottom_right = if (lines.down == .double) v_light_left else left_right;
            arms.add(.{ .x = rect.x, .y = h_double_top, .w = top_right - rect.x, .h = light_stroke });
            arms.add(.{ .x = rect.x, .y = h_light_bottom, .w = bottom_right - rect.x, .h = light_stroke });
        },
    }
}

// Dashed box-drawing cells preserve their Unicode dash count and weight.
fn queueBoxDashes(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, clip: ?palette.Rect, horizontal: bool, count: u8, style: BoxLineStyle, desired_gap: f32) void {
    const stroke = if (style == .heavy) @max(@round(@min(rect.w, rect.h) * 0.105), 1.0) * 2.0 else @max(@round(@min(rect.w, rect.h) * 0.105), 1.0);
    const span = if (horizontal) rect.w else rect.h;
    const count_f: f32 = @floatFromInt(count);
    if (span < count_f * 2.0) {
        const lines: BoxLines = if (horizontal) .{ .left = style, .right = style } else .{ .up = style, .down = style };
        const light_stroke: f32 = if (style == .heavy) stroke / 2.0 else stroke;
        queueBoxLines(state, rect, lines, color, clip, light_stroke);
        return;
    }
    const gap = @floor(@min(desired_gap, span / (2.0 * count_f)));
    const total_dash = span - gap * count_f;
    const dash = @floor(total_dash / count_f);
    var extra = total_dash - dash * count_f;
    var pos = if (horizontal) @floor(gap * 0.5) else 0.0;
    for (0..count) |_| {
        const extra_dash: f32 = if (extra >= 1.0) 1.0 else 0.0;
        const length = dash + extra_dash;
        extra = @max(extra - 1.0, 0.0);
        if (horizontal) {
            queueClippedRect(state, .{ .x = rect.x + pos, .y = rect.y + @floor((rect.h - stroke) * 0.5), .w = length, .h = stroke }, color, clip);
        } else {
            queueClippedRect(state, .{ .x = rect.x + @floor((rect.w - stroke) * 0.5), .y = rect.y + pos, .w = stroke, .h = length }, color, clip);
        }
        pos += length + gap;
    }
}

// Rounded box corners are quarter-circle borders with straight tails to the cell edges.
fn queueRoundedBoxCorner(state: *app_state.AppState, rect: palette.Rect, cp: u21, color: palette.Color, clip: ?palette.Rect, stroke: f32) void {
    const lines = roundedBoxCornerLines(cp) orelse unreachable;
    const center_x = rect.x + @floor((rect.w - stroke) * 0.5) + stroke * 0.5;
    const center_y = rect.y + @floor((rect.h - stroke) * 0.5) + stroke * 0.5;
    const radius = @min(rect.w, rect.h) * 0.5;
    // Offset the arc center toward the box interior so its endpoints are tangent to both tails.
    const arc_cx = if (lines.right != .none) center_x + radius else center_x - radius;
    const arc_cy = if (lines.down != .none) center_y + radius else center_y - radius;
    const outer_radius = radius + stroke * 0.5;
    const circle: palette.Rect = .{ .x = arc_cx - outer_radius, .y = arc_cy - outer_radius, .w = outer_radius * 2.0, .h = outer_radius * 2.0 };
    // The quadrant runs from the tails' outer edge (half a stroke past the
    // centerline) to the tangent points, so the ring keeps its full thickness
    // where it meets each tail instead of losing the outer half to the clip.
    const half_stroke = stroke * 0.5;
    const quadrant: palette.Rect = .{
        .x = if (lines.right != .none) center_x - half_stroke else center_x - radius,
        .y = if (lines.down != .none) center_y - half_stroke else center_y - radius,
        .w = radius + half_stroke,
        .h = radius + half_stroke,
    };
    const cell_clip = intersectRect(rect, quadrant) orelse return;
    if (clip) |outer_clip| {
        if (intersectRect(cell_clip, outer_clip)) |arc_clip| queueClippedBorder(state, circle, color, outer_radius, stroke, arc_clip);
    } else {
        queueClippedBorder(state, circle, color, outer_radius, stroke, cell_clip);
    }

    // Tails end exactly at the arc's tangent point. The arc ring is full-stroke
    // thick there, so abutting leaves no gap, while overlapping would
    // double-blend faint (translucent) colors into a bright dot at the join.
    const center_left = center_x - stroke * 0.5;
    const center_top = center_y - stroke * 0.5;
    if (lines.up != .none) queueClippedRect(state, .{ .x = center_left, .y = rect.y, .w = stroke, .h = center_y - radius - rect.y }, color, clip);
    if (lines.right != .none) queueClippedRect(state, .{ .x = center_x + radius, .y = center_top, .w = rect.x + rect.w - (center_x + radius), .h = stroke }, color, clip);
    if (lines.down != .none) queueClippedRect(state, .{ .x = center_left, .y = center_y + radius, .w = stroke, .h = rect.y + rect.h - (center_y + radius) }, color, clip);
    if (lines.left != .none) queueClippedRect(state, .{ .x = rect.x, .y = center_top, .w = center_x - radius - rect.x, .h = stroke }, color, clip);
}

fn queueDiagonalGlyph(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, clip: ?palette.Rect, rising: bool) void {
    const steps: usize = 8;
    const step_w = rect.w / @as(f32, @floatFromInt(steps));
    const step_h = rect.h / @as(f32, @floatFromInt(steps));
    for (0..steps) |i| {
        const fi = @as(f32, @floatFromInt(i));
        const y_index = if (rising) steps - 1 - i else i;
        queueClippedRect(state, .{
            .x = rect.x + fi * step_w,
            .y = rect.y + @as(f32, @floatFromInt(y_index)) * step_h,
            .w = @max(step_w, 1.0),
            .h = @max(step_h, 1.0),
        }, color, clip);
    }
}

fn queueBraillePattern(state: *app_state.AppState, rect: palette.Rect, cp: u21, color: palette.Color, clip: ?palette.Rect) bool {
    if (cp < 0x2800 or cp > 0x28ff) return false;
    const bits = cp - 0x2800;
    if (bits == 0) return true;
    const dot_w = @max(@floor(rect.w / 3.0), 1.0);
    const dot_h = @max(@floor(rect.h / 5.0), 1.0);
    const x0 = rect.x + rect.w * 0.18;
    const x1 = rect.x + rect.w * 0.62;
    const ys = [_]f32{
        rect.y + rect.h * 0.08,
        rect.y + rect.h * 0.32,
        rect.y + rect.h * 0.56,
        rect.y + rect.h * 0.80,
    };
    const dots = [_]struct { bit: u8, x: f32, y: f32 }{
        .{ .bit = 0, .x = x0, .y = ys[0] },
        .{ .bit = 1, .x = x0, .y = ys[1] },
        .{ .bit = 2, .x = x0, .y = ys[2] },
        .{ .bit = 6, .x = x0, .y = ys[3] },
        .{ .bit = 3, .x = x1, .y = ys[0] },
        .{ .bit = 4, .x = x1, .y = ys[1] },
        .{ .bit = 5, .x = x1, .y = ys[2] },
        .{ .bit = 7, .x = x1, .y = ys[3] },
    };
    for (dots) |dot| {
        if ((bits & (@as(u21, 1) << @intCast(dot.bit))) == 0) continue;
        queueClippedRect(state, .{ .x = dot.x, .y = dot.y, .w = dot_w, .h = dot_h }, color, clip);
    }
    return true;
}

fn queueMiscSymbol(state: *app_state.AppState, rect: palette.Rect, cp: u21, color: palette.Color, clip: ?palette.Rect) bool {
    const inset_x = rect.w * 0.12;
    const inset_y = rect.h * 0.20;
    const left = rect.x + inset_x;
    const right = rect.x + rect.w - inset_x;
    const top = rect.y + inset_y;
    const bottom = rect.y + rect.h - inset_y;
    const mid_y = rect.y + rect.h * 0.5;
    switch (cp) {
        0x23f5 => queueTriangle(
            state,
            .{ .x = left, .y = top },
            .{ .x = left, .y = bottom },
            .{ .x = right, .y = mid_y },
            color,
            clip,
        ),
        0x23f4 => queueTriangle(
            state,
            .{ .x = right, .y = top },
            .{ .x = right, .y = bottom },
            .{ .x = left, .y = mid_y },
            color,
            clip,
        ),
        // ⎿ — the corner connector TUIs like Claude Code draw under a tool/tree
        // node. Box-drawing (0x2500..0x257f) doesn't cover it, so without this it
        // falls back to the font and renders as tofu. Draw a bottom-left elbow:
        // a full-height vertical that joins the line above, plus a short foot.
        0x23bf => {
            const stroke = @max(@round(@min(rect.w, rect.h) * 0.105), 1.0);
            const lx = rect.x + rect.w * 0.5 - stroke * 0.5;
            queueClippedRect(state, .{ .x = lx, .y = rect.y, .w = stroke, .h = rect.h }, color, clip);
            queueClippedRect(state, .{ .x = lx, .y = rect.y + rect.h - stroke, .w = rect.w * 0.5 + stroke * 0.5, .h = stroke }, color, clip);
        },
        else => return false,
    }
    return true;
}

fn paletteColor(color: [4]f32) palette.Color {
    return .{ .r = color[0], .g = color[1], .b = color[2], .a = color[3] };
}

fn rgbPaletteColor(rgb: ghostty_vt.color.RGB, alpha: f32) palette.Color {
    return .{
        .r = @as(f32, @floatFromInt(rgb.r)) / 255.0,
        .g = @as(f32, @floatFromInt(rgb.g)) / 255.0,
        .b = @as(f32, @floatFromInt(rgb.b)) / 255.0,
        .a = alpha,
    };
}

fn terminalGlyphKind(cp: u21) TerminalGlyphKind {
    // Only the powerline codepoints whose geometry `queuePowerlineGlyph`
    // actually draws (filled right- and left-pointing triangles, plus their
    // half-circle / hexagonal / flame stylistic variants — same triangle
    // approximation for all). Everything else in the broader powerline range
    // (E0B1 thin right, E0B3 thin left, E0B5/E0B7 lower / upper triangles,
    // etc.) falls through to .text so it renders via the user's Nerd Font
    // which has the correct glyph shapes — instead of hitting the `else =>
    // "?"` placeholder in queuePowerlineGlyph that rendered as tofu.
    return switch (cp) {
        0xe0b0,
        0xe0b2,
        0xe0b4,
        0xe0b6,
        0xe0b8,
        0xe0ba,
        0xe0bc,
        0xe0be,
        0xe0c0,
        0xe0c2,
        0xe0c4,
        0xe0c6,
        => .powerline,
        else => .text,
    };
}

test "terminal cell text truncation preserves UTF-8 at buffer capacity" {
    const cell = ghostty_vt.Cell{ .content_tag = .codepoint_grapheme, .content = .{ .codepoint = .{ .data = '—' } } };
    var buffer: [9]u8 = undefined;
    const graphemes = [_]u21{ '🐟', 0x0301 };
    for (0..buffer.len + 1) |capacity| {
        const text = cellText(cell, &graphemes, buffer[0..capacity]);
        if (capacity < "—".len) {
            try std.testing.expect(text == null);
            continue;
        }
        const expected = if (capacity < "—🐟".len) "—" else if (capacity < "—🐟́".len) "—🐟" else "—🐟́";
        try std.testing.expectEqualStrings(expected, text.?);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text.?));
    }
}

test "box drawing mappings preserve tee directions and line styles" {
    try std.testing.expectEqual(BoxLines{ .up = .light, .right = .light, .left = .light }, boxLinesForCodepoint(0x2534).?); // ┴
    try std.testing.expectEqual(BoxLines{ .right = .light, .down = .light, .left = .light }, boxLinesForCodepoint(0x252c).?); // ┬
    try std.testing.expectEqual(BoxLines{ .up = .light, .right = .light, .down = .light }, boxLinesForCodepoint(0x251c).?); // ├
    try std.testing.expectEqual(BoxLines{ .up = .light, .down = .light, .left = .light }, boxLinesForCodepoint(0x2524).?); // ┤
    try std.testing.expectEqual(BoxLines{ .up = .light, .right = .light, .down = .light, .left = .light }, boxLinesForCodepoint(0x253c).?); // ┼
    try std.testing.expectEqual(BoxLines{ .up = .heavy, .right = .light, .down = .light }, boxLinesForCodepoint(0x251e).?); // ┞
    try std.testing.expectEqual(BoxLines{ .up = .double, .right = .double, .down = .double, .left = .double }, boxLinesForCodepoint(0x256c).?); // ╬
}

test "disjoint box arms never overlap and preserve total coverage" {
    // A `┼` cell: horizontal arms and vertical arms cross at the center.
    var arms: DisjointRects = .{};
    arms.add(.{ .x = 0, .y = 7, .w = 8, .h = 2 }); // left arm through center
    arms.add(.{ .x = 7, .y = 7, .w = 9, .h = 2 }); // right arm, overlaps 2x2 center
    arms.add(.{ .x = 7, .y = 0, .w = 2, .h = 9 }); // up arm through center
    arms.add(.{ .x = 7, .y = 7, .w = 2, .h = 25 }); // down arm through center
    var area: f32 = 0.0;
    for (arms.rects[0..arms.len], 0..) |a, i| {
        area += a.w * a.h;
        for (arms.rects[i + 1 .. arms.len]) |b| try std.testing.expect(intersectRect(a, b) == null);
    }
    // Union: 16x2 horizontal band + 2x32 vertical band - 2x2 shared center.
    try std.testing.expectApproxEqAbs(@as(f32, 16 * 2 + 2 * 32 - 4), area, 0.001);
}

test "terminal row cache geometry allows translation and partial dirtiness" {
    var render_state: ghostty_vt.RenderState = .empty;
    render_state.rows = 24;
    render_state.cols = 80;
    const cache: TerminalPaneDrawCache = .{
        .active = true,
        .rect = .{ .x = 100.0, .y = 50.0, .w = 800.0, .h = 600.0 },
        .rows = 24,
        .cols = 80,
        .font_scale = 1.0,
        .screen = .primary,
        .cursor_visible = true,
        .visible_rows = 24,
    };

    try std.testing.expect(cache.geometryValidFor(&render_state, .{ .x = -220.0, .y = 80.0, .w = 800.0, .h = 600.0 }, 1.0, 0, 24, false));
    try std.testing.expect(!cache.geometryValidFor(&render_state, .{ .x = -220.0, .y = 80.0, .w = 799.0, .h = 600.0 }, 1.0, 0, 24, false));
    try std.testing.expect(!cache.geometryValidFor(&render_state, .{ .x = -220.0, .y = 80.0, .w = 800.0, .h = 600.0 }, 1.1, 0, 24, false));

    render_state.dirty = .partial;
    try std.testing.expect(cache.geometryValidFor(&render_state, .{ .x = -220.0, .y = 80.0, .w = 800.0, .h = 600.0 }, 1.0, 0, 24, false));
    try std.testing.expect(!cache.geometryValidFor(&render_state, .{ .x = -220.0, .y = 80.0, .w = 800.0, .h = 600.0 }, 1.0, 0, 24, true));
}

test "setup terminal click counter detects double and triple clicks" {
    var counter: ClickCounter = .{};
    try std.testing.expectEqual(@as(u8, 1), counter.press(1, 1_000, 10.0, 10.0));
    try std.testing.expectEqual(@as(u8, 2), counter.press(1, 1_200, 12.0, 11.0));
    try std.testing.expectEqual(@as(u8, 3), counter.press(1, 1_400, 12.0, 11.0));
    // Too slow, too far, or another button starts a new sequence.
    try std.testing.expectEqual(@as(u8, 1), counter.press(1, 2_000, 12.0, 11.0));
    try std.testing.expectEqual(@as(u8, 1), counter.press(1, 2_100, 40.0, 11.0));
    try std.testing.expectEqual(@as(u8, 1), counter.press(3, 2_200, 40.0, 11.0));
}

test "selection rows are absolute so scrolling moves the highlight with its text" {
    // Selection on absolute rows 12..14; viewport of 10 rows.
    const start: TerminalCellCoord = .{ .x = 3, .y = 12 };
    const end: TerminalCellCoord = .{ .x = 5, .y = 14 };
    // Viewport starting at row 10: rows 2..4 on screen.
    const at_ten = viewportSelectionRange(start, end, 10, 10).?;
    try std.testing.expectEqual(@as(usize, 2), at_ten.start.y);
    try std.testing.expectEqual(@as(usize, 4), at_ten.end.y);
    // Scrolled up by 4 (viewport starts at row 6): the same text is 4 rows lower.
    const at_six = viewportSelectionRange(start, end, 6, 10).?;
    try std.testing.expectEqual(@as(usize, 6), at_six.start.y);
    try std.testing.expectEqual(@as(usize, 3), at_six.start.x);
    // Partly above the viewport: clipped to its first row.
    const at_thirteen = viewportSelectionRange(start, end, 13, 10).?;
    try std.testing.expectEqual(TerminalCellCoord{ .x = 0, .y = 0 }, at_thirteen.start);
    try std.testing.expectEqual(TerminalCellCoord{ .x = 5, .y = 1 }, at_thirteen.end);
    // Fully scrolled out.
    try std.testing.expect(viewportSelectionRange(start, end, 20, 10) == null);
    try std.testing.expect(viewportSelectionRange(start, end, 0, 10) == null);
}

test "terminal pane menu keys skip disabled rows and never reach terminal input" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    var storage = try @import("../state/storage.zig").Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try app_state.AppState.init(allocator, &storage, @import("../app/config.zig").AppConfig{}, .{
        .gl_texture_uploads_enabled = false,
        .browser_textures_enabled = false,
    });
    const previous_hits = hit_cache;
    defer {
        hit_cache = previous_hits;
        state.lifecycle.clearDirty();
        state.deinit();
    }
    hit_cache.menu_open = true;
    hit_cache.menu_count = 0;
    hit_cache.menu_dock_id = 999999; // An off-screen/closed dock.
    try std.testing.expect(!menuOpen());
    try std.testing.expect(!workspaceMenuOpen());
    try std.testing.expect(!handlePaletteKeyDown(&state, &.{ .key = .character, .codepoint = 'x' }));
    try std.testing.expect(!handlePaletteKeyDown(&state, &.{ .key = .escape }));
    try std.testing.expect(!handleMouseButtonInPanes(&state, 1, 1, 1, true, 1));
    try std.testing.expect(!menuRequested());
    hit_cache.menu_open = true;
    hit_cache.menu_dock_id = STANDALONE_DOCK_ID;
    hit_cache.menu_count = 1;
    try std.testing.expect(standaloneMenuOpen());
    try std.testing.expect(!workspaceMenuOpen());
    try std.testing.expect(handlePaletteKeyDown(&state, &.{ .key = .escape }));
    try std.testing.expect(!standaloneMenuOpen());
    hit_cache.menu_open = true;
    try std.testing.expect(!handleStandaloneMenuKeyDown(&state, &.{ .key = .character, .codepoint = 'a' }));
    try std.testing.expect(!menuRequested()); // The auth character may proceed to onboarding.
    hit_cache.menu_open = true;
    try std.testing.expect(!handleStandaloneMenuKeyDown(&state, &.{ .key = .v, .mod = .{ .ctrl = true } }));
    try std.testing.expect(!menuRequested()); // Paste shortcuts may proceed too.
    hit_cache.menu_open = true;
    hit_cache.menu_dock_id = 1;
    hit_cache.menu_count = 3;
    hit_cache.menu_focus_action = null;
    hit_cache.menu_hits[0] = .{ .action = .copy_selection, .enabled = true };
    hit_cache.menu_hits[1] = .{ .action = .copy_link, .enabled = false };
    hit_cache.menu_hits[2] = .{ .action = .close_pane, .enabled = true };
    try std.testing.expect(handlePaletteKeyDown(&state, &.{ .key = .down }));
    try std.testing.expectEqual(TerminalContextMenuAction.copy_selection, hit_cache.menu_focus_action.?);
    try std.testing.expect(handlePaletteKeyDown(&state, &.{ .key = .down }));
    try std.testing.expectEqual(TerminalContextMenuAction.close_pane, hit_cache.menu_focus_action.?);
    try std.testing.expect(handlePaletteKeyDown(&state, &.{ .key = .down }));
    try std.testing.expectEqual(TerminalContextMenuAction.copy_selection, hit_cache.menu_focus_action.?);
    try std.testing.expect(handlePaletteKeyDown(&state, &.{ .key = .character, .codepoint = 'x' }));
    try std.testing.expect(handlePaletteKeyDown(&state, &.{ .key = .escape }));
    try std.testing.expect(!menuOpen());
    try std.testing.expect(!handlePaletteKeyDown(&state, &.{ .key = .character, .codepoint = 'x' }));
}
