//! Needs-you list in the main area (Companions v2 R2.2): opened by the
//! sidebar "Needs you" row, it covers the workspace panes with every
//! companion's cards (`companion.needs_you.list {}`) grouped by companion,
//! then other chats that need the user. Card buttons resolve in place:
//! approvals via `chat.turn.approve`, workspace requests via
//! `companion.access.resolve`, routine proposals via
//! `companion.routine.resolve`, budget warnings via `companion.budget.extend`.
//!
//! Keyboard: Tab/Shift+Tab and the arrows move between buttons, Enter/Space
//! run the focused one, Escape closes the list (after clearing a selection).
//!
//! Card text (titles, bodies, reasons, commands, schedules) is selectable:
//! drag, double-click word, triple-click line, primary+C, primary+A once the
//! text was clicked, right-click Copy / Select all, Escape to clear. Each drawn
//! line is recorded with its position during render, so hit-testing, the
//! highlight, and copy read one layout. Buttons stay plain controls.

const std = @import("std");
const palette = @import("palette");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const companion_ui = @import("companion.zig");
const composer_mentions = @import("../state/composer_mentions.zig");
const companion_controller = @import("../state/companion_controller.zig");
const LineSelection = @import("line_selection.zig");
const profiler = @import("../runtime/profiler.zig");

/// Between the workspace panes (and their popovers) and the Companion
/// surface (`layout.COMPANION_Z` = 1550); modals and toasts stay above.
pub const VIEW_Z: i32 = 1500;
const BASE_STOPS: usize = 128;
const PAD_CSS: f32 = 28.0;
const CARD_W_MAX_CSS: f32 = 760.0;

pub const StopAction = union(enum) {
    close,
    question: Control,
    history,
    card: struct { index: usize, action: composer_mentions.CardAction },
    /// Local in-place dismiss for `.blocked` cards that have no daemon dismiss RPC.
    dismiss_blocked: usize,
    /// Open an inbox chat (`companion_controller.inbox` index).
    inbox: usize,
};

const Stop = struct { rect: palette.Rect, action: StopAction };

const MAX_DISMISSED_BLOCKED: usize = 32;
var dismissed_blocked_ids: [MAX_DISMISSED_BLOCKED][96]u8 = undefined;
var dismissed_blocked_lens: [MAX_DISMISSED_BLOCKED]usize = @as([MAX_DISMISSED_BLOCKED]usize, @splat(0));
var dismissed_blocked_count: usize = 0;

fn isBlockedDismissed(id: []const u8) bool {
    if (id.len == 0) return false;
    for (0..dismissed_blocked_count) |i| {
        if (std.mem.eql(u8, dismissed_blocked_ids[i][0..dismissed_blocked_lens[i]], id)) return true;
    }
    return false;
}

fn dismissBlockedId(id: []const u8) void {
    if (id.len == 0 or isBlockedDismissed(id)) return;
    const slot = if (dismissed_blocked_count < MAX_DISMISSED_BLOCKED) blk: {
        const idx = dismissed_blocked_count;
        dismissed_blocked_count += 1;
        break :blk idx;
    } else 0;
    const n = @min(id.len, dismissed_blocked_ids[slot].len);
    @memcpy(dismissed_blocked_ids[slot][0..n], id[0..n]);
    dismissed_blocked_lens[slot] = n;
}

const View = struct {
    inline_key: ?u64 = null,
    expanded: bool = false,
    rect: palette.Rect = .{},
    body_rect: palette.Rect = .{},
    scroll_y: f32 = 0.0,
    max_scroll: f32 = 0.0,
    stops: []Stop = &.{},
    stop_count: usize = 0,
    /// Keyboard focus by identity, so a re-render keeps it on the same button.
    focus: ?StopAction = null,
    focus_visible: bool = false,
    scroll_to_focus: bool = false,
    /// Selection when opened; navigating elsewhere closes the list.
    project_index: usize = 0,
    thread_index: ?usize = null,
};

var view: View = .{};

pub fn isOpen() bool {
    return composer_mentions.needsListOpen();
}

/// Sidebar "Needs you" row: the full-width list in the main area.
pub fn openNeedsYouList(state: *runtime.AppState) void {
    if (!state.isCompanionEnabled() and state.questions.open().len == 0) return;
    inline_visible = false;
    composer_mentions.setNeedsListOpen(true);
    const companion = &state.companion_controller;
    if (companion.visibility == .sidecar_open and companion.expanded) {
        companion.collapse();
        state.blurCompanionComposer();
    }
    state.blurPaletteComposer();
    setFocus(state, null, false);
    view = .{};
    text.reset();
    view.project_index = state.project_controller.selected_index;
    view.thread_index = currentThreadIndex(state);
    if (state.isCompanionEnabled()) composer_mentions.refreshCards(state, nowMs());
    state.markDirty();
}

pub fn close(state: *runtime.AppState) void {
    if (!isOpen()) return;
    text.reset();
    composer_mentions.setNeedsListOpen(false);
    setFocus(state, null, false);
}

fn currentThreadIndex(state: *runtime.AppState) ?usize {
    const projects = state.project_controller.projects.items;
    if (projects.len == 0 or state.project_controller.selected_index >= projects.len) return null;
    return projects[state.project_controller.selected_index].selected_thread_index;
}

/// Monotonic milliseconds; only intervals matter (refresh cadence).
fn nowMs() i64 {
    return @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms));
}

// ---- render -------------------------------------------------------------------------

/// Called every frame from `layout.renderRoot` with the workspace content
/// rect: collects finished companion requests, then draws the list if open.
pub fn render(state: *runtime.AppState, rect: palette.Rect) void {
    composer_mentions.poll(state);
    if (!isOpen()) {
        if (!inline_visible and view.inline_key != null) {
            view = .{};
            text.reset();
            field_drag = false;
        }
        return;
    }
    prepareStops(state);
    const companion = &state.companion_controller;
    if ((companion.visibility == .sidecar_open and companion.expanded) or
        state.project_controller.selected_index != view.project_index or !std.meta.eql(currentThreadIndex(state), view.thread_index))
    {
        composer_mentions.setNeedsListOpen(false);
        return;
    }
    if (state.isCompanionEnabled()) composer_mentions.refreshCards(state, nowMs());
    view.rect = rect;
    text.beginFrame(rect);
    const previous_z = state.palette_overlay_batch.setZIndex(VIEW_Z);
    defer state.palette_overlay_batch.restoreZIndex(previous_z);
    queueRect(state, rect, color(theme.background()));

    const pad = theme.scaledUi(PAD_CSS);
    const column_w = @min(rect.w - pad * 2.0, theme.scaledUi(CARD_W_MAX_CSS));
    const column_x = rect.x + pad;
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;

    // Header: title, count, close — shares the desktop panel header baseline.
    const header_h = @round(theme.scaledUi(theme.ui.HEADER_H));
    const title_font = theme.scaledUi(theme.ui.FONT_TITLE);
    const cards = composer_mentions.cards();
    const other = otherChatCount(companion);
    var visible_cards: usize = 0;
    for (cards) |*card| {
        if (card.kind == .blocked and isBlockedDismissed(card.id.slice())) continue;
        visible_cards += 1;
    }
    const total = visible_cards + other + state.questions.open().len;
    const sub_font = theme.scaledUi(theme.ui.FONT_META);
    const title_h = title_font * 1.3;
    const sub_h = sub_font * 1.3;
    const title_y = rect.y + @max((header_h - title_h - sub_h) * 0.5, theme.scaledUi(4.0));
    queueLabel(state, .{ .x = column_x, .y = title_y, .w = column_w, .h = title_h }, "Needs you", color(theme.COLOR_WHITE), title_font, rect);
    var sub_buf: [96]u8 = undefined;
    const subtitle = if (state.isCompanionEnabled() and !composer_mentions.cardsLoaded() and total == 0)
        "Loading…"
    else if (total == 0)
        "Nothing needs you right now."
    else
        std.fmt.bufPrint(&sub_buf, "{d} item{s} across your companions and chats", .{ total, if (total == 1) "" else "s" }) catch "";
    queueLabel(state, .{ .x = column_x, .y = title_y + title_h, .w = column_w, .h = sub_h }, subtitle, color(theme.COLOR_TEXT_MUTED), sub_font, rect);
    const close_size = theme.scaledUi(theme.ui.CONTROL_MD);
    const close_rect = snap(.{ .x = rect.x + rect.w - pad - close_size, .y = rect.y + (header_h - close_size) * 0.5, .w = close_size, .h = close_size });
    button(state, close_rect, "×", .close, false, mx, my, rect);
    const header_stroke = theme.ui.hairlineWidth();
    queueRect(state, .{ .x = rect.x, .y = rect.y + header_h - header_stroke, .w = rect.w, .h = header_stroke }, color(theme.ui.dividerColor()));

    // Body: groups by companion, then other chats; scrolls under the header.
    const body: palette.Rect = .{ .x = rect.x, .y = rect.y + header_h, .w = rect.w, .h = @max(rect.h - header_h, 0.0) };
    view.body_rect = body;
    var y = body.y + theme.scaledUi(16.0) - view.scroll_y;
    if (state.questions.open().len > 0) {
        y = groupHeader(state, column_x, y, column_w, "Questions", state.questions.open().len, null, body);
        var block: u32 = 10000;
        for (state.questions.open()) |c| y = questionCard(state, c, column_x, y, column_w, body, &block);
    }
    const roster = &state.companion_roster;
    var grouped: [composer_mentions.MAX_CARDS]bool = @as([composer_mentions.MAX_CARDS]bool, @splat(false));
    for (roster.items(), 0..) |*entry, roster_index| {
        var count: usize = 0;
        for (cards) |*card| {
            if (card.kind == .blocked and isBlockedDismissed(card.id.slice())) continue;
            if (card.companion_id.eql(entry.id.slice())) count += 1;
        }
        if (count == 0) continue;
        y = groupHeader(state, column_x, y, column_w, entry.name.slice(), count, roster_index, body);
        for (cards, 0..) |*card, index| {
            if (card.kind == .blocked and isBlockedDismissed(card.id.slice())) {
                grouped[index] = true;
                continue;
            }
            if (!card.companion_id.eql(entry.id.slice())) continue;
            grouped[index] = true;
            y = renderCard(state, column_x, y, column_w, index, card, entry.name.slice(), mx, my, body);
        }
        y += theme.scaledUi(10.0);
    }
    var ungrouped: usize = 0;
    for (cards, 0..) |*card, index| {
        if (card.kind == .blocked and isBlockedDismissed(card.id.slice())) {
            grouped[index] = true;
            continue;
        }
        if (!grouped[index]) ungrouped += 1;
    }
    if (ungrouped > 0) {
        y = groupHeader(state, column_x, y, column_w, "Other companions", ungrouped, null, body);
        for (cards, 0..) |*card, index| if (!grouped[index]) {
            y = renderCard(state, column_x, y, column_w, index, card, "Companion", mx, my, body);
        };
        y += theme.scaledUi(10.0);
    }
    if (other > 0) {
        y = groupHeader(state, column_x, y, column_w, "Other chats", other, null, body);
        for (companion.inbox[0..companion.inbox_count], 0..) |*row, index| {
            if (!needsUser(row.attention)) continue;
            y = renderInboxRow(state, column_x, y, column_w, index, row, mx, my, body);
        }
    }
    finishBody(state, body, y);
}

fn finishBody(state: *runtime.AppState, body: palette.Rect, y: f32) void {
    if (view.focus != null and focusedStop() == null) setFocus(state, null, false);
    const content_h = y + view.scroll_y - body.y + theme.scaledUi(16.0);
    view.max_scroll = @max(content_h - body.h, 0.0);
    if (view.max_scroll > 0 and view.inline_key != null) {
        const thumb = @min(body.h, @max(theme.scaledUi(16), body.h * body.h / content_h));
        const width = theme.scaledUi(3);
        roundedClipped(state, .{ .x = body.x + body.w - 2 * width, .y = body.y + (body.h - thumb) * view.scroll_y / view.max_scroll, .w = width, .h = thumb }, color(theme.COLOR_TEXT_MUTED), width / 2, body);
    }
    view.scroll_y = std.math.clamp(view.scroll_y, 0.0, view.max_scroll);
    if (view.scroll_to_focus) {
        view.scroll_to_focus = false;
        if (focusedStop()) |stop| {
            const margin = theme.scaledUi(12.0);
            if (stop.rect.y < body.y) view.scroll_y = @max(view.scroll_y - (body.y - stop.rect.y) - margin, 0.0);
            if (stop.rect.y + stop.rect.h > body.y + body.h) view.scroll_y = @min(view.scroll_y + (stop.rect.y + stop.rect.h - body.y - body.h) + margin, view.max_scroll);
            state.markDirty();
        }
    }
    drawFocusRing(state);
    text.drawMenu(state);
}

fn needsUser(attention: companion_controller.Attention) bool {
    return attention == .approval or attention == .blocked;
}

fn otherChatCount(companion: *const companion_controller) usize {
    var count: usize = 0;
    for (companion.inbox[0..companion.inbox_count]) |row| {
        if (needsUser(row.attention)) count += 1;
    }
    return count;
}

fn groupHeader(state: *runtime.AppState, x: f32, y: f32, w: f32, name: []const u8, count: usize, roster_index: ?usize, clip: palette.Rect) f32 {
    const h = theme.scaledUi(30.0);
    const font = theme.scaledUi(12.0);
    var text_x = x;
    if (roster_index) |index| {
        const avatar = theme.scaledUi(20.0);
        if (y + h > clip.y and y < clip.y + clip.h) companion_ui.drawChipAvatar(state, state.companion_roster.entries[index].appearance(), .{ .x = x, .y = y + (h - avatar) * 0.5, .w = avatar, .h = avatar }, clip);
        text_x += avatar + theme.scaledUi(8.0);
    }
    const label = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s} · {d}", .{ name, count }) catch name;
    queueLabel(state, .{ .x = text_x, .y = y + (h - font * 1.4) * 0.5, .w = x + w - text_x, .h = font * 1.4 }, label, color(theme.COLOR_TEXT_MUTED), font, clip);
    return y + h + theme.scaledUi(4.0);
}

fn kindLabel(kind: composer_mentions.CardKind) []const u8 {
    return switch (kind) {
        .approval => "Approval",
        .routine_proposal => "Routine proposal",
        .workspace_request => "Workspace request",
        .budget => "Budget",
        .blocked => "Blocked",
        .self_change => "Wants to change",
        .decision => "Decision",
        .other => "Needs you",
    };
}

/// One card: kind · title, a body line, an optional detail line, then its
/// buttons. Returns the y below it.
fn renderCard(state: *runtime.AppState, x: f32, y: f32, w: f32, index: usize, card: *const composer_mentions.Card, name: []const u8, mx: f32, my: f32, clip: palette.Rect) f32 {
    const arena = state.palette_frame_text_arena.allocator();
    const pad = theme.scaledUi(14.0);
    const title_font = theme.scaledUi(12.5);
    const body_font = theme.scaledUi(14.0);
    const meta_font = theme.scaledUi(12.0);
    const button_h = theme.scaledUi(28.0);
    const title = switch (card.kind) {
        .workspace_request => std.fmt.allocPrint(arena, "{s} wants a new workspace", .{name}) catch "",
        else => std.fmt.allocPrint(arena, "{s}{s}{s}", .{ kindLabel(card.kind), if (card.title.len > 0) " · " else "", card.title.slice() }) catch "",
    };
    const body_text = switch (card.kind) {
        .workspace_request => std.fmt.allocPrint(arena, "Access {s}?", .{if (card.workspace_label.len > 0) card.workspace_label.slice() else card.workspace_id.slice()}) catch "",
        .budget => std.fmt.allocPrint(arena, "{d}/{d} background turns used today{s}", .{ card.used, card.limit, if (card.paused) " · routines paused" else "" }) catch "",
        .routine_proposal => if (card.prompt.len > 0) card.prompt.slice() else card.summary.slice(),
        else => card.summary.slice(),
    };
    const meta = switch (card.kind) {
        .workspace_request, .self_change, .decision => card.reason.slice(),
        .routine_proposal => card.schedule.slice(),
        else => "",
    };
    const body_w = @max(w - pad * 2.0, theme.scaledUi(80.0));
    var body_lines: [4][]const u8 = undefined;
    const body_line_count = wrapLines(body_text, body_w, body_font, &body_lines);
    var meta_lines: [3][]const u8 = undefined;
    const meta_line_count = if (meta.len > 0) wrapLines(meta, body_w, meta_font, &meta_lines) else 0;
    const body_h = @as(f32, @floatFromInt(@max(body_line_count, 1))) * body_font * 1.4;
    const meta_h = if (meta_line_count > 0) @as(f32, @floatFromInt(meta_line_count)) * meta_font * 1.4 + theme.scaledUi(2.0) else 0.0;
    const h = pad * 2.0 + title_font * 1.4 + theme.scaledUi(4.0) + body_h + meta_h + theme.scaledUi(10.0) + button_h;
    const rect = snap(.{ .x = x, .y = y, .w = w, .h = h });
    const tone = switch (card.kind) {
        .approval, .workspace_request, .budget, .routine_proposal, .self_change, .decision => theme.warning(),
        .blocked => theme.danger(),
        .other => theme.accent(),
    };
    if (rect.y + rect.h > clip.y and rect.y < clip.y + clip.h) {
        state.palette_overlay_batch.panel(state.allocator, rect, color(theme.mix(theme.background(), theme.COLOR_WHITE, 0.04)), color(theme.mix(theme.background(), tone, 0.45)), theme.scaledUi(10.0), @max(@round(theme.scaledUi(1.0)), 1.0)) catch {};
        const dot = theme.scaledUi(7.0);
        var line_y = rect.y + pad;
        roundedClipped(state, .{ .x = rect.x + pad, .y = line_y + (title_font * 1.4 - dot) * 0.5, .w = dot, .h = dot }, color(tone), dot * 0.5, clip);
        const inner_x = rect.x + pad + dot + theme.scaledUi(8.0);
        const inner_w = rect.x + rect.w - pad - inner_x;
        const block = cardBlock(index);
        selectableLabel(state, block, .{ .x = inner_x, .y = line_y, .w = inner_w, .h = title_font * 1.4 }, title, color(theme.COLOR_TEXT_MUTED), title_font, intersect(rect, clip));
        line_y += title_font * 1.4 + theme.scaledUi(4.0);
        if (body_line_count == 0) {
            line_y += body_font * 1.4;
        } else {
            for (body_lines[0..body_line_count], 0..) |line, li| {
                selectableLabel(state, block + 1 + @as(u32, @intCast(li)), .{ .x = rect.x + pad, .y = line_y, .w = body_w, .h = body_font * 1.4 }, line, color(theme.COLOR_WHITE), body_font, intersect(rect, clip));
                line_y += body_font * 1.4;
            }
        }
        if (meta_line_count > 0) {
            line_y += theme.scaledUi(2.0);
            for (meta_lines[0..meta_line_count], 0..) |line, mi| {
                selectableLabel(state, block + 5 + @as(u32, @intCast(mi)), .{ .x = rect.x + pad, .y = line_y, .w = body_w, .h = meta_font * 1.4 }, line, color(theme.COLOR_TEXT_SUBTLE), meta_font, intersect(rect, clip));
                line_y += meta_font * 1.4;
            }
        }
    }
    // Buttons register even off screen so Tab can reach (and scroll to) them.
    var bx = rect.x + pad;
    const by = rect.y + rect.h - pad - button_h;
    for (composer_mentions.cardActions(card.kind), 0..) |action, position| {
        const label = if (action == .add) std.fmt.allocPrint(arena, "Add to {s}'s workspaces", .{name}) catch action.label() else action.label();
        const bw = textWidth(theme.scaledUi(13.0), label) + theme.scaledUi(24.0);
        button(state, snap(.{ .x = bx, .y = by, .w = bw, .h = button_h }), label, .{ .card = .{ .index = index, .action = action } }, position == 0 and action != .open, mx, my, clip);
        bx += bw + theme.scaledUi(8.0);
    }
    if (card.kind == .blocked) {
        const dismiss_w = textWidth(theme.scaledUi(13.0), "Dismiss") + theme.scaledUi(24.0);
        button(state, snap(.{ .x = bx, .y = by, .w = dismiss_w, .h = button_h }), "Dismiss", .{ .dismiss_blocked = index }, false, mx, my, clip);
    }
    return y + h + theme.scaledUi(8.0);
}

fn renderInboxRow(state: *runtime.AppState, x: f32, y: f32, w: f32, index: usize, row: *const companion_controller.ChatRow, mx: f32, my: f32, clip: palette.Rect) f32 {
    const h = theme.scaledUi(52.0);
    const rect = snap(.{ .x = x, .y = y, .w = w, .h = h });
    const font = theme.scaledUi(14.0);
    const meta_font = theme.scaledUi(12.0);
    const button_h = theme.scaledUi(28.0);
    const button_w = textWidth(theme.scaledUi(13.0), "Open") + theme.scaledUi(24.0);
    if (rect.y + rect.h > clip.y and rect.y < clip.y + clip.h) {
        state.palette_overlay_batch.panel(state.allocator, rect, color(theme.mix(theme.background(), theme.COLOR_WHITE, 0.04)), color(theme.borderMuted()), theme.scaledUi(10.0), @max(@round(theme.scaledUi(1.0)), 1.0)) catch {};
        const text_w = rect.w - theme.scaledUi(28.0) - button_w - theme.scaledUi(12.0);
        selectableLabel(state, inboxBlock(index), .{ .x = rect.x + theme.scaledUi(14.0), .y = rect.y + theme.scaledUi(7.0), .w = text_w, .h = font * 1.4 }, row.title.slice(), color(theme.COLOR_WHITE), font, intersect(rect, clip));
        const meta = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "{s}{s}{s}", .{ row.attention.label(), if (row.detail.slice().len > 0) " · " else "", row.detail.slice() }) catch row.attention.label();
        selectableLabel(state, inboxBlock(index) + 1, .{ .x = rect.x + theme.scaledUi(14.0), .y = rect.y + theme.scaledUi(7.0) + font * 1.4, .w = text_w, .h = meta_font * 1.4 }, meta, color(theme.COLOR_TEXT_MUTED), meta_font, intersect(rect, clip));
    }
    button(state, snap(.{ .x = rect.x + rect.w - theme.scaledUi(14.0) - button_w, .y = rect.y + (h - button_h) * 0.5, .w = button_w, .h = button_h }), "Open", .{ .inbox = index }, false, mx, my, clip);
    return y + h + theme.scaledUi(8.0);
}

/// A button: drawn when visible, always a stop (click target and Tab stop
/// come from the same registration).
// Keep unclipped keyboard stops alive until the next frame, including
// controls in long global lists and newly expanded Other fields.
fn prepareStops(state: *runtime.AppState) void {
    var capacity: usize = BASE_STOPS;
    for (state.questions.open()) |c| {
        capacity += 1;
        for (c.questions) |q| capacity += q.options.len + 2;
    }
    view.stops = state.palette_frame_text_arena.allocator().alloc(Stop, capacity) catch &.{};
    view.stop_count = 0;
}

fn button(state: *runtime.AppState, rect: palette.Rect, label: []const u8, action: StopAction, primary: bool, mx: f32, my: f32, clip: palette.Rect) void {
    if (view.stop_count < view.stops.len) {
        view.stops[view.stop_count] = .{ .rect = rect, .action = action };
        view.stop_count += 1;
    }
    if (rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    const hovered = contains(intersect(rect, clip), mx, my);
    const danger = switch (action) {
        .card => |card| card.action == .deny,
        else => false,
    };
    const base = theme.mix(theme.background(), theme.COLOR_WHITE, 0.08);
    const fill = if (primary) theme.mix(base, theme.accent(), if (hovered) 0.75 else 0.6) else theme.mix(base, theme.COLOR_WHITE, if (hovered) 0.08 else 0.0);
    const border = if (danger) theme.mix(theme.background(), theme.danger(), 0.6) else theme.mix(theme.background(), theme.COLOR_WHITE, 0.18);
    const clipped = intersect(rect, clip);
    if (clipped.h < rect.h) {
        roundedClipped(state, rect, color(fill), theme.scaledUi(7.0), clip);
    } else {
        state.palette_overlay_batch.panel(state.allocator, rect, color(fill), color(border), theme.scaledUi(theme.ui.RADIUS_SM), theme.ui.hairlineWidth()) catch {};
    }
    const font = theme.scaledUi(theme.ui.FONT_BODY);
    const w = textWidth(font, label);
    const text_color = if (danger) theme.danger() else theme.COLOR_WHITE;
    queueLabel(state, .{ .x = rect.x + @max((rect.w - w) * 0.5, 0.0), .y = rect.y + (rect.h - font * 1.4) * 0.5, .w = @min(w + 1.0, rect.w), .h = font * 1.4 }, label, color(text_color), font, clip);
}

fn drawFocusRing(state: *runtime.AppState) void {
    if (!view.focus_visible) return;
    const stop = focusedStop() orelse return;
    if (stop.action != .close and intersect(stop.rect, view.body_rect).h + 0.1 < stop.rect.h) return;
    const ring_w = theme.ui.focusRingWidth();
    const gap = theme.ui.focusRingGap();
    const ring = theme.ui.focusRingRect(stop.rect, gap);
    state.palette_overlay_batch.rectBorder(state.allocator, ring, color(theme.ui.focusRingColor()), theme.scaledUi(theme.ui.RADIUS_SM) + gap, ring_w) catch {};
}

fn focusedStop() ?Stop {
    const focus = view.focus orelse return null;
    for (view.stops[0..view.stop_count]) |stop| {
        if (std.meta.eql(stop.action, focus)) return stop;
    }
    return null;
}

fn focusedIndex() ?usize {
    const focus = view.focus orelse return null;
    for (view.stops[0..view.stop_count], 0..) |stop, index| {
        if (std.meta.eql(stop.action, focus)) return index;
    }
    return null;
}

// ---- input --------------------------------------------------------------------------

fn stopHitClip(action: StopAction) palette.Rect {
    return switch (action) {
        .close => view.rect,
        else => view.body_rect,
    };
}

fn run(state: *runtime.AppState, action: StopAction) void {
    switch (action) {
        .close => close(state),
        .question => |control| activate(state, control),
        .history => {
            view.expanded = !view.expanded;
            view.scroll_y = 0;
        },
        .card => |card| composer_mentions.runCardAction(state, card.index, card.action),
        .dismiss_blocked => |index| {
            const cards = composer_mentions.cards();
            if (index < cards.len) dismissBlockedId(cards[index].id.slice());
        },
        .inbox => |index| {
            composer_mentions.setNeedsListOpen(false);
            state.openCompanionChatRow(true, index);
        },
    }
    state.markDirty();
}

/// Clicks inside the open list never reach the panes beneath it.
pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button_index: u8, down: bool, clicks: u8) bool {
    if (!active()) return false;
    // The text menu and a running drag own the pointer wherever it is.
    if (text.ownsPointer()) return text.handleMouseButton(state, x, y, button_index, down, clicks) or true;
    if (!down) field_drag = false;
    if (!contains(view.rect, x, y)) {
        if (down and inline_visible and (view.focus != null or text.surface_clicked)) {
            setFocus(state, null, false);
            text.reset();
        }
        return false;
    }
    if (down and button_index == 1) for (view.stops[0..view.stop_count]) |stop| {
        if (!contains(intersect(stop.rect, stopHitClip(stop.action)), x, y)) continue;
        setFocus(state, stop.action, false);
        if (wantsTextInput()) fieldMouse(state, stop.rect, x, clicks, false);
        run(state, stop.action);
        return true;
    };
    if (down) setFocus(state, null, false);
    _ = text.handleMouseButton(state, x, y, button_index, down, clicks);
    return true;
}

/// Extends a text drag (auto-scrolling past the body edge).
pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32, left_down: bool) bool {
    if (!active()) return false;
    // A release another surface consumed still ends the drag.
    if (!left_down) field_drag = false;
    if (field_drag) if (focusedStop()) |stop| {
        fieldMouse(state, stop.rect, x, 1, true);
        return true;
    };
    if (!left_down) text.dragging = false;
    if (!text.dragging) return false;
    // Dragging past the body edge scrolls the list.
    const body_top = view.body_rect.y;
    const body_bottom = view.rect.y + view.rect.h;
    if (y < body_top) {
        view.scroll_y = @max(view.scroll_y - (body_top - y) * 0.5, 0.0);
    } else if (y > body_bottom) {
        view.scroll_y = @min(view.scroll_y + (y - body_bottom) * 0.5, view.max_scroll);
    }
    return text.dragTo(state, x, y);
}

pub fn handleWheel(state: *runtime.AppState, x: f32, y: f32, wheel_y: f32) bool {
    if (!active() or !contains(view.rect, x, y)) return false;
    view.scroll_y = std.math.clamp(view.scroll_y - wheel_y * theme.scaledUi(48.0), 0.0, view.max_scroll);
    state.markDirty();
    return true;
}

pub fn systemCursorAt(x: f32, y: f32) ?palette.platform.CursorShape {
    if (!active()) return null;
    if (text.menu != null or text.dragging) if (text.systemCursorAt(x, y)) |cursor| return cursor;
    if (!contains(view.rect, x, y)) return null;
    for (view.stops[0..view.stop_count]) |stop| {
        if (contains(intersect(stop.rect, stopHitClip(stop.action)), x, y)) return if (stop.action == .question and stop.action.question.kind == .field) .text else .pointer;
    }
    if (text.systemCursorAt(x, y)) |cursor| return cursor;
    return .default;
}

/// Tab/Shift+Tab and arrows move between buttons, Enter/Space run the
/// focused one, Escape closes. Other keys (shortcuts) pass through.
pub fn handleKeyDown(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!active() or !event.down) return false;
    if (inline_visible and view.focus == null and text.menu == null) {
        if (text.handleKey(state, event)) return true;
        if (event.key != .tab or state.prefix_armed or state.companion_composer.focused or state.terminal_controller.focused or
            @import("sidebar.zig").hasKeyboardFocus() or @import("workspace_strip.zig").hasKeyboardFocus() or
            state.composer_controller.model_picker.isOpen() or state.composer_controller.directory_picker.isOpen() or
            state.composer_controller.runtime_picker.isOpen()) return false;
    }
    if (currentField(state)) |f| {
        const result = f.handleKeyWithClipboard(state, event.key, event.mod) catch return true;
        switch (result) {
            .changed, .moved => {
                state.markDirty();
                return true;
            },
            else => {},
        }
        if (event.key == .space) return true;
    }
    if (text.handleKey(state, event)) return true;
    if (event.mod.primary() or event.mod.alt) return false;
    if (questionShortcut(state, event)) return true;
    switch (event.key) {
        .escape => {
            if (inline_visible) {
                setFocus(state, null, false);
                text.reset();
                state.requestComposerFocus();
            } else close(state);
            return true;
        },
        .tab, .up, .down, .left, .right => {
            if (view.stop_count == 0) return true;
            const backwards = event.key == .up or event.key == .left or (event.key == .tab and event.mod.shift);
            const count = view.stop_count;
            const next = if (focusedIndex()) |index| (if (backwards) (index + count - 1) % count else (index + 1) % count) else if (backwards) count - 1 else 0;
            setFocus(state, view.stops[next].action, true);
            return true;
        },
        .@"return", .kp_enter, .space => {
            if (event.repeat) return true;
            const stop = focusedStop() orelse return true;
            run(state, stop.action);
            if (event.key == .space) state.prefix_swallow_text_input = true;
            return true;
        },
        else => return isOpen() or view.focus != null,
    }
}

const questions = @import("../state/questions.zig");
const edit = @import("text_edit.zig");

const Control = struct {
    card: u64,
    question: usize = 0,
    kind: enum { choice, field, send },
    option: usize = 0,
};

var inline_visible = false;
var field_drag = false;

pub fn beginFrame() void {
    inline_visible = false;
}

fn active() bool {
    return isOpen() or inline_visible;
}

/// The same controls and selection layer serve the focused chat and the
/// full list. Only one of those surfaces is interactive in a frame.
pub fn renderInline(state: *runtime.AppState, bounds: palette.Rect) f32 {
    if (isOpen() or bounds.w < theme.scaledUi(120)) return 0;
    const thread = state.currentThread().local_thread_id;
    const history = state.questions.history(thread);
    var first: ?u64 = null;
    for (state.questions.open()) |card| {
        if (std.mem.eql(u8, card.thread_id, thread)) {
            first = card.key();
            break;
        }
    }
    var count: usize = 0;
    var latest: ?questions.Card = null;
    for (history) |c| if (c.status == .resolved) {
        latest = c;
        count += 1;
    };
    if (first == null and count == 0) return 0;
    const identity = first orelse std.hash.Wyhash.hash(1, thread);
    if (view.inline_key != identity) {
        if (view.inline_key != null and view.focus != null and first == null) state.requestComposerFocus();
        view = .{ .inline_key = identity };
        text.reset();
        field_drag = false;
    }
    inline_visible = true;
    prepareStops(state);
    const compact = first == null and !view.expanded;
    const h = @min(bounds.h * 0.58, theme.scaledUi(if (compact) 46 else 320));
    const rect = palette.Rect{ .x = bounds.x, .y = bounds.y + bounds.h - h, .w = bounds.w, .h = h };
    view.rect = rect;
    view.body_rect = rect;
    text.beginFrame(rect);
    const pad = theme.scaledUi(10);
    roundedClipped(state, rect, color(theme.mix(theme.background(), theme.COLOR_WHITE, 0.055)), pad, rect);
    const x = rect.x + pad;
    const w = rect.w - 2 * pad;
    var y = rect.y + pad - view.scroll_y;
    var block: u32 = 10000;
    for (state.questions.open()) |c| {
        if (std.mem.eql(u8, c.thread_id, thread)) y = questionCard(state, c, x, y, w, rect, &block);
    }
    if (count > 0) {
        const label = if (view.expanded) "Hide answers" else print(state, "Answered · {d}  ›", .{count});
        const r = palette.Rect{ .x = x, .y = y, .w = @min(w, theme.scaledUi(132)), .h = theme.scaledUi(26) };
        controlButton(state, r, label, .history, false, rect);
        if (compact) {
            if (latest) |c| {
                const sx = x + r.w + pad;
                selectableLabel(state, block, .{ .x = sx, .y = y + theme.scaledUi(4), .w = @max(x + w - sx, 0), .h = r.h }, summary(state, c), color(theme.COLOR_WHITE), theme.scaledUi(13), rect);
            }
        }
        y += r.h + pad;
        if (view.expanded) for (history) |c| {
            if (c.status == .resolved) y = questionCard(state, c, x, y, w, rect, &block);
        };
    }
    finishBody(state, rect, y - theme.scaledUi(16));
    return h;
}

fn print(state: *runtime.AppState, comptime fmt: []const u8, args: anytype) []const u8 {
    return state.palette_frame_text_arena.allocator().print(fmt, args) catch "";
}

fn summary(state: *runtime.AppState, c: questions.Card) []const u8 {
    const a = state.palette_frame_text_arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (c.answers orelse &.{}) |ans| {
        for (c.questions) |q| {
            if (!std.mem.eql(u8, q.id, ans.id)) continue;
            if (out.items.len > 0) out.appendSlice(a, "  ·  ") catch return c.title;
            out.appendSlice(a, q.question) catch return c.title;
            for (q.options) |opt| if (questions.includes(ans.selected, opt.id)) {
                out.appendSlice(a, "  ") catch return c.title;
                out.appendSlice(a, opt.label) catch return c.title;
            };
            if (ans.other orelse ans.text) |value| {
                out.appendSlice(a, "  ") catch return c.title;
                out.appendSlice(a, value) catch return c.title;
            }
        }
    }
    return if (out.items.len > 0) out.items else c.title;
}

fn lines(state: *runtime.AppState, x: f32, y: f32, w: f32, value: []const u8, muted: bool, clip: palette.Rect, block: *u32) f32 {
    const font = theme.scaledUi(if (muted) 12 else 14);
    const h = font * 1.45;
    var wrapped: [128][]const u8 = undefined;
    const n = wrapLines(value, w, font, &wrapped);
    var top = y;
    for (wrapped[0..n]) |line| {
        selectableLabel(state, block.*, .{ .x = x, .y = top, .w = w, .h = h }, line, color(if (muted) theme.COLOR_TEXT_MUTED else theme.COLOR_WHITE), font, clip);
        block.* += 1;
        top += h;
    }
    return top;
}

fn controlButton(state: *runtime.AppState, r: palette.Rect, label: []const u8, action: StopAction, primary: bool, clip: palette.Rect) void {
    button(state, r, label, action, primary, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, clip);
}

fn chatTitle(state: *runtime.AppState, c: questions.Card) []const u8 {
    for (state.project_controller.projects.items) |*project| {
        if (!std.mem.eql(u8, project.id, c.workspace_id)) continue;
        for (project.threads.items) |*thread| if (std.mem.eql(u8, thread.local_thread_id, c.thread_id)) return thread.title;
    }
    return c.thread_id;
}

fn questionCard(state: *runtime.AppState, c: questions.Card, x: f32, top: f32, w: f32, clip: palette.Rect, block: *u32) f32 {
    // Question text stays selectable alongside numbered toggle buttons.
    const gap = theme.scaledUi(6);
    const height = theme.scaledUi(30);
    const key = c.key();
    const title = if (isOpen()) print(state, "{s}  ·  {s}", .{ c.title, chatTitle(state, c) }) else c.title;
    var y = lines(state, x, top, w, title, true, clip, block) + gap;
    if (c.status == .resolved) return lines(state, x, y, w, summary(state, c), false, clip, block) + 2 * gap;
    const ds = state.questions.draftsFor(state.allocator, c) catch return y;
    for (c.questions, ds, 0..) |q, *d, i| {
        y = lines(state, x, y, w, q.question, false, clip, block) + gap;
        const multi = q.kind == .multi;
        if (multi) y = lines(state, x, y, w, "Select all that apply", true, clip, block) + gap;
        const other = q.allow_other and q.kind != .text;
        for (0..q.options.len + @as(usize, @intFromBool(other))) |n| {
            const opt = if (n < q.options.len) q.options[n] else questions.Option{ .id = "", .label = "Other" };
            const chosen = if (n < q.options.len) d.selected[n] else d.other;
            const btn = palette.Rect{ .x = x, .y = y, .w = theme.scaledUi(50), .h = height };
            const action = Control{ .card = key, .question = i, .kind = .choice, .option = n };
            const marker = if (multi) (if (chosen) "☑" else "☐") else (if (chosen) "●" else "○");
            const shortcut = if (n == q.options.len) "O" else print(state, "{d}", .{(n + 1) % 10});
            controlButton(state, btn, print(state, "{s} {s}", .{ shortcut, marker }), .{ .question = action }, chosen, clip);
            const left = x + btn.w + gap * 2;
            const width = @max(x + w - left, 1);
            const label = if (opt.recommended) print(state, "{s}  ·  Recommended", .{opt.label}) else opt.label;
            y = lines(state, left, y + gap * 0.5, width, label, false, clip, block);
            if (opt.description) |desc| y = lines(state, left, y, width, desc, true, clip, block);
            y = @max(y, btn.y + height) + gap;
        }
        if (q.kind == .text or d.other) {
            const action = Control{ .card = key, .question = i, .kind = .field };
            const r = palette.Rect{ .x = x, .y = y, .w = w, .h = height };
            controlButton(state, r, "", .{ .question = action }, false, clip);
            renderField(state, r, &d.field, action, clip);
            y += height + gap;
        }
        y += gap;
    }
    if (state.questions.incomplete == key) y = lines(state, x, y, w, "Please answer each question before sending.", false, clip, block) + gap;
    if (state.questions.failed == key) y = lines(state, x, y, w, "Could not send. Your answers are saved here. Try again.", false, clip, block) + gap;
    const send = palette.Rect{ .x = x, .y = y, .w = @min(w, theme.scaledUi(116)), .h = height };
    controlButton(state, send, if (state.questions.busy(key)) "Sending…" else if (state.questions.sending != null) "Please wait" else "Send answer", .{ .question = .{ .card = key, .kind = .send } }, true, clip);
    if (w > theme.scaledUi(320)) {
        const hint = if (isOpen()) "1–9 to choose · Enter to send" else "Tab to focus · 1–9 to choose · Enter to send";
        queueLabel(state, .{ .x = x + send.w + gap * 2, .y = y + gap, .w = w - send.w - gap * 2, .h = height }, hint, color(theme.COLOR_TEXT_MUTED), theme.scaledUi(12), clip);
    }
    return y + height + gap * 3;
}

fn measurePrefix(font: f32, value: []const u8, end: usize) f32 {
    return textWidth(font, value[0..end]);
}

fn fieldOrigin(r: palette.Rect, f: *edit.Field, font: f32) f32 {
    const pad = theme.scaledUi(8);
    return r.x + pad - @max(measurePrefix(font, f.value(), f.cursor) - r.w + 2 * pad, 0);
}

fn renderField(state: *runtime.AppState, r: palette.Rect, f: *edit.Field, action: Control, clip: palette.Rect) void {
    // Use the same measured, horizontally scrolled origin for clicks and paint.
    if (r.y + r.h <= clip.y or r.y >= clip.y + clip.h) return;
    const font = theme.scaledUi(14);
    const box = intersect(r, clip);
    const x = fieldOrigin(r, f, font);
    const y = r.y + (r.h - font * 1.4) * 0.5;
    const bytes = f.value();
    const focused = view.focus != null and view.focus.? == .question and std.meta.eql(view.focus.?.question, action);
    if (focused) {
        if (f.selection()) |sel| {
            const start = measurePrefix(font, bytes, sel.start);
            roundedClipped(state, .{ .x = x + start, .y = y, .w = measurePrefix(font, bytes, sel.end) - start, .h = font * 1.4 }, color(theme.mix(theme.background(), theme.accent(), 0.55)), 0, box);
        }
        roundedClipped(state, .{ .x = x + measurePrefix(font, bytes, f.cursor), .y = y, .w = theme.ui.hairlineWidth(), .h = font * 1.4 }, color(theme.COLOR_WHITE), 0, box);
    }
    queueLabel(state, .{ .x = x, .y = y, .w = r.x + r.w - x, .h = font * 1.4 }, if (bytes.len == 0) "Type your answer" else bytes, color(if (bytes.len == 0) theme.COLOR_TEXT_MUTED else theme.COLOR_WHITE), font, box);
}

fn setFocus(state: *runtime.AppState, action: ?StopAction, keyboard: bool) void {
    if (currentField(state)) |f| f.anchor = null;
    field_drag = false;
    view.focus = action;
    view.focus_visible = keyboard;
    view.scroll_to_focus = keyboard;
    if (action != null) {
        text.surface_clicked = false;
        text.anchor = null;
        text.focus = null;
        if (inline_visible) state.blurPaletteComposer();
    }
    state.markDirty();
}

fn currentField(state: *runtime.AppState) ?*edit.Field {
    const a = view.focus orelse return null;
    if (a != .question or a.question.kind != .field) return null;
    const ds = state.questions.drafts.get(a.question.card) orelse return null;
    if (a.question.question >= ds.len) return null;
    return &ds[a.question.question].field;
}

fn fieldMouse(state: *runtime.AppState, r: palette.Rect, x: f32, clicks: u8, drag: bool) void {
    const f = currentField(state) orelse return;
    const font = theme.scaledUi(14);
    const offset = edit.offsetAtX(f.value(), x - fieldOrigin(r, f, font), font, measurePrefix);
    if (clicks >= 3) f.selectAll() else if (clicks == 2) f.selectWordAt(offset) else f.moveTo(offset, drag);
    field_drag = clicks < 2;
    state.markDirty();
}

pub fn wantsTextInput() bool {
    if (!active()) return false;
    const a = view.focus orelse return false;
    return a == .question and a.question.kind == .field;
}

pub fn handleTextInput(state: *runtime.AppState, bytes: []const u8) bool {
    if (!active()) return false;
    if (currentField(state)) |f| {
        _ = f.insert(state.allocator, bytes) catch return true;
        state.markDirty();
        return true;
    }
    return isOpen() or view.focus != null;
}

fn activate(state: *runtime.AppState, control: Control) void {
    const c = state.questions.find(control.card) orelse return;
    if (state.questions.busy(control.card)) return;
    const ds = state.questions.drafts.get(control.card) orelse return;
    switch (control.kind) {
        .choice => {
            const d = &ds[control.question];
            const q = c.questions[control.question];
            d.choose(q, control.option);
            if (control.option == q.options.len and d.other) {
                setFocus(state, .{ .question = .{ .card = c.key(), .question = control.question, .kind = .field } }, view.focus_visible);
                view.scroll_to_focus = true;
            }
        },
        .send => state.questions.submit(state.storage.pref_path, c),
        .field => {},
    }
}

fn questionShortcut(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    const focus_action = view.focus orelse if (isOpen() and view.stop_count > 1) view.stops[1].action else return false;
    if (focus_action != .question) return false;
    const control = focus_action.question;
    const card = state.questions.find(control.card) orelse return false;
    const q = card.questions[control.question];
    if (event.key == .@"return" or event.key == .kp_enter) {
        if (event.repeat or view.focus == null) return true;
        // Enter activates an unselected focused choice. Once selected,
        // Enter advances or submits, while Space can still toggle it.
        if (control.kind == .choice) {
            const ds = state.questions.drafts.get(control.card) orelse return true;
            const d = ds[control.question];
            const selected = if (control.option < d.selected.len) d.selected[control.option] else d.other;
            if (!selected) {
                run(state, focus_action);
                return true;
            }
        }
        if (control.kind != .send and control.question + 1 < card.questions.len) {
            for (view.stops[0..view.stop_count]) |s| {
                if (s.action == .question and s.action.question.card == control.card and s.action.question.question == control.question + 1) {
                    setFocus(state, s.action, true);
                    return true;
                }
            }
        }
        const send = StopAction{ .question = .{ .card = control.card, .kind = .send } };
        run(state, send);
        if (state.questions.incomplete == null) setFocus(state, send, true) else view.scroll_to_focus = true;
        return true;
    }
    if (control.kind == .field and view.focus != null) return false;
    const key = @backingInt(event.key);
    const number: usize = switch (event.key) {
        .@"1", .@"2", .@"3", .@"4", .@"5", .@"6", .@"7", .@"8", .@"9" => key - @backingInt(palette.event.Keycode.@"1"),
        .@"0" => 9,
        .o => if (q.allow_other) q.options.len else return false,
        else => return false,
    };
    if (event.repeat or number >= q.options.len + @as(usize, @intFromBool(q.allow_other))) return true;
    const action = StopAction{ .question = .{ .card = control.card, .question = control.question, .kind = .choice, .option = number } };
    setFocus(state, action, true);
    run(state, action);
    state.prefix_swallow_text_input = true;
    return true;
}

// ---- drawing helpers ---------------------------------------------------------------

fn textWidth(font: f32, value: []const u8) f32 {
    return text_measure.textWidth(.ui, font, value);
}

fn queueLabel(state: *runtime.AppState, rect: palette.Rect, value: []const u8, value_color: palette.Color, font: f32, clip: palette.Rect) void {
    if (rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    const owned = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, snap(rect), owned, value_color, font, .ui, null, intersect(rect, clip)) catch {};
}

fn queueRect(state: *runtime.AppState, rect: palette.Rect, value: palette.Color) void {
    state.palette_overlay_batch.rect(state.allocator, snap(rect), value) catch {};
}

fn roundedClipped(state: *runtime.AppState, rect: palette.Rect, value: palette.Color, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, value, radius, clip) catch {};
}

fn color(value: [4]f32) palette.Color {
    return .{ .r = value[0], .g = value[1], .b = value[2], .a = value[3] };
}

fn snap(rect: palette.Rect) palette.Rect {
    return .{ .x = @round(rect.x), .y = @round(rect.y), .w = @round(rect.w), .h = @round(rect.h) };
}

fn contains(rect: palette.Rect, x: f32, y: f32) bool {
    return x >= rect.x and y >= rect.y and x <= rect.x + rect.w and y <= rect.y + rect.h;
}

fn intersect(a: palette.Rect, b: palette.Rect) palette.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{ .x = x, .y = y, .w = @max(@min(a.x + a.w, b.x + b.w) - x, 0.0), .h = @max(@min(a.y + a.h, b.y + b.h) - y, 0.0) };
}

// ---- selectable text -------------------------------------------------------------

/// Stable selection blocks: four per card (title, body, detail) and per
/// inbox row (title, detail), keyed by list position.
fn cardBlock(index: usize) u32 {
    return @as(u32, @intCast(index)) * 8 + 1;
}

fn inboxBlock(index: usize) u32 {
    return 1024 + @as(u32, @intCast(index)) * 4;
}

fn wrapLines(value: []const u8, max_w: f32, font: f32, out: [][]const u8) usize {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0 or out.len == 0) return 0;
    var count: usize = 0;
    var start: usize = 0;
    while (start < trimmed.len and count < out.len) {
        while (start < trimmed.len and (trimmed[start] == ' ' or trimmed[start] == '\t' or trimmed[start] == '\r')) start += 1;
        if (start >= trimmed.len) break;
        if (count + 1 == out.len) {
            out[count] = std.mem.trimEnd(u8, trimmed[start..], " \t\r\n");
            count += 1;
            break;
        }
        var end = start;
        var last_break: ?usize = null;
        while (end < trimmed.len) {
            if (trimmed[end] == '\n') {
                last_break = end;
                break;
            }
            const step = std.unicode.utf8ByteSequenceLength(trimmed[end]) catch 1;
            const next = @min(end + step, trimmed.len);
            if (textWidth(font, trimmed[start..next]) > max_w and end > start) break;
            if (trimmed[end] == ' ' or trimmed[end] == '\t') last_break = end;
            end = next;
        }
        const cut = if (end < trimmed.len) (last_break orelse end) else end;
        const line_end = if (cut > start) cut else end;
        out[count] = std.mem.trimEnd(u8, trimmed[start..line_end], " \t\r\n");
        count += 1;
        start = line_end;
        if (start < trimmed.len and (trimmed[start] == '\n' or trimmed[start] == ' ' or trimmed[start] == '\t')) start += 1;
    }
    return count;
}

/// A content line: recorded for selection (highlight first), then drawn.
fn selectableLabel(state: *runtime.AppState, block: u32, rect: palette.Rect, value: []const u8, value_color: palette.Color, font: f32, clip: palette.Rect) void {
    if (rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    text.recordLine(state, block, snap(rect), value, font, intersect(rect, clip));
    queueLabel(state, rect, value, value_color, font, clip);
}

/// Selection over the card lines drawn this frame.
var text: LineSelection = .{};

// ---- tests ------------------------------------------------------------------------

const testing = std.testing;

test "Needs-you list groups cards by companion and its buttons dispatch the card RPCs" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    composer_mentions.captureRequests(true);

    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 2;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    roster.entries[1].id.set("cmp_o");
    roster.entries[1].name.set("Otto");
    composer_mentions.applyCardsJson(allocator,
        \\{"cards":[
        \\ {"kind":"budget","id":"c4","companion_id":"cmp_o","used":17,"limit":20},
        \\ {"kind":"approval","id":"c1","companion_id":"cmp_j","title":"Fix CI flake","workspace_id":"ws","thread_id":"t1","turn_id":"turn_9","call_id":"call_3"},
        \\ {"kind":"workspace_request","id":"c3","companion_id":"cmp_j","request_id":"req_1","workspace_label":"verde-mobile","reason":"bump"},
        \\ {"kind":"routine_proposal","id":"c2","companion_id":"cmp_o","schedule_id":"sch_1","schedule":"0 9 * * 1-5","prompt":"check CI"}
        \\]}
    );

    openNeedsYouList(&state);
    try testing.expect(isOpen());
    // The open list asked for fresh cards (captured, not sent).
    try testing.expectEqualStrings(composer_mentions.METHOD_NEEDS_YOU_LIST, composer_mentions.capturedRequests()[0].method);

    const rect: palette.Rect = .{ .x = 260, .y = 0, .w = 1000, .h = 2400 };
    render(&state, rect);
    try testing.expect(isOpen());
    // Close, then Juniper's cards (approval: 3 buttons, request: 3), then
    // Otto's routine (2), in roster order. Budget cards never show (R4).
    try testing.expectEqual(@as(usize, 1 + 3 + 3 + 2), view.stop_count);
    try testing.expect(view.stops[0].action == .close);
    const first = view.stops[1].action.card;
    try testing.expectEqual(@as(usize, 0), first.index);
    try testing.expectEqual(composer_mentions.CardAction.approve, first.action);
    try testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(view.stops[1].rect.x + 2.0, view.stops[1].rect.y + 2.0));

    // Click Approve.
    try testing.expect(handleMouseButton(&state, view.stops[1].rect.x + 2.0, view.stops[1].rect.y + 2.0, 1, true, 1));
    var captured = composer_mentions.capturedRequests();
    try testing.expectEqualStrings(composer_mentions.METHOD_APPROVE, captured[captured.len - 1].method);
    try testing.expectEqualStrings("{\"turn_id\":\"turn_9\",\"call_id\":\"call_3\",\"decision\":\"approve\"}", captured[captured.len - 1].paramsJson());
    // The resolved card hides at once.
    try testing.expectEqual(@as(usize, 2), composer_mentions.cards().len);

    // Keyboard: Tab to the workspace request's "Add to …" and press Enter.
    render(&state, rect);
    view.focus = null;
    var add_stop: ?usize = null;
    for (view.stops[0..view.stop_count], 0..) |stop, index| switch (stop.action) {
        .card => |card| if (card.action == .add) {
            add_stop = index;
        },
        else => {},
    };
    const target = add_stop orelse return error.TestExpectedEqual;
    var tab: palette.event.KeyEvent = .{ .key = .tab, .down = true };
    for (0..target + 1) |_| try testing.expect(handleKeyDown(&state, &tab));
    var enter: palette.event.KeyEvent = .{ .key = .@"return", .down = true };
    try testing.expect(handleKeyDown(&state, &enter));
    captured = composer_mentions.capturedRequests();
    try testing.expectEqualStrings(composer_mentions.METHOD_ACCESS_RESOLVE, captured[captured.len - 1].method);
    try testing.expectEqualStrings("{\"id\":\"cmp_j\",\"request_id\":\"req_1\",\"action\":\"add\"}", captured[captured.len - 1].paramsJson());

    // Routine deny.
    render(&state, rect);
    for (view.stops[0..view.stop_count]) |stop| switch (stop.action) {
        .card => |card| if (card.action == .deny) {
            run(&state, stop.action);
            break;
        },
        else => {},
    };
    captured = composer_mentions.capturedRequests();
    try testing.expectEqualStrings(composer_mentions.METHOD_ROUTINE_RESOLVE, captured[captured.len - 1].method);
    try testing.expectEqualStrings("{\"id\":\"cmp_o\",\"schedule_id\":\"sch_1\",\"approve\":false}", captured[captured.len - 1].paramsJson());

    // Escape closes.
    var escape: palette.event.KeyEvent = .{ .key = .escape, .down = true };
    try testing.expect(handleKeyDown(&state, &escape));
    try testing.expect(!isOpen());
    try testing.expect(!handleMouseButton(&state, 300, 300, 1, true, 1));
}

test "Needs-you card text is selectable and copies through one line layout" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    composer_mentions.captureRequests(true);
    defer text.reset();
    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    composer_mentions.applyCardsJson(allocator,
        \\{"cards":[{"kind":"approval","id":"c1","companion_id":"cmp_j","title":"Fix CI flake","summary":"Run mise run headless-test","turn_id":"t","call_id":"c"}]}
    );
    openNeedsYouList(&state);
    const rect: palette.Rect = .{ .x = 260, .y = 0, .w = 1000, .h = 900 };
    render(&state, rect);
    // Title and body lines are recorded where they are drawn.
    try testing.expectEqual(@as(usize, 2), text.line_count);
    const body = text.lines[1];
    try testing.expectEqualStrings("Run mise run headless-test", body.value());
    const box = body.box();
    try testing.expectEqual(@as(?palette.platform.CursorShape, .text), systemCursorAt(box.x + 2.0, box.y + 2.0));

    // Triple-click selects the line; primary+C copies it (a button click does not select).
    try testing.expect(handleMouseButton(&state, box.x + 2.0, box.y + 2.0, 1, true, 3));
    const copied = (try text.selectedTextAlloc(allocator)) orelse return error.TestExpectedEqual;
    defer allocator.free(copied);
    try testing.expectEqualStrings("Run mise run headless-test", copied);
    try testing.expect(composer_mentions.capturedRequests().len == 1); // only the list read

    // Double-click a word.
    try testing.expect(handleMouseButton(&state, box.x + 2.0, box.y + 2.0, 1, true, 2));
    const word = (try text.selectedTextAlloc(allocator)) orelse return error.TestExpectedEqual;
    defer allocator.free(word);
    try testing.expectEqualStrings("Run", word);

    // Primary+A selects every recorded line once the text was clicked.
    var select_all: palette.event.KeyEvent = .{ .key = .a, .mod = .{ .ctrl = true } };
    if (!select_all.mod.primary()) select_all.mod = .{ .super = true };
    try testing.expect(handleKeyDown(&state, &select_all));
    const all = (try text.selectedTextAlloc(allocator)) orelse return error.TestExpectedEqual;
    defer allocator.free(all);
    try testing.expectEqualStrings("Approval · Fix CI flake\nRun mise run headless-test", all);

    // Right-click opens Copy / Select all; Escape closes the menu, then clears, then closes the list.
    try testing.expect(handleMouseButton(&state, box.x + 2.0, box.y + 2.0, 3, true, 1));
    try testing.expect(text.menu != null);
    var escape: palette.event.KeyEvent = .{ .key = .escape };
    try testing.expect(handleKeyDown(&state, &escape));
    try testing.expect(text.menu == null);
    try testing.expect(handleKeyDown(&state, &escape));
    try testing.expect(!text.hasSelection());
    try testing.expect(isOpen());
    try testing.expect(handleKeyDown(&state, &escape));
    try testing.expect(!isOpen());
}

test "Needs-you clips scrolled card hits below the fixed header and dismisses blocked cards" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    dismissed_blocked_count = 0;
    defer dismissed_blocked_count = 0;
    composer_mentions.captureRequests(true);

    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    composer_mentions.applyCardsJson(allocator,
        \\{"cards":[{"kind":"blocked","id":"blk_1","companion_id":"cmp_j","title":"Routine paused","summary":"Command failed after 3 attempts with a very long error message that should wrap onto multiple lines cleanly without clipping silently."}]}
    );
    openNeedsYouList(&state);
    const rect: palette.Rect = .{ .x = 260, .y = 0, .w = 500, .h = 260 };
    render(&state, rect);
    // Close + Open + Dismiss for the blocked card.
    try testing.expectEqual(@as(usize, 3), view.stop_count);
    try testing.expect(view.stops[2].action == .dismiss_blocked);
    // Scroll the card's buttons up behind the fixed 64px header: pointer & click
    // on the header region must NOT hit the scrolled-under card button.
    view.scroll_y = view.stops[1].rect.y - rect.y - 20.0;
    render(&state, rect);
    const hidden_btn = view.stops[1].rect;
    try testing.expect(hidden_btn.y < view.body_rect.y);
    try testing.expectEqual(@as(?palette.platform.CursorShape, .default), systemCursorAt(hidden_btn.x + 2.0, rect.y + 20.0));
    // Scroll back and click Dismiss: blocked card hides immediately.
    view.scroll_y = 0.0;
    render(&state, rect);
    const dismiss_btn = view.stops[2].rect;
    try testing.expect(handleMouseButton(&state, dismiss_btn.x + 2.0, dismiss_btn.y + 2.0, 1, true, 1));
    render(&state, rect);
    try testing.expectEqual(@as(usize, 1), view.stop_count);
}

test "desktop questions share drafts, keyboard selection and Other with Needs you when companions are off" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{ .companion_enabled = false }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    defer {
        view = .{};
        inline_visible = false;
        text.reset();
    }
    if (state.project_controller.projects.items.len == 0) try state.project_controller.projects.append(allocator, try @import("../state.zig").Project.init(allocator, "ws", "Fixture", "/tmp/fixture", 0));
    const thread = state.currentThread().local_thread_id;
    const card = questions.Card{
        .id = "ask",
        .thread_id = thread,
        .workspace_id = "ws",
        .turn_id = "turn",
        .title = "Pick a color",
        .status = .open,
        .questions = &.{.{ .id = "color", .question = "Which color?", .kind = .single, .allow_other = true, .options = &.{ .{ .id = "b", .label = "Blue", .recommended = true }, .{ .id = "g", .label = "Green" } } }},
    };
    try state.questions.installTestCards(thread, &.{card});
    try testing.expectEqual(@as(usize, 1), companion_ui.sidebarNeedsYouTotal(&state));
    const bounds = palette.Rect{ .x = 0, .y = 0, .w = 700, .h = 600 };
    try testing.expect(renderInline(&state, bounds) > 0);
    try testing.expect(handleKeyDown(&state, &.{ .key = .tab, .down = true }));
    try testing.expect(handleKeyDown(&state, &.{ .key = .@"2", .down = true }));
    const ds = state.questions.drafts.get(card.key()).?;
    try testing.expect(ds[0].selected[1]);
    openNeedsYouList(&state);
    defer close(&state);
    render(&state, bounds);
    try testing.expect(isOpen());
    try testing.expect(handleKeyDown(&state, &.{ .key = .o, .down = true }));
    try testing.expect(ds[0].other and !ds[0].selected[1]);
    render(&state, bounds);
    try testing.expect(wantsTextInput());
    try testing.expect(handleKeyDown(&state, &.{ .key = .@"return", .down = true }));
    try testing.expectEqual(card.key(), state.questions.incomplete.?);
    try testing.expect(handleTextInput(&state, "Orange"));
    try testing.expectEqualStrings("Orange", ds[0].field.value());
    close(&state);
    try testing.expect(renderInline(&state, bounds) > 0);
    try testing.expectEqualStrings("Orange", state.questions.drafts.get(card.key()).?[0].field.value());
    var resolved = card;
    resolved.answers = &.{.{ .id = "color", .other = "Orange" }};
    try testing.expectEqualStrings("Which color?  Orange", summary(&state, resolved));
}
