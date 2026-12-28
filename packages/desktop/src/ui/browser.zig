//! Browser dock rendering for the native shell.

const std = @import("std");
const palette = @import("palette");
const host = @import("host.zig");

const app_state = @import("../state.zig");
const browser_history_controller = @import("../state/browser_history_controller.zig");
const browser_runtime = @import("../browser/mod.zig");
const colors = @import("colors.zig");
const context_menu = @import("context_menu.zig");
const theme = @import("theme.zig");
const tooltip = @import("tooltip.zig");
const text_edit = @import("text_edit.zig");
const local_servers = @import("../state/local_servers.zig");

// Nerd Font Symbols codicon glyphs. Codepoints match the Microsoft Codicons
// table (https://microsoft.github.io/vscode-codicons/dist/codicon.html) and
// are present in SymbolsNerdFontMono-Regular.ttf.
const NF_COD_ARROW_LEFT = "\u{EA9B}";
const NF_COD_ARROW_RIGHT = "\u{EA9C}";
const NF_COD_REFRESH = "\u{EB37}";
const NF_COD_INSPECT = "\u{EBD1}";
const NF_COD_CHEVRON_DOWN = "\u{EAB4}";
const NF_COD_CLOSE = "\u{EA76}";
const NF_COD_ADD = "\u{EA60}";
const NF_COD_COPY = "\u{EBCC}";
const NF_COD_ELLIPSIS = "\u{EA7C}";
const NF_COD_LOADING = "\u{EB19}";
const NF_COD_ERROR = "\u{EA87}";
const NF_COD_PINNED = "\u{EB2B}";
const NF_COD_LOCK = "\u{EA75}";
const NF_COD_WARNING = "\u{EA6C}";
const NF_COD_LINK_EXTERNAL = "\u{EB14}";
const NF_COD_GLOBE = "\u{EB01}";

const TAB_ROW_HEIGHT: f32 = 38.0;
const NAV_ROW_HEIGHT: f32 = 42.0;
const TOOLBAR_HEIGHT: f32 = TAB_ROW_HEIGHT + NAV_ROW_HEIGHT;
const TOOLBAR_BUTTON_SIZE: f32 = theme.ui.CONTROL_MD;
const TOOLBAR_BUTTON_RADIUS: f32 = theme.ui.RADIUS_SM;
const TOOLBAR_ICON_SIZE: f32 = 15.0;
const TOOLBAR_CHEVRON_SIZE: f32 = 11.0;
const TOOLBAR_GAP: f32 = 6.0;
const TOOLBAR_DROPDOWN_WIDTH: f32 = 20.0;
const TOOLBAR_FIELD_MIN_WIDTH: f32 = 120.0;

const BrowserContextMenuAction = union(enum) {
    backend_item: app_state.BrowserContextMenuItem,
    open_link_current,
    open_link_new_tab,
    close_pane,
};

const BrowserContextMenuHit = struct {
    rect: palette.Rect,
    action: BrowserContextMenuAction,
};

const BrowserHitKind = enum {
    address,
    back,
    forward,
    navigate,
    inspect_toggle,
    inspect_mode_menu,
    inspect_mode_point,
    inspect_mode_draw_box,
    inspect_mode_draw_freeform,
    setup_dev_server,
    local_server,
    new_tab,
    close_tab,
    copy_url,
    open_external,
    overflow,
    security_info,
    close,
};

const BrowserHit = struct {
    rect: palette.Rect,
    kind: BrowserHitKind,
    /// Loopback port for `.local_server` rows.
    port: u16 = 0,
};

var palette_hits: [40]BrowserHit = undefined;
var palette_hit_count: usize = 0;
var palette_toolbar_rect: palette.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var palette_menu_rect: palette.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var palette_context_menu_rect: palette.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var palette_context_menu_panels: [8]palette.Rect = undefined;
var palette_context_menu_panel_count: usize = 0;
var palette_context_menu_hits: [128]BrowserContextMenuHit = undefined;
var palette_context_menu_hit_count: usize = 0;
var palette_mouse_pos: [2]f32 = .{ -1.0, -1.0 };
const BrowserTabHitKind = enum { select, close };
const BrowserTabHit = struct {
    rect: palette.Rect,
    index: usize,
    kind: BrowserTabHitKind,
};
var palette_tab_hits: [64]BrowserTabHit = undefined;
var palette_tab_hit_count: usize = 0;
var tab_drag_source: ?usize = null;
var tab_drag_target: ?usize = null;
var tab_drag_start_x: f32 = 0.0;
var tab_drag_active = false;
var palette_overflow_menu_rect: palette.Rect = .{};

const BrowserOverflowAction = union(enum) {
    select_tab: usize,
    duplicate_tab,
    close_tab,
    toggle_pin,
    maximize_pane,
    toggle_detach,
    reload,
    copy_url,
    open_external,
    toggle_inspector,
    inspector_mode_point,
    inspector_mode_draw_box,
    inspector_mode_draw_freeform,
    clear_history,
    import_cookies,
    tab_placement,
    close_pane,
};

const BrowserOverflowHit = struct {
    rect: palette.Rect,
    action: BrowserOverflowAction,
    enabled: bool,
};

var palette_overflow_hits: [32]BrowserOverflowHit = undefined;
var palette_overflow_hit_count: usize = 0;
var overflow_keyboard_action: ?BrowserOverflowAction = null;
var inspector_keyboard_kind: ?BrowserHitKind = null;
var context_keyboard_active = false;

/// Address-bar suggestion dropdown geometry; one rect per visible row.
var palette_suggestion_rect: palette.Rect = .{};
var palette_suggestion_hits: [12]palette.Rect = undefined;
var palette_suggestion_hit_count: usize = 0;

const CLOSE_PANE_MENU_INDEX = std.math.maxInt(u32);

/// Clears browser chrome hit geometry. The workspace calls this every frame so a
/// browser pane that is no longer drawn (another strip tab is shown) cannot keep
/// claiming clicks over the pane that replaced it.
pub fn resetPaletteHitCache() void {
    palette_hit_count = 0;
    palette_tab_hit_count = 0;
    palette_toolbar_rect = .{ .x = 0.0, .y = 0.0, .w = 0.0, .h = 0.0 };
    palette_menu_rect = .{ .x = 0.0, .y = 0.0, .w = 0.0, .h = 0.0 };
    palette_context_menu_rect = .{ .x = 0.0, .y = 0.0, .w = 0.0, .h = 0.0 };
    palette_context_menu_panel_count = 0;
    palette_context_menu_hit_count = 0;
    palette_overflow_menu_rect = .{};
    palette_overflow_hit_count = 0;
    palette_suggestion_rect = .{};
    palette_suggestion_hit_count = 0;
}

/// Renders the browser dock that manages the in-app browser pane and bridge controls.
pub fn renderDockAt(state: *app_state.AppState, rect: palette.Rect) void {
    renderDockAtWithReserve(state, rect, 0.0);
}

/// Renders the browser dock while leaving toolbar space for workspace chrome.
pub fn renderDockAtWithReserve(state: *app_state.AppState, rect: palette.Rect, toolbar_right_reserve: f32) void {
    if (!state.isBrowserVisible()) return;
    resetPaletteHitCache();

    const toolbar_height = theme.scaledUi(TOOLBAR_HEIGHT);
    renderPaneCanvas(state, .{
        .x = rect.x,
        .y = rect.y + toolbar_height,
        .w = rect.w,
        .h = @max(rect.h - toolbar_height, theme.scaledUi(180.0)),
    });
    renderToolbar(state, rect, toolbar_right_reserve);
    renderAddressSuggestions(state);
    renderBrowserContextMenu(state);
    renderToolbarTooltip(state);
}

/// Stand-in for a browser pane while its page takes over the live runtime
/// (or reloads after idle eviction). Ownership moves on the next poll.
pub fn renderPendingPresentation(state: *app_state.AppState, rect: palette.Rect) void {
    queuePaletteRect(state, rect, paletteColor(theme.background()));
    const font_size = theme.scaledUi(13.0);
    const label = "Loading browser\u{2026}";
    const width = @min(rect.w, theme.scaledUi(220.0));
    queuePaletteText(state, .{
        .x = rect.x + (rect.w - width) * 0.5,
        .y = rect.y + rect.h * 0.4,
        .w = width,
        .h = font_size * 1.4,
    }, label, paletteColor(theme.COLOR_TEXT_MUTED), font_size, rect);
}

/// Returns the height reserved for the browser pane's toolbar chrome.
pub fn paneToolbarHeight() f32 {
    return theme.scaledUi(TOOLBAR_HEIGHT);
}

/// Returns the top toolbar row used by pane-level actions.
pub fn paneToolbarActionRowHeight() f32 {
    return theme.scaledUi(TAB_ROW_HEIGHT);
}

pub fn handlePaletteMouseMotion(state: *app_state.AppState, x: f32, y: f32) void {
    palette_mouse_pos = .{ x, y };
    context_keyboard_active = false;
    overflow_keyboard_action = null;
    inspector_keyboard_kind = null;
    if (browser_history_controller.browserSuggestionsVisible(state)) {
        if (suggestionRowAtPoint(x, y)) |row| browser_history_controller.selectBrowserSuggestion(state, row);
    }
    if (state.browser_controller.context_menu_open) {
        if (browserContextMenuActionAtPoint(x, y)) |action| {
            switch (action) {
                .backend_item => |item| if (item.enabled and !item.separator) {
                    state.browser_controller.context_menu_selected_index = item.index;
                    state.browser_controller.context_menu_active_parent = if (item.submenu) item.index else item.parent_index;
                },
                .close_pane => {
                    state.browser_controller.context_menu_selected_index = CLOSE_PANE_MENU_INDEX;
                    state.browser_controller.context_menu_active_parent = null;
                },
                .open_link_current, .open_link_new_tab => {
                    state.browser_controller.context_menu_selected_index = null;
                    state.browser_controller.context_menu_active_parent = null;
                },
            }
        }
    }
    // Drag-to-extend the URL-bar selection. We re-find the address hit rect
    // each frame (the toolbar may have re-laid out) so the cursor stays
    // accurate even if the field moves under the pointer.
    if (state.browser_controller.address_drag_active and state.browser_controller.address_focused) {
        if (findHit(.address)) |hit| {
            state.browser_controller.address_cursor = cursorForAddressPoint(state, hit.rect, x);
        }
    }
    if (tab_drag_source != null) {
        if (@abs(x - tab_drag_start_x) >= theme.scaledUi(5.0)) tab_drag_active = true;
        if (tab_drag_active) {
            for (palette_tab_hits[0..palette_tab_hit_count]) |hit| {
                if (hit.kind == .select and rectContainsPoint(hit.rect, x, y)) {
                    tab_drag_target = hit.index;
                    break;
                }
            }
        }
    }
}

/// Returns whether the pointer is over an enabled browser chrome action.
/// OS cursor for browser chrome: I-beam over the address bar, pointer over
/// enabled buttons/tabs/menus, null otherwise.
pub fn systemCursorAt(state: *app_state.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!state.isBrowserVisible()) return null;
    if (browser_history_controller.browserSuggestionsVisible(state) and suggestionRowAtPoint(x, y) != null) return .pointer;
    if (state.browser_controller.toolbar_overflow_open and rectContainsPoint(palette_overflow_menu_rect, x, y)) return .pointer;
    var index = palette_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = palette_hits[index];
        if (!rectContainsPoint(hit.rect, x, y)) continue;
        return switch (hit.kind) {
            .address => .text,
            .back => if (state.browserCanGoBack()) .pointer else .default,
            .forward => if (state.browserCanGoForward()) .pointer else .default,
            .inspect_toggle, .inspect_mode_menu => if (state.canUseBrowserInspector()) .pointer else .default,
            .copy_url, .open_external => if (state.browserState().current_url != null) .pointer else .default,
            else => .pointer,
        };
    }
    if (wantsPointerAt(state, x, y)) return .pointer;
    return null;
}

pub fn wantsPointerAt(state: *app_state.AppState, x: f32, y: f32) bool {
    if (!state.isBrowserVisible()) return false;

    if (browser_history_controller.browserSuggestionsVisible(state) and suggestionRowAtPoint(x, y) != null) return true;
    if (state.browser_controller.toolbar_overflow_open and rectContainsPoint(palette_overflow_menu_rect, x, y)) return true;

    var index = palette_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = palette_hits[index];
        if (!rectContainsPoint(hit.rect, x, y)) continue;
        return switch (hit.kind) {
            .address => false,
            .back => state.browserCanGoBack(),
            .forward => state.browserCanGoForward(),
            .inspect_toggle, .inspect_mode_menu => state.canUseBrowserInspector(),
            .copy_url => state.browserState().current_url != null,
            .open_external => state.browserState().current_url != null,
            else => true,
        };
    }

    index = palette_tab_hit_count;
    while (index > 0) {
        index -= 1;
        if (rectContainsPoint(palette_tab_hits[index].rect, x, y)) return true;
    }

    if (state.browser_controller.context_menu_open) {
        if (browserContextMenuActionAtPoint(x, y)) |action| {
            return switch (action) {
                .backend_item => |item| item.enabled and !item.separator,
                .open_link_current, .open_link_new_tab => true,
                .close_pane => true,
            };
        }
    }
    return false;
}

fn findHit(kind: BrowserHitKind) ?BrowserHit {
    var index = palette_hit_count;
    while (index > 0) {
        index -= 1;
        if (palette_hits[index].kind == kind) return palette_hits[index];
    }
    return null;
}

pub fn triggerPaletteToolbarHit(state: *app_state.AppState, name: []const u8) bool {
    const kind = toolbarHitKindByName(name) orelse return false;
    const hit = findHit(kind) orelse return false;
    return handlePaletteMouseButton(
        state,
        hit.rect.x + hit.rect.w * 0.5,
        hit.rect.y + hit.rect.h * 0.5,
        true,
        1,
    );
}

fn toolbarHitKindByName(name: []const u8) ?BrowserHitKind {
    if (std.mem.eql(u8, name, "address")) return .address;
    if (std.mem.eql(u8, name, "back")) return .back;
    if (std.mem.eql(u8, name, "forward")) return .forward;
    if (std.mem.eql(u8, name, "navigate") or std.mem.eql(u8, name, "reload")) return .navigate;
    if (std.mem.eql(u8, name, "inspect-toggle")) return .inspect_toggle;
    if (std.mem.eql(u8, name, "inspect-menu")) return .inspect_mode_menu;
    if (std.mem.eql(u8, name, "inspect-point")) return .inspect_mode_point;
    if (std.mem.eql(u8, name, "inspect-draw-box")) return .inspect_mode_draw_box;
    if (std.mem.eql(u8, name, "inspect-draw-freeform")) return .inspect_mode_draw_freeform;
    if (std.mem.eql(u8, name, "close")) return .close;
    if (std.mem.eql(u8, name, "new-tab")) return .new_tab;
    if (std.mem.eql(u8, name, "close-tab")) return .close_tab;
    if (std.mem.eql(u8, name, "overflow")) return .overflow;
    if (std.mem.eql(u8, name, "open-external")) return .open_external;
    return null;
}

pub fn handlePaletteMouseButton(state: *app_state.AppState, x: f32, y: f32, down: bool, clicks: u8) bool {
    if (!state.isBrowserVisible()) return false;
    palette_mouse_pos = .{ x, y };

    if (browser_history_controller.browserSuggestionsVisible(state)) {
        if (!down and rectContainsPoint(palette_suggestion_rect, x, y)) return true;
        if (down) {
            if (suggestionRowAtPoint(x, y)) |row| {
                // Accept before blurring: blurAddress hides the dropdown,
                // which clears the selection the click just made.
                browser_history_controller.selectBrowserSuggestion(state, row);
                _ = browser_history_controller.acceptBrowserSuggestion(state);
                blurAddress(state);
                state.noteInteraction();
                return true;
            }
            if (rectContainsPoint(palette_suggestion_rect, x, y)) return true;
        }
    }

    if (state.browser_controller.toolbar_overflow_open) {
        if (!down) return rectContainsPoint(palette_overflow_menu_rect, x, y) or rectContainsPoint(palette_toolbar_rect, x, y);
        if (overflowActionAtPoint(x, y)) |hit| {
            if (hit.enabled) activateOverflowAction(state, hit.action);
            state.browser_controller.toolbar_overflow_open = false;
            state.noteInteraction();
            return true;
        }
        if (rectContainsPoint(palette_overflow_menu_rect, x, y)) return true;
        state.browser_controller.toolbar_overflow_open = false;
        // A second click on "..." closes the menu; falling through would
        // toggle it straight back open.
        if (findHit(.overflow)) |hit| {
            if (rectContainsPoint(hit.rect, x, y)) {
                state.noteInteraction();
                return true;
            }
        }
    }

    if (state.browser_controller.context_menu_open) {
        if (!down) {
            return browserContextMenuContainsPoint(x, y);
        }
        if (browserContextMenuContainsPoint(x, y)) {
            if (browserContextMenuActionAtPoint(x, y)) |action| {
                switch (action) {
                    .backend_item => |item| {
                        if (item.enabled and !item.separator and item.submenu) {
                            state.browser_controller.context_menu_selected_index = item.index;
                            state.browser_controller.context_menu_active_parent = item.index;
                        } else if (item.enabled and !item.separator) {
                            state.activateBrowserContextMenuItem(item.index);
                        }
                    },
                    .close_pane => {
                        state.dismissBrowserContextMenu();
                        if (state.currentProjectVisibleBrowserPaneId()) |pane_id| {
                            _ = state.closeCurrentProjectWorkspacePane(pane_id);
                        }
                    },
                    .open_link_current => state.openBrowserContextLink(false),
                    .open_link_new_tab => state.openBrowserContextLink(true),
                }
            }
            state.noteInteraction();
            return true;
        }
        state.dismissBrowserContextMenu();
        if (!state.browserPaneContains(x, y)) return true;
    }

    if (down and (rectContainsPoint(palette_toolbar_rect, x, y) or
        (state.browser_controller.inspector_menu_open and rectContainsPoint(palette_menu_rect, x, y))))
    {
        if (state.currentProjectVisibleBrowserPaneId()) |pane_id| {
            _ = state.focusCurrentProjectWorkspacePane(pane_id);
        }
    }

    if (!down) {
        const dragged = tab_drag_source != null;
        if (tab_drag_active) {
            if (tab_drag_source) |from| {
                if (tab_drag_target) |to| state.moveBrowserTab(from, to);
            }
        }
        tab_drag_source = null;
        tab_drag_target = null;
        tab_drag_active = false;
        if (state.browser_controller.address_drag_active) {
            state.browser_controller.address_drag_active = false;
            if (addressSelectionRange(state, state.browserState().addressInput()) == null) {
                clearAddressSelection(state);
            }
        }
        return dragged or rectContainsPoint(palette_toolbar_rect, x, y) or
            (state.browser_controller.inspector_menu_open and rectContainsPoint(palette_menu_rect, x, y));
    }

    var index = palette_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = palette_hits[index];
        if (!rectContainsPoint(hit.rect, x, y)) continue;

        switch (hit.kind) {
            .address => {
                const was_focused = state.browser_controller.address_focused;
                focusAddress(state);
                const address = state.browserState().addressInput();
                const offset = cursorForAddressPointWithFocus(state, hit.rect, x, was_focused);
                if (clicks >= 3) {
                    // Triple-click: select the whole URL — single-line field,
                    // no need for a line scan.
                    state.browser_controller.address_cursor = address.len;
                    state.browser_controller.address_selection_anchor = 0;
                    state.browser_controller.address_drag_active = false;
                } else if (clicks == 2) {
                    const bounds = wordBoundsAt(address, offset);
                    state.browser_controller.address_selection_anchor = bounds.start;
                    state.browser_controller.address_cursor = bounds.end;
                    state.browser_controller.address_drag_active = false;
                } else {
                    state.browser_controller.address_cursor = offset;
                    state.browser_controller.address_selection_anchor = offset;
                    state.browser_controller.address_drag_active = true;
                }
            },
            .back => {
                blurAddress(state);
                state.browser_controller.inspector_menu_open = false;
                state.navigateBrowserHistory(-1);
            },
            .forward => {
                blurAddress(state);
                state.browser_controller.inspector_menu_open = false;
                state.navigateBrowserHistory(1);
            },
            .navigate => {
                blurAddress(state);
                state.browser_controller.inspector_menu_open = false;
                state.navigateOrReloadBrowserFromAddress();
            },
            .inspect_toggle => {
                blurAddress(state);
                state.browser_controller.inspector_menu_open = false;
                if (state.canUseBrowserInspector()) state.toggleBrowserInspector();
            },
            .inspect_mode_menu => {
                inspector_keyboard_kind = null;
                blurAddress(state);
                if (state.canUseBrowserInspector()) {
                    state.browser_controller.inspector_menu_open = !state.browser_controller.inspector_menu_open;
                }
            },
            .inspect_mode_point => selectInspectorMode(state, .point),
            .inspect_mode_draw_box => selectInspectorMode(state, .draw_box),
            .inspect_mode_draw_freeform => selectInspectorMode(state, .draw_freeform),
            .setup_dev_server => {
                blurAddress(state);
                state.setupBrowserDevServer();
            },
            .local_server => {
                blurAddress(state);
                var url_buffer: [32]u8 = undefined;
                const url = std.fmt.bufPrint(&url_buffer, "http://localhost:{d}", .{hit.port}) catch unreachable;
                state.navigateBrowserToUrl(url) catch {};
            },
            .new_tab => {
                blurAddress(state);
                state.createBrowserTab();
            },
            .close_tab => {
                blurAddress(state);
                state.closeBrowserTab(state.activeBrowserTabIndex());
            },
            .copy_url => copyCurrentUrl(state),
            .open_external => state.openCurrentBrowserUrlExternally(),
            .overflow => {
                overflow_keyboard_action = null;
                state.browser_controller.toolbar_overflow_open = !state.browser_controller.toolbar_overflow_open;
                state.browser_controller.inspector_menu_open = false;
            },
            .security_info => state.setSidebarNotice(browserSecurityNotice(state.browserState().current_url)),
            .close => {
                blurAddress(state);
                state.browser_controller.inspector_menu_open = false;
                if (state.currentProjectVisibleBrowserPaneId()) |pane_id| {
                    _ = state.closeCurrentProjectWorkspacePane(pane_id);
                } else {
                    state.closeBrowser();
                }
            },
        }
        state.noteInteraction();
        return true;
    }

    var tab_index = palette_tab_hit_count;
    while (tab_index > 0) {
        tab_index -= 1;
        const hit = palette_tab_hits[tab_index];
        if (!rectContainsPoint(hit.rect, x, y)) continue;
        blurAddress(state);
        switch (hit.kind) {
            .select => {
                tab_drag_source = hit.index;
                tab_drag_target = hit.index;
                tab_drag_start_x = x;
                tab_drag_active = false;
                state.switchBrowserTab(hit.index);
            },
            .close => state.closeBrowserTab(hit.index),
        }
        state.noteInteraction();
        return true;
    }

    if (rectContainsPoint(palette_toolbar_rect, x, y) or
        (state.browser_controller.inspector_menu_open and rectContainsPoint(palette_menu_rect, x, y)))
    {
        blurAddress(state);
        if (!rectContainsPoint(palette_menu_rect, x, y)) {
            state.browser_controller.inspector_menu_open = false;
        }
        return true;
    }

    blurAddress(state);
    state.browser_controller.inspector_menu_open = false;
    return false;
}

pub fn handlePaletteTextInput(state: *app_state.AppState, text: []const u8) bool {
    if (!state.browser_controller.address_focused) return false;
    _ = deleteAddressSelection(state);
    insertAddressText(state, text);
    browser_history_controller.refreshBrowserSuggestions(state);
    state.noteInteraction();
    return true;
}

pub fn menuOpen(state: *const app_state.AppState) bool {
    if (!state.isBrowserVisible()) return false;
    return contextMenuRendered(state) or overflowMenuRendered(state) or inspectorMenuRendered(state);
}

fn contextMenuRendered(state: *const app_state.AppState) bool {
    return state.browser_controller.context_menu_open and palette_context_menu_panel_count > 0;
}

fn overflowMenuRendered(state: *const app_state.AppState) bool {
    return state.browser_controller.toolbar_overflow_open and palette_overflow_hit_count > 0;
}

fn inspectorMenuRendered(state: *const app_state.AppState) bool {
    return state.browser_controller.inspector_menu_open and palette_menu_rect.w > 0 and palette_menu_rect.h > 0;
}

pub fn closeMenus(state: *app_state.AppState) void {
    state.dismissBrowserContextMenu();
    state.browser_controller.toolbar_overflow_open = false;
    state.browser_controller.inspector_menu_open = false;
    overflow_keyboard_action = null;
    inspector_keyboard_kind = null;
    context_keyboard_active = false;
}

fn handleChromeMenuKeyDown(state: *app_state.AppState, event: *const palette.event.KeyEvent) bool {
    if (!state.isBrowserVisible() or (!overflowMenuRendered(state) and !inspectorMenuRendered(state))) return false;
    defer state.markDirty();
    if (!event.down) return true;
    if (event.key == .escape or event.key == .tab) {
        closeMenus(state);
        return true;
    }
    if (overflowMenuRendered(state)) {
        var rows: [32]BrowserOverflowHit = undefined;
        var count: usize = 0;
        var selected: ?usize = null;
        for (palette_overflow_hits[0..palette_overflow_hit_count]) |hit| {
            if (!hit.enabled) continue;
            if (overflow_keyboard_action) |action| {
                if (std.meta.eql(action, hit.action)) selected = count;
            }
            rows[count] = hit;
            count += 1;
        }
        if (count == 0) return true;
        switch (event.key) {
            .up, .down, .home, .end => {
                const index = switch (event.key) {
                    .home => 0,
                    .end => count - 1,
                    .up => if (selected) |i| (i + count - 1) % count else count - 1,
                    else => if (selected) |i| (i + 1) % count else 0,
                };
                overflow_keyboard_action = rows[index].action;
            },
            .@"return", .space => if (selected) |i| {
                activateOverflowAction(state, rows[i].action);
                closeMenus(state);
            },
            else => {},
        }
    } else {
        const kinds = [_]BrowserHitKind{ .inspect_mode_point, .inspect_mode_draw_box, .inspect_mode_draw_freeform };
        var selected: ?usize = null;
        for (kinds, 0..) |kind, i| if (inspector_keyboard_kind == kind) {
            selected = i;
        };
        switch (event.key) {
            .up, .down, .home, .end => {
                const index = switch (event.key) {
                    .home => 0,
                    .end => kinds.len - 1,
                    .up => if (selected) |i| (i + kinds.len - 1) % kinds.len else kinds.len - 1,
                    else => if (selected) |i| (i + 1) % kinds.len else 0,
                };
                inspector_keyboard_kind = kinds[index];
            },
            .@"return", .space => if (inspector_keyboard_kind) |kind| {
                if (findHit(kind)) |hit| _ = handlePaletteMouseButton(state, hit.rect.x + hit.rect.w * 0.5, hit.rect.y + hit.rect.h * 0.5, true, 1);
                closeMenus(state);
            },
            else => {},
        }
    }
    return true;
}

pub fn handlePaletteKeyDown(state: *app_state.AppState, event: *const palette.event.KeyEvent) bool {
    if (!state.isBrowserVisible()) return false;
    if (contextMenuRendered(state)) {
        context_keyboard_active = true;
        return handleBrowserContextMenuKeyDown(state, event);
    }
    if (handleChromeMenuKeyDown(state, event)) return true;
    if (!state.browser_controller.address_focused) return false;
    if (!event.down) return true;

    const primary = isPrimaryModifierPressed(event.mod);
    const shift = isShiftPressed(event.mod);
    const address_len = state.browserState().addressInput().len;
    switch (event.key) {
        .@"return", .kp_enter => {
            // A highlighted suggestion wins; otherwise the typed text loads.
            // Accept before blurring: blurAddress hides the dropdown, which
            // clears the selection, and Enter would then load the raw text.
            const suggestion_taken = browser_history_controller.browserSuggestionsVisible(state) and
                state.browser_controller.suggestions.selected != null and
                browser_history_controller.acceptBrowserSuggestion(state);
            blurAddress(state);
            if (!suggestion_taken) state.navigateBrowserFromAddress();
        },
        .escape => {
            if (browser_history_controller.browserSuggestionsVisible(state)) {
                browser_history_controller.hideBrowserSuggestions(state);
            } else {
                blurAddress(state);
            }
        },
        .up => browser_history_controller.moveBrowserSuggestionSelection(state, -1),
        .down => {
            if (browser_history_controller.browserSuggestionsVisible(state)) {
                browser_history_controller.moveBrowserSuggestionSelection(state, 1);
            } else {
                browser_history_controller.refreshBrowserSuggestions(state);
            }
        },
        .tab => acceptAddressCompletion(state),
        .left => {
            const target = text_edit.prevBoundary(state.browserState().addressInput(), state.browser_controller.address_cursor);
            moveAddressCursor(state, target, shift);
        },
        .right => {
            const target = text_edit.nextBoundary(state.browserState().addressInput(), state.browser_controller.address_cursor);
            moveAddressCursor(state, target, shift);
        },
        .home => moveAddressCursor(state, 0, shift),
        .end => moveAddressCursor(state, address_len, shift),
        .backspace => {
            if (!deleteAddressSelection(state)) deleteAddressBackward(state);
            browser_history_controller.refreshBrowserSuggestions(state);
        },
        .delete => {
            if (!deleteAddressSelection(state)) deleteAddressForward(state);
            browser_history_controller.refreshBrowserSuggestions(state);
        },
        .a => {
            if (primary) {
                state.browser_controller.address_selection_anchor = 0;
                state.browser_controller.address_cursor = address_len;
            }
        },
        .c => {
            if (primary) copyAddressSelection(state);
        },
        .x => {
            if (primary) {
                copyAddressSelection(state);
                _ = deleteAddressSelection(state);
                browser_history_controller.refreshBrowserSuggestions(state);
            }
        },
        .v => {
            if (primary) {
                pasteIntoAddress(state);
                browser_history_controller.refreshBrowserSuggestions(state);
            }
        },
        else => return true,
    }
    state.noteInteraction();
    return true;
}

fn handleBrowserContextMenuKeyDown(state: *app_state.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down) return true;
    switch (event.key) {
        .escape, .tab => {
            state.dismissBrowserContextMenu();
            context_keyboard_active = false;
        },
        .up => moveBrowserContextMenuSelection(state, -1),
        .down => moveBrowserContextMenuSelection(state, 1),
        .home => selectBrowserContextMenuBoundary(state, false),
        .end => selectBrowserContextMenuBoundary(state, true),
        .left => closeBrowserContextSubmenu(state),
        .right => openSelectedBrowserContextSubmenu(state),
        .@"return", .kp_enter, .space => activateSelectedBrowserContextMenuItem(state),
        else => return true,
    }
    state.noteInteraction();
    return true;
}

fn contextMenuItemByIndex(state: *const app_state.AppState, item_index: u32) ?*const app_state.BrowserContextMenuItem {
    for (state.browser_controller.context_menu_items.items) |*item| {
        if (item.index == item_index) return item;
    }
    return null;
}

fn selectableBrowserContextMenuIndexes(state: *const app_state.AppState, parent_index: ?u32, indexes: *[128]u32) usize {
    return selectableBrowserContextMenuIndexesFromItems(
        state.browser_controller.context_menu_items.items,
        parent_index,
        !state.browser_controller.context_menu_is_option and state.currentProjectVisibleBrowserPaneId() != null,
        indexes,
    );
}

fn selectableBrowserContextMenuIndexesFromItems(
    items: []const app_state.BrowserContextMenuItem,
    parent_index: ?u32,
    include_close_pane: bool,
    indexes: *[128]u32,
) usize {
    var count: usize = 0;
    for (items) |item| {
        if (item.parent_index != parent_index or !item.enabled or item.separator) continue;
        if (count >= indexes.len) break;
        indexes[count] = item.index;
        count += 1;
    }
    if (parent_index == null and include_close_pane and count < indexes.len) {
        indexes[count] = CLOSE_PANE_MENU_INDEX;
        count += 1;
    }
    return count;
}

fn nextBrowserContextMenuSelection(indexes: []const u32, current: ?u32, direction: i32) u32 {
    std.debug.assert(indexes.len > 0);
    var selected: usize = if (direction < 0) indexes.len - 1 else 0;
    if (current) |selected_index| {
        for (indexes, 0..) |item_index, index| {
            if (item_index != selected_index) continue;
            selected = if (direction < 0)
                (index + indexes.len - 1) % indexes.len
            else
                (index + 1) % indexes.len;
            break;
        }
    }
    return indexes[selected];
}

fn moveBrowserContextMenuSelection(state: *app_state.AppState, direction: i32) void {
    var indexes: [128]u32 = undefined;
    const count = selectableBrowserContextMenuIndexes(state, state.browser_controller.context_menu_active_parent, &indexes);
    if (count == 0) return;
    state.browser_controller.context_menu_selected_index = nextBrowserContextMenuSelection(
        indexes[0..count],
        state.browser_controller.context_menu_selected_index,
        direction,
    );
}

fn selectBrowserContextMenuBoundary(state: *app_state.AppState, last: bool) void {
    var indexes: [128]u32 = undefined;
    const count = selectableBrowserContextMenuIndexes(state, state.browser_controller.context_menu_active_parent, &indexes);
    if (count == 0) return;
    state.browser_controller.context_menu_selected_index = indexes[if (last) count - 1 else 0];
}

fn openSelectedBrowserContextSubmenu(state: *app_state.AppState) void {
    const selected = state.browser_controller.context_menu_selected_index orelse return;
    if (selected == CLOSE_PANE_MENU_INDEX) return;
    const item = contextMenuItemByIndex(state, selected) orelse return;
    if (!item.enabled or !item.submenu) return;
    state.browser_controller.context_menu_active_parent = item.index;
    selectBrowserContextMenuBoundary(state, false);
}

fn closeBrowserContextSubmenu(state: *app_state.AppState) void {
    const parent_index = state.browser_controller.context_menu_active_parent orelse return;
    const parent_item = contextMenuItemByIndex(state, parent_index) orelse return;
    state.browser_controller.context_menu_active_parent = parent_item.parent_index;
    state.browser_controller.context_menu_selected_index = parent_item.index;
}

fn activateSelectedBrowserContextMenuItem(state: *app_state.AppState) void {
    const selected = state.browser_controller.context_menu_selected_index orelse return;
    if (selected == CLOSE_PANE_MENU_INDEX) {
        state.dismissBrowserContextMenu();
        if (state.currentProjectVisibleBrowserPaneId()) |pane_id| {
            _ = state.closeCurrentProjectWorkspacePane(pane_id);
        }
        return;
    }
    const item = contextMenuItemByIndex(state, selected) orelse return;
    if (!item.enabled or item.separator) return;
    if (item.submenu) {
        openSelectedBrowserContextSubmenu(state);
        return;
    }
    state.activateBrowserContextMenuItem(item.index);
}

fn moveAddressCursor(state: *app_state.AppState, target: usize, shift: bool) void {
    if (shift) {
        if (state.browser_controller.address_selection_anchor == null) {
            state.browser_controller.address_selection_anchor = state.browser_controller.address_cursor;
        }
    } else {
        clearAddressSelection(state);
    }
    state.browser_controller.address_cursor = utf8PrefixLen(state.browserState().addressInput(), target);
}

fn copyAddressSelection(state: *app_state.AppState) void {
    const address = state.browserState().addressInput();
    const sel = addressSelectionRange(state, address) orelse return;
    const slice = address[sel.start..sel.end];
    if (slice.len == 0) return;
    const z = state.allocator.dupeSentinel(u8, slice, 0) catch return;
    defer state.allocator.free(z);
    host.setClipboardText(z) catch |err| {
        app_state.log.warn("failed to copy URL bar selection: {s}", .{@errorName(err)});
    };
}

fn copyCurrentUrl(state: *app_state.AppState) void {
    const url = state.browserState().current_url orelse return;
    const value = state.allocator.dupeSentinel(u8, url, 0) catch return;
    defer state.allocator.free(value);
    host.setClipboardText(value) catch |err| {
        app_state.log.warn("failed to copy current browser URL: {s}", .{@errorName(err)});
    };
}

fn pasteIntoAddress(state: *app_state.AppState) void {
    const text = state.readClipboardTextForPaste() orelse return;
    defer state.allocator.free(text);
    pasteTextIntoAddress(state, text);
}

fn pasteTextIntoAddress(state: *app_state.AppState, text: []const u8) void {
    if (text.len == 0) return;
    _ = deleteAddressSelection(state);
    // Strip control chars (newlines from multi-line clipboard contents); the
    // URL field is single-line.
    var sanitized: [4096]u8 = undefined;
    var n: usize = 0;
    for (text) |b| {
        if (b == '\n' or b == '\r' or b == '\t') continue;
        if (n >= sanitized.len) break;
        sanitized[n] = b;
        n += 1;
    }
    insertAddressText(state, sanitized[0..n]);
}

fn isShiftPressed(modifier_state: palette.event.Mods) bool {
    return modifier_state.shift;
}

fn paletteColor(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn queuePaletteRoundedRect(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, radius: f32) void {
    state.palette_overlay_batch.roundedRect(state.allocator, rect, color, radius) catch |err| {
        app_state.log.warn("failed to queue browser palette rounded rect: {s}", .{@errorName(err)});
    };
}

fn queuePaletteRect(state: *app_state.AppState, rect: palette.Rect, color: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, rect, color) catch |err| {
        app_state.log.warn("failed to queue browser palette rect: {s}", .{@errorName(err)});
    };
}

fn queuePaletteBorder(state: *app_state.AppState, rect: palette.Rect, color: palette.Color, radius: f32, width: f32) void {
    state.palette_overlay_batch.rectBorder(state.allocator, snapEdges(rect), color, radius, strokeWidth(width)) catch |err| {
        app_state.log.warn("failed to queue browser palette border: {s}", .{@errorName(err)});
    };
}

/// Draws a bordered surface as ONE panel command (fill + border composited in
/// a single SDF pass) on edge-snapped geometry with a whole-pixel stroke, so
/// borders stay crisp at fractional display scales.
fn queuePalettePanel(state: *app_state.AppState, rect: palette.Rect, fill: palette.Color, border: palette.Color, radius: f32, width: f32) void {
    state.palette_overlay_batch.panel(state.allocator, snapEdges(rect), fill, border, radius, strokeWidth(width)) catch |err| {
        app_state.log.warn("failed to queue browser palette panel: {s}", .{@errorName(err)});
    };
}

/// Whole-device-pixel stroke width for a UI-unit width (1.25 px -> 1 px).
fn strokeWidth(ui_width: f32) f32 {
    return @max(@round(ui_width), 1.0);
}

/// Standard one-UI-unit hairline/border width, rounded to whole pixels.
fn hairline() f32 {
    return strokeWidth(theme.scaledUi(1.0));
}

/// Snaps each edge independently to the pixel grid (not origin + size) so
/// chrome edges land on whole pixels and neighbours never gap or overlap.
fn snapEdges(rect: palette.Rect) palette.Rect {
    const x = @round(rect.x);
    const y = @round(rect.y);
    return .{ .x = x, .y = y, .w = @max(@round(rect.x + rect.w) - x, 0.0), .h = @max(@round(rect.y + rect.h) - y, 0.0) };
}

fn queuePaletteText(state: *app_state.AppState, rect: palette.Rect, value: []const u8, color: palette.Color, font_size: f32, clip: ?palette.Rect) void {
    const stable_value = stablePaletteText(state, value) catch |err| {
        app_state.log.warn("failed to retain browser palette text: {s}", .{@errorName(err)});
        return;
    };
    // Variable-width rendering on the `.ui` font role. Caret math goes
    // through `paletteUiTextPrefixWidth` which measures with the same role,
    // so glyph positions and the caret align to the same pixel. Plain
    // `batch.text()` would fall back to the renderer's default font and
    // re-introduce the drift.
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
        app_state.log.warn("failed to queue browser palette text: {s}", .{@errorName(err)});
    };
}

fn stablePaletteText(state: *app_state.AppState, value: []const u8) ![]const u8 {
    return try state.palette_frame_text_arena.allocator().dupe(u8, value);
}

fn queuePaletteIcon(
    state: *app_state.AppState,
    rect: palette.Rect,
    glyph: []const u8,
    font_size: f32,
    color: palette.Color,
) void {
    const stable_value = stablePaletteText(state, glyph) catch |err| {
        app_state.log.warn("failed to retain browser palette icon: {s}", .{@errorName(err)});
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
        null,
    ) catch |err| {
        app_state.log.warn("failed to queue browser palette icon: {s}", .{@errorName(err)});
    };
}

fn snapRect(rect: palette.Rect) palette.Rect {
    return .{ .x = @round(rect.x), .y = @round(rect.y), .w = @round(rect.w), .h = @round(rect.h) };
}

/// Centers a square `font_size`×`font_size` icon rect inside `button_rect`.
fn iconRectForButton(button_rect: palette.Rect, font_size: f32) palette.Rect {
    return .{
        .x = button_rect.x + (button_rect.w - font_size) * 0.5,
        .y = button_rect.y + (button_rect.h - font_size) * 0.5,
        .w = font_size,
        .h = font_size,
    };
}

/// Renders a single icon toolbar button with consistent state styling. The
/// caller controls the base color (so the accent refresh button can stay green
/// while the neutral nav buttons share a single palette).
fn renderToolbarIconButton(
    state: *app_state.AppState,
    rect: palette.Rect,
    glyph: []const u8,
    base_color: [4]f32,
    icon_color: [4]f32,
    hovered: bool,
    disabled: bool,
) void {
    const bg = if (disabled)
        theme.sink(base_color, 0.04)
    else if (hovered)
        theme.raise(base_color, 0.10)
    else
        base_color;
    queuePaletteRoundedRect(state, snapEdges(rect), paletteColor(bg), theme.scaledUi(TOOLBAR_BUTTON_RADIUS));
    const icon_size = theme.scaledUi(TOOLBAR_ICON_SIZE);
    queuePaletteIcon(state, iconRectForButton(rect, icon_size), glyph, icon_size, paletteColor(icon_color));
}

// Compact toolbar control: quiet at rest, with a precise hover surface.
fn renderCompactIconButton(
    state: *app_state.AppState,
    rect: palette.Rect,
    glyph: []const u8,
    hovered: bool,
    disabled: bool,
) void {
    if (hovered and !disabled) {
        queuePaletteRoundedRect(state, rect, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(5.0));
    }
    const color = if (disabled) theme.COLOR_TEXT_SUBTLE else if (hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    const icon_size = theme.scaledUi(13.0);
    queuePaletteIcon(state, iconRectForButton(rect, icon_size), glyph, icon_size, paletteColor(color));
}

fn renderTabIndicator(state: *app_state.AppState, tab_index: usize, tab_rect: palette.Rect) f32 {
    const indicator = state.browserTabIndicator(tab_index);
    const pinned = state.browserTabPinned(tab_index);
    if (indicator == .none and !pinned) return 0.0;

    const rect: palette.Rect = .{
        .x = tab_rect.x + theme.scaledUi(6.0),
        .y = tab_rect.y + (tab_rect.h - theme.scaledUi(14.0)) * 0.5,
        .w = theme.scaledUi(14.0),
        .h = theme.scaledUi(14.0),
    };
    const glyph = switch (indicator) {
        .loading => NF_COD_LOADING,
        .failed => NF_COD_ERROR,
        .none => NF_COD_PINNED,
    };
    const color = if (indicator == .failed) theme.danger() else if (indicator == .loading) theme.accent() else theme.COLOR_TEXT_MUTED;
    queuePaletteIcon(state, rect, glyph, rect.w, paletteColor(color));
    return rect.w + theme.scaledUi(4.0);
}

// Inspector segments retain an accent treatment while the tool is armed.
fn renderInspectorIconButton(
    state: *app_state.AppState,
    rect: palette.Rect,
    glyph: []const u8,
    hovered: bool,
    disabled: bool,
    active: bool,
) void {
    if (active and !disabled) {
        queuePalettePanel(state, rect, paletteColor(theme.withAlpha(theme.accent(), 92)), paletteColor(theme.withAlpha(theme.accent(), 180)), theme.scaledUi(5.0), hairline());
    } else if (hovered and !disabled) {
        queuePaletteRoundedRect(state, rect, paletteColor(theme.COLOR_PANEL_ALT), theme.scaledUi(5.0));
    }
    const color = if (disabled) theme.COLOR_TEXT_SUBTLE else if (active or hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
    const icon_size = theme.scaledUi(13.0);
    queuePaletteIcon(state, iconRectForButton(rect, icon_size), glyph, icon_size, paletteColor(color));
}

/// Renders the inspector toggle and its mode dropdown as a single split-button
/// unit: one shared rounded background, a hairline divider, and per-segment
/// hover pills. This avoids the visual mismatch of two abutting rounded rects.
fn renderInspectorSplitButton(
    state: *app_state.AppState,
    inspect_rect: palette.Rect,
    dropdown_rect: palette.Rect,
    base_color: [4]f32,
    icon_color: [4]f32,
    inspect_hovered: bool,
    dropdown_hovered: bool,
    disabled: bool,
) void {
    const combined: palette.Rect = .{
        .x = inspect_rect.x,
        .y = inspect_rect.y,
        .w = inspect_rect.w + dropdown_rect.w,
        .h = inspect_rect.h,
    };
    const bg = if (disabled) theme.sink(base_color, 0.04) else base_color;
    queuePaletteRoundedRect(state, snapEdges(combined), paletteColor(bg), theme.scaledUi(TOOLBAR_BUTTON_RADIUS));

    if (!disabled and (inspect_hovered or dropdown_hovered)) {
        const pill_inset = theme.scaledUi(2.0);
        const pill_radius = theme.scaledUi(TOOLBAR_BUTTON_RADIUS - 2.0);
        const hover_color = paletteColor(theme.raise(base_color, 0.10));
        const seg = if (inspect_hovered) inspect_rect else dropdown_rect;
        queuePaletteRoundedRect(state, .{
            .x = seg.x + pill_inset,
            .y = seg.y + pill_inset,
            .w = seg.w - pill_inset * 2.0,
            .h = seg.h - pill_inset * 2.0,
        }, hover_color, pill_radius);
    }

    // Hairline divider between the segments, inset vertically so it reads as
    // a separator rather than a hard edge.
    const divider_inset = theme.scaledUi(8.0);
    const divider = snapEdges(.{
        .x = dropdown_rect.x,
        .y = inspect_rect.y + divider_inset,
        .w = 0.0,
        .h = inspect_rect.h - divider_inset * 2.0,
    });
    queuePaletteRect(state, .{ .x = divider.x, .y = divider.y, .w = hairline(), .h = divider.h }, paletteColor(theme.withAlpha(theme.background(), 70)));

    const icon_size = theme.scaledUi(TOOLBAR_ICON_SIZE);
    queuePaletteIcon(state, iconRectForButton(inspect_rect, icon_size), NF_COD_INSPECT, icon_size, paletteColor(icon_color));
    const chevron_size = theme.scaledUi(TOOLBAR_CHEVRON_SIZE);
    queuePaletteIcon(state, iconRectForButton(dropdown_rect, chevron_size), NF_COD_CHEVRON_DOWN, chevron_size, paletteColor(icon_color));
}

/// Renders the compact browser toolbar with URL entry and primary actions.
fn renderToolbar(state: *app_state.AppState, dock_rect: palette.Rect, right_reserve: f32) void {
    const toolbar_height = theme.scaledUi(TOOLBAR_HEIGHT);
    const tab_row_height = theme.scaledUi(TAB_ROW_HEIGHT);
    const button_size = theme.scaledUi(TOOLBAR_BUTTON_SIZE);
    const pad_x = theme.scaledUi(8.0);
    const gap = theme.scaledUi(4.0);

    palette_toolbar_rect = .{ .x = dock_rect.x, .y = dock_rect.y, .w = dock_rect.w, .h = toolbar_height };
    queuePaletteRect(state, palette_toolbar_rect, paletteColor(theme.background()));

    // Tab/title row: tabs expand into the available middle while pane chrome
    // keeps a fixed reserve on the right.
    const tab_count = state.browserTabCount();
    const row_y = dock_rect.y + (tab_row_height - button_size) * 0.5;
    const new_tab_rect: palette.Rect = .{ .x = dock_rect.x + pad_x, .y = row_y, .w = button_size, .h = button_size };
    renderCompactIconButton(state, new_tab_rect, NF_COD_ADD, rectHovered(new_tab_rect), false);
    addPaletteHit(new_tab_rect, .new_tab);

    const row_right = dock_rect.x + dock_rect.w - pad_x;
    const close_pane_rect: palette.Rect = .{ .x = row_right - button_size, .y = row_y, .w = button_size, .h = button_size };
    // A docked browser already has the side panel close action above it.
    if (!browserPaneIsDocked(state)) {
        renderCompactIconButton(state, close_pane_rect, NF_COD_CLOSE, rectHovered(close_pane_rect), false);
        addPaletteHit(close_pane_rect, .close);
    }
    const overflow_rect: palette.Rect = .{
        .x = if (browserPaneIsDocked(state)) row_right - button_size else close_pane_rect.x - right_reserve - gap - button_size,
        .y = row_y,
        .w = button_size,
        .h = button_size,
    };
    renderCompactIconButton(state, overflow_rect, NF_COD_ELLIPSIS, rectHovered(overflow_rect) or state.browser_controller.toolbar_overflow_open, false);
    addPaletteHit(overflow_rect, .overflow);

    const tabs_x = new_tab_rect.x + new_tab_rect.w + gap;
    const tabs_right = overflow_rect.x - gap;
    const tabs_w = @max(tabs_right - tabs_x, 0.0);
    if (tabs_w >= theme.scaledUi(40.0) and tab_count <= 1) {
        const tab_rect: palette.Rect = .{
            .x = tabs_x,
            .y = row_y,
            .w = @min(tabs_w, theme.scaledUi(190.0)),
            .h = button_size,
        };
        queuePalettePanel(state, tab_rect, paletteColor(theme.ui.surfaceElevated()), paletteColor(theme.ui.borderSubtle()), theme.scaledUi(theme.ui.RADIUS_SM), hairline());
        const tab_close_size: f32 = 0.0;
        const tab_close_rect: palette.Rect = .{
            .x = tab_rect.x + tab_rect.w - tab_close_size - theme.scaledUi(3.0),
            .y = tab_rect.y + (tab_rect.h - tab_close_size) * 0.5,
            .w = tab_close_size,
            .h = tab_close_size,
        };
        const leading = renderTabIndicator(state, 0, tab_rect);
        renderTabTitle(state, .{
            .x = tab_rect.x + theme.scaledUi(6.0) + leading,
            .y = row_y + theme.scaledUi(6.0),
            .w = @max(tab_close_rect.x - tab_rect.x - theme.scaledUi(10.0) - leading, 1.0),
            .h = theme.scaledUi(18.0),
        }, state.browserTabTitle(0), paletteColor(theme.COLOR_TEXT_MUTED), theme.scaledUi(13.0));
    } else if (tabs_w >= theme.scaledUi(40.0)) {
        const visible_count = @min(tab_count, palette_tab_hits.len / 2);
        const tab_width = @min(theme.scaledUi(180.0), @max(tabs_w / @as(f32, @floatFromInt(visible_count)), theme.scaledUi(56.0)));
        const slot_count = @max(@as(usize, 1), @as(usize, @intFromFloat(@floor((tabs_w + gap) / (tab_width + gap)))));
        const active_index = state.activeBrowserTabIndex();
        const first_visible = firstVisibleBrowserTabIndex(tab_count, active_index, slot_count);
        const last_visible = @min(first_visible + slot_count, tab_count);
        var tab_x = tabs_x;
        for (first_visible..last_visible) |tab_index| {
            if (palette_tab_hit_count + 2 > palette_tab_hits.len) break;
            if (tab_x + tab_width > tabs_right) break;
            const tab_rect: palette.Rect = .{ .x = tab_x, .y = row_y, .w = tab_width, .h = button_size };
            const active = tab_index == state.activeBrowserTabIndex();
            queuePalettePanel(
                state,
                tab_rect,
                paletteColor(if (active) theme.ui.surfaceSelected() else if (rectHovered(tab_rect)) theme.ui.surfaceRowHover() else theme.ui.surfaceChrome()),
                paletteColor(if (active) theme.ui.borderSelected() else theme.ui.borderSubtle()),
                theme.scaledUi(theme.ui.RADIUS_SM),
                hairline(),
            );
            const tab_close_size = theme.scaledUi(18.0);
            const tab_close_rect: palette.Rect = .{
                .x = tab_rect.x + tab_rect.w - tab_close_size - theme.scaledUi(3.0),
                .y = tab_rect.y + (tab_rect.h - tab_close_size) * 0.5,
                .w = tab_close_size,
                .h = tab_close_size,
            };
            const leading = renderTabIndicator(state, tab_index, tab_rect);
            renderTabTitle(state, .{
                .x = tab_rect.x + theme.scaledUi(8.0) + leading,
                .y = tab_rect.y + theme.scaledUi(6.0),
                .w = @max(tab_close_rect.x - tab_rect.x - theme.scaledUi(12.0) - leading, 1.0),
                .h = theme.scaledUi(18.0),
            }, state.browserTabTitle(tab_index), paletteColor(if (tab_index == state.activeBrowserTabIndex()) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED), theme.scaledUi(12.0));
            renderCompactIconButton(state, tab_close_rect, NF_COD_CLOSE, rectHovered(tab_close_rect), false);
            palette_tab_hits[palette_tab_hit_count] = .{ .rect = tab_rect, .index = tab_index, .kind = .select };
            palette_tab_hit_count += 1;
            palette_tab_hits[palette_tab_hit_count] = .{ .rect = tab_close_rect, .index = tab_index, .kind = .close };
            palette_tab_hit_count += 1;
            if (tab_drag_active and tab_drag_target == tab_index) {
                queuePaletteBorder(state, tab_rect, paletteColor(theme.accent()), theme.scaledUi(6.0), theme.scaledUi(2.0));
            }
            tab_x += tab_width + gap;
        }
    }

    const nav_y = dock_rect.y + tab_row_height + (theme.scaledUi(NAV_ROW_HEIGHT) - button_size) * 0.5;
    var cursor_x = dock_rect.x + pad_x;
    const show_copy = dock_rect.w >= theme.scaledUi(430.0);
    const show_external = dock_rect.w >= theme.scaledUi(560.0);
    const show_inspector = dock_rect.w >= theme.scaledUi(680.0);
    const trailing_count: f32 = 1.0 +
        @as(f32, if (show_copy) 1.0 else 0.0) +
        @as(f32, if (show_external) 1.0 else 0.0) +
        @as(f32, if (show_inspector) 1.65 else 0.0);
    const address_rect: palette.Rect = .{
        .x = cursor_x + (button_size + gap) * 2.0,
        .y = nav_y,
        .w = @max(dock_rect.w - pad_x * 2.0 - (button_size + gap) * (2.0 + trailing_count), theme.scaledUi(48.0)),
        .h = button_size,
    };
    const back_rect: palette.Rect = .{ .x = cursor_x, .y = nav_y, .w = button_size, .h = button_size };
    renderCompactIconButton(state, back_rect, NF_COD_ARROW_LEFT, rectHovered(back_rect), !state.browserCanGoBack());
    addPaletteHit(back_rect, .back);
    cursor_x += button_size + gap;
    const forward_rect: palette.Rect = .{ .x = cursor_x, .y = nav_y, .w = button_size, .h = button_size };
    renderCompactIconButton(state, forward_rect, NF_COD_ARROW_RIGHT, rectHovered(forward_rect), !state.browserCanGoForward());
    addPaletteHit(forward_rect, .forward);
    addPaletteHit(address_rect, .address);
    renderPaletteAddressField(state, address_rect);

    cursor_x = address_rect.x + address_rect.w + gap;
    const navigate_rect: palette.Rect = .{ .x = cursor_x, .y = nav_y, .w = button_size, .h = button_size };
    renderCompactIconButton(state, navigate_rect, NF_COD_REFRESH, rectHovered(navigate_rect), false);
    addPaletteHit(navigate_rect, .navigate);
    cursor_x += button_size + gap;
    if (show_copy) {
        const copy_rect: palette.Rect = .{ .x = cursor_x, .y = nav_y, .w = button_size, .h = button_size };
        renderCompactIconButton(state, copy_rect, NF_COD_COPY, rectHovered(copy_rect), state.browserState().current_url == null);
        addPaletteHit(copy_rect, .copy_url);
        cursor_x += button_size + gap;
    }
    if (show_external) {
        const external_rect: palette.Rect = .{ .x = cursor_x, .y = nav_y, .w = button_size, .h = button_size };
        renderCompactIconButton(state, external_rect, NF_COD_LINK_EXTERNAL, rectHovered(external_rect), state.browserState().current_url == null);
        addPaletteHit(external_rect, .open_external);
        cursor_x += button_size + gap;
    }
    if (show_inspector) {
        const inspector_active = state.isBrowserInspectorEnabled();
        const inspect_rect: palette.Rect = .{ .x = cursor_x, .y = nav_y, .w = button_size, .h = button_size };
        renderInspectorIconButton(state, inspect_rect, NF_COD_INSPECT, rectHovered(inspect_rect), !state.canUseBrowserInspector(), inspector_active);
        addPaletteHit(inspect_rect, .inspect_toggle);
        const dropdown_width = theme.scaledUi(20.0);
        const inspect_menu_rect: palette.Rect = .{
            .x = inspect_rect.x + inspect_rect.w,
            .y = nav_y,
            .w = dropdown_width,
            .h = button_size,
        };
        renderInspectorIconButton(state, inspect_menu_rect, NF_COD_CHEVRON_DOWN, rectHovered(inspect_menu_rect), !state.canUseBrowserInspector(), inspector_active);
        addPaletteHit(inspect_menu_rect, .inspect_mode_menu);
        if (!state.canUseBrowserInspector()) state.browser_controller.inspector_menu_open = false;
        if (state.browser_controller.inspector_menu_open) {
            renderInspectorModeMenu(state, inspect_menu_rect, state.browserInspectorMode());
        }
    } else {
        state.browser_controller.inspector_menu_open = false;
    }
    if (state.browser_controller.toolbar_overflow_open) renderToolbarOverflowMenu(state, overflow_rect, show_copy, show_external, show_inspector);
}

/// Draws a tab title ellipsized to `rect.w` and clipped to `rect`, so long
/// titles never run under the tab's close button.
fn renderTabTitle(state: *app_state.AppState, rect: palette.Rect, title: []const u8, color: palette.Color, font_size: f32) void {
    var buffer: [256]u8 = undefined;
    queuePaletteText(state, rect, ellipsizedTabTitle(&buffer, title, rect.w, font_size), color, font_size, rect);
}

/// Largest complete UTF-8 prefix within a byte limit (input is valid UTF-8).
fn utf8PrefixLen(value: []const u8, max_bytes: usize) usize {
    var end = @min(value.len, max_bytes);
    while (end > 0 and end < value.len and (value[end] & 0xc0) == 0x80) end -= 1;
    return end;
}

/// Truncates `title` with a trailing ellipsis to fit `max_w`, cutting only at
/// UTF-8 codepoint boundaries.
fn ellipsizedTabTitle(buffer: []u8, title: []const u8, max_w: f32, font_size: f32) []const u8 {
    const ellipsis = "\u{2026}";
    if (buffer.len < ellipsis.len) return "";
    const bounded = title[0..utf8PrefixLen(title, buffer.len - ellipsis.len)];
    if (bounded.len == title.len and app_state.paletteUiTextPrefixWidth(bounded, font_size, bounded.len) <= max_w) return title;
    const ellipsis_w = app_state.paletteUiTextPrefixWidth(ellipsis, font_size, ellipsis.len);
    var end: usize = 0;
    var fit_end: usize = 0;
    while (end < bounded.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(bounded[end]) catch 1;
        const next = end + cp_len;
        if (next > bounded.len) break;
        if (app_state.paletteUiTextPrefixWidth(bounded, font_size, next) + ellipsis_w > max_w) break;
        fit_end = next;
        end = next;
    }
    @memcpy(buffer[0..fit_end], bounded[0..fit_end]);
    @memcpy(buffer[fit_end .. fit_end + ellipsis.len], ellipsis);
    return buffer[0 .. fit_end + ellipsis.len];
}

fn firstVisibleBrowserTabIndex(tab_count: usize, active_index: usize, slot_count: usize) usize {
    if (tab_count == 0 or slot_count >= tab_count) return 0;
    const centered_start = @min(active_index, tab_count - 1) -| slot_count / 2;
    return @min(centered_start, tab_count - slot_count);
}

fn renderToolbarOverflowMenu(
    state: *app_state.AppState,
    anchor: palette.Rect,
    copy_visible: bool,
    external_visible: bool,
    inspector_visible: bool,
) void {
    const row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const pad = theme.scaledUi(context_menu.PAD_UI);
    const menu_w = theme.scaledUi(238.0);
    const max_tab_rows = @min(state.browserTabCount(), @as(usize, 8));
    const hidden_action_rows: usize =
        @as(usize, if (copy_visible) 0 else 1) +
        @as(usize, if (external_visible) 0 else 1) +
        @as(usize, if (inspector_visible) 0 else 4);
    const action_rows: usize = 10 + hidden_action_rows;
    const row_count = max_tab_rows + action_rows;
    const separator_h = theme.scaledUi(context_menu.SEPARATOR_HEIGHT_UI);
    const separator_count: usize = if (max_tab_rows > 0) 4 else 3;
    const menu_h = pad * 2.0 + row_h * @as(f32, @floatFromInt(row_count)) + separator_h * @as(f32, @floatFromInt(separator_count));
    const min_x = palette_toolbar_rect.x + theme.scaledUi(4.0);
    const max_x = palette_toolbar_rect.x + palette_toolbar_rect.w - menu_w - theme.scaledUi(4.0);
    palette_overflow_menu_rect = .{
        .x = std.math.clamp(anchor.x + anchor.w - menu_w, min_x, @max(min_x, max_x)),
        .y = anchor.y + anchor.h + theme.scaledUi(4.0),
        .w = menu_w,
        .h = menu_h,
    };
    palette_overflow_menu_rect = context_menu.queuePanel(state, palette_overflow_menu_rect);

    var y = palette_overflow_menu_rect.y + pad;
    for (0..max_tab_rows) |tab_index| {
        var label_buf = std.mem.zeroes([160]u8);
        const prefix = if (tab_index == state.activeBrowserTabIndex()) "Current: " else "Tab: ";
        const label = std.fmt.bufPrint(&label_buf, "{s}{s}", .{ prefix, state.browserTabTitle(tab_index) }) catch state.browserTabTitle(tab_index);
        renderToolbarOverflowRow(state, .{ .x = palette_overflow_menu_rect.x + pad, .y = y, .w = menu_w - pad * 2.0, .h = row_h }, label, .{ .select_tab = tab_index }, true);
        y += row_h;
    }

    if (max_tab_rows > 0) {
        context_menu.queueSeparator(state, palette_overflow_menu_rect.x + pad, y, menu_w - pad * 2.0);
        y += separator_h;
    }
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), "Duplicate active tab", .duplicate_tab, state.browserTabCount() > 0);
    y += row_h;
    renderToolbarOverflowRow(
        state,
        overflowRowRect(y, row_h, pad, menu_w),
        if (state.browserTabPinned(state.activeBrowserTabIndex())) "Unpin active tab" else "Pin active tab",
        .toggle_pin,
        state.browserTabCount() > 0,
    );
    y += row_h;
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), "Close active tab", .close_tab, state.browserTabCount() > 0);
    y += row_h;
    context_menu.queueSeparator(state, palette_overflow_menu_rect.x + pad, y, menu_w - pad * 2.0);
    y += separator_h;
    const pane_id = state.currentProjectVisibleBrowserPaneId();
    const docked = browserPaneIsDocked(state);
    const maximized = if (pane_id) |id| state.isCurrentProjectWorkspacePaneMaximized(id) else false;
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), if (maximized) "Restore pane" else "Maximize pane", .maximize_pane, if (pane_id) |id| !docked and state.canToggleCurrentProjectWorkspacePaneMaximized(id) else false);
    y += row_h;
    const detached = browserPaneIsDetached(state);
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), if (detached) "Return pane to layout" else "Float pane", .toggle_detach, pane_id != null and !docked);
    y += row_h;
    // A tab's side-panel browser can become its own tab, and back.
    const can_attach = if (pane_id) |id| !docked and state.canAttachBrowserToTab(id) else false;
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), if (docked) "Move to own tab" else "Attach to tab", .tab_placement, docked or can_attach);
    y += row_h;
    context_menu.queueSeparator(state, palette_overflow_menu_rect.x + pad, y, menu_w - pad * 2.0);
    y += separator_h;
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), "Reload page", .reload, true);
    y += row_h;
    if (!copy_visible) {
        renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), "Copy URL", .copy_url, state.browserState().current_url != null);
        y += row_h;
    }
    if (!external_visible) {
        renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), "Open in default browser", .open_external, state.browserState().current_url != null);
        y += row_h;
    }
    if (!inspector_visible) {
        const can_inspect = state.canUseBrowserInspector();
        const mode = state.browserInspectorMode();
        renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), if (state.isBrowserInspectorEnabled()) "Disable inspector" else "Enable inspector", .toggle_inspector, can_inspect);
        y += row_h;
        renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), if (mode == .point) "\u{2713} Inspector: Point" else "Inspector: Point", .inspector_mode_point, can_inspect);
        y += row_h;
        renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), if (mode == .draw_box) "\u{2713} Inspector: Draw box" else "Inspector: Draw box", .inspector_mode_draw_box, can_inspect);
        y += row_h;
        renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), if (mode == .draw_freeform) "\u{2713} Inspector: Draw freeform" else "Inspector: Draw freeform", .inspector_mode_draw_freeform, can_inspect);
        y += row_h;
    }
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), "Clear browsing history", .clear_history, true);
    y += row_h;
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), "Import cookies\xE2\x80\xA6", .import_cookies, true);
    y += row_h;
    context_menu.queueSeparator(state, palette_overflow_menu_rect.x + pad, y, menu_w - pad * 2.0);
    y += separator_h;
    renderToolbarOverflowRow(state, overflowRowRect(y, row_h, pad, menu_w), "Close browser pane", .close_pane, pane_id != null);
}

fn overflowRowRect(y: f32, row_h: f32, pad: f32, menu_w: f32) palette.Rect {
    return .{ .x = palette_overflow_menu_rect.x + pad, .y = y, .w = menu_w - pad * 2.0, .h = row_h };
}

fn renderToolbarOverflowRow(state: *app_state.AppState, rect: palette.Rect, label: []const u8, action: BrowserOverflowAction, enabled: bool) void {
    const keyboard_focused = if (overflow_keyboard_action) |selected| std.meta.eql(selected, action) else false;
    const hovered = keyboard_focused or rectHovered(rect);
    context_menu.queueRowState(state, rect, hovered and enabled, keyboard_focused);
    const destructive = action == .close_pane or action == .close_tab or action == .clear_history;
    const text_color = context_menu.actionColor(enabled, destructive);
    const glyph: []const u8 = switch (action) {
        .select_tab, .duplicate_tab => "\u{EAAE}",
        .close_pane, .close_tab => NF_COD_CLOSE,
        .copy_url => NF_COD_COPY,
        .reload => NF_COD_REFRESH,
        .toggle_inspector, .inspector_mode_point, .inspector_mode_draw_box, .inspector_mode_draw_freeform => NF_COD_INSPECT,
        .toggle_pin => NF_COD_PINNED,
        .maximize_pane => "\u{F0616}",
        .clear_history => "\u{EA81}",
        .import_cookies => "\u{EB29}",
        else => NF_COD_LINK_EXTERNAL,
    };
    context_menu.queueIcon(state, rect, glyph, text_color, palette_overflow_menu_rect);
    context_menu.queueLabel(state, rect, label, text_color, theme.scaledUi(context_menu.CHECK_SLOT_UI), 0, palette_overflow_menu_rect);
    if (palette_overflow_hit_count < palette_overflow_hits.len) {
        palette_overflow_hits[palette_overflow_hit_count] = .{ .rect = rect, .action = action, .enabled = enabled };
        palette_overflow_hit_count += 1;
    }
}

fn overflowActionAtPoint(x: f32, y: f32) ?BrowserOverflowHit {
    var index = palette_overflow_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = palette_overflow_hits[index];
        if (rectContainsPoint(hit.rect, x, y)) return hit;
    }
    return null;
}

fn browserPaneIsDocked(state: *app_state.AppState) bool {
    const pane_id = state.currentProjectVisibleBrowserPaneId() orelse return false;
    if (state.project_controller.projects.items.len == 0) return false;
    return state.project_controller.projects.items[state.project_controller.selected_index].workspace_layout.isDockedPane(pane_id);
}

fn browserPaneIsDetached(state: *app_state.AppState) bool {
    const pane_id = state.currentProjectVisibleBrowserPaneId() orelse return false;
    const quick = state.currentProjectQuickPane() orelse return false;
    return quick.pane_id == pane_id and quick.detached;
}

fn activateOverflowAction(state: *app_state.AppState, action: BrowserOverflowAction) void {
    switch (action) {
        .select_tab => |index| state.switchBrowserTab(index),
        .duplicate_tab => state.duplicateBrowserTab(state.activeBrowserTabIndex()),
        .close_tab => state.closeBrowserTab(state.activeBrowserTabIndex()),
        .toggle_pin => state.toggleBrowserTabPinned(state.activeBrowserTabIndex()),
        .maximize_pane => if (state.currentProjectVisibleBrowserPaneId()) |pane_id| {
            _ = state.toggleCurrentProjectWorkspacePaneMaximized(pane_id);
        },
        .toggle_detach => if (browserPaneIsDetached(state)) {
            _ = state.returnCurrentProjectQuickPaneToTile();
        } else if (state.currentProjectVisibleBrowserPaneId()) |pane_id| {
            _ = state.focusCurrentProjectWorkspacePane(pane_id);
            _ = state.floatFocusedWorkspacePane();
        },
        .reload => state.reloadBrowser(),
        .copy_url => copyCurrentUrl(state),
        .open_external => state.openCurrentBrowserUrlExternally(),
        .toggle_inspector => if (state.canUseBrowserInspector()) state.toggleBrowserInspector(),
        .inspector_mode_point => if (state.canUseBrowserInspector()) state.setBrowserInspectorMode(.point),
        .inspector_mode_draw_box => if (state.canUseBrowserInspector()) state.setBrowserInspectorMode(.draw_box),
        .inspector_mode_draw_freeform => if (state.canUseBrowserInspector()) state.setBrowserInspectorMode(.draw_freeform),
        .clear_history => browser_history_controller.clearBrowserHistory(state),
        .import_cookies => state.beginCookieImport(),
        .tab_placement => if (state.currentProjectVisibleBrowserPaneId()) |pane_id| {
            if (browserPaneIsDocked(state)) state.moveBrowserToOwnTab(pane_id) else state.attachBrowserToTab(pane_id);
        },
        .close_pane => if (state.currentProjectVisibleBrowserPaneId()) |pane_id| {
            _ = state.closeCurrentProjectWorkspacePane(pane_id);
        },
    }
}

fn renderToolbarTooltip(state: *app_state.AppState) void {
    if (state.browser_controller.toolbar_overflow_open or state.browser_controller.inspector_menu_open or state.browser_controller.context_menu_open) return;
    var index = palette_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = palette_hits[index];
        if (!rectHovered(hit.rect) or hit.kind == .address or hit.kind == .local_server) continue;
        const label = toolbarTooltipLabel(state, hit.kind);
        tooltip.queueAvoiding(state, hit.rect, label, &.{palette_toolbar_rect});
        return;
    }
}

fn toolbarTooltipLabel(state: *app_state.AppState, kind: BrowserHitKind) []const u8 {
    return switch (kind) {
        .address => "",
        .back => "Back",
        .forward => "Forward",
        .navigate => if (state.browserState().status == .opening) "Loading" else "Reload",
        .inspect_toggle => if (state.isBrowserInspectorEnabled()) "Disable inspector" else "Enable inspector",
        .inspect_mode_menu => "Inspector mode",
        .inspect_mode_point => "Point inspector",
        .inspect_mode_draw_box => "Box inspector",
        .inspect_mode_draw_freeform => "Freeform inspector",
        .setup_dev_server => "Set up development server",
        .local_server => "",
        .new_tab => "New tab",
        .close_tab => "Close active tab",
        .copy_url => "Copy URL",
        .open_external => "Open in default browser",
        .overflow => "Browser actions",
        .security_info => browserSecurityNotice(state.browserState().current_url),
        .close => "Close browser pane",
    };
}

fn renderInspectorModeMenu(state: *app_state.AppState, anchor: palette.Rect, inspector_mode: browser_runtime.InspectorMode) void {
    const menu_width = theme.scaledUi(180.0);
    const row_height = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const pad = theme.scaledUi(context_menu.PAD_UI);
    palette_menu_rect = .{
        .x = anchor.x + anchor.w - menu_width,
        .y = anchor.y + anchor.h + theme.scaledUi(6.0),
        .w = menu_width,
        .h = row_height * 3.0 + pad * 2.0,
    };
    palette_menu_rect = context_menu.queuePanel(state, palette_menu_rect);

    var y = palette_menu_rect.y + pad;
    renderInspectorModeMenuRow(state, .{ .x = palette_menu_rect.x + pad, .y = y, .w = palette_menu_rect.w - pad * 2.0, .h = row_height }, "Point", inspector_mode == .point, .inspect_mode_point);
    y += row_height;
    renderInspectorModeMenuRow(state, .{ .x = palette_menu_rect.x + pad, .y = y, .w = palette_menu_rect.w - pad * 2.0, .h = row_height }, "Draw box", inspector_mode == .draw_box, .inspect_mode_draw_box);
    y += row_height;
    renderInspectorModeMenuRow(state, .{ .x = palette_menu_rect.x + pad, .y = y, .w = palette_menu_rect.w - pad * 2.0, .h = row_height }, "Draw freeform", inspector_mode == .draw_freeform, .inspect_mode_draw_freeform);
}

fn renderInspectorModeMenuRow(state: *app_state.AppState, rect: palette.Rect, label: []const u8, selected: bool, kind: BrowserHitKind) void {
    const keyboard_focused = inspector_keyboard_kind == kind;
    const hovered = keyboard_focused or rectHovered(rect);
    context_menu.queueRowState(state, rect, hovered, keyboard_focused);
    const leading = theme.scaledUi(context_menu.CHECK_SLOT_UI);
    if (selected) context_menu.queueCheck(state, rect, theme.accent(), palette_menu_rect);
    context_menu.queueLabel(state, rect, label, context_menu.labelColor(true, hovered), leading, 0, palette_menu_rect);
    addPaletteHit(rect, kind);
}

// Renders the root browser context menu plus the active recursive submenu chain.
fn renderBrowserContextMenu(state: *app_state.AppState) void {
    if (!state.browser_controller.context_menu_open) return;
    if (state.browser_controller.context_menu_selected_index == null) {
        selectBrowserContextMenuBoundary(state, false);
    }
    const root_height = browserContextMenuContentHeight(state, null);
    const root_rect = clampedBrowserContextMenuRect(
        state,
        state.browser_controller.context_menu_anchor_x,
        state.browser_controller.context_menu_anchor_y,
        root_height,
    );
    palette_context_menu_rect = root_rect;
    renderBrowserContextMenuPanel(state, null, root_rect, 0);
}

fn browserContextMenuContentHeight(state: *const app_state.AppState, parent_index: ?u32) f32 {
    const row_height = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const separator_height = theme.scaledUi(context_menu.SEPARATOR_HEIGHT_UI);
    const pad = theme.scaledUi(context_menu.PAD_UI);
    var height = pad * 2.0;
    if (parent_index == null and state.browserContextMenuHasLink()) height += row_height * 2.0 + separator_height;
    for (state.browser_controller.context_menu_items.items) |item| {
        if (item.parent_index != parent_index) continue;
        height += if (item.separator) separator_height else row_height;
    }
    if (parent_index == null and !state.browser_controller.context_menu_is_option and state.currentProjectVisibleBrowserPaneId() != null) {
        height += separator_height + row_height;
    }
    return height;
}

fn clampedBrowserContextMenuRect(state: *const app_state.AppState, desired_x: f32, desired_y: f32, height: f32) palette.Rect {
    const menu_width = theme.scaledUi(260.0);
    const edge = theme.scaledUi(4.0);
    const min_x = state.browser_controller.pane_min[0] + edge;
    const min_y = state.browser_controller.pane_min[1] + edge;
    const max_x = state.browser_controller.pane_max[0] - menu_width - edge;
    const max_y = state.browser_controller.pane_max[1] - height - edge;
    return .{
        .x = theme.clampf(desired_x, min_x, @max(min_x, max_x)),
        .y = theme.clampf(desired_y, min_y, @max(min_y, max_y)),
        .w = menu_width,
        .h = height,
    };
}

fn browserContextMenuParentIsOpen(state: *const app_state.AppState, candidate: u32) bool {
    var current = state.browser_controller.context_menu_active_parent;
    while (current) |item_index| {
        if (item_index == candidate) return true;
        const item = contextMenuItemByIndex(state, item_index) orelse return false;
        current = item.parent_index;
    }
    return false;
}

// Renders one menu level and recursively places the open child beside its parent row.
fn renderBrowserContextMenuPanel(state: *app_state.AppState, parent_index: ?u32, requested_rect: palette.Rect, depth: usize) void {
    if (depth >= palette_context_menu_panels.len) return;
    const panel_rect = context_menu.queuePanel(state, requested_rect);
    palette_context_menu_panels[palette_context_menu_panel_count] = panel_rect;
    palette_context_menu_panel_count += 1;

    const row_height = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const separator_height = theme.scaledUi(context_menu.SEPARATOR_HEIGHT_UI);
    const pad = theme.scaledUi(context_menu.PAD_UI);
    const row_w = panel_rect.w - pad * 2.0;
    var row_y = panel_rect.y + pad;
    var open_child: ?app_state.BrowserContextMenuItem = null;
    var open_child_y: f32 = 0.0;

    if (parent_index == null and state.browserContextMenuHasLink()) {
        renderBrowserContextLinkRow(state, .{ .x = panel_rect.x + pad, .y = row_y, .w = row_w, .h = row_height }, "Open link", .open_link_current, panel_rect);
        row_y += row_height;
        renderBrowserContextLinkRow(state, .{ .x = panel_rect.x + pad, .y = row_y, .w = row_w, .h = row_height }, "Open link in new tab", .open_link_new_tab, panel_rect);
        row_y += row_height;
        context_menu.queueSeparator(state, panel_rect.x + pad, row_y, row_w);
        row_y += separator_height;
    }

    for (state.browser_controller.context_menu_items.items) |item| {
        if (item.parent_index != parent_index) continue;
        if (item.separator) {
            context_menu.queueSeparator(state, panel_rect.x + pad, row_y, row_w);
            row_y += separator_height;
            continue;
        }

        const row_rect: palette.Rect = .{ .x = panel_rect.x + pad, .y = row_y, .w = row_w, .h = row_height };
        const keyboard_focused = context_keyboard_active and state.browser_controller.context_menu_selected_index == item.index;
        const highlighted = item.enabled and (state.browser_controller.context_menu_selected_index == item.index or rectHovered(row_rect));
        context_menu.queueRowState(state, row_rect, highlighted, keyboard_focused and item.enabled);
        const label_color = context_menu.labelColor(item.enabled, highlighted);
        const leading_width = theme.scaledUi(context_menu.CHECK_SLOT_UI);
        const trailing_width = if (item.submenu) theme.scaledUi(context_menu.CHEVRON_SLOT_UI) else 0.0;
        context_menu.queueLabel(state, row_rect, item.label, label_color, leading_width, trailing_width, panel_rect);
        if (state.browser_controller.context_menu_is_option and item.selected) {
            context_menu.queueCheck(state, row_rect, theme.accent(), panel_rect);
        }
        if (item.submenu) {
            context_menu.queueChevron(state, row_rect, label_color, panel_rect);
            if (browserContextMenuParentIsOpen(state, item.index)) {
                open_child = item;
                open_child_y = row_rect.y - pad;
            }
        }
        addBrowserContextMenuHit(row_rect, .{ .backend_item = item });
        row_y += row_height;
    }

    if (parent_index == null and !state.browser_controller.context_menu_is_option and state.currentProjectVisibleBrowserPaneId() != null) {
        context_menu.queueSeparator(state, panel_rect.x + pad, row_y, row_w);
        row_y += separator_height;
        const close_rect: palette.Rect = .{ .x = panel_rect.x + pad, .y = row_y, .w = row_w, .h = row_height };
        const highlighted = state.browser_controller.context_menu_selected_index == CLOSE_PANE_MENU_INDEX or rectHovered(close_rect);
        context_menu.queueRowState(state, close_rect, highlighted, context_keyboard_active and state.browser_controller.context_menu_selected_index == CLOSE_PANE_MENU_INDEX);
        const danger = context_menu.actionColor(true, true);
        context_menu.queueIcon(state, close_rect, NF_COD_CLOSE, danger, panel_rect);
        context_menu.queueLabel(state, close_rect, "Close pane", danger, theme.scaledUi(context_menu.CHECK_SLOT_UI), 0.0, panel_rect);
        addBrowserContextMenuHit(close_rect, .close_pane);
    }

    if (open_child) |child| {
        const overlap = theme.scaledUi(2.0);
        const right_x = panel_rect.x + panel_rect.w - overlap;
        const child_x = if (right_x + panel_rect.w <= state.browser_controller.pane_max[0] - theme.scaledUi(4.0))
            right_x
        else
            panel_rect.x - panel_rect.w + overlap;
        const child_rect = clampedBrowserContextMenuRect(
            state,
            child_x,
            open_child_y,
            browserContextMenuContentHeight(state, child.index),
        );
        renderBrowserContextMenuPanel(state, child.index, child_rect, depth + 1);
    }
}

fn renderBrowserContextLinkRow(state: *app_state.AppState, rect: palette.Rect, label: []const u8, action: BrowserContextMenuAction, clip: palette.Rect) void {
    const highlighted = rectHovered(rect);
    if (highlighted) context_menu.queueRowHighlight(state, rect);
    context_menu.queueIcon(state, rect, NF_COD_LINK_EXTERNAL, theme.COLOR_WHITE, clip);
    context_menu.queueLabel(state, rect, label, context_menu.labelColor(true, highlighted), theme.scaledUi(context_menu.CHECK_SLOT_UI), 0.0, clip);
    addBrowserContextMenuHit(rect, action);
}

fn addBrowserContextMenuHit(rect: palette.Rect, action: BrowserContextMenuAction) void {
    if (palette_context_menu_hit_count >= palette_context_menu_hits.len) return;
    palette_context_menu_hits[palette_context_menu_hit_count] = .{ .rect = rect, .action = action };
    palette_context_menu_hit_count += 1;
}

fn browserContextMenuContainsPoint(x: f32, y: f32) bool {
    for (palette_context_menu_panels[0..palette_context_menu_panel_count]) |panel| {
        if (rectContainsPoint(panel, x, y)) return true;
    }
    return false;
}

fn browserContextMenuActionAtPoint(x: f32, y: f32) ?BrowserContextMenuAction {
    var index = palette_context_menu_hit_count;
    while (index > 0) {
        index -= 1;
        const hit = palette_context_menu_hits[index];
        if (rectContainsPoint(hit.rect, x, y)) return hit.action;
    }
    return null;
}

const BrowserSecurityState = enum {
    secure,
    local,
    insecure,
    internal,
    unknown,
};

fn browserSecurityState(url: ?[]const u8) BrowserSecurityState {
    const value = url orelse return .unknown;
    if (std.mem.startsWith(u8, value, "https://")) return .secure;
    if (std.mem.startsWith(u8, value, "http://localhost") or
        std.mem.startsWith(u8, value, "http://127.") or
        std.mem.startsWith(u8, value, "http://[::1]"))
    {
        return .local;
    }
    if (std.mem.startsWith(u8, value, "http://")) return .insecure;
    if (std.mem.startsWith(u8, value, "about:") or std.mem.startsWith(u8, value, "file:")) return .internal;
    return .unknown;
}

fn browserSecurityNotice(url: ?[]const u8) []const u8 {
    return switch (browserSecurityState(url)) {
        .secure => "Secure HTTPS connection.",
        .local => "Local development page.",
        .insecure => "Connection is not encrypted.",
        .internal => "Browser-internal or local page.",
        .unknown => "Connection security is unavailable.",
    };
}

fn renderPaletteAddressField(state: *app_state.AppState, rect: palette.Rect) void {
    const focused = state.browser_controller.address_focused;
    const address = state.browserState().addressInput();
    const text = if (address.len == 0 and !focused) "Search or enter address" else address;
    const font_size = theme.scaledUi(theme.ui.FONT_BODY);
    const pad_x = theme.scaledUi(10.0);
    const security_slot = theme.scaledUi(20.0);
    const text_rect: palette.Rect = .{
        .x = rect.x + pad_x + security_slot,
        .y = rect.y + (rect.h - font_size * 1.25) * 0.5,
        .w = rect.w - pad_x * 2.0 - security_slot,
        .h = font_size * 1.25,
    };
    queuePalettePanel(
        state,
        rect,
        paletteColor(if (focused) theme.ui.surfaceElevated() else theme.ui.surfaceInput()),
        paletteColor(if (state.browserState().status == .failed) theme.danger() else if (focused) theme.ui.borderFocus() else theme.ui.borderSubtle()),
        theme.scaledUi(theme.ui.RADIUS_SM),
        hairline(),
    );

    const security = browserSecurityState(state.browserState().current_url);
    const security_rect: palette.Rect = .{
        .x = rect.x + theme.scaledUi(7.0),
        .y = rect.y + (rect.h - theme.scaledUi(14.0)) * 0.5,
        .w = theme.scaledUi(14.0),
        .h = theme.scaledUi(14.0),
    };
    const security_glyph = switch (security) {
        .secure => NF_COD_LOCK,
        .insecure => NF_COD_WARNING,
        .local, .internal, .unknown => NF_COD_GLOBE,
    };
    const security_color = switch (security) {
        .secure => theme.success(),
        .local => theme.accent(),
        .insecure => theme.danger(),
        .internal, .unknown => theme.COLOR_TEXT_MUTED,
    };
    queuePaletteIcon(state, security_rect, security_glyph, security_rect.w, paletteColor(security_color));
    addPaletteHit(security_rect, .security_info);

    // Horizontal scroll while editing keeps the caret visible in narrow panes.
    const cursor = if (focused) utf8PrefixLen(address, state.browser_controller.address_cursor) else 0;
    const prefix_w = if (focused) app_state.paletteUiTextPrefixWidth(address, font_size, cursor) else 0.0;
    const scroll_x = addressScrollX(address, rect, font_size, focused, cursor);

    // Draw selection highlight underneath the text so glyphs read over it.
    if (focused) {
        if (addressSelectionRange(state, address)) |sel| {
            const x0 = text_rect.x - scroll_x + app_state.paletteUiTextPrefixWidth(address, font_size, sel.start);
            const x1 = text_rect.x - scroll_x + app_state.paletteUiTextPrefixWidth(address, font_size, sel.end);
            const clamped_x0 = @max(x0, text_rect.x);
            const clamped_x1 = @min(x1, text_rect.x + text_rect.w);
            if (clamped_x1 > clamped_x0) {
                queuePaletteRect(state, .{
                    .x = clamped_x0,
                    .y = text_rect.y,
                    .w = clamped_x1 - clamped_x0,
                    .h = text_rect.h,
                }, paletteColor(theme.withAlpha(theme.selection(), 200)));
            }
        }
    }

    queuePaletteText(
        state,
        .{ .x = text_rect.x - scroll_x, .y = text_rect.y, .w = text_rect.w + scroll_x, .h = text_rect.h },
        text,
        paletteColor(if (address.len == 0 and !focused) theme.COLOR_TEXT_SUBTLE else theme.COLOR_WHITE),
        font_size,
        text_rect,
    );

    if (focused) {
        const caret_x = text_rect.x - scroll_x + prefix_w;
        queuePaletteRect(state, .{
            .x = std.math.clamp(caret_x, text_rect.x, rect.x + rect.w - pad_x - theme.scaledUi(1.5)),
            .y = text_rect.y + theme.scaledUi(1.0),
            .w = theme.scaledUi(1.5),
            .h = text_rect.h - theme.scaledUi(2.0),
        }, paletteColor(theme.COLOR_WHITE));
        // Inline host completion reads as ghost text after the caret; Tab
        // (or Enter on the leading history row) takes it.
        const completion = state.browser_controller.suggestions.completion;
        if (completion.len > 0 and cursor == address.len and addressSelectionRange(state, address) == null and
            caret_x < text_rect.x + text_rect.w)
        {
            queuePaletteText(state, .{
                .x = caret_x + theme.scaledUi(1.5),
                .y = text_rect.y,
                .w = text_rect.x + text_rect.w - caret_x,
                .h = text_rect.h,
            }, completion, paletteColor(theme.COLOR_TEXT_SUBTLE), font_size, text_rect);
        }
    }
}

/// Commits the ghost host completion into the address text.
fn acceptAddressCompletion(state: *app_state.AppState) void {
    const completion = state.browser_controller.suggestions.completion;
    if (completion.len == 0) return;
    const address = state.browserState().addressInput();
    if (state.browser_controller.address_cursor != address.len) return;
    var buffer: [256]u8 = undefined;
    const len = utf8PrefixLen(completion, buffer.len);
    @memcpy(buffer[0..len], completion[0..len]);
    clearAddressSelection(state);
    insertAddressText(state, buffer[0..len]);
    browser_history_controller.refreshBrowserSuggestions(state);
}

/// Region: address-bar suggestion dropdown. Drawn below the URL field while
/// it is focused with text; rows share the context-menu chrome.
fn renderAddressSuggestions(state: *app_state.AppState) void {
    palette_suggestion_hit_count = 0;
    palette_suggestion_rect = .{};
    if (!state.browser_controller.address_focused) return;
    if (!browser_history_controller.browserSuggestionsVisible(state)) return;
    const address_hit = findHit(.address) orelse return;
    const suggestions = &state.browser_controller.suggestions;
    const row_count = @min(suggestions.items.len, palette_suggestion_hits.len);

    const row_h = theme.scaledUi(context_menu.ROW_HEIGHT_UI);
    const pad = theme.scaledUi(context_menu.PAD_UI);
    const anchor = address_hit.rect;
    const panel = context_menu.queuePanel(state, suggestionPanelRect(
        anchor,
        state.browser_controller.pane_min[0],
        state.browser_controller.pane_max[0],
        pad * 2.0 + row_h * @as(f32, @floatFromInt(row_count)),
    ));
    palette_suggestion_rect = panel;

    const font_size = theme.scaledUi(context_menu.FONT_SIZE_UI);
    const inset = theme.scaledUi(context_menu.LABEL_INSET_UI);
    const gap = theme.scaledUi(10.0);
    var y = panel.y + pad;
    for (suggestions.items[0..row_count], 0..) |item, index| {
        const row: palette.Rect = .{ .x = panel.x + pad, .y = y, .w = panel.w - pad * 2.0, .h = row_h };
        palette_suggestion_hits[index] = row;
        palette_suggestion_hit_count = index + 1;
        const highlighted = suggestions.selected == index;
        if (highlighted) context_menu.queueRowHighlight(state, row);

        // Title first, URL after it in a muted tone; the title yields once it
        // would crowd out the URL.
        const label_w = @max(row.w - inset * 2.0, 1.0);
        const show_url = item.kind != .search;
        const title_w = app_state.paletteUiTextPrefixWidth(item.title, font_size, item.title.len);
        const title_max = if (show_url) label_w * 0.45 else label_w;
        const title_clip_w = @min(title_w, title_max);
        const title_clip: palette.Rect = .{ .x = row.x, .y = row.y, .w = inset + title_clip_w, .h = row.h };
        context_menu.queueLabel(state, row, item.title, context_menu.labelColor(true, highlighted), 0.0, 0.0, title_clip);
        if (show_url) {
            context_menu.queueLabel(state, row, item.url, theme.COLOR_TEXT_SUBTLE, title_clip_w + gap, 0.0, row);
        }
        y += row_h;
    }
}

/// Places the dropdown under the address field, at least 320 wide but kept
/// inside the browser pane: a narrow pane at the window's right edge would
/// otherwise push the URLs past the window.
fn suggestionPanelRect(anchor: palette.Rect, pane_left: f32, pane_right: f32, height: f32) palette.Rect {
    const y = anchor.y + anchor.h + theme.scaledUi(4.0);
    const desired_w = @max(anchor.w, theme.scaledUi(320.0));
    if (pane_right <= pane_left) return .{ .x = anchor.x, .y = y, .w = desired_w, .h = height };
    const edge = theme.scaledUi(4.0);
    const w = @min(desired_w, @max(anchor.w, pane_right - pane_left - edge * 2.0));
    const x = theme.clampf(anchor.x, pane_left + edge, @max(pane_left + edge, pane_right - edge - w));
    return .{ .x = x, .y = y, .w = w, .h = height };
}

fn suggestionRowAtPoint(x: f32, y: f32) ?usize {
    for (palette_suggestion_hits[0..palette_suggestion_hit_count], 0..) |rect, index| {
        if (rectContainsPoint(rect, x, y)) return index;
    }
    return null;
}

const SelectionRange = struct { start: usize, end: usize };

/// Returns the normalized selection range if the URL bar has a non-empty
/// selection. The anchor + cursor form the unordered endpoints; this returns
/// them in order so callers don't have to worry about direction.
fn addressSelectionRange(state: *app_state.AppState, address: []const u8) ?SelectionRange {
    const anchor = state.browser_controller.address_selection_anchor orelse return null;
    const cursor = utf8PrefixLen(address, state.browser_controller.address_cursor);
    const a = utf8PrefixLen(address, anchor);
    if (a == cursor) return null;
    return .{ .start = @min(a, cursor), .end = @max(a, cursor) };
}

fn clearAddressSelection(state: *app_state.AppState) void {
    state.browser_controller.address_selection_anchor = null;
}

fn deleteAddressSelection(state: *app_state.AppState) bool {
    const browser_state = state.browserState();
    const address = browser_state.addressInput();
    const sel = addressSelectionRange(state, address) orelse {
        clearAddressSelection(state);
        return false;
    };
    const buffer = browser_state.addressBuffer();
    const current_len = address.len;
    std.mem.copyForwards(u8, buffer[sel.start .. current_len - (sel.end - sel.start)], buffer[sel.end..current_len]);
    buffer[current_len - (sel.end - sel.start)] = 0;
    state.browser_controller.address_cursor = sel.start;
    clearAddressSelection(state);
    return true;
}

fn isWordChar(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_' or b == '-';
}

fn wordBoundsAt(address: []const u8, offset: usize) SelectionRange {
    if (address.len == 0) return .{ .start = 0, .end = 0 };
    const clicked = if (offset >= address.len) text_edit.prevBoundary(address, address.len) else utf8PrefixLen(address, offset);
    // Punctuation (including a multi-byte dash) selects the clicked codepoint,
    // rather than the ASCII word immediately before it or part of its bytes.
    if (!isWordChar(address[clicked])) return .{ .start = clicked, .end = text_edit.nextBoundary(address, clicked) };
    var start = clicked;
    var end = clicked + 1;
    while (start > 0 and isWordChar(address[start - 1])) start -= 1;
    while (end < address.len and isWordChar(address[end])) end += 1;
    return .{ .start = start, .end = end };
}

fn addPaletteHit(rect: palette.Rect, kind: BrowserHitKind) void {
    addPaletteHitWithPort(rect, kind, 0);
}

fn addPaletteHitWithPort(rect: palette.Rect, kind: BrowserHitKind, port: u16) void {
    if (palette_hit_count >= palette_hits.len) return;
    palette_hits[palette_hit_count] = .{ .rect = rect, .kind = kind, .port = port };
    palette_hit_count += 1;
}

fn rectHovered(rect: palette.Rect) bool {
    return rectContainsPoint(rect, palette_mouse_pos[0], palette_mouse_pos[1]);
}

fn rectContainsPoint(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn focusAddress(state: *app_state.AppState) void {
    state.browser_controller.address_focused = true;
    state.terminal_controller.focused = false;
    state.composer_controller.focused = false;
    state.blurPaletteComposer();
    state.unfocusBrowserPane();
    state.browser_controller.inspector_menu_open = false;
    state.browser_controller.address_cursor = utf8PrefixLen(state.browserState().addressInput(), state.browser_controller.address_cursor);
}

pub fn blurAddress(state: *app_state.AppState) void {
    state.browser_controller.address_focused = false;
    browser_history_controller.hideBrowserSuggestions(state);
    state.browser_controller.address_cursor = utf8PrefixLen(state.browserState().addressInput(), state.browser_controller.address_cursor);
    state.browser_controller.address_drag_active = false;
    clearAddressSelection(state);
}

fn selectInspectorMode(state: *app_state.AppState, mode: browser_runtime.InspectorMode) void {
    blurAddress(state);
    state.setBrowserInspectorMode(mode);
    state.browser_controller.inspector_menu_open = false;
}

fn addressIndexForClick(address: []const u8, font_size: f32, rel: f32) usize {
    if (address.len == 0 or rel <= 0.0) return 0;
    const total = app_state.paletteUiTextPrefixWidth(address, font_size, address.len);
    if (rel >= total) return address.len;

    var i: usize = 0;
    while (i < address.len) {
        const step = std.unicode.utf8ByteSequenceLength(address[i]) catch 1;
        const next = @min(i + step, address.len);
        const w_before = app_state.paletteUiTextPrefixWidth(address, font_size, i);
        const w_after = app_state.paletteUiTextPrefixWidth(address, font_size, next);
        if (w_after > rel) {
            return if (rel - w_before <= w_after - rel) i else next;
        }
        i = next;
    }
    return address.len;
}

fn addressScrollX(address: []const u8, rect: palette.Rect, font_size: f32, focused: bool, raw_cursor: usize) f32 {
    if (!focused) return 0.0;
    const pad_x = theme.scaledUi(10.0);
    const security_slot = theme.scaledUi(20.0);
    const text_w = rect.w - pad_x * 2.0 - security_slot;
    const caret_margin = theme.scaledUi(8.0);
    if (text_w <= caret_margin) return 0.0;
    const cursor = utf8PrefixLen(address, raw_cursor);
    const prefix_w = app_state.paletteUiTextPrefixWidth(address, font_size, cursor);
    return if (prefix_w > text_w - caret_margin) prefix_w - (text_w - caret_margin) else 0.0;
}

fn cursorForAddressPoint(state: *app_state.AppState, rect: palette.Rect, x: f32) usize {
    return cursorForAddressPointWithFocus(state, rect, x, state.browser_controller.address_focused);
}

fn cursorForAddressPointWithFocus(state: *app_state.AppState, rect: palette.Rect, x: f32, focused: bool) usize {
    const font_size = theme.scaledUi(theme.ui.FONT_BODY);
    const pad_x = theme.scaledUi(10.0);
    const security_slot = theme.scaledUi(20.0);
    const address = state.browserState().addressInput();
    const scroll_x = addressScrollX(address, rect, font_size, focused, state.browser_controller.address_cursor);
    const rel = @max(x - rect.x - pad_x - security_slot + scroll_x, 0.0);
    return @min(addressIndexForClick(address, font_size, rel), address.len);
}

fn insertAddressText(state: *app_state.AppState, text: []const u8) void {
    if (text.len == 0) return;
    const browser_state = state.browserState();
    const buffer = browser_state.addressBuffer();
    const current_len = browser_state.addressInput().len;
    const cursor = utf8PrefixLen(browser_state.addressInput(), state.browser_controller.address_cursor);
    const available = if (buffer.len > current_len) buffer.len - current_len else 0;
    const insert_len = utf8PrefixLen(text, available);
    if (insert_len == 0) return;

    std.mem.copyBackwards(u8, buffer[cursor + insert_len .. current_len + insert_len], buffer[cursor..current_len]);
    @memcpy(buffer[cursor .. cursor + insert_len], text[0..insert_len]);
    buffer[current_len + insert_len] = 0;
    state.browser_controller.address_cursor = cursor + insert_len;
    clearAddressSelection(state);
}

fn deleteAddressBackward(state: *app_state.AppState) void {
    const browser_state = state.browserState();
    const buffer = browser_state.addressBuffer();
    const current_len = browser_state.addressInput().len;
    const cursor = utf8PrefixLen(browser_state.addressInput(), state.browser_controller.address_cursor);
    if (cursor == 0) {
        clearAddressSelection(state);
        return;
    }
    const previous = text_edit.prevBoundary(browser_state.addressInput(), cursor);
    const removed = cursor - previous;
    std.mem.copyForwards(u8, buffer[previous .. current_len - removed], buffer[cursor..current_len]);
    buffer[current_len - removed] = 0;
    state.browser_controller.address_cursor = previous;
    clearAddressSelection(state);
}

fn deleteAddressForward(state: *app_state.AppState) void {
    const browser_state = state.browserState();
    const buffer = browser_state.addressBuffer();
    const current_len = browser_state.addressInput().len;
    const cursor = utf8PrefixLen(browser_state.addressInput(), state.browser_controller.address_cursor);
    if (cursor >= current_len) {
        clearAddressSelection(state);
        return;
    }
    const next = text_edit.nextBoundary(browser_state.addressInput(), cursor);
    const removed = next - cursor;
    std.mem.copyForwards(u8, buffer[cursor .. current_len - removed], buffer[next..current_len]);
    buffer[current_len - removed] = 0;
    state.browser_controller.address_cursor = cursor;
    clearAddressSelection(state);
}

fn isPrimaryModifierPressed(modifier_state: palette.event.Mods) bool {
    return modifier_state.primary();
}

/// Renders the in-app browser pane canvas or the current scaffold placeholder.
fn renderPaneCanvas(state: *app_state.AppState, pane_rect: palette.Rect) void {
    const browser_state = state.browserState();
    const pane_hovered = rectHovered(pane_rect);
    const input_size = state.browserPaneInputSize(pane_rect.w, pane_rect.h);
    state.noteBrowserPaneRegion(
        .{ pane_rect.x, pane_rect.y },
        .{ pane_rect.x + pane_rect.w, pane_rect.y + pane_rect.h },
        input_size,
        pane_hovered,
    );

    const page_is_empty = browserPageIsEmpty(browser_state);
    state.noteBrowserEmptyStateRendered(page_is_empty);

    queuePaletteRect(state, pane_rect, paletteColor(theme.background()));

    if (page_is_empty) {
        renderPanePlaceholder(state, pane_rect);
        if (browser_state.status == .failed) renderFailedLoadBanner(state, pane_rect, browser_state.last_error);
        return;
    }

    if (browser_state.controller.paneTexture()) |pane_texture| {
        if (pane_texture.isReady()) {
            state.palette_overlay_batch.image(
                state.allocator,
                snapRect(pane_rect),
                palette.TextureId.init(pane_texture.texture_id),
                .{ .x = 0.0, .y = 0.0, .w = 1.0, .h = 1.0 },
                browserTextureTint(),
                null,
            ) catch {};
            if (browser_state.status == .failed and !state.browser_controller.surface_suspended_for_palette_overlay) {
                renderFailedLoadBanner(state, pane_rect, browser_state.last_error);
            }
            return;
        }
    }

    // A loaded page hidden under a Palette overlay (menus, the address
    // suggestion list) stays a plain background, not the empty-state card.
    if (state.browser_controller.surface_suspended_for_palette_overlay) return;

    // Fall back to the full pane bounds while the browser frame has not arrived yet.
    renderPanePlaceholder(state, pane_rect);
    if (browser_state.status == .failed) renderFailedLoadBanner(state, pane_rect, browser_state.last_error);
}

fn renderFailedLoadBanner(state: *app_state.AppState, pane_rect: palette.Rect, last_error: ?[]const u8) void {
    const pad = theme.scaledUi(10.0);
    const bar_h = theme.scaledUi(40.0);
    if (pane_rect.w < theme.scaledUi(180.0) or pane_rect.h < bar_h + pad) return;
    const bar = snapEdges(.{
        .x = pane_rect.x + pad,
        .y = pane_rect.y + pad,
        .w = pane_rect.w - pad * 2.0,
        .h = bar_h,
    });
    queuePalettePanel(state, bar, paletteColor(theme.COLOR_PANEL_ALT), paletteColor(theme.danger()), theme.scaledUi(8.0), hairline());
    const font = theme.scaledUi(12.5);
    const btn_h = theme.scaledUi(26.0);
    const btn_w = theme.scaledUi(74.0);
    const reload_rect = snapEdges(.{
        .x = bar.x + bar.w - theme.scaledUi(8.0) - btn_w,
        .y = bar.y + (bar.h - btn_h) * 0.5,
        .w = btn_w,
        .h = btn_h,
    });
    const hovered = rectHovered(reload_rect);
    const fill = if (hovered) theme.raise(theme.accent(), 0.08) else theme.accent();
    queuePaletteRoundedRect(state, reload_rect, paletteColor(fill), theme.scaledUi(6.0));
    const label_w = app_state.paletteUiTextPrefixWidth("Reload", font, "Reload".len);
    queuePaletteText(state, .{
        .x = reload_rect.x + @max((reload_rect.w - label_w) * 0.5, 0.0),
        .y = reload_rect.y + (reload_rect.h - font * 1.3) * 0.5,
        .w = @min(label_w + 1.0, reload_rect.w),
        .h = font * 1.3,
    }, "Reload", paletteColor(theme.foregroundOn(fill)), font, bar);
    addPaletteHit(reload_rect, .navigate);

    const icon_sz = theme.scaledUi(14.0);
    queuePaletteIcon(state, .{
        .x = bar.x + theme.scaledUi(10.0),
        .y = bar.y + (bar.h - icon_sz) * 0.5,
        .w = icon_sz,
        .h = icon_sz,
    }, NF_COD_ERROR, icon_sz, paletteColor(theme.danger()));
    const text_x = bar.x + theme.scaledUi(10.0) + icon_sz + theme.scaledUi(8.0);
    const text_w = @max(reload_rect.x - theme.scaledUi(10.0) - text_x, 0.0);
    const msg = if (last_error) |err| if (err.len > 0) err else "Page failed to load." else "Page failed to load.";
    var buf: [200]u8 = undefined;
    queuePaletteText(state, .{
        .x = text_x,
        .y = bar.y + (bar.h - font * 1.35) * 0.5,
        .w = text_w,
        .h = font * 1.35,
    }, ellipsizedTabTitle(&buf, msg, text_w, font), paletteColor(theme.COLOR_WHITE), font, bar);
}

fn browserTextureTint() palette.Color {
    // Browser frames are already composited; a theme color would recolor the page.
    return palette.Color.white;
}

fn renderWrappedPaletteText(
    state: *app_state.AppState,
    rect: palette.Rect,
    value: []const u8,
    color: palette.Color,
    font_size: f32,
    max_lines: usize,
) f32 {
    const line_height = font_size * 1.35;
    var cursor: usize = 0;
    var line: usize = 0;
    while (cursor < value.len and line < max_lines) : (line += 1) {
        while (cursor < value.len and value[cursor] == ' ') cursor += 1;
        if (cursor >= value.len) break;

        const line_start = cursor;
        var line_end = cursor;
        var scan = cursor;
        while (scan < value.len) {
            const word_end = std.mem.findScalarPos(u8, value, scan, ' ') orelse value.len;
            if (app_state.paletteUiTextPrefixWidth(value[line_start..word_end], font_size, word_end - line_start) > rect.w and line_end > line_start) break;
            line_end = word_end;
            scan = word_end;
            while (scan < value.len and value[scan] == ' ') scan += 1;
        }
        if (line_end == line_start) line_end = std.mem.findScalarPos(u8, value, cursor, ' ') orelse value.len;
        queuePaletteText(state, .{
            .x = rect.x,
            .y = rect.y + @as(f32, @floatFromInt(line)) * line_height,
            .w = rect.w,
            .h = line_height,
        }, value[line_start..line_end], color, font_size, rect);
        cursor = line_end;
    }
    return @as(f32, @floatFromInt(line)) * line_height;
}

// Renders the browser's useful empty/loading region.
fn renderPanePlaceholder(state: *app_state.AppState, pane_rect: palette.Rect) void {
    const content_width = @min(pane_rect.w - theme.scaledUi(48.0), theme.scaledUi(520.0));
    if (content_width <= 0.0) return;
    const title_size = theme.scaledUi(22.0);
    const body_size = theme.scaledUi(14.0);
    const button_width = theme.scaledUi(170.0);
    const button_height = theme.scaledUi(38.0);
    const intro_height = theme.scaledUi(180.0);
    const servers = state.browser_controller.local_servers.list();
    const server_rows = visibleLocalServerRows(servers.len, pane_rect.h - intro_height - theme.scaledUi(56.0));
    const servers_height = if (server_rows > 0) theme.scaledUi(LOCAL_SERVERS_GAP) + localServersSectionHeight(server_rows) else 0.0;
    const block_height = intro_height + servers_height;
    const x = pane_rect.x + (pane_rect.w - content_width) * 0.5;
    const y = pane_rect.y + @max((pane_rect.h - block_height) * 0.38, theme.scaledUi(28.0));

    queuePaletteText(state, .{ .x = x, .y = y, .w = content_width, .h = title_size * 1.3 }, "Browse and verify", paletteColor(theme.COLOR_WHITE), title_size, pane_rect);
    const body_y = y + theme.scaledUi(38.0);
    const body_height = renderWrappedPaletteText(state, .{
        .x = x,
        .y = body_y,
        .w = content_width,
        .h = body_size * 5.4,
    }, "Your agent can browse, interact with, and screenshot pages in this browser. Enter a URL above or start your development server to preview and verify your app.", paletteColor(theme.COLOR_TEXT_MUTED), body_size, 4);

    const button_rect: palette.Rect = .{
        .x = x,
        .y = body_y + body_height + theme.scaledUi(18.0),
        .w = button_width,
        .h = button_height,
    };
    const button_fill = if (rectHovered(button_rect)) theme.raise(theme.accent(), 0.08) else theme.accent();
    queuePaletteRoundedRect(state, snapEdges(button_rect), paletteColor(button_fill), theme.scaledUi(8.0));
    queuePaletteText(state, .{
        .x = button_rect.x + theme.scaledUi(14.0),
        .y = button_rect.y + (button_rect.h - body_size * 1.25) * 0.5,
        .w = button_rect.w - theme.scaledUi(28.0),
        .h = body_size * 1.25,
    }, "Set up dev server", paletteColor(theme.foregroundOn(button_fill)), body_size, button_rect);
    addPaletteHit(button_rect, .setup_dev_server);

    if (server_rows > 0) {
        renderLocalServers(state, .{
            .x = x,
            .y = button_rect.y + button_rect.h + theme.scaledUi(LOCAL_SERVERS_GAP),
            .w = content_width,
            .h = localServersSectionHeight(server_rows),
        }, servers[0..server_rows], pane_rect);
    }
}

const LOCAL_SERVERS_GAP: f32 = 36.0;
const LOCAL_SERVER_HEADER_HEIGHT: f32 = 34.0;
const LOCAL_SERVER_ROW_HEIGHT: f32 = 72.0;
const LOCAL_SERVER_CAPTION_HEIGHT: f32 = 34.0;
const LOCAL_SERVER_RADIUS: f32 = 12.0;
const LOCAL_SERVER_ICON_SIZE: f32 = 32.0;

fn localServersSectionHeight(rows: usize) f32 {
    return theme.scaledUi(LOCAL_SERVER_HEADER_HEIGHT + LOCAL_SERVER_CAPTION_HEIGHT) +
        theme.scaledUi(LOCAL_SERVER_ROW_HEIGHT) * @as(f32, @floatFromInt(rows));
}

/// Drops rows that would overflow short panes; the list hides entirely when
/// not even one row fits.
fn visibleLocalServerRows(count: usize, available_height: f32) usize {
    var rows = count;
    while (rows > 0 and theme.scaledUi(LOCAL_SERVERS_GAP) + localServersSectionHeight(rows) > available_height) rows -= 1;
    return rows;
}

// Renders the "Local servers" card: header, one clickable row per loopback
// server, and a caption. Rows share a bordered card split by hairlines.
fn renderLocalServers(
    state: *app_state.AppState,
    rect: palette.Rect,
    servers: []const local_servers.Server,
    clip: palette.Rect,
) void {
    const header_size = theme.scaledUi(15.0);
    const name_size = theme.scaledUi(15.0);
    const detail_size = theme.scaledUi(12.5);
    const header_h = theme.scaledUi(LOCAL_SERVER_HEADER_HEIGHT);
    const row_h = theme.scaledUi(LOCAL_SERVER_ROW_HEIGHT);
    const radius = theme.scaledUi(LOCAL_SERVER_RADIUS);
    const muted = paletteColor(theme.COLOR_TEXT_MUTED);

    queuePaletteText(state, .{
        .x = rect.x + theme.scaledUi(4.0),
        .y = rect.y + (header_h - header_size * 1.3) * 0.5 - theme.scaledUi(4.0),
        .w = rect.w,
        .h = header_size * 1.3,
    }, "Local servers", muted, header_size, clip);

    // The card is one panel command on snapped edges; hover fills and
    // hairlines sit inside its whole-pixel border so they never overdraw it.
    const card = snapEdges(.{
        .x = rect.x,
        .y = rect.y + header_h,
        .w = rect.w,
        .h = row_h * @as(f32, @floatFromInt(servers.len)),
    });
    const stroke = hairline();
    queuePalettePanel(state, card, paletteColor(theme.raise(theme.background(), 0.03)), paletteColor(theme.COLOR_PANEL_MUTED), radius, stroke);
    const inner_x = card.x + stroke;
    const inner_w = @max(card.w - stroke * 2.0, 0.0);
    const inner_radius = @max(radius - stroke, 0.0);
    const hover_color = paletteColor(theme.raise(theme.background(), 0.08));

    for (servers, 0..) |*server, index| {
        const row: palette.Rect = .{
            .x = card.x,
            .y = card.y + row_h * @as(f32, @floatFromInt(index)),
            .w = card.w,
            .h = row_h,
        };
        const first = index == 0;
        const last = index + 1 == servers.len;
        // Row bands snap to whole-pixel y so hairlines and hover fills share edges.
        const band_top = if (first) card.y + stroke else @round(row.y);
        const band_bottom = if (last) card.y + card.h - stroke else @round(row.y + row.h);
        const band: palette.Rect = .{ .x = inner_x, .y = band_top, .w = inner_w, .h = @max(band_bottom - band_top, 0.0) };
        if (rectHovered(row)) {
            // Round only the card's outer corners so the hover fill hugs the border.
            if (first or last) {
                queuePaletteRoundedRect(state, band, hover_color, inner_radius);
                if (!first) queuePaletteRect(state, .{ .x = band.x, .y = band.y, .w = band.w, .h = @min(inner_radius, band.h) }, hover_color);
                if (!last) queuePaletteRect(state, .{ .x = band.x, .y = band.y + band.h - @min(inner_radius, band.h), .w = band.w, .h = @min(inner_radius, band.h) }, hover_color);
            } else {
                queuePaletteRect(state, band, hover_color);
            }
        }
        if (!first) {
            queuePaletteRect(state, .{ .x = inner_x, .y = band_top, .w = inner_w, .h = stroke }, paletteColor(theme.COLOR_PANEL_MUTED));
        }

        const icon_size = theme.scaledUi(LOCAL_SERVER_ICON_SIZE);
        const pad = theme.scaledUi(16.0);
        renderLocalServerIcon(state, .{
            .x = row.x + pad,
            .y = row.y + (row.h - icon_size) * 0.5,
            .w = icon_size,
            .h = icon_size,
        });

        const text_x = row.x + pad + icon_size + theme.scaledUi(14.0);
        const text_w = row.x + row.w - pad - text_x;
        const text_block_h = name_size * 1.3 + detail_size * 1.3;
        const text_y = row.y + (row.h - text_block_h) * 0.5;
        queuePaletteText(state, .{ .x = text_x, .y = text_y, .w = text_w, .h = name_size * 1.3 }, server.name(), paletteColor(theme.COLOR_WHITE), name_size, row);
        var detail_buffer: [24]u8 = undefined;
        const detail = std.fmt.bufPrint(&detail_buffer, "localhost:{d}", .{server.port}) catch "";
        queuePaletteText(state, .{ .x = text_x, .y = text_y + name_size * 1.3, .w = text_w, .h = detail_size * 1.3 }, detail, muted, detail_size, row);
        addPaletteHitWithPort(row, .local_server, server.port);
    }

    const caption_size = theme.scaledUi(13.0);
    queuePaletteText(state, .{
        .x = rect.x + theme.scaledUi(4.0),
        .y = card.y + card.h + theme.scaledUi(12.0),
        .w = rect.w,
        .h = caption_size * 1.3,
    }, "Select a live local server to open it in this browser tab.", muted, caption_size, clip);
}

// A neutral server tile shares the browser toolbar's icon family.
fn renderLocalServerIcon(state: *app_state.AppState, rect: palette.Rect) void {
    queuePaletteRoundedRect(state, rect, paletteColor(theme.COLOR_PANEL_MUTED), theme.scaledUi(6.0));
    const glyph_size = rect.w * 0.55;
    queuePaletteIcon(state, iconRectForButton(rect, glyph_size), NF_COD_GLOBE, glyph_size, paletteColor(theme.COLOR_TEXT_MUTED));
}

fn browserPageIsEmpty(browser_state: *const browser_runtime.State) bool {
    const raw = browser_state.current_url orelse browser_state.addressInput();
    const url = std.mem.trim(u8, raw, &std.ascii.whitespace);
    return url.len == 0 or std.mem.eql(u8, url, "about:blank");
}

test "browser tab truncation preserves UTF-8 at em dash and emoji buffer cuts" {
    const title = "UI fix R3 Stream A — details 🐟";
    const dash = std.mem.indexOf(u8, title, "—").?;
    const emoji = std.mem.indexOf(u8, title, "🐟").?;
    var buffer: [128]u8 = undefined;
    // A fixed buffer can end inside a codepoint even with ample visual width.
    for ([_]usize{ dash + 1, dash + 2, emoji + 1, emoji + 2, emoji + 3 }) |cut| {
        const shown = ellipsizedTabTitle(buffer[0 .. cut + "…".len], title, 10000, 13);
        try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
        const prefix_end = if (cut < emoji) dash else emoji;
        try std.testing.expectEqualSlices(u8, title[0..prefix_end], shown[0 .. shown.len - "…".len]);
        try std.testing.expect(std.mem.endsWith(u8, shown, "…"));
    }
    // Width-based cuts must be safe too, including narrow and tiny buffers.
    for (0..100) |width| {
        const shown = ellipsizedTabTitle(&buffer, title, @floatFromInt(width), 13);
        try std.testing.expect(std.unicode.utf8ValidateSlice(shown));
    }
    try std.testing.expectEqualStrings("", ellipsizedTabTitle(buffer[0..2], title, 10000, 13));
    try std.testing.expectEqualStrings(title, ellipsizedTabTitle(&buffer, title, 10000, 13));
}

test "browser context-menu keyboard selection filters rows by level and wraps" {
    var label: [0]u8 = .{};
    const items = [_]app_state.BrowserContextMenuItem{
        .{ .index = 1, .label = &label, .enabled = true, .separator = false, .submenu = true, .parent_index = null },
        .{ .index = 2, .label = &label, .enabled = false, .separator = false, .submenu = false, .parent_index = null },
        .{ .index = 3, .label = &label, .enabled = true, .separator = true, .submenu = false, .parent_index = null },
        .{ .index = 4, .label = &label, .enabled = true, .separator = false, .submenu = false, .parent_index = 1 },
    };
    var indexes: [128]u32 = undefined;

    const root_count = selectableBrowserContextMenuIndexesFromItems(&items, null, true, &indexes);
    try std.testing.expectEqualSlices(u32, &.{ 1, CLOSE_PANE_MENU_INDEX }, indexes[0..root_count]);
    try std.testing.expectEqual(@as(u32, 1), nextBrowserContextMenuSelection(indexes[0..root_count], CLOSE_PANE_MENU_INDEX, 1));
    try std.testing.expectEqual(CLOSE_PANE_MENU_INDEX, nextBrowserContextMenuSelection(indexes[0..root_count], 1, -1));

    const option_count = selectableBrowserContextMenuIndexesFromItems(&items, null, false, &indexes);
    try std.testing.expectEqualSlices(u32, &.{1}, indexes[0..option_count]);

    const child_count = selectableBrowserContextMenuIndexesFromItems(&items, 1, false, &indexes);
    try std.testing.expectEqualSlices(u32, &.{4}, indexes[0..child_count]);
}

test "browser security presentation distinguishes remote local and internal URLs" {
    try std.testing.expectEqual(BrowserSecurityState.secure, browserSecurityState("https://verdeai.dev"));
    try std.testing.expectEqual(BrowserSecurityState.local, browserSecurityState("http://localhost:3000"));
    try std.testing.expectEqual(BrowserSecurityState.insecure, browserSecurityState("http://example.com"));
    try std.testing.expectEqual(BrowserSecurityState.internal, browserSecurityState("about:blank"));
    try std.testing.expectEqual(BrowserSecurityState.unknown, browserSecurityState(null));
}

const SuggestionTestFixture = struct {
    state: app_state.AppState,
    navigation: std.ArrayList(u8),

    /// Restores a one-browser-pane workspace, captures navigations, and opens
    /// the dropdown for typed "m" with one highlighted history row.
    fn init(self: *SuggestionTestFixture) !void {
        const allocator = std.testing.allocator;
        const browser_controller = @import("../state/browser_controller.zig");
        const state = &self.state;
        state.* = undefined;
        state.allocator = allocator;
        state.app_config = .{};
        state.project_controller.projects = .empty;
        state.project_controller.selected_index = 0;
        state.surface_controller = .{};
        state.browser_controller = try browser_controller.State.init(allocator);
        state.browser_textures_enabled = true;
        state.browser_controller.pane_focused = false;
        state.browser_controller.address_focused = false;
        state.terminal_controller.focused = false;
        state.composer_controller.focused = false;
        state.composer_controller.composer = app_state.PaletteComposerPrompt.init();
        state.composer_controller.model_picker = app_state.PaletteModelPicker.init(0);
        state.composer_controller.popover_restore_focus = false;
        state.composer_controller.run_config_open = false;
        state.palette_modal_text_focus = .none;
        state.lifecycle.dirty = false;
        state.lifecycle.last_dirty_at_ms = 0;
        state.lifecycle.last_interaction_at_ms = 0;
        @memset(&state.sidebar_notice_storage, 0);
        self.navigation = .empty;
        errdefer self.deinit();

        var project = try app_state.Project.init(allocator, "browser-enter", "Browser enter", "/tmp/browser-enter", 0);
        state.project_controller.projects.append(allocator, project) catch |err| {
            project.deinit(allocator);
            return err;
        };
        try state.project_controller.projects.items[0].workspace_layout.applyPersistedWorkspaceJson(allocator,
            \\{"v":2,"next":2,"focused":1,"maximized":null,"panes":[
            \\{"id":1,"kind":"browser","active_tab":0,"tabs":[{"url":"https://start.example/","title":"Start","history_index":0,"history":["https://start.example/"]}]}],
            \\"root":{"leaf":1}}
        );
        state.browser_controller.runtime.controller.test_navigation_capture = &self.navigation;
        try std.testing.expect(state.restoreWorkspacePaneFocus(0, 1));
        self.navigation.clearRetainingCapacity();

        // Typed "m"; history offers a row that is highlighted by default.
        state.browser_controller.address_focused = true;
        state.browserState().setAddress("m");
        state.browser_controller.address_cursor = 1;
        try state.browser_controller.suggestions.setResults("m", &.{
            .{ .url = "https://mirage.example/lme/", .title = "LME" },
        });
    }

    fn deinit(self: *SuggestionTestFixture) void {
        const allocator = std.testing.allocator;
        const state = &self.state;
        for (state.project_controller.projects.items) |*project| project.deinit(allocator);
        state.project_controller.projects.deinit(allocator);
        state.surface_controller.surfaces.deinit(allocator);
        state.composer_controller.composer.deinit(allocator);
        state.browser_controller.deinit(allocator);
        self.navigation.deinit(allocator);
    }
};

test "browser address edits preserve UTF-8 boundaries and capacity" {
    var fixture: SuggestionTestFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    const address = state.browserState();
    browser_history_controller.hideBrowserSuggestions(state);
    address.setAddress("a—🐟b");
    state.browser_controller.address_cursor = "a—".len;
    deleteAddressBackward(state);
    try std.testing.expectEqualStrings("a🐟b", address.addressInput());
    try std.testing.expectEqual(@as(usize, 1), state.browser_controller.address_cursor);
    deleteAddressForward(state);
    try std.testing.expectEqualStrings("ab", address.addressInput());
    insertAddressText(state, "—🐟");
    try std.testing.expectEqualStrings("a—🐟b", address.addressInput());
    try std.testing.expectEqual(@as(usize, "a—🐟".len), state.browser_controller.address_cursor);
    // Clicking a non-ASCII character selects its whole encoded codepoint.
    const word = wordBoundsAt(address.addressInput(), 2);
    try std.testing.expectEqualStrings("—", address.addressInput()[word.start..word.end]);
    state.browser_controller.address_selection_anchor = null;
    state.browser_controller.address_cursor = 1;
    try std.testing.expect(handlePaletteKeyDown(state, &.{ .key = .right }));
    try std.testing.expectEqual(@as(usize, "a—".len), state.browser_controller.address_cursor);
    try std.testing.expect(handlePaletteKeyDown(state, &.{ .key = .left }));
    try std.testing.expectEqual(@as(usize, 1), state.browser_controller.address_cursor);
    // A paste near the byte capacity must reject an incomplete codepoint.
    const buffer = address.addressBuffer();
    @memset(buffer[0 .. buffer.len - 2], 'a');
    buffer[buffer.len - 2] = 0;
    state.browser_controller.address_cursor = buffer.len - 2;
    insertAddressText(state, "—");
    try std.testing.expectEqual(buffer.len - 2, address.addressInput().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(address.addressInput()));
}

test "Enter in the address bar loads the highlighted suggestion, not the typed text" {
    var fixture: SuggestionTestFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    try std.testing.expectEqual(@as(?usize, 0), state.browser_controller.suggestions.selected);

    const enter: palette.event.KeyEvent = .{ .key = .@"return", .down = true };
    _ = handlePaletteKeyDown(state, &enter);

    try std.testing.expectEqualStrings("https://mirage.example/lme/", fixture.navigation.items);
    try std.testing.expect(!state.browser_controller.address_focused);
    try std.testing.expect(!browser_history_controller.browserSuggestionsVisible(state));
}

test "browser stale menus cannot capture input before paint or after hiding" {
    var fixture: SuggestionTestFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    defer resetPaletteHitCache();
    const state = &fixture.state;
    state.browser_controller.address_focused = false;
    // Restoring browser focus establishes the runtime presentation in this fixture.
    try std.testing.expect(state.isBrowserVisible());
    resetPaletteHitCache();
    state.browser_controller.toolbar_overflow_open = true;
    state.browser_controller.inspector_menu_open = true;
    state.browser_controller.context_menu_open = true; // Async backend callback.
    try std.testing.expect(!menuOpen(state));
    try std.testing.expect(!handlePaletteKeyDown(state, &.{ .key = .character, .codepoint = 'x' }));
    try std.testing.expect(!handleChromeMenuKeyDown(state, &.{ .key = .escape }));
    palette_overflow_hit_count = 1;
    try std.testing.expect(menuOpen(state));
    palette_overflow_hit_count = 0;
    palette_menu_rect = .{ .x = 1, .y = 1, .w = 100, .h = 100 };
    try std.testing.expect(menuOpen(state));
    palette_menu_rect = .{};
    palette_context_menu_panel_count = 1;
    try std.testing.expect(menuOpen(state));
    state.browser_controller.background_access = true;
    try std.testing.expect(!menuOpen(state));
    try std.testing.expect(!handlePaletteKeyDown(state, &.{ .key = .character, .codepoint = 'x' }));
    try std.testing.expect(!handleChromeMenuKeyDown(state, &.{ .key = .escape }));
    // A later hidden-frame reset also invalidates every menu's painted geometry.
    resetPaletteHitCache();
    state.browser_controller.background_access = false;
    try std.testing.expect(!menuOpen(state));
}

test {
    _ = @import("../state/cookie_import_controller.zig");
}

test "address bar click hit-testing matches rendered font size and horizontal scroll" {
    var fixture: SuggestionTestFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const state = &fixture.state;
    const long_url = "https://example.com/very/long/path/segment/one/two/three/four/five/six/seven/end";
    state.browserState().setAddress(long_url);
    state.browser_controller.address_focused = true;
    state.browser_controller.address_cursor = long_url.len;

    const rect: palette.Rect = .{ .x = 10.0, .y = 10.0, .w = 200.0, .h = 30.0 };
    const font_size = theme.scaledUi(theme.ui.FONT_BODY);
    const pad_x = theme.scaledUi(10.0);
    const security_slot = theme.scaledUi(20.0);
    const text_w = rect.w - pad_x * 2.0 - security_slot;
    const total_w = app_state.paletteUiTextPrefixWidth(long_url, font_size, long_url.len);
    try std.testing.expect(total_w > text_w);

    // Clicking near the right edge of the scrolled address bar must land near the end of the URL.
    const click_x = rect.x + pad_x + security_slot + text_w - theme.scaledUi(10.0);
    const offset = cursorForAddressPoint(state, rect, click_x);
    try std.testing.expect(offset >= long_url.len - 4);
}

const AddressBarEditFixture = struct {
    const storage_mod = @import("../state/storage.zig");

    tmp: std.testing.TmpDir = undefined,
    storage: storage_mod.Storage = undefined,
    state: app_state.AppState = undefined,
    navigation: std.ArrayList(u8) = .empty,

    fn init(self: *AddressBarEditFixture) !void {
        const allocator = std.testing.allocator;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path_len = try self.tmp.dir.realPath(std.testing.io, &path_buf);
        self.storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
        errdefer self.storage.deinit();
        self.state = try app_state.AppState.init(allocator, &self.storage, .{}, .{
            .gl_texture_uploads_enabled = false,
            .browser_textures_enabled = true,
        });
        errdefer {
            self.state.lifecycle.clearDirty();
            self.state.deinit();
        }
        self.navigation = .empty;
        errdefer self.navigation.deinit(allocator);

        for (self.state.project_controller.projects.items) |*project| project.deinit(allocator);
        self.state.project_controller.projects.clearRetainingCapacity();
        var project = try app_state.Project.init(allocator, "browser-edit", "Browser edit", "/tmp/browser-edit", 0);
        self.state.project_controller.projects.append(allocator, project) catch |err| {
            project.deinit(allocator);
            return err;
        };
        try self.state.project_controller.projects.items[0].workspace_layout.applyPersistedWorkspaceJson(allocator,
            \\{"v":2,"next":2,"focused":1,"maximized":null,"panes":[
            \\{"id":1,"kind":"browser","active_tab":0,"tabs":[{"url":"https://start.example/","title":"Start","history_index":0,"history":["https://start.example/"]}]}],
            \\"root":{"leaf":1}}
        );
        self.state.browser_controller.runtime.controller.test_navigation_capture = &self.navigation;
        try std.testing.expect(self.state.restoreWorkspacePaneFocus(0, 1));
        self.navigation.clearRetainingCapacity();
        browser_history_controller.hideBrowserSuggestions(&self.state);
    }

    fn deinit(self: *AddressBarEditFixture) void {
        self.state.lifecycle.clearDirty();
        self.state.deinit();
        self.navigation.deinit(std.testing.allocator);
        self.storage.deinit();
        self.tmp.cleanup();
    }
};

fn addressClickX(rect: palette.Rect, text: []const u8, offset: usize) f32 {
    const font_size = theme.scaledUi(theme.ui.FONT_BODY);
    const pad_x = theme.scaledUi(10.0);
    const security_slot = theme.scaledUi(20.0);
    return rect.x + pad_x + security_slot + app_state.paletteUiTextPrefixWidth(text, font_size, offset);
}

test "address bar click then typing keeps all typed characters" {
    var fixture: AddressBarEditFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    defer resetPaletteHitCache();
    const state = &fixture.state;

    const addr_rect: palette.Rect = .{ .x = 10.0, .y = 5.0, .w = 300.0, .h = 30.0 };
    resetPaletteHitCache();
    palette_toolbar_rect = .{ .x = 0.0, .y = 0.0, .w = 400.0, .h = 40.0 };
    addPaletteHit(addr_rect, .address);

    state.browserState().setAddress("");
    const x0 = addressClickX(addr_rect, "", 0);
    try std.testing.expect(handlePaletteMouseButton(state, x0, 20.0, true, 1));
    try std.testing.expect(handlePaletteMouseButton(state, x0, 20.0, false, 1));
    try std.testing.expect(handlePaletteTextInput(state, "a"));
    try std.testing.expect(handlePaletteTextInput(state, "b"));
    try std.testing.expect(handlePaletteTextInput(state, "c"));
    try std.testing.expect(handlePaletteTextInput(state, "d"));
    try std.testing.expectEqualStrings("abcd", state.browserState().addressInput());

    // Even if an edit arrives with a collapsed anchor still present (before mouse-up).
    state.browser_controller.address_selection_anchor = state.browser_controller.address_cursor;
    try std.testing.expect(handlePaletteTextInput(state, "e"));
    try std.testing.expect(handlePaletteTextInput(state, "f"));
    try std.testing.expectEqualStrings("abcdef", state.browserState().addressInput());
}

test "address bar click then paste then typing keeps pasted text" {
    var fixture: AddressBarEditFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    defer resetPaletteHitCache();
    const state = &fixture.state;

    const addr_rect: palette.Rect = .{ .x = 10.0, .y = 5.0, .w = 300.0, .h = 30.0 };
    resetPaletteHitCache();
    palette_toolbar_rect = .{ .x = 0.0, .y = 0.0, .w = 400.0, .h = 40.0 };
    addPaletteHit(addr_rect, .address);

    state.browserState().setAddress("");
    const x0 = addressClickX(addr_rect, "", 0);
    try std.testing.expect(handlePaletteMouseButton(state, x0, 20.0, true, 1));
    try std.testing.expect(handlePaletteMouseButton(state, x0, 20.0, false, 1));
    pasteTextIntoAddress(state, "foo\nbar");
    try std.testing.expect(handlePaletteTextInput(state, "z"));
    try std.testing.expectEqualStrings("foobarz", state.browserState().addressInput());

    // Collapsed anchor still set before paste must not leave pasted text selected.
    state.browser_controller.address_selection_anchor = state.browser_controller.address_cursor;
    pasteTextIntoAddress(state, "12");
    try std.testing.expect(handlePaletteTextInput(state, "3"));
    try std.testing.expectEqualStrings("foobarz123", state.browserState().addressInput());
}

test "address bar click in middle, Backspace, then typing preserves following text" {
    var fixture: AddressBarEditFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    defer resetPaletteHitCache();
    const state = &fixture.state;

    const addr_rect: palette.Rect = .{ .x = 10.0, .y = 5.0, .w = 300.0, .h = 30.0 };
    resetPaletteHitCache();
    palette_toolbar_rect = .{ .x = 0.0, .y = 0.0, .w = 400.0, .h = 40.0 };
    addPaletteHit(addr_rect, .address);

    state.browserState().setAddress("abcd");
    const x2 = addressClickX(addr_rect, "abcd", 2);
    try std.testing.expect(handlePaletteMouseButton(state, x2, 20.0, true, 1));
    try std.testing.expect(handlePaletteMouseButton(state, x2, 20.0, false, 1));
    try std.testing.expectEqual(@as(usize, 2), state.browser_controller.address_cursor);

    try std.testing.expect(handlePaletteKeyDown(state, &.{ .key = .backspace, .down = true }));
    try std.testing.expectEqualStrings("acd", state.browserState().addressInput());
    try std.testing.expect(handlePaletteTextInput(state, "X"));
    try std.testing.expectEqualStrings("aXcd", state.browserState().addressInput());

    // Delete with a collapsed anchor must not leave the next typed character selected either.
    state.browser_controller.address_selection_anchor = state.browser_controller.address_cursor;
    try std.testing.expect(handlePaletteKeyDown(state, &.{ .key = .delete, .down = true }));
    try std.testing.expectEqualStrings("aXd", state.browserState().addressInput());
    try std.testing.expect(handlePaletteTextInput(state, "Y"));
    try std.testing.expect(handlePaletteTextInput(state, "Z"));
    try std.testing.expectEqualStrings("aXYZd", state.browserState().addressInput());
}

test "address bar drag, double-click, triple-click, and Shift+arrows still select" {
    var fixture: AddressBarEditFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    defer resetPaletteHitCache();
    const state = &fixture.state;

    const addr_rect: palette.Rect = .{ .x = 10.0, .y = 5.0, .w = 300.0, .h = 30.0 };
    resetPaletteHitCache();
    palette_toolbar_rect = .{ .x = 0.0, .y = 0.0, .w = 400.0, .h = 40.0 };
    addPaletteHit(addr_rect, .address);

    // Drag selection replaces the dragged range.
    state.browserState().setAddress("abcd");
    const x0 = addressClickX(addr_rect, "abcd", 0);
    const x2 = addressClickX(addr_rect, "abcd", 2);
    try std.testing.expect(handlePaletteMouseButton(state, x0, 20.0, true, 1));
    handlePaletteMouseMotion(state, x2, 20.0);
    try std.testing.expect(handlePaletteMouseButton(state, x2, 20.0, false, 1));
    try std.testing.expect(handlePaletteTextInput(state, "Z"));
    try std.testing.expectEqualStrings("Zcd", state.browserState().addressInput());

    // Double-click selects a word.
    state.browserState().setAddress("foo/bar");
    const x_foo = addressClickX(addr_rect, "foo/bar", 1);
    try std.testing.expect(handlePaletteMouseButton(state, x_foo, 20.0, true, 2));
    try std.testing.expect(handlePaletteMouseButton(state, x_foo, 20.0, false, 2));
    try std.testing.expect(handlePaletteTextInput(state, "baz"));
    try std.testing.expectEqualStrings("baz/bar", state.browserState().addressInput());

    // Triple-click selects the entire address.
    try std.testing.expect(handlePaletteMouseButton(state, x_foo, 20.0, true, 3));
    try std.testing.expect(handlePaletteMouseButton(state, x_foo, 20.0, false, 3));
    try std.testing.expect(handlePaletteTextInput(state, "xy"));
    try std.testing.expectEqualStrings("xy", state.browserState().addressInput());

    // Shift+Left extends a selection from the caret.
    try std.testing.expect(handlePaletteKeyDown(state, &.{ .key = .left, .down = true, .mod = .{ .shift = true } }));
    try std.testing.expect(handlePaletteTextInput(state, "z"));
    try std.testing.expectEqualStrings("xz", state.browserState().addressInput());
}
