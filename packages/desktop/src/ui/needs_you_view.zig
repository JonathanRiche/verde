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
const wrapped_lines = @import("wrapped_lines.zig");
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
    details: u64,
    disposition: struct { card: u64, action: questions.Action },
    card: struct { index: usize, key: u64, action: composer_mentions.CardAction },
    approval: struct { index: usize, key: u64, allow: bool },
    /// Show all of a request, or only its first lines.
    fold: u64,
    /// Open an inbox chat (`companion_controller.inbox` index).
    inbox: struct { index: usize, key: u64 },
};

const Stop = struct { rect: palette.Rect, action: StopAction };

const approval_card = @import("approval_card.zig");
const features = @import("../daemon/features.zig");
const chat_controller = @import("../state/chat_controller.zig");
var tab_visible = false;

fn visibleCard(card: *const composer_mentions.Card) bool {
    return switch (card.kind) {
        .blocked, .budget, .other => false,
        .decision => !features.current().questions,
        else => true,
    };
}

fn showInbox(row: *const companion_controller.ChatRow) bool {
    if (row.attention != .approval) return false;
    for (composer_mentions.cards()) |*card| {
        if (card.kind == .approval and card.workspace_id.eql(row.workspace_id.slice()) and card.thread_id.eql(row.thread_id.slice())) return false;
    }
    return true;
}

/// Count exactly the local items offered by the shared lists. The roster
/// count can include legacy decisions and remains authoritative only remotely.
pub fn humanCount(state: *runtime.AppState, owner: ?[]const u8) usize {
    var count: usize = 0;
    for (state.questions.open()) |c| {
        if (owner) |id| if (!c.belongsTo(id)) continue;
        count += 1;
    }
    if (!state.isCompanionEnabled()) return count;
    for (composer_mentions.cards()) |*card| {
        if (!visibleCard(card)) continue;
        if (owner) |id| if (!card.companion_id.eql(id)) continue;
        count += 1;
    }
    if (owner == null) count += otherChatCount(&state.companion_controller);
    return count;
}

/// The owner-specific inspector uses the same cards, drafts, and action
/// dispatch as Needs you. The focused transcript yields its form to this tab.
pub fn renderCompanionTab(state: *runtime.AppState, body: palette.Rect, owner: []const u8) void {
    if (isOpen() or body.w <= 0 or body.h <= 0) return;
    const key = std.hash.Wyhash.hash(2, owner);
    if (view.tab_key != key) {
        view = .{ .tab_key = key };
        text.reset();
        field_drag = false;
    }
    tab_visible = true;
    view.rect = body;
    view.body_rect = body;
    text.beginFrame(body);
    prepareStops(state);
    const pad = theme.scaledUi(6);
    const x = body.x + pad;
    const w = @max(body.w - pad * 2, 1);
    var y = body.y + pad - view.scroll_y;
    var block: u32 = 10000;
    for (state.questions.open()) |c| if (c.belongsTo(owner)) {
        y = questionCard(state, c, x, y, w, body, &block);
    };
    const name = state.companion_controller.identity.name.slice();
    for (composer_mentions.cards(), 0..) |*card, index| {
        if (!visibleCard(card) or !card.companion_id.eql(owner)) continue;
        y = renderCard(state, x, y, w, index, card, name, body);
    }
    // Answered questions leave the pinned strip; this chat's stay here.
    const history: []const questions.Card = if (state.project_controller.projects.items.len == 0 or state.currentProject().threads.items.len == 0)
        &.{}
    else
        state.questions.history(state.currentThread().local_thread_id);
    var answered: usize = 0;
    for (history) |c| {
        if (c.status == .resolved) answered += 1;
    }
    if (answered > 0) {
        const label = if (view.expanded) "Hide answers" else print(state, "Answered · {d}  ›", .{answered});
        const r = palette.Rect{ .x = x, .y = y, .w = @min(w, theme.scaledUi(132)), .h = theme.scaledUi(26) };
        controlButton(state, r, label, .history, false, body);
        y += r.h + pad;
        if (view.expanded) for (history) |c| {
            if (c.status == .resolved) y = questionCard(state, c, x, y, w, body, &block);
        };
    }
    if (view.stop_count == 0 and answered == 0) y = lines(state, x, y, w, if (composer_mentions.cardsLoaded()) "Nothing needs you right now." else "Loading…", true, body, &block);
    finishBody(state, body, y);
}

pub fn tabActive() bool {
    return tab_visible and !isOpen();
}
pub fn tabFocused() bool {
    return tabActive() and (view.focus != null or text.surface_clicked or text.menu != null);
}
pub fn focusTab(state: *runtime.AppState, backwards: bool) bool {
    if (!tabActive() or view.stop_count == 0) return false;
    setFocus(state, view.stops[if (backwards) view.stop_count - 1 else 0].action, true);
    return true;
}

fn leaveTab(state: *runtime.AppState) void {
    setFocus(state, null, false);
    text.reset();
    const companion = &state.companion_controller;
    for (companion.main_stops[0..companion.main_stop_count]) |stop| if (stop.action == .full_tab) {
        companion.main_focus = stop;
        companion.main_focus_visible = true;
        break;
    };
}

const View = struct {
    inline_key: ?u64 = null,
    tab_key: ?u64 = null,
    expanded: bool = false,
    /// The request shown with all its lines.
    open_request: ?u64 = null,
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
    tab_visible = false;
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
    if (state.isCompanionEnabled() and features.current().questions) composer_mentions.refreshCards(state, nowMs());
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
    const cards = if (state.isCompanionEnabled()) composer_mentions.cards() else &.{};
    const other = if (state.isCompanionEnabled()) otherChatCount(companion) else 0;
    var visible_cards: usize = 0;
    for (cards) |*card| {
        if (!visibleCard(card)) continue;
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
            if (!visibleCard(card)) continue;
            if (card.companion_id.eql(entry.id.slice())) count += 1;
        }
        if (count == 0) continue;
        y = groupHeader(state, column_x, y, column_w, entry.name.slice(), count, roster_index, body);
        for (cards, 0..) |*card, index| {
            if (!visibleCard(card)) {
                grouped[index] = true;
                continue;
            }
            if (!card.companion_id.eql(entry.id.slice())) continue;
            grouped[index] = true;
            y = renderCard(state, column_x, y, column_w, index, card, entry.name.slice(), body);
        }
        y += theme.scaledUi(10.0);
    }
    var ungrouped: usize = 0;
    for (cards, 0..) |*card, index| {
        if (!visibleCard(card)) {
            grouped[index] = true;
            continue;
        }
        if (!grouped[index]) ungrouped += 1;
    }
    if (ungrouped > 0) {
        y = groupHeader(state, column_x, y, column_w, "Other companions", ungrouped, null, body);
        for (cards, 0..) |*card, index| if (!grouped[index]) {
            y = renderCard(state, column_x, y, column_w, index, card, "Companion", body);
        };
        y += theme.scaledUi(10.0);
    }
    if (other > 0) {
        y = groupHeader(state, column_x, y, column_w, "Other chats", other, null, body);
        for (companion.inbox[0..companion.inbox_count], 0..) |*row, index| {
            if (!showInbox(row)) continue;
            y = renderInboxRow(state, column_x, y, column_w, index, row, body);
        }
    }
    finishBody(state, body, y);
}

fn finishBody(state: *runtime.AppState, body: palette.Rect, y: f32) void {
    if (view.focus != null and focusedStop() == null) setFocus(state, null, false);
    const content_h = y + view.scroll_y - body.y + theme.scaledUi(16.0);
    view.max_scroll = @max(content_h - body.h, 0.0);
    if (view.max_scroll > 0 and (view.inline_key != null or tab_visible)) {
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

fn otherChatCount(companion: *const companion_controller) usize {
    var count: usize = 0;
    for (companion.inbox[0..companion.inbox_count]) |row| {
        if (showInbox(&row)) count += 1;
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

// A refresh or an earlier click can replace the card at the same index.
fn cardKey(card: *const composer_mentions.Card) u64 {
    var hash = std.hash.Wyhash.init(@backingInt(card.kind));
    inline for (.{ "id", "companion_id", "turn_id", "call_id", "request_id", "schedule_id", "decision_id", "title", "summary", "reason", "prompt", "schedule", "workspace_label" }) |field| {
        const value = @field(card, field).slice();
        hash.update(std.mem.asBytes(&value.len));
        hash.update(value);
    }
    return hash.final();
}

/// Protected provider approvals and account requests retain their original
/// RPCs. Details always opens the owner, including for a crew approval.
fn renderCard(state: *runtime.AppState, x: f32, top: f32, w: f32, index: usize, card: *const composer_mentions.Card, name: []const u8, clip: palette.Rect) f32 {
    // Use the same measured, selectable layout on narrow and wide surfaces.
    const gap = theme.scaledUi(6);
    var block = cardBlock(index);
    const title = if (card.kind == .workspace_request and card.title.len == 0) print(state, "{s} wants a new workspace", .{name}) else print(state, "{s}{s}{s}", .{ kindLabel(card.kind), if (card.title.len > 0) " · " else "", card.title.slice() });
    var y = lines(state, x, top, w, title, true, clip, &block) + gap;
    const ask = switch (card.kind) {
        .workspace_request => print(state, "Allow access to {s}?", .{card.workspace_label.slice()}),
        .routine_proposal => if (card.prompt.len > 0) card.prompt.slice() else card.summary.slice(),
        .self_change => "Allow this change?",
        else => card.summary.slice(),
    };
    const key = cardKey(card);
    // Every line of a command counts, also blank ones.
    y = (if (card.kind == .approval) requestLines(state, x, y, w, ask, false, key, clip, &block) else lines(state, x, y, w, ask, false, clip, &block)) + gap;
    const why = switch (card.kind) {
        .approval => "The provider needs your approval before it can continue.",
        .routine_proposal => card.schedule.slice(),
        else => card.reason.slice(),
    };
    if (why.len > 0) y = lines(state, x, y, w, print(state, "Why · {s}", .{why}), true, clip, &block) + gap;
    var actions = Actions.init(state, x, y, w, clip);
    for (composer_mentions.cardActions(card.kind), 0..) |action, position| {
        if (action == .open or !composer_mentions.cardOffers(card, action)) continue;
        if (card.kind == .approval and (card.turn_id.len == 0 or card.call_id.len == 0)) continue;
        const label = if (action == .add) print(state, "Add to {s}'s workspaces", .{name}) else action.label();
        actions.add(label, .{ .card = .{ .index = index, .key = key, .action = action } }, position == 0);
    }
    actions.add("View details", .{ .card = .{ .index = index, .key = key, .action = .open } }, false);
    return actions.bottom();
}

/// `whole`: this list shows all of the request, so it can be approved here.
const ApprovalInfo = struct { key: u64, title: []const u8, parts: []const approval_card.Part, whole: bool };

fn approvalInfo(state: *runtime.AppState, row: *const companion_controller.ChatRow) ?ApprovalInfo {
    const thread = state.threadByLocalId(row.workspace_id.slice(), row.thread_id.slice()) orelse return null;
    const send = thread.send_state;
    if (!send.mutex.tryLock()) return null;
    defer send.mutex.unlock();
    const key = chat_controller.approvalKeyLocked(thread) orelse return null;
    const approval = send.pending_approval.?;
    const arena = state.palette_frame_text_arena.allocator();
    const sent = if (approval.request) |request| request.view() else null;
    const parts = arena.dupe(approval_card.Part, (approval_card.partsAlloc(arena, approval.title, approval.body, sent) catch return null)[1..]) catch return null;
    // Its texts may be replaced before the frame is drawn.
    for (parts) |*part| part.text = arena.dupe(u8, part.text) catch return null;
    return .{ .key = key, .title = arena.dupe(u8, approval.title) catch return null, .parts = parts, .whole = sent == null or sent.?.whole };
}

fn renderInboxRow(state: *runtime.AppState, x: f32, top: f32, w: f32, index: usize, row: *const companion_controller.ChatRow, clip: palette.Rect) f32 {
    // The ordinary chat inbox contains live provider approvals only.
    const gap = theme.scaledUi(6);
    var block = inboxBlock(index);
    const approval = approvalInfo(state, row) orelse return top;
    var y = lines(state, x, top, w, print(state, "{s} · {s}", .{ row.title.slice(), approval.title }), true, clip, &block) + gap;
    // The command and the agent's words open on their own.
    for (approval.parts, 0..) |part, nth| y = requestLines(state, x, y, w, part.text, part.style != .body, approval.key +% nth, clip, &block) + gap;
    y = lines(state, x, y, w, "The provider needs your approval before it can continue.", true, clip, &block) + gap;
    var actions = Actions.init(state, x, y, w, clip);
    if (approval.whole) actions.add("Approve", .{ .approval = .{ .index = index, .key = approval.key, .allow = true } }, true);
    actions.add("Deny", .{ .approval = .{ .index = index, .key = approval.key, .allow = false } }, false);
    actions.add("View details", .{ .inbox = .{ .index = index, .key = approval.key } }, false);
    return actions.bottom();
}

// Keep unclipped keyboard stops alive until the next frame, including
// controls in long global lists and newly expanded Other fields.
fn prepareStops(state: *runtime.AppState) void {
    var capacity: usize = BASE_STOPS + 4 * composer_mentions.cards().len;
    for (state.questions.open()) |c| {
        capacity += 5;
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
        .approval => |a| !a.allow,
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
        .details => |key| if (state.questions.find(key)) |c| {
            showDetails(state, c);
        },
        .disposition => |d| if (state.questions.find(d.card)) |c| {
            state.questions.act(state.storage.pref_path, c, d.action);
        },
        .card => |control| {
            const cards = composer_mentions.cards();
            if (control.index >= cards.len or cardKey(&cards[control.index]) != control.key) {
                return state.setSidebarNotice("This request changed. Review the current request.");
            }
            if (control.action == .open) return showCompanion(state, cards[control.index].companion_id.slice(), null, null);
            composer_mentions.runCardAction(state, control.index, control.action);
        },
        .history => {
            view.expanded = !view.expanded;
            view.scroll_y = 0;
        },
        .fold => |key| view.open_request = if (view.open_request == key) null else key,
        .approval => |a| {
            const panel = &state.companion_controller;
            if (a.index >= panel.inbox_count) return;
            const row = &panel.inbox[a.index];
            const thread = state.threadByLocalId(row.workspace_id.slice(), row.thread_id.slice()) orelse return unavailable(state);
            if (!chat_controller.resolveReviewedApproval(state, thread, if (a.allow) .approve else .deny, a.key)) state.setSidebarNotice("This approval changed. Review the current request.");
        },
        .inbox => |item| {
            const panel = &state.companion_controller;
            if (item.index >= panel.inbox_count) return unavailable(state);
            const row = &panel.inbox[item.index];
            const current = approvalInfo(state, row) orelse return unavailable(state);
            if (item.key != current.key) return unavailable(state);
            if (companion_ui.crewOwnerFor(state, row.workspace_id.slice(), row.thread_id.slice())) |owner| {
                return showCompanion(state, state.companion_roster.entries[owner.index].id.slice(), null, null);
            }
            close(state);
            state.openCompanionChatRow(true, item.index);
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
        if (down and (inline_visible or tab_visible) and (view.focus != null or text.surface_clicked)) {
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
    if (tab_visible and !tabFocused()) return false;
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
            if (tab_visible) {
                leaveTab(state);
            } else if (inline_visible) {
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
            if (tab_visible and event.key == .tab and focusedIndex() == @as(?usize, if (backwards) 0 else count - 1)) {
                leaveTab(state);
                return true;
            }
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

const ANSWERED_ROW_H_CSS: f32 = 24.0;
const ANSWERED_ROW_GAP_CSS: f32 = 6.0;

pub fn beginFrame() void {
    inline_visible = false;
    tab_visible = false;
}

fn active() bool {
    return isOpen() or inline_visible or tab_visible;
}

/// Only open questions stay pinned above the composer; answered questions
/// settle into the scrollable transcript at the point they were asked.
pub fn renderInline(state: *runtime.AppState, bounds: palette.Rect) f32 {
    if (isOpen() or bounds.w < theme.scaledUi(120) or companion_ui.sharedTabShown(state)) return 0;
    const thread = state.currentThread().local_thread_id;
    var first: ?u64 = null;
    for (state.questions.open()) |card| {
        if (std.mem.eql(u8, card.contextThread(), thread)) {
            first = card.key();
            break;
        }
    }
    const identity = first orelse {
        if (view.inline_key != null and view.focus != null) {
            view = .{};
            text.reset();
            field_drag = false;
            state.requestComposerFocus();
        }
        return 0;
    };
    if (view.inline_key != identity) {
        view = .{ .inline_key = identity };
        text.reset();
        field_drag = false;
    }
    inline_visible = true;
    prepareStops(state);
    const h = @min(bounds.h * 0.58, theme.scaledUi(320));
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
        if (std.mem.eql(u8, c.contextThread(), thread)) y = questionCard(state, c, x, y, w, rect, &block);
    }
    finishBody(state, rect, y - theme.scaledUi(16));
    return h;
}

/// Parsed `[Verde decision resolved: <title> (<id>)]` continuation wake prompt.
pub const ResolvedDecisionPrompt = struct {
    title: []const u8,
    answers: [16][]const u8 = undefined,
    count: usize = 0,

    pub fn items(self: *const ResolvedDecisionPrompt) []const []const u8 {
        return self.answers[0..self.count];
    }
};

const DECISION_RESOLVED_PREFIX = "[Verde decision resolved: ";
const DECISION_RESOLVED_FOOTER = "Continue the waiting work using this decision.";
const DECISION_RESOLVED_INTROS = [_][]const u8{
    "The user answered this pending decision:",
    "The companion decided this delegated item:",
};

fn isDecisionIdToken(token: []const u8) bool {
    if (token.len == 0) return false;
    for (token) |ch| {
        if (std.ascii.isWhitespace(ch) or ch == '(' or ch == ')' or ch == '[' or ch == ']') return false;
    }
    return true;
}

/// Strips trailing `" (<id>)"` from a decision header title (keeping any parenthetical
/// words in the title itself, such as `"(one last time)"`).
fn stripDecisionHeaderId(inside: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, inside, " \r\n\t");
    if (std.mem.endsWith(u8, trimmed, ")")) {
        if (std.mem.lastIndexOf(u8, trimmed, " (")) |pos| {
            const token = trimmed[pos + 2 .. trimmed.len - 1];
            if (isDecisionIdToken(token)) {
                return std.mem.trim(u8, trimmed[0..pos], " \r\n\t");
            }
        }
    }
    return trimmed;
}

/// Strips `"- <question> (<qid>): "` from a structured bullet line, returning the raw choice list.
fn stripQuestionBulletPrefix(line: []const u8) []const u8 {
    const rest = std.mem.trimStart(u8, line[2..], " \t");
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, rest, cursor, " (")) |open_pos| {
        const after_open = open_pos + 2;
        if (std.mem.indexOfPos(u8, rest, after_open, "): ")) |close_pos| {
            const qid = rest[after_open..close_pos];
            if (isDecisionIdToken(qid)) {
                return std.mem.trim(u8, rest[close_pos + 3 ..], " \r\n\t");
            }
        }
        cursor = after_open;
    }
    return std.mem.trim(u8, rest, " \r\n\t");
}

/// Removes internal `[<option_id>]` tags and `"Other: "` prefixes from choice text into `buf`.
fn cleanDecisionChoiceText(raw: []const u8, buf: []u8, pos: *usize) []const u8 {
    const start = pos.*;
    var i: usize = 0;
    var at_segment_start = true;
    while (i < raw.len) {
        if (at_segment_start and std.mem.startsWith(u8, raw[i..], "Other: ")) {
            i += "Other: ".len;
            at_segment_start = false;
            continue;
        }
        if (raw[i] == ' ' and i + 1 < raw.len and raw[i + 1] == '[') {
            if (std.mem.indexOfScalarPos(u8, raw, i + 2, ']')) |close_idx| {
                const token = raw[i + 2 .. close_idx];
                const after = close_idx + 1;
                const boundary = after == raw.len or std.mem.startsWith(u8, raw[after..], ", ");
                if (boundary and isDecisionIdToken(token)) {
                    i = after;
                    continue;
                }
            }
        }
        if (pos.* < buf.len) {
            buf[pos.*] = raw[i];
            pos.* += 1;
        }
        if (raw[i] == ' ' and i >= 1 and raw[i - 1] == ',') {
            at_segment_start = true;
        } else {
            at_segment_start = false;
        }
        i += 1;
    }
    return std.mem.trim(u8, buf[start..pos.*], " \r\n\t");
}

pub fn isDecisionResolvedPrompt(role: anytype, body_raw: []const u8) bool {
    if (role != .user and role != .system) return false;
    const trimmed = std.mem.trim(u8, body_raw, " \r\n\t");
    if (!std.mem.startsWith(u8, trimmed, DECISION_RESOLVED_PREFIX)) return false;
    const nl = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    const header = std.mem.trimEnd(u8, trimmed[0..nl], "\r ");
    return header.len > DECISION_RESOLVED_PREFIX.len and std.mem.endsWith(u8, header, "]");
}

/// Parses a `[Verde decision resolved: ...]` wake row (both new `.system` rows
/// and legacy `.user` rows) into its human title and cleaned answer labels.
pub fn parseDecisionResolvedPrompt(role: anytype, body_raw: []const u8, out_buf: []u8) ?ResolvedDecisionPrompt {
    if (!isDecisionResolvedPrompt(role, body_raw)) return null;
    const trimmed = std.mem.trim(u8, body_raw, " \r\n\t");
    const nl = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    const header = std.mem.trimEnd(u8, trimmed[0..nl], "\r ");
    const inside = header[DECISION_RESOLVED_PREFIX.len .. header.len - 1];
    const title_raw = stripDecisionHeaderId(inside);
    var parsed: ResolvedDecisionPrompt = .{ .title = if (title_raw.len > 0) title_raw else "Decision" };
    if (nl >= trimmed.len) return parsed;

    var rest = std.mem.trim(u8, trimmed[nl + 1 ..], " \r\n\t");
    for (DECISION_RESOLVED_INTROS) |intro| {
        if (std.mem.startsWith(u8, rest, intro)) {
            rest = std.mem.trim(u8, rest[intro.len..], " \r\n\t");
            break;
        }
    }
    if (std.mem.endsWith(u8, rest, DECISION_RESOLVED_FOOTER)) {
        rest = std.mem.trim(u8, rest[0 .. rest.len - DECISION_RESOLVED_FOOTER.len], " \r\n\t");
    }
    if (rest.len == 0) return parsed;

    var has_bullets = false;
    {
        var scan = std.mem.splitScalar(u8, rest, '\n');
        while (scan.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \r\t");
            if (std.mem.startsWith(u8, line, "- ")) {
                has_bullets = true;
                break;
            }
        }
    }

    var buf_pos: usize = 0;
    if (has_bullets) {
        var lines_it = std.mem.splitScalar(u8, rest, '\n');
        while (lines_it.next()) |raw_line| {
            if (parsed.count >= parsed.answers.len) break;
            const line = std.mem.trim(u8, raw_line, " \r\t");
            if (!std.mem.startsWith(u8, line, "- ")) continue;
            const raw_choices = stripQuestionBulletPrefix(line);
            const cleaned = cleanDecisionChoiceText(raw_choices, out_buf, &buf_pos);
            if (cleaned.len > 0) {
                parsed.answers[parsed.count] = cleaned;
                parsed.count += 1;
            }
        }
    } else {
        const start = buf_pos;
        var lines_it = std.mem.splitScalar(u8, rest, '\n');
        while (lines_it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \r\t");
            if (line.len == 0) continue;
            if (buf_pos > start and buf_pos < out_buf.len) {
                out_buf[buf_pos] = ' ';
                buf_pos += 1;
            }
            const n = @min(line.len, out_buf.len - buf_pos);
            @memcpy(out_buf[buf_pos .. buf_pos + n], line[0..n]);
            buf_pos += n;
        }
        const prose = std.mem.trim(u8, out_buf[start..buf_pos], " \r\n\t");
        if (prose.len > 0) {
            parsed.answers[0] = prose;
            parsed.count = 1;
        }
    }
    return parsed;
}

pub fn formatDecisionResolvedLines(state: *runtime.AppState, role: anytype, body_raw: []const u8, out_lines: *[17][]const u8) usize {
    var clean_buf: [4096]u8 = undefined;
    const parsed = parseDecisionResolvedPrompt(role, body_raw, &clean_buf) orelse return 0;
    if (parsed.count == 0) {
        out_lines[0] = print(state, "✓ {s} · Answered: Resolved", .{parsed.title});
        return 1;
    }
    if (parsed.count == 1) {
        out_lines[0] = print(state, "✓ {s} · Answered: {s}", .{ parsed.title, parsed.answers[0] });
        return 1;
    }
    out_lines[0] = print(state, "✓ {s} · Answered:", .{parsed.title});
    var n: usize = 1;
    for (parsed.items()) |choice| {
        if (n >= out_lines.len) break;
        out_lines[n] = print(state, "· {s}", .{choice});
        n += 1;
    }
    return n;
}

const DECISION_RESOLVED_LINE_H_CSS: f32 = 20.0;

pub fn decisionResolvedRowHeight(role: anytype, body_raw: []const u8) f32 {
    var clean_buf: [4096]u8 = undefined;
    const parsed = parseDecisionResolvedPrompt(role, body_raw, &clean_buf) orelse return theme.scaledUi(ANSWERED_ROW_H_CSS);
    if (parsed.count <= 1) return theme.scaledUi(ANSWERED_ROW_H_CSS);
    return @as(f32, @floatFromInt(1 + parsed.count)) * theme.scaledUi(DECISION_RESOLVED_LINE_H_CSS) + theme.scaledUi(4.0);
}

pub fn renderDecisionResolvedRow(state: *runtime.AppState, message_index: usize, role: anytype, body_raw: []const u8, column: palette.Rect, top_y: f32, clip: palette.Rect) void {
    var out_lines: [17][]const u8 = undefined;
    const count = formatDecisionResolvedLines(state, role, body_raw, &out_lines);
    if (count == 0) return;
    const companion_transcript = @import("companion_transcript.zig");
    companion_transcript.setMenuBounds(clip);
    const font = theme.scaledUi(13.0);
    const line_h = if (count == 1) theme.scaledUi(ANSWERED_ROW_H_CSS) else theme.scaledUi(DECISION_RESOLVED_LINE_H_CSS);
    const indent = theme.scaledUi(14.0);
    var y = top_y + if (count > 1) theme.scaledUi(2.0) else 0.0;
    for (out_lines[0..count], 0..) |line, i| {
        const x = if (i == 0) column.x else column.x + indent;
        const w = @max(column.w - (x - column.x), 0.0);
        const rect = snap(.{
            .x = x,
            .y = y + (line_h - font * 1.4) * 0.5,
            .w = w,
            .h = font * 1.4,
        });
        const block: u32 = 0x6000_0000 | ((@as(u32, @truncate(message_index)) & 0x00FF_FFFF) << 5) | @as(u32, @intCast(i));
        companion_transcript.drawSelectableLine(state, block, rect, line, theme.COLOR_TEXT_MUTED, font, clip);
        y += line_h;
    }
}

pub fn isSyntheticQuestionPromptBody(role: anytype, body_raw: []const u8) bool {
    if (role != .user and role != .system) return false;
    const body = std.mem.trim(u8, body_raw, " \r\n\t");
    return std.mem.eql(u8, body, "[Verde] A crew question is ready for your review.") or
        std.mem.eql(u8, body, "[Verde] The user asked you to decide.");
}

/// Synthetic companion wake prompts for crew question review/delegation are
/// internal control messages and must never render as human user bubbles.
pub fn isSyntheticQuestionPrompt(msg: anytype) bool {
    if (msg.message_id) |mid| {
        if (std.mem.endsWith(u8, mid, ":user") and
            (std.mem.startsWith(u8, mid, "turn:child-event:question:review:") or
                std.mem.startsWith(u8, mid, "turn:child-event:question:delegate:")))
        {
            return true;
        }
    }
    return isSyntheticQuestionPromptBody(msg.role, msg.body);
}

fn isQuestionToolMessage(msg: anytype) bool {
    if (msg.role != .system) return false;
    return std.mem.indexOf(u8, msg.author, "ask_user") != null or
        std.mem.indexOf(u8, msg.author, "record_decision") != null or
        std.mem.indexOf(u8, msg.author, "answer_question") != null or
        std.mem.indexOf(u8, msg.body, "ask_user") != null or
        std.mem.indexOf(u8, msg.body, "record_decision") != null or
        std.mem.indexOf(u8, msg.body, "answer_question") != null;
}

fn turnPrefixOf(message_id: []const u8, buf: []u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, message_id, ":user")) return null;
    const stem = message_id[0 .. message_id.len - "user".len];
    if (std.mem.startsWith(u8, message_id, "turn:")) return stem;
    return std.fmt.bufPrint(buf, "turn:{s}", .{stem}) catch null;
}

fn anchorByTurnPrefix(prefix: []const u8, messages: anytype) ?usize {
    var last_tool: ?usize = null;
    var last_any: ?usize = null;
    for (messages, 0..) |msg, index| {
        if (isSyntheticQuestionPrompt(msg)) continue;
        const mid = msg.message_id orelse continue;
        if (!std.mem.startsWith(u8, mid, prefix)) continue;
        last_any = index;
        if (isQuestionToolMessage(msg)) last_tool = index;
    }
    return last_tool orelse last_any;
}

/// Transcript message index where a resolved question settles into scroll
/// history. Never falls back to the tail: if the card's turn is not in the
/// loaded messages, returns null.
pub fn answeredAnchorIndex(card: questions.Card, messages: anytype) ?usize {
    if (card.status != .resolved) return null;
    if (card.context_message_id) |id| {
        if (id.len > 0) {
            for (messages, 0..) |msg, index| {
                if (isSyntheticQuestionPrompt(msg)) continue;
                const mid = msg.message_id orelse continue;
                if (std.mem.eql(u8, mid, id)) return index;
            }
            var prefix_buf: [256]u8 = undefined;
            if (turnPrefixOf(id, &prefix_buf)) |prefix| {
                return anchorByTurnPrefix(prefix, messages);
            }
            return null;
        }
    }
    if (card.turn_id.len > 0) {
        var prefix_buf: [256]u8 = undefined;
        var user_buf: [256]u8 = undefined;
        var turn_user_buf: [256]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "turn:{s}:", .{card.turn_id}) catch null;
        const user_id = std.fmt.bufPrint(&user_buf, "{s}:user", .{card.turn_id}) catch null;
        const turn_user_id = std.fmt.bufPrint(&turn_user_buf, "turn:{s}:user", .{card.turn_id}) catch null;
        var last_tool: ?usize = null;
        var first_user: ?usize = null;
        for (messages, 0..) |msg, index| {
            if (isSyntheticQuestionPrompt(msg)) continue;
            const mid = msg.message_id orelse continue;
            if (prefix) |p| if (std.mem.startsWith(u8, mid, p) and isQuestionToolMessage(msg)) {
                last_tool = index;
            };
            if (first_user == null and msg.role == .user) {
                const match_user = if (user_id) |u| std.mem.eql(u8, mid, u) else false;
                const match_turn_user = if (turn_user_id) |u| std.mem.eql(u8, mid, u) else false;
                if (match_user or match_turn_user) first_user = index;
            }
        }
        if (last_tool orelse first_user) |found| return found;
    }
    if (card.companion_thread_id != null and card.id.len > 0) {
        var review_buf: [256]u8 = undefined;
        if (std.fmt.bufPrint(&review_buf, "turn:child-event:question:review:{s}:", .{card.id}) catch null) |prefix| {
            if (anchorByTurnPrefix(prefix, messages)) |found| return found;
        }
    }
    return null;
}

/// Compact chosen answer text for the inline transcript row.
fn answerSummary(state: *runtime.AppState, c: questions.Card) []const u8 {
    const a = state.palette_frame_text_arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (c.questions) |q| {
        var found: ?questions.Answer = null;
        for (c.answers orelse &.{}) |ans| {
            if (std.mem.eql(u8, q.id, ans.id)) {
                found = ans;
                break;
            }
        }
        const ans = found orelse continue;
        var part: std.ArrayList(u8) = .empty;
        for (ans.selected) |sel_id| {
            var label_text: []const u8 = sel_id;
            for (q.options) |opt| {
                if (std.mem.eql(u8, opt.id, sel_id)) {
                    label_text = opt.label;
                    break;
                }
            }
            if (part.items.len > 0) part.appendSlice(a, ", ") catch return "Resolved";
            part.appendSlice(a, label_text) catch return "Resolved";
        }
        if (ans.other) |value| if (value.len > 0) {
            if (part.items.len > 0) part.appendSlice(a, ", ") catch return "Resolved";
            part.appendSlice(a, value) catch return "Resolved";
        };
        if (ans.text) |value| if (value.len > 0) {
            if (part.items.len > 0) part.appendSlice(a, ", ") catch return "Resolved";
            part.appendSlice(a, value) catch return "Resolved";
        };
        if (part.items.len == 0) continue;
        if (out.items.len > 0) out.appendSlice(a, " · ") catch return "Resolved";
        out.appendSlice(a, part.items) catch return "Resolved";
    }
    if (out.items.len == 0) return "Resolved";
    for (out.items) |*ch| {
        if (ch.* == '\n' or ch.* == '\r') ch.* = ' ';
    }
    return out.items;
}

pub fn answeredLineText(state: *runtime.AppState, c: questions.Card) []const u8 {
    const title = if (c.title.len > 0) c.title else "Question";
    return print(state, "✓ {s} · Answered: {s}", .{ title, answerSummary(state, c) });
}

/// Folded into the transcript layout variant hash so answering a question
/// immediately reserves space under its anchor row.
pub fn answeredLayoutHash(state: *runtime.AppState) u64 {
    if (state.project_controller.projects.items.len == 0 or state.currentProject().threads.items.len == 0) return 0;
    const thread = state.currentThread();
    const history = state.questions.history(thread.local_thread_id);
    if (history.len == 0) return 0;
    var hasher = std.hash.Wyhash.init(0xA45E_ED01);
    var count: usize = 0;
    for (history) |c| {
        if (c.status != .resolved) continue;
        const anchor = answeredAnchorIndex(c, thread.messages.items) orelse continue;
        count += 1;
        const k = c.key();
        hasher.update(std.mem.asBytes(&k));
        hasher.update(std.mem.asBytes(&anchor));
    }
    return if (count == 0) 0 else hasher.final();
}

/// Height reserved after the transcript row covering `[start, end)` for any
/// answered questions anchored within that span.
pub fn answeredRowsHeight(state: *runtime.AppState, thread: anytype, start: usize, end: usize) f32 {
    const history = state.questions.history(thread.local_thread_id);
    if (history.len == 0) return 0.0;
    var count: usize = 0;
    for (history) |c| {
        const anchor = answeredAnchorIndex(c, thread.messages.items) orelse continue;
        if (anchor >= start and anchor < end) count += 1;
    }
    if (count == 0) return 0.0;
    return @as(f32, @floatFromInt(count)) * theme.scaledUi(ANSWERED_ROW_GAP_CSS + ANSWERED_ROW_H_CSS);
}

/// Renders settled answered question rows at `top_y` for the transcript row
/// covering `[start, end)`. Text is selectable and copyable via the shared
/// transcript selection layer.
pub fn renderAnsweredRows(state: *runtime.AppState, thread: anytype, start: usize, end: usize, column: palette.Rect, top_y: f32, clip: palette.Rect) void {
    const history = state.questions.history(thread.local_thread_id);
    if (history.len == 0) return;
    const companion_transcript = @import("companion_transcript.zig");
    var y = top_y;
    var drew = false;
    const gap = theme.scaledUi(ANSWERED_ROW_GAP_CSS);
    const row_h = theme.scaledUi(ANSWERED_ROW_H_CSS);
    const font = theme.scaledUi(13.0);
    for (history) |c| {
        const anchor = answeredAnchorIndex(c, thread.messages.items) orelse continue;
        if (anchor < start or anchor >= end) continue;
        if (!drew) {
            companion_transcript.setMenuBounds(clip);
            drew = true;
        }
        y += gap;
        const rect = snap(.{
            .x = column.x,
            .y = y + (row_h - font * 1.4) * 0.5,
            .w = column.w,
            .h = font * 1.4,
        });
        const block: u32 = 0x4000_0000 | (@as(u32, @truncate(c.key())) & 0x3FFF_FFFF);
        companion_transcript.drawSelectableLine(state, block, rect, answeredLineText(state, c), theme.COLOR_TEXT_MUTED, font, clip);
        y += row_h;
    }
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

/// Lines of a request before it is opened.
const REQUEST_LINES: usize = 12;

/// What a person approves: every line, or the first ones and a button that
/// says how many more there are.
fn requestLines(state: *runtime.AppState, x: f32, y: f32, w: f32, value: []const u8, muted: bool, key: u64, clip: palette.Rect, block: *u32) f32 {
    const font = theme.scaledUi(if (muted) 12 else 14);
    const rows = wrapped_lines.wrapAlloc(state.palette_frame_text_arena.allocator(), .ui, font, value, w) catch return y;
    const open = view.open_request == key;
    const shown = if (open or rows.len <= REQUEST_LINES + 1) rows.len else REQUEST_LINES;
    const h = font * 1.45;
    var top = y;
    for (rows[0..shown]) |line| {
        selectableLabel(state, block.*, .{ .x = x, .y = top, .w = w, .h = h }, line, color(if (muted) theme.COLOR_TEXT_MUTED else theme.COLOR_WHITE), font, clip);
        block.* += 1;
        top += h;
    }
    if (rows.len <= REQUEST_LINES + 1) return top;
    const label = if (open) "Show less" else print(state, "{d} more lines \u{00B7} Show all", .{rows.len - shown});
    const button_w = @min(w, textWidth(theme.scaledUi(theme.ui.FONT_BODY), label) + theme.scaledUi(22));
    controlButton(state, snap(.{ .x = x, .y = top + theme.scaledUi(4), .w = button_w, .h = theme.scaledUi(26) }), label, .{ .fold = key }, false, clip);
    return top + theme.scaledUi(34);
}

fn controlButton(state: *runtime.AppState, r: palette.Rect, label: []const u8, action: StopAction, primary: bool, clip: palette.Rect) void {
    button(state, r, label, action, primary, state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y, clip);
}

/// A wrapping row keeps the actions in visual and keyboard order even
/// in the narrow companion inspector.
const Actions = struct {
    state: *runtime.AppState,
    clip: palette.Rect,
    left: f32,
    width: f32,
    x: f32,
    y: f32,

    fn init(state: *runtime.AppState, x: f32, y: f32, w: f32, clip: palette.Rect) Actions {
        return .{ .state = state, .clip = clip, .left = x, .width = w, .x = x, .y = y };
    }
    fn add(self: *Actions, label: []const u8, action: StopAction, primary: bool) void {
        const gap = theme.scaledUi(8);
        const height = theme.scaledUi(30);
        const bw = @min(self.width, textWidth(theme.scaledUi(theme.ui.FONT_BODY), label) + theme.scaledUi(22));
        if (self.x > self.left and self.x + bw > self.left + self.width) {
            self.x = self.left;
            self.y += height + gap;
        }
        controlButton(self.state, snap(.{ .x = self.x, .y = self.y, .w = bw, .h = height }), label, action, primary, self.clip);
        self.x += bw + gap;
    }
    fn bottom(self: Actions) f32 {
        return self.y + theme.scaledUi(44);
    }
};

fn showDetails(state: *runtime.AppState, c: questions.Card) void {
    if (c.companion_id) |id| return showCompanion(state, id, c.context_message_id, c.companion_thread_id);
    // A companion-owned card must never fall back to a crew chat.
    if (c.companion_thread_id) |thread| {
        const index = state.companion_roster.indexForThread(c.workspace_id, thread) orelse return unavailable(state);
        return showCompanion(state, state.companion_roster.entries[index].id.slice(), c.context_message_id, thread);
    }
    const where = state.projectThreadIndexByLocalId(c.workspace_id, c.thread_id) orelse return unavailable(state);
    close(state);
    if (c.context_message_id) |id| @import("companion_transcript.zig").requestReveal(c.workspace_id, c.thread_id, id);
    state.selectThreadForProject(where.project_index, where.thread_index);
}

fn unavailable(state: *runtime.AppState) void {
    state.setSidebarNotice("That conversation is no longer available.");
    state.questions.next_ms = 0;
}

fn showCompanion(state: *runtime.AppState, id: []const u8, message: ?[]const u8, thread: ?[]const u8) void {
    const index = state.companion_roster.indexForId(id) orelse return unavailable(state);
    const entry = &state.companion_roster.entries[index];
    if (entry.is_remote or (thread != null and !entry.thread_id.eql(thread.?))) return unavailable(state);
    if (message) |mid| if (mid.len > 0) {
        @import("companion_transcript.zig").requestReveal(entry.home_workspace_id.slice(), entry.thread_id.slice(), mid);
    };
    close(state);
    setFocus(state, null, false);
    companion_ui.openFullView(state, index, null);
}

fn chatTitle(state: *runtime.AppState, c: questions.Card) []const u8 {
    for (state.project_controller.projects.items) |*project| {
        if (!std.mem.eql(u8, project.id, c.workspace_id)) continue;
        for (project.threads.items) |*thread| if (std.mem.eql(u8, thread.local_thread_id, c.thread_id)) return thread.title;
    }
    return "Chat";
}

fn questionCard(state: *runtime.AppState, c: questions.Card, x: f32, top: f32, w: f32, clip: palette.Rect, block: *u32) f32 {
    // Question text stays selectable alongside numbered toggle buttons.
    const gap = theme.scaledUi(6);
    const height = theme.scaledUi(30);
    const key = c.key();
    const title = if (isOpen()) print(state, "{s}  ·  {s}", .{ c.title, c.companion_name orelse chatTitle(state, c) }) else c.title;
    var y = lines(state, x, top, w, title, false, clip, block) + gap;
    const ask = c.ask orelse "";
    if (ask.len > 0 and !std.mem.eql(u8, ask, c.title)) y = lines(state, x, y, w, ask, false, clip, block) + gap;
    if (c.why) |why| if (why.len > 0) {
        y = lines(state, x, y, w, print(state, "Why · {s}", .{why}), true, clip, block) + gap;
    };
    if (c.status == .resolved) return lines(state, x, y, w, summary(state, c), false, clip, block) + 2 * gap;
    const ds = state.questions.draftsFor(state.allocator, c) catch return y;
    for (c.questions, ds, 0..) |q, *d, i| {
        if (!std.mem.eql(u8, q.question, ask) and !std.mem.eql(u8, q.question, c.title)) y = lines(state, x, y, w, q.question, false, clip, block) + gap;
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
    var actions = Actions.init(state, x, y, w, clip);
    actions.add(if (state.questions.busy(key)) "Sending…" else if (state.questions.sending != null) "Please wait" else "Submit", .{ .question = .{ .card = key, .kind = .send } }, true);
    for ([_]questions.Action{ .delegate, .snooze, .dismiss }) |action| {
        if (!c.offers(action)) continue;
        const label = switch (action) {
            .delegate => print(state, "Let {s} decide", .{c.companion_name orelse "companion"}),
            .snooze => "Snooze",
            .dismiss => "Dismiss",
        };
        actions.add(label, .{ .disposition = .{ .card = key, .action = action } }, false);
    }
    actions.add("View details", .{ .details = key }, false);
    y = actions.bottom();
    if (w > theme.scaledUi(320) and !tab_visible) {
        const hint = if (isOpen()) "Tab to focus · Enter to submit" else "Tab to focus · Enter to submit · Esc to return";
        queueLabel(state, .{ .x = x, .y = y - gap, .w = w, .h = height }, hint, color(theme.COLOR_TEXT_MUTED), theme.scaledUi(12), clip);
        y += height;
    }
    return y;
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
        if (inline_visible or tab_visible) state.blurPaletteComposer();
        if (tab_visible) {
            state.blurCompanionComposer();
            state.companion_controller.main_focus = null;
            state.companion_controller.main_focus_visible = false;
            state.companion_controller.conversation_focused = false;
        }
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
    if (control.question >= card.questions.len) return false;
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
    return 1000000 + @as(u32, @intCast(index)) * 512;
}

fn inboxBlock(index: usize) u32 {
    // Room for the lines of an opened request.
    return 2000000 + @as(u32, @intCast(index)) * 100000;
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
    try testing.expectEqual(@as(usize, 1 + 3 + 4 + 3), view.stop_count);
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
    try testing.expectEqual(@as(usize, 3), text.line_count);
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
    try testing.expectEqualStrings("Approval · Fix CI flake\nRun mise run headless-test\nWhy · The provider needs your approval before it can continue.", all);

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

test "Needs-you hides crew blockers and clips scrolled approval controls below the header" {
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
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    composer_mentions.applyCardsJson(allocator,
        \\{"cards":[{"kind":"blocked","id":"blk_1","companion_id":"cmp_j","title":"Private blocker","summary":"private"},{"kind":"approval","id":"ap","turn_id":"t","call_id":"c","companion_id":"cmp_j","title":"Confirm","summary":"Command failed after 3 attempts with a very long error message that should wrap onto multiple lines cleanly without clipping silently."}]}
    );
    openNeedsYouList(&state);
    const rect: palette.Rect = .{ .x = 260, .y = 0, .w = 500, .h = 260 };
    render(&state, rect);
    try testing.expectEqual(@as(usize, 4), view.stop_count);
    try testing.expect(view.stops[3].action.card.action == .open);
    for (text.lines[0..text.line_count]) |*line| try testing.expect(std.mem.indexOf(u8, line.value(), "Private blocker") == null);
    // Scroll the card's buttons up behind the fixed 64px header: pointer & click
    // on the header region must NOT hit the scrolled-under card button.
    view.scroll_y = view.stops[1].rect.y - rect.y - 20.0;
    render(&state, rect);
    const hidden_btn = view.stops[1].rect;
    try testing.expect(hidden_btn.y < view.body_rect.y);
    try testing.expectEqual(@as(?palette.platform.CursorShape, .default), systemCursorAt(hidden_btn.x + 2.0, rect.y + 20.0));
    const stale = view.stops[1].action;
    composer_mentions.applyCardsJson(allocator,
        \\{"cards":[{"kind":"approval","id":"ap","turn_id":"t","call_id":"replacement","companion_id":"cmp_j","title":"Confirm","summary":"Another command"}]}
    );
    run(&state, stale);
    try testing.expectEqual(@as(usize, 1), composer_mentions.capturedRequests().len); // list read only
    close(&state);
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

test "desktop questions filter companion tabs and badge without exposing crew blockers or duplicate decisions" {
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
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    _ = features.publish(.{ .known = true, .store = true, .questions = true });
    defer features.resetForTesting();
    defer {
        view = .{};
        beginFrame();
        text.reset();
    }
    composer_mentions.applyCardsJson(allocator,
        \\{"cards":[{"kind":"blocked","id":"blk","companion_id":"cmp_j","summary":"private"},{"kind":"decision","id":"dec","companion_id":"cmp_j","summary":"old decision"},{"kind":"approval","id":"ap","turn_id":"t","call_id":"c","companion_id":"cmp_j","title":"Allow command?","summary":"Run tests"}]}
    );
    try testing.expectEqual(@as(usize, 1), composer_mentions.cards().len);
    const card = questions.Card{
        .id = "dec",
        .thread_id = "home",
        .workspace_id = "ws",
        .turn_id = "turn",
        .title = "Delivery",
        .ask = "Which day?",
        .why = "A date is required.",
        .status = .open,
        .actions = &.{ "snooze", "dismiss", "delegate" },
        .companion_id = "cmp_j",
        .companion_name = "Juniper",
        .companion_thread_id = "home",
        .questions = &.{.{ .id = "answer", .question = "Which day?", .kind = .text }},
    };
    var other = card;
    other.id = "other";
    other.companion_id = "other";
    other.title = "Not Juniper";
    try state.questions.installTestCards("home", &.{ card, other });
    roster.entries[0].needs_you = 5;
    try testing.expectEqual(@as(usize, 3), companion_ui.sidebarNeedsYouTotal(&state));
    try testing.expectEqual(@as(usize, 2), companion_ui.sidebarCompanion(&state, 0).needs_you);
    try testing.expectEqual(@as(usize, 2), companion_ui.fullNeedsYouCount(&state));
    const body = palette.Rect{ .x = 0, .y = 0, .w = 300, .h = 950 };
    beginFrame();
    renderCompanionTab(&state, body, "cmp_j");
    try testing.expectEqual(@as(usize, 9), view.stop_count);
    try testing.expect(view.stops[0].action.question.kind == .field);
    try testing.expect(view.stops[1].action.question.kind == .send);
    try testing.expectEqual(questions.Action.delegate, view.stops[2].action.disposition.action);
    try testing.expectEqual(questions.Action.snooze, view.stops[3].action.disposition.action);
    try testing.expectEqual(questions.Action.dismiss, view.stops[4].action.disposition.action);
    try testing.expectEqual(card.key(), view.stops[5].action.details);
    try testing.expect(view.stops[6].action.card.action == .approve);
    var asks: usize = 0;
    var whys: usize = 0;
    for (text.lines[0..text.line_count]) |*line| {
        if (std.mem.eql(u8, line.value(), "Which day?")) asks += 1;
        if (std.mem.indexOf(u8, line.value(), "A date is required.") != null) whys += 1;
        for ([_][]const u8{ "Not Juniper", "private", "old decision" }) |hidden| try testing.expect(std.mem.indexOf(u8, line.value(), hidden) == null);
    }
    try testing.expectEqual(@as(usize, 1), asks);
    try testing.expectEqual(@as(usize, 1), whys);
    try testing.expect(focusTab(&state, false));
    try testing.expect(handleTextInput(&state, "Friday"));
    try testing.expect(handleKeyDown(&state, &.{ .key = .tab, .down = true }));
    try testing.expect(view.focus.?.question.kind == .send);
    openNeedsYouList(&state);
    defer close(&state);
    render(&state, body);
    try testing.expectEqualStrings("Friday", state.questions.drafts.get(card.key()).?[0].field.value());
}

test "answered questions settle into transcript history and never stay pinned above the composer" {
    const storage_mod = @import("../state/storage.zig");
    const app_config = @import("../app/config.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try runtime.AppState.init(allocator, &storage, app_config.AppConfig{}, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    defer {
        view = .{};
        beginFrame();
        text.reset();
    }
    if (state.project_controller.projects.items.len == 0) try state.project_controller.projects.append(allocator, try @import("../state.zig").Project.init(allocator, "ws", "Fixture", "/tmp/fixture", 0));
    const thread = state.currentThreadMutable();
    const bounds = palette.Rect{ .x = 0, .y = 0, .w = 700, .h = 600 };

    // Turn 1: companion decision whose blocked child-event :user row is absent, leaving the record_decision tool row.
    const blocked_turn = "turn:child-event:cli-turn-1:comp-1:2";
    const fixtures = [_]struct { role: @import("../state/provider_models.zig").ChatRole, author: []const u8, body: []const u8, mid: []const u8 }{
        .{ .role = .system, .author = "Think", .body = "Checking host", .mid = blocked_turn ++ ":msg:1" },
        .{ .role = .system, .author = "MCP Tool record_decision", .body = "Confirm host", .mid = blocked_turn ++ ":msg:2" },
        // Turn 2: direct ask_user turn.
        .{ .role = .user, .author = "You", .body = "Next step?", .mid = "turn-2:user" },
        .{ .role = .system, .author = "MCP Tool ask_user", .body = "Pick a color", .mid = "turn:turn-2:msg:1" },
        .{ .role = .assistant, .author = "Assistant", .body = "Sounds good.", .mid = "turn:turn-2:msg:2" },
        // Later turns after both questions were answered.
        .{ .role = .user, .author = "You", .body = "Now ship it.", .mid = "turn-3:user" },
        .{ .role = .assistant, .author = "Assistant", .body = "Shipped.", .mid = "turn:turn-3:msg:1" },
    };
    for (fixtures) |f| {
        try thread.messages.append(allocator, .{
            .role = f.role,
            .author = try allocator.dupeSentinel(u8, f.author, 0),
            .body = try allocator.dupeSentinel(u8, f.body, 0),
            .message_id = try allocator.dupe(u8, f.mid),
        });
    }

    const open_card = questions.Card{
        .id = "dec-blocked",
        .thread_id = thread.local_thread_id,
        .workspace_id = "ws",
        .turn_id = "dec-blocked",
        .title = "Confirm target Mac Mini",
        .status = .open,
        .context_message_id = blocked_turn ++ ":user",
        .questions = &.{.{ .id = "answer", .question = "Is this the right host?", .kind = .text }},
    };
    try state.questions.installTestCards(thread.local_thread_id, &.{open_card});
    // While open, the card pins above the composer.
    try testing.expect(renderInline(&state, bounds) > 0);

    // Once answered (no open cards remain), renderInline returns 0 immediately — never pinned!
    var resolved_blocked = open_card;
    resolved_blocked.status = .resolved;
    resolved_blocked.answers = &.{.{ .id = "answer", .text = "yes it is" }};
    const resolved_ask = questions.Card{
        .id = "ask-color",
        .thread_id = thread.local_thread_id,
        .workspace_id = "ws",
        .turn_id = "turn-2",
        .title = "Pick a color",
        .status = .resolved,
        .questions = &.{.{ .id = "color", .question = "Which color?", .kind = .single, .options = &.{ .{ .id = "b", .label = "Blue" }, .{ .id = "g", .label = "Green" } } }},
        .answers = &.{.{ .id = "color", .selected = &.{"b"} }},
    };
    const off_page = questions.Card{
        .id = "off-page",
        .thread_id = thread.local_thread_id,
        .workspace_id = "ws",
        .turn_id = "old",
        .title = "Old decision",
        .status = .resolved,
        .context_message_id = "missing-source",
        .questions = &.{.{ .id = "answer", .question = "Old?", .kind = .text }},
        .answers = &.{.{ .id = "answer", .text = "Done" }},
    };
    try state.questions.installTestHistory(thread.local_thread_id, &.{ resolved_blocked, resolved_ask, off_page });
    beginFrame();
    try testing.expectEqual(@as(f32, 0), renderInline(&state, bounds));

    // Anchoring puts each answered card in scroll history right at its own turn, never on later turns or off-page.
    try testing.expectEqual(@as(?usize, 1), answeredAnchorIndex(resolved_blocked, thread.messages.items));
    try testing.expectEqual(@as(?usize, 3), answeredAnchorIndex(resolved_ask, thread.messages.items));
    try testing.expectEqual(@as(?usize, null), answeredAnchorIndex(off_page, thread.messages.items));

    // Layout reserves space only on each card's anchor row, never on later turns (indices 5..7).
    try testing.expect(answeredRowsHeight(&state, thread, 0, 2) > 0);
    try testing.expect(answeredRowsHeight(&state, thread, 3, 4) > 0);
    try testing.expectEqual(@as(f32, 0), answeredRowsHeight(&state, thread, 4, 5));
    try testing.expectEqual(@as(f32, 0), answeredRowsHeight(&state, thread, 5, 6));
    try testing.expectEqual(@as(f32, 0), answeredRowsHeight(&state, thread, 6, 7));

    // Formatting matches "✓ <title> · Answered: <choice>".
    try testing.expectEqualStrings("✓ Confirm target Mac Mini · Answered: yes it is", answeredLineText(&state, resolved_blocked));
    try testing.expectEqualStrings("✓ Pick a color · Answered: Blue", answeredLineText(&state, resolved_ask));

    // Escalated crew question review turn: synthetic prompt row is hidden (both legacy .user and .system),
    // and the answered card anchors to MCP Tool answer_question with or without context_message_id.
    const review_turn = "turn:child-event:question:review:dec_crew_1";
    const review_fixtures = [_]struct { role: @import("../state/provider_models.zig").ChatRole, author: []const u8, body: []const u8, mid: []const u8 }{
        .{ .role = .user, .author = "You", .body = "[Verde] A crew question is ready for your review.", .mid = review_turn ++ ":user" },
        .{ .role = .system, .author = "Think", .body = "Escalating to user", .mid = review_turn ++ ":msg:1" },
        .{ .role = .system, .author = "Ran command", .body = "Tool:\nMCP Tool answer_question\n", .mid = review_turn ++ ":msg:2" },
    };
    const base_idx = thread.messages.items.len;
    for (review_fixtures) |f| {
        try thread.messages.append(allocator, .{
            .role = f.role,
            .author = try allocator.dupeSentinel(u8, f.author, 0),
            .body = try allocator.dupeSentinel(u8, f.body, 0),
            .message_id = try allocator.dupe(u8, f.mid),
        });
    }
    try testing.expect(isSyntheticQuestionPrompt(thread.messages.items[base_idx]));
    try testing.expect(isSyntheticQuestionPromptBody(.system, "[Verde] A crew question is ready for your review."));
    try testing.expect(isSyntheticQuestionPromptBody(.user, "[Verde] The user asked you to decide."));
    try testing.expect(!isSyntheticQuestionPrompt(thread.messages.items[2]));
    const escalated_with_ctx = questions.Card{
        .id = "dec_crew_1",
        .thread_id = thread.local_thread_id,
        .companion_thread_id = thread.local_thread_id,
        .workspace_id = "ws",
        .turn_id = "child-turn-99",
        .title = "Pick App Store name",
        .status = .resolved,
        .context_message_id = review_turn ++ ":user",
        .questions = &.{.{ .id = "name", .question = "Which name?", .kind = .single }},
        .answers = &.{.{ .id = "name", .other = "Sigil Remote" }},
    };
    try testing.expectEqual(@as(?usize, base_idx + 2), answeredAnchorIndex(escalated_with_ctx, thread.messages.items));
    var escalated_legacy = escalated_with_ctx;
    escalated_legacy.context_message_id = null;
    try testing.expectEqual(@as(?usize, base_idx + 2), answeredAnchorIndex(escalated_legacy, thread.messages.items));

    // Decision-resolved continuation wake prompts render as compact settled answered rows
    // (both legacy .user rows and new .system rows), stripping ids, brackets, and footer text.
    const multi_body =
        \\[Verde decision resolved: Mid-task replies: three calls before building (dec_3ef3aa7fa6e3fabc)]
        \\The user answered this pending decision:
        \\- While a task runs, what does plain Enter do? (enter): Keep steering as today; answer is a modifier [steer]
        \\- Which providers first? (providers): All providers at once [all]
        \\- When a message changes scope ("drop the migration")? (scope): Acknowledge and steer the running task, showing what changed [steer]
        \\
        \\Continue the waiting work using this decision.
    ;
    try testing.expect(isDecisionResolvedPrompt(.user, multi_body));
    try testing.expect(isDecisionResolvedPrompt(.system, multi_body));
    try testing.expect(!isDecisionResolvedPrompt(.assistant, multi_body));
    var out_lines: [17][]const u8 = undefined;
    const multi_count = formatDecisionResolvedLines(&state, .user, multi_body, &out_lines);
    try testing.expectEqual(@as(usize, 4), multi_count);
    try testing.expectEqualStrings("✓ Mid-task replies: three calls before building · Answered:", out_lines[0]);
    try testing.expectEqualStrings("· Keep steering as today; answer is a modifier", out_lines[1]);
    try testing.expectEqualStrings("· All providers at once", out_lines[2]);
    try testing.expectEqualStrings("· Acknowledge and steer the running task, showing what changed", out_lines[3]);
    try testing.expect(decisionResolvedRowHeight(.system, multi_body) > theme.scaledUi(ANSWERED_ROW_H_CSS));

    const single_body =
        \\[Verde decision resolved: Re-enable Sigil Host in Mac Privacy settings (one last time) (dec_641e71c6b8cb4114)]
        \\The user answered this pending decision:
        \\- Have you switched Sigil Host on under both Screen Recording and Accessibility? (granted): Done, verify now [done]
        \\
        \\Continue the waiting work using this decision.
    ;
    const single_count = formatDecisionResolvedLines(&state, .system, single_body, &out_lines);
    try testing.expectEqual(@as(usize, 1), single_count);
    try testing.expectEqualStrings("✓ Re-enable Sigil Host in Mac Privacy settings (one last time) · Answered: Done, verify now", out_lines[0]);

    const prose_body =
        \\[Verde decision resolved: Re-grant Sigil Host permissions on Mac Mini (dec_b19809f7296656b0)]
        \\The user answered this pending decision:
        \\ok I did both
        \\
        \\Continue the waiting work using this decision.
    ;
    const prose_count = formatDecisionResolvedLines(&state, .user, prose_body, &out_lines);
    try testing.expectEqual(@as(usize, 1), prose_count);
    try testing.expectEqualStrings("✓ Re-grant Sigil Host permissions on Mac Mini · Answered: ok I did both", out_lines[0]);
}

test "a long request in Needs you says how many lines are left out" {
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
    view = .{};
    defer {
        view = .{};
        text.reset();
    }
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(allocator);
    for (0..300) |index| try long.print(allocator, "{s}step {d}", .{ if (index > 0) "\n" else "", index });
    const clip: palette.Rect = .{ .x = 0, .y = 0, .w = 600, .h = 100_000 };
    view.body_rect = clip;
    for ([_]struct { value: []const u8, open: bool, lines: usize, button: bool }{
        .{ .value = "make all", .open = false, .lines = 1, .button = false },
        .{ .value = long.items, .open = false, .lines = REQUEST_LINES, .button = true },
        .{ .value = long.items, .open = true, .lines = 300, .button = true },
    }) |case| {
        prepareStops(&state);
        text.beginFrame(clip);
        view.open_request = null;
        if (case.open) run(&state, .{ .fold = 7 });
        var block = inboxBlock(0);
        _ = requestLines(&state, 0, 0, 600, case.value, false, 7, clip, &block);
        try testing.expectEqual(case.lines, block - inboxBlock(0));
        try testing.expectEqual(@as(usize, if (case.button) 1 else 0), view.stop_count);
        if (case.button) try testing.expectEqual(@as(u64, 7), view.stops[0].action.fold);
    }
}
