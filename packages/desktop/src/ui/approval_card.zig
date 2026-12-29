//! The approval card above the composer. It shows the request, says when lines
//! are left out ("14 more lines · Show all"), and scrolls inside itself once
//! opened, so its buttons stay in reach. Every button answers the request that
//! was drawn, never one that took its place.
//!
//! The command comes first, then what Verde notes about it, and last the
//! agent's own words, marked as such. Copy gives the real text, also when
//! hidden characters are marked here or the text is too long to show.
//!
//! Keyboard: Tab from the transcript steps through the buttons, Enter/Space
//! runs the focused one, Escape leaves. The text is selectable.

const std = @import("std");
const palette = @import("palette");

const provider_types = @import("headless").provider_types;

const chat_controller = @import("../state/chat_controller.zig");
const chat_types = @import("../state/chat_types.zig");
const LineSelection = @import("line_selection.zig");
const runtime = @import("runtime.zig");
const text_measure = @import("text_measure.zig");
const theme = @import("theme.zig");
const wrapped_lines = @import("wrapped_lines.zig");

const PAD: f32 = 16.0;
const TOP: f32 = 12.0;
const BUTTON_H: f32 = 36.0;
const SIGN_H: f32 = 26.0;
const MIN_H: f32 = 164.0;
/// Lines of a closed card.
const TITLE_LINES: usize = 2;
const BODY_LINES: usize = 6;
const NOTE_LINES: usize = 4;
const SAYS_LINES: usize = 2;

const Action = enum { expand, copy, deny, allow_rest, approve };

pub const Style = enum {
    title,
    body,
    /// Verde's own remarks: something is missing, cut or marked.
    warning,
    note,
    says,

    fn font(self: Style) f32 {
        return theme.scaledUi(switch (self) {
            .title => 14.0,
            .body => 13.0,
            .warning, .note, .says => 12.5,
        });
    }
    fn role(self: Style) palette.FontRole {
        return switch (self) {
            .body => .mono,
            .title, .warning, .note, .says => .ui,
        };
    }
    fn limit(self: Style) usize {
        return switch (self) {
            .title => TITLE_LINES,
            .body => BODY_LINES,
            .warning, .note => NOTE_LINES,
            .says => SAYS_LINES,
        };
    }
    fn lineHeight(self: Style) f32 {
        return @round(self.font() * 1.4);
    }
    fn color(self: Style) palette.Color {
        return rgba(switch (self) {
            .title, .body => theme.COLOR_WHITE,
            .warning => theme.warning(),
            .note, .says => theme.COLOR_TEXT_MUTED,
        });
    }
};

pub const Part = struct { style: Style, text: []const u8 };

/// The request in the order it is read, everything Verde knows about it.
pub fn partsAlloc(arena: std.mem.Allocator, title: []const u8, body: []const u8, request: ?*const provider_types.ApprovalView) ![]const Part {
    return partsAllocWithRest(arena, title, body, request, null);
}

pub fn partsAllocWithRest(
    arena: std.mem.Allocator,
    title: []const u8,
    body: []const u8,
    request: ?*const provider_types.ApprovalView,
    rest_offer: ?provider_types.ApprovalRestOffer,
) ![]const Part {
    var out: std.ArrayList(Part) = .empty;
    try out.append(arena, .{ .style = .title, .text = title });
    const view = request orelse {
        try out.append(arena, .{ .style = .body, .text = body });
        return out.items;
    };
    // A question has no command; all of it is the agent's.
    if (view.kind == .question) try out.append(arena, .{ .style = .says, .text = try arena.print("{s} says:", .{view.speaker}) });
    try out.append(arena, .{ .style = .body, .text = view.text });
    for (view.warnings) |warning| try out.append(arena, .{ .style = .warning, .text = warning });
    for (view.notes) |note| try out.append(arena, .{ .style = .note, .text = note });
    if (view.says) |words| try out.append(arena, .{ .style = .says, .text = try arena.print("{s} says: {s}", .{ view.speaker, words }) });
    if (rest_offer) |rest| try out.append(arena, .{ .style = .note, .text = try arena.print("{s}: {s}", .{ rest.label, rest.text }) });
    return out.items;
}

const Row = struct { text: []const u8, style: Style, y: f32 };

const Layout = struct {
    rows: []const Row = &.{},
    /// Lines a closed card leaves out.
    hidden: usize = 0,
    open: bool = false,
    sign: bool = false,
    rest_own_row: bool = false,
    rest_w: f32 = 0,
    content_h: f32 = 0,
    card_h: f32 = 0,
};

/// What the last frame drew.
const Drawn = struct {
    pane_id: ?runtime.WorkspacePaneId = null,
    /// The request the buttons belong to; null once it is answered.
    key: ?u64 = null,
    /// The card shows the real text; otherwise Copy asks the daemon for it.
    exact: bool = true,
    text_rect: palette.Rect = .{},
    rects: std.EnumArray(Action, palette.Rect) = .initFill(.{}),
    visible: bool = false,
};

var drawn: Drawn = .{};
var open_key: ?u64 = null;
var scroll_y: f32 = 0;
var max_scroll: f32 = 0;
/// Keyboard focus, for the request it was put on.
var focus: ?Action = null;
var focus_key: ?u64 = null;
var text: LineSelection = .{};

pub fn height(state: *runtime.AppState, approval: runtime.PendingApproval, key: ?u64, card_w: f32, max_h: f32) f32 {
    return layoutFor(state, approval, key, card_w, max_h).card_h;
}

fn layoutFor(state: *runtime.AppState, approval: runtime.PendingApproval, key: ?u64, card_w: f32, max_h: f32) Layout {
    const arena = state.palette_frame_text_arena.allocator();
    const inner_w = @max(card_w - theme.scaledUi(PAD) * 2.0, theme.scaledUi(120.0));
    var layout: Layout = .{ .open = key != null and open_key == key };
    var rows: std.ArrayList(Row) = .empty;
    var y: f32 = 0;
    const rest_offer = if (approval.request) |request| request.restOffer() else null;
    const parts = partsAllocWithRest(arena, approval.title, approval.body, if (approval.request) |request| request.view() else null, rest_offer) catch return layout;
    for (parts) |part| {
        const style = part.style;
        const value = part.text;
        const limit = style.limit();
        if (value.len == 0) continue;
        if (rows.items.len > 0) y += theme.scaledUi(6.0);
        const lines = wrapped_lines.wrapAlloc(arena, style.role(), style.font(), value, inner_w) catch return layout;
        // One line behind the limit costs as much room as the sign for it.
        const shown = if (layout.open or lines.len <= limit + 1) lines.len else limit;
        for (lines[0..shown]) |line| {
            rows.append(arena, .{ .text = line, .style = style, .y = y }) catch return layout;
            y += style.lineHeight();
        }
        layout.hidden += lines.len - shown;
    }
    layout.rows = rows.items;
    layout.content_h = y;
    const gap = theme.scaledUi(12.0);
    const btn_font = theme.scaledUi(13.0);
    if (rest_offer) |rest| {
        const raw_w = text_measure.textWidth(.ui, btn_font, rest.label) + theme.scaledUi(24.0);
        layout.rest_w = @min(@max(raw_w, theme.scaledUi(160.0)), inner_w);
        const base_row_w = theme.scaledUi(72.0 + 96.0 + 96.0) + gap * 3.0 + layout.rest_w;
        layout.rest_own_row = base_row_w > inner_w;
    }
    const buttons_h_extra: f32 = if (layout.rest_own_row) theme.scaledUi(BUTTON_H + 8.0) else 0.0;
    const chrome = theme.scaledUi(TOP + 10.0 + BUTTON_H + PAD) + buttons_h_extra;
    const limit_h = @max(max_h, theme.scaledUi(MIN_H) + buttons_h_extra);
    layout.sign = layout.hidden > 0 or layout.open or y > limit_h - chrome + 0.5;
    const sign_h = if (layout.sign) theme.scaledUi(SIGN_H) else 0;
    layout.card_h = std.math.clamp(chrome + sign_h + y, theme.scaledUi(MIN_H) + buttons_h_extra, limit_h);
    return layout;
}

/// The card takes input only in a frame that drew it.
pub fn beginFrame() void {
    drawn.visible = false;
}

pub fn render(state: *runtime.AppState, rect: palette.Rect, approval: runtime.PendingApproval, key: ?u64, pane_id: ?runtime.WorkspacePaneId) void {
    const layout = layoutFor(state, approval, key, rect.w, rect.h);
    if (drawn.key != key) {
        scroll_y = 0;
        text.reset();
    }
    if (focus_key != key) focus = null;

    const batch = &state.palette_overlay_batch;
    const allocator = state.allocator;
    const hairline = @max(@round(theme.scaledUi(1.0)), 1.0);
    batch.panel(allocator, snap(rect), rgba(theme.COLOR_PANEL_ALT), rgba(theme.warning()), theme.scaledUi(12.0), hairline) catch {};

    // Text, between the top edge and the sign or the buttons.
    const pad = theme.scaledUi(PAD);
    const button_h = theme.scaledUi(BUTTON_H);
    const rest_row_h: f32 = if (layout.rest_own_row) button_h + theme.scaledUi(8.0) else 0.0;
    const buttons_y = rect.y + rect.h - pad - button_h;
    const buttons_top_y = buttons_y - rest_row_h;
    const sign_h = if (layout.sign) theme.scaledUi(SIGN_H) else 0;
    const area = snap(.{ .x = rect.x + pad, .y = rect.y + theme.scaledUi(TOP), .w = rect.w - pad * 2.0, .h = @max(buttons_top_y - theme.scaledUi(10.0) - sign_h - rect.y - theme.scaledUi(TOP), 0) });
    max_scroll = layout.content_h - area.h;
    if (max_scroll < 1.0) max_scroll = 0;
    scroll_y = std.math.clamp(scroll_y, 0, max_scroll);
    text.beginFrame(rect);
    var first: usize = layout.rows.len;
    var below: usize = 0;
    for (layout.rows, 0..) |row, index| {
        const top = area.y + row.y - scroll_y;
        if (first == layout.rows.len and top + row.style.lineHeight() > area.y) first = index;
        if (top + row.style.lineHeight() > area.y + area.h + 1.0) below += 1;
    }
    // A selection can start above the visible lines, so those are recorded too.
    const from = first -| LineSelection.MAX_LINES / 4;
    for (layout.rows[from..@min(from + LineSelection.MAX_LINES, layout.rows.len)], from..) |row, index| {
        const line = snap(.{ .x = area.x, .y = area.y + row.y - scroll_y, .w = area.w, .h = row.style.lineHeight() });
        text.recordRoleLine(state, @intCast(index), line, row.text, row.style.font(), row.style.role(), area);
        if (line.y + line.h > area.y and line.y < area.y + area.h) label(state, line, row.text, row.style, area);
    }
    if (max_scroll > 0) {
        const thumb_h = @max(theme.scaledUi(16.0), area.h * area.h / layout.content_h);
        const thumb_w = theme.scaledUi(3.0);
        batch.roundedRect(allocator, .{ .x = rect.x + rect.w - thumb_w * 2.0, .y = area.y + (area.h - thumb_h) * scroll_y / max_scroll, .w = thumb_w, .h = thumb_h }, rgba(theme.COLOR_TEXT_MUTED), thumb_w / 2.0) catch {};
    }

    // Controls. Drawing one also makes it clickable.
    drawn = .{ .pane_id = pane_id, .key = key, .text_rect = area, .visible = true };
    if (layout.sign) {
        const value = signLabel(state, layout, below);
        const font = theme.scaledUi(theme.ui.FONT_META);
        const w = @min(text_measure.textWidth(.ui, font, value) + theme.scaledUi(2.0), area.w);
        const sign: palette.Rect = .{ .x = area.x, .y = area.y + area.h, .w = w, .h = theme.scaledUi(SIGN_H) };
        drawn.rects.set(.expand, sign);
        const tint = if (hovered(state, sign)) theme.COLOR_WHITE else theme.warning();
        batch.roleText(allocator, snap(.{ .x = sign.x, .y = sign.y + (sign.h - font * 1.4) * 0.5, .w = sign.w, .h = font * 1.4 }), value, rgba(tint), font, .ui, null, rect) catch {};
    }
    const rest_offer = if (approval.request) |request| request.restOffer() else null;
    const gap = theme.scaledUi(12.0);
    const drawButton = struct {
        fn paint(
            st: *runtime.AppState,
            alloc: std.mem.Allocator,
            hl: f32,
            action: Action,
            name: []const u8,
            button: palette.Rect,
        ) void {
            const b = &st.palette_overlay_batch;
            drawn.rects.set(action, button);
            const hover = hovered(st, button);
            const fill = if (action == .approve)
                (if (hover) theme.raise(theme.COLOR_GREEN, 0.08) else theme.COLOR_GREEN)
            else
                (if (hover) theme.raise(theme.COLOR_PANEL_MUTED, 0.10) else theme.COLOR_PANEL_MUTED);
            const border = if (action == .approve) fill else if (hover) theme.COLOR_TEXT_MUTED else theme.borderMuted();
            b.panel(alloc, button, rgba(fill), rgba(border), theme.scaledUi(8.0), hl) catch {};
            const ink = if (action == .approve) theme.foregroundOn(fill) else if (hover) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED;
            const font = theme.scaledUi(13.0);
            const name_w = text_measure.textWidth(.ui, font, name);
            b.roleText(alloc, snap(.{ .x = button.x + @max((button.w - name_w) * 0.5, 0), .y = button.y + (button.h - font * 1.4) * 0.5, .w = @min(name_w + 1.0, button.w), .h = font * 1.4 }), name, rgba(ink), font, .ui, null, button) catch {};
        }
    }.paint;

    if (rest_offer) |rest| if (layout.rest_own_row) {
        const rest_button = snap(.{ .x = rect.x + rect.w - pad - layout.rest_w, .y = buttons_top_y, .w = layout.rest_w, .h = button_h });
        drawButton(state, allocator, hairline, .allow_rest, rest.label, rest_button);
    };
    var x = rect.x + rect.w - pad;
    {
        const w = theme.scaledUi(96.0);
        x -= w;
        drawButton(state, allocator, hairline, .approve, "Allow", snap(.{ .x = x, .y = buttons_y, .w = w, .h = button_h }));
        x -= gap;
    }
    if (rest_offer) |rest| if (!layout.rest_own_row) {
        x -= layout.rest_w;
        drawButton(state, allocator, hairline, .allow_rest, rest.label, snap(.{ .x = x, .y = buttons_y, .w = layout.rest_w, .h = button_h }));
        x -= gap;
    };
    for ([_]struct { Action, []const u8, f32 }{ .{ .deny, "Decline", 96.0 }, .{ .copy, "Copy", 72.0 } }) |entry| {
        const action, const name, const w = entry;
        x -= theme.scaledUi(w);
        drawButton(state, allocator, hairline, action, name, snap(.{ .x = x, .y = buttons_y, .w = theme.scaledUi(w), .h = button_h }));
        x -= gap;
    }
    const real = if (approval.request) |request| request.view().text else approval.body;
    drawn.exact = if (approval.request) |request| request.view().exact else true;
    if (drawn.exact) state.recordTranscriptCopyHit(drawn.rects.get(.copy), real, std.hash.Wyhash.hash(key orelse 0, real));
    if (focus) |action| if (drawn.rects.get(action).w <= 0) {
        focus = null;
    };
    if (focus) |action| {
        const ring_gap = theme.ui.focusRingGap();
        const ring = theme.ui.focusRingRect(drawn.rects.get(action), ring_gap);
        batch.rectBorder(allocator, ring, rgba(theme.ui.focusRingColor()), theme.scaledUi(8.0) + ring_gap, theme.ui.focusRingWidth()) catch {};
    }
    text.drawMenu(state);
}

fn signLabel(state: *runtime.AppState, layout: Layout, below: usize) []const u8 {
    const left = layout.hidden + below;
    const ending = if (layout.open) "Show less" else "Show all";
    if (left == 0) return ending;
    return state.palette_frame_text_arena.allocator().print("{d} more line{s}{s} \u{00B7} {s}", .{ left, if (left == 1) "" else "s", if (layout.open) " below" else "", ending }) catch ending;
}

fn label(state: *runtime.AppState, rect: palette.Rect, value: []const u8, style: Style, clip: palette.Rect) void {
    const owned = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, rect, owned, style.color(), style.font(), style.role(), null, clip) catch {};
}

// ---- input --------------------------------------------------------------------------

fn actionAt(x: f32, y: f32) ?Action {
    if (!drawn.visible) return null;
    for (std.enums.values(Action)) |action| if (contains(drawn.rects.get(action), x, y)) return action;
    return null;
}

fn run(state: *runtime.AppState, action: Action) void {
    if (drawn.pane_id) |id| _ = state.focusCurrentProjectWorkspacePane(id);
    switch (action) {
        .expand => {
            open_key = if (open_key == drawn.key) null else drawn.key;
            scroll_y = 0;
        },
        .copy => if (drawn.exact) {
            const rect = drawn.rects.get(.copy);
            _ = state.consumeCodeCopyButtonClick(rect.x + rect.w * 0.5, rect.y + rect.h * 0.5);
        } else if (drawn.key) |key| {
            if (state.project_controller.projects.items.len > 0) chat_controller.copyApprovalText(state, state.currentThreadMutable(), key);
        },
        .approve, .deny => answer(state, action == .approve),
        .allow_rest => allowRest(state),
    }
    state.noteInteraction();
    state.markDirty();
}

fn allowRest(state: *runtime.AppState) void {
    const key = drawn.key orelse return;
    if (state.project_controller.projects.items.len == 0) return;
    const thread = state.currentThreadMutable();
    const result = chat_controller.allowRestApproval(state, thread, key);
    if (result == .gone or result == .too_early) {
        if (result.failure()) |msg| state.setSidebarNotice(msg);
    }
}

fn answer(state: *runtime.AppState, allow: bool) void {
    // Already answered: the card only waits for the daemon to clear it.
    const key = drawn.key orelse return;
    if (state.project_controller.projects.items.len == 0) return;
    const thread = state.currentThreadMutable();
    // A failure to send it is shown in the chat.
    const result = chat_controller.answerApproval(state, thread, if (allow) .approve else .deny, key);
    if (result == .gone) state.setSidebarNotice(result.failure().?);
}

pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!drawn.visible) return false;
    if (text.ownsPointer()) return text.handleMouseButton(state, x, y, button, down, clicks) or true;
    if (button == 1) if (actionAt(x, y)) |action| {
        focus = null;
        if (down) run(state, action);
        return true;
    };
    if (down) focus = null;
    if (!text.handleMouseButton(state, x, y, button, down, clicks)) return false;
    if (drawn.pane_id) |id| _ = state.focusCurrentProjectWorkspacePane(id);
    state.blurPaletteComposer();
    return true;
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32) bool {
    if (!drawn.visible or !text.dragging) return false;
    // Past an edge the text follows the pointer.
    const area = drawn.text_rect;
    const step = Style.body.lineHeight();
    if (y < area.y) scroll_y = @max(scroll_y - step, 0) else if (y > area.y + area.h) scroll_y = @min(scroll_y + step, max_scroll);
    return text.dragTo(state, x, y);
}

pub fn handleWheel(state: *runtime.AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (!drawn.visible or max_scroll <= 0 or !contains(drawn.text_rect, x, y)) return false;
    scroll_y = std.math.clamp(scroll_y - wheel_y * theme.scaledUi(48.0), 0, max_scroll);
    state.markDirty();
    return true;
}

pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    if (!drawn.visible) return null;
    if (text.ownsPointer()) return text.systemCursorAt(x, y);
    if (actionAt(x, y) != null) return .pointer;
    return text.systemCursorAt(x, y);
}

pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down or !drawn.visible) return false;
    if (state.composer_controller.focused or state.focusedWorkspacePaneKind() != .chat) {
        focus = null;
        return false;
    }
    if (text.handleKey(state, event)) return true;
    if (event.mod.ctrl or event.mod.alt or event.mod.super) return false;
    if (focus == null and !state.isTranscriptFocused()) return false;
    switch (event.hidScancode()) {
        .tab => {
            // The same rects a click uses, from left to right.
            const order = [_]Action{ .expand, .copy, .deny, .allow_rest, .approve };
            var at: ?usize = if (focus) |action| std.mem.indexOfScalar(Action, &order, action) else null;
            if (at == null and event.mod.shift) return false;
            while (true) {
                at = if (at) |index| (if (event.mod.shift) (if (index == 0) null else index - 1) else index + 1) else if (event.mod.shift) null else 0;
                const index = at orelse break;
                if (index >= order.len) break;
                if (drawn.rects.get(order[index]).w <= 0) continue;
                focus = order[index];
                focus_key = drawn.key;
                state.markDirty();
                return true;
            }
            focus = null;
            state.markDirty();
            return event.mod.shift;
        },
        .@"return", .kp_enter, .space => {
            const action = focus orelse return false;
            if (!event.repeat) run(state, action);
            if (event.hidScancode() == .space) state.prefix_swallow_text_input = true;
            return true;
        },
        .pageup, .pagedown => {
            if (focus == null or max_scroll <= 0) return false;
            const page = drawn.text_rect.h * 0.9;
            scroll_y = std.math.clamp(scroll_y + if (event.hidScancode() == .pagedown) page else -page, 0, max_scroll);
            state.markDirty();
            return true;
        },
        .escape => {
            if (focus == null) return false;
            focus = null;
            state.markDirty();
            return true;
        },
        else => return false,
    }
}

// ---- helpers ------------------------------------------------------------------------

fn hovered(state: *const runtime.AppState, rect: palette.Rect) bool {
    return contains(rect, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
}

fn rgba(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn snap(rect: palette.Rect) palette.Rect {
    return .{ .x = @round(rect.x), .y = @round(rect.y), .w = @round(rect.w), .h = @round(rect.h) };
}

fn contains(rect: palette.Rect, x: f32, y: f32) bool {
    return rect.w > 0 and x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

// ---- tests --------------------------------------------------------------------------

const testing = std.testing;

fn setTestRequest(state: *runtime.AppState, call_id: []const u8, title: []const u8, body: []const u8) !void {
    const page = std.heap.page_allocator;
    const send_state = state.currentThreadMutable().send_state;
    chat_types.freePendingApproval(page, &send_state.pending_approval);
    send_state.status = .pending;
    send_state.started_at_ms = 1;
    send_state.pending_approval = .{ .call_id = try page.dupe(u8, call_id), .title = try page.dupe(u8, title), .body = try page.dupe(u8, body) };
    send_state.ui_revision += 1;
}

fn drawTestFrame(state: *runtime.AppState) palette.Rect {
    state.palette_overlay_batch.clear();
    state.palette_frame_text.clearRetainingCapacity();
    state.code_copy_buttons.clearRetainingCapacity();
    beginFrame();
    const approval = state.pendingApprovalSnapshotCached().?.*;
    const key = state.pending_ui_snapshot_cache.approval_key;
    const rect: palette.Rect = .{ .x = 100, .y = 100, .w = 700, .h = height(state, approval, key, 700, 420) };
    render(state, rect, approval, key, null);
    return rect;
}

fn clickTest(state: *runtime.AppState, action: Action) !void {
    const rect = drawn.rects.get(action);
    try testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(rect.x + 2, rect.y + 2));
    try testing.expect(handleMouseButton(state, rect.x + 2, rect.y + 2, 1, true, 1));
    try testing.expect(handleMouseButton(state, rect.x + 2, rect.y + 2, 1, false, 1));
}

test "the command comes first, and the agent's words are marked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const view: provider_types.ApprovalView = .{
        .kind = .command,
        .text = "make all",
        .exact = true,
        .whole = true,
        .speaker = "Claude",
        .says = "Build the project",
        .notes = &.{"Runs in the background."},
        .warnings = &.{"It has Windows line ends (CR LF)."},
    };
    for (try partsAlloc(arena, "Claude wants to run a command", "unused", &view), [_]Part{
        .{ .style = .title, .text = "Claude wants to run a command" },
        .{ .style = .body, .text = "make all" },
        .{ .style = .warning, .text = "It has Windows line ends (CR LF)." },
        .{ .style = .note, .text = "Runs in the background." },
        .{ .style = .says, .text = "Claude says: Build the project" },
    }) |part, expected| {
        try testing.expectEqual(expected.style, part.style);
        try testing.expectEqualStrings(expected.text, part.text);
    }
    const asked: provider_types.ApprovalView = .{ .kind = .question, .text = "Go on?", .exact = true, .whole = true, .speaker = "Cursor" };
    const parts = try partsAlloc(arena, "Cursor asks a question", "unused", &asked);
    try testing.expectEqualStrings("Cursor says:", parts[1].text);
    try testing.expectEqualStrings("Go on?", parts[2].text);
    // An older daemon: title and body.
    try testing.expectEqualStrings("ls", (try partsAlloc(arena, "Run command", "ls", null))[1].text);
}

test "the approval card says what it leaves out, and answers only the request it drew" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, .{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    var project = try runtime.Project.init(allocator, "approvals", "Approvals", "/tmp/approvals", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    state.project_controller.selected_index = 0;
    defer {
        drawn = .{};
        open_key = null;
        focus = null;
        text.reset();
    }

    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(allocator);
    for (0..200) |index| try long.print(allocator, "{s}step {d}", .{ if (index > 0) "\n" else "", index });
    try setTestRequest(&state, "1", "Run command", long.items);

    // Closed: the first lines, and how many there are more.
    var rect = drawTestFrame(&state);
    var layout = layoutFor(&state, state.pendingApprovalSnapshotCached().?.*, drawn.key, rect.w, rect.h);
    try testing.expectEqual(@as(usize, 200 - BODY_LINES), layout.hidden);
    try testing.expectEqualStrings("194 more lines \u{00B7} Show all", signLabel(&state, layout, 0));
    // Copy gives all of it.
    const copy = state.code_copy_buttons.items[state.code_copy_buttons.items.len - 1];
    try testing.expectEqualStrings(long.items, state.palette_frame_text.items[copy.payload_offset..][0..copy.payload_len]);

    // Open: every line, inside a card that still shows its buttons.
    try clickTest(&state, .expand);
    rect = drawTestFrame(&state);
    layout = layoutFor(&state, state.pendingApprovalSnapshotCached().?.*, drawn.key, rect.w, rect.h);
    try testing.expectEqual(@as(usize, 0), layout.hidden);
    try testing.expectEqual(@as(usize, 201), layout.rows.len);
    try testing.expect(rect.h <= theme.scaledUi(420.0));
    try testing.expect(max_scroll > 0);
    const allow = drawn.rects.get(.approve);
    try testing.expect(allow.y + allow.h <= rect.y + rect.h and allow.y >= drawn.text_rect.y + drawn.text_rect.h);
    try testing.expect(handleWheel(&state, drawn.text_rect.x + 5, drawn.text_rect.y + 5, -1000));
    try testing.expectEqual(max_scroll, scroll_y);
    try testing.expectEqualStrings("Show less", signLabel(&state, layout, 0));

    // The text can be selected and copied.
    rect = drawTestFrame(&state);
    const last = text.lines[text.line_count - 1];
    try testing.expectEqualStrings("step 199", last.value());
    try testing.expectEqual(@as(?palette.platform.CursorShape, .text), systemCursorAt(last.x + 2, last.y + 4));
    try testing.expect(handleMouseButton(&state, last.x + 2, last.y + 4, 1, true, 3));
    const copied = (try text.selectedTextAlloc(allocator)).?;
    defer allocator.free(copied);
    try testing.expectEqualStrings("step 199", copied);

    // Another request takes its place before the click: nothing is answered.
    const send_state = state.currentThreadMutable().send_state;
    try setTestRequest(&state, "2", "Run command", "make all");
    try clickTest(&state, .approve);
    try testing.expect(send_state.approval_decision == null);

    // The new one is drawn closed and from its top, and can be answered.
    rect = drawTestFrame(&state);
    try testing.expectEqual(@as(f32, 0), scroll_y);
    try testing.expectEqual(@as(f32, 0), drawn.rects.get(.expand).w);
    state.composer_controller.focused = false;
    state.terminal_controller.focused = false;
    state.browser_controller.pane_focused = false;
    state.transcript_controller.focused = true;
    var tab: palette.event.KeyEvent = std.mem.zeroes(palette.event.KeyEvent);
    tab.down = true;
    tab.scancode = 15; // evdev KEY_TAB
    for ([_]Action{ .copy, .deny }) |action| {
        try testing.expect(handleKeyDown(&state, &tab));
        try testing.expectEqual(@as(?Action, action), focus);
    }
    var enter = tab;
    enter.scancode = 28; // evdev KEY_ENTER
    try testing.expect(handleKeyDown(&state, &enter));
    try testing.expect(send_state.approval_decision.? == .deny);
}

test "allow_rest desktop card shows explanation, non-green button, wraps on narrow width, and keeps Tab order" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, .{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    var project = try runtime.Project.init(allocator, "approvals", "Approvals", "/tmp/approvals", 0);
    state.project_controller.projects.append(allocator, project) catch |err| {
        project.deinit(allocator);
        return err;
    };
    state.project_controller.selected_index = 0;
    defer {
        drawn = .{};
        open_key = null;
        focus = null;
        text.reset();
    }

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"call_id":"c-rest","title":"Claude wants to run a command","body":"npm test","request":{"kind":"command","text":"npm test","exact":true,"whole":true,"speaker":"Claude","notes":[],"warnings":[],"card":{"text":"npm test","cut":false},"rest":{"label":"Allow the rest of this turn","text":"Claude may change files and run commands in this workspace without asking.","offer":"deadbeef0123456789abcdef01234567"}}}
    , .{});
    defer parsed.deinit();
    const send_state = state.currentThreadMutable().send_state;
    send_state.status = .pending;
    send_state.started_at_ms = 1;
    try testing.expect(try chat_controller.syncDaemonPendingApprovalLocked(send_state, parsed.value));
    send_state.ui_revision += 1;

    // A follow-up chat.turn.list without `rest` preserves the existing `rest` offer.
    var list_parsed = try std.json.parseFromSlice(std.json.Value, allocator,
        \\{"call_id":"c-rest","title":"Claude wants to run a command","body":"npm test","request":{"kind":"command","text":"npm test","exact":true,"whole":true,"speaker":"Claude","notes":[],"warnings":[],"card":{"text":"npm test","cut":false}}}
    , .{});
    defer list_parsed.deinit();
    try testing.expect(!(try chat_controller.syncDaemonPendingApprovalLocked(send_state, list_parsed.value)));
    try testing.expect(send_state.pending_approval.?.request.?.restOffer() != null);

    // Wide window: single row, left-to-right [Copy] [Decline] [Allow the rest of this turn] [Allow].
    _ = drawTestFrame(&state);
    try testing.expect(drawn.rects.get(.allow_rest).w > 0);
    try testing.expect(drawn.rects.get(.copy).x < drawn.rects.get(.deny).x);
    try testing.expect(drawn.rects.get(.deny).x < drawn.rects.get(.allow_rest).x);
    try testing.expect(drawn.rects.get(.allow_rest).x < drawn.rects.get(.approve).x);
    try testing.expectEqual(drawn.rects.get(.allow_rest).y, drawn.rects.get(.approve).y);

    // Narrow window: allow_rest moves onto its own row above [Copy] [Decline] [Allow].
    state.palette_overlay_batch.clear();
    beginFrame();
    const approval = state.pendingApprovalSnapshotCached().?.*;
    const key = state.pending_ui_snapshot_cache.approval_key;
    const narrow_rect: palette.Rect = .{ .x = 20, .y = 100, .w = 340, .h = height(&state, approval, key, 340, 420) };
    render(&state, narrow_rect, approval, key, null);
    try testing.expect(drawn.rects.get(.allow_rest).y < drawn.rects.get(.approve).y);

    // Keyboard Tab order: copy -> deny -> allow_rest -> approve; Escape clears focus.
    state.composer_controller.focused = false;
    state.terminal_controller.focused = false;
    state.browser_controller.pane_focused = false;
    state.transcript_controller.focused = true;
    var tab: palette.event.KeyEvent = std.mem.zeroes(palette.event.KeyEvent);
    tab.down = true;
    tab.scancode = 15; // KEY_TAB
    for ([_]Action{ .copy, .deny, .allow_rest, .approve }) |action| {
        try testing.expect(handleKeyDown(&state, &tab));
        try testing.expectEqual(@as(?Action, action), focus);
    }
    var esc = tab;
    esc.scancode = 1; // KEY_ESC
    try testing.expect(handleKeyDown(&state, &esc));
    try testing.expect(focus == null);
}
