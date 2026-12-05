//! Inline items in a companion's own thread (Companions v2 R2.2), placed
//! between transcript rows:
//! - crew task cards at each crew chat's start (activity `chat_opened`, else
//!   the link's creation, else its last update): avatar, workspace chip,
//!   title, status dot + label; the card opens that chat;
//! - "🧠 Remembered: <topic> → <text> · Undo" right after each `remember`
//!   tool row; Undo calls `companion.memory.undo` and the chip turns into a
//!   struck-through "Forgotten";
//! - approval cards for the companion's crew approvals at their time, with
//!   Approve / Deny (`chat.turn.approve`) and Open;
//! - R9 "📌 Rule saved · <scope> — <text>" right after each `add_rule` /
//!   `update_rule` / `remove_rule` tool row; the chip opens the Rules tab.
//!
//! Each item is anchored after one message (its row's layout height grows by
//! the items' block, see `rowExtrasHeight`), so the transcript's own
//! virtualized layout and scrolling carry them. Buttons join the chat's F6
//! keyboard chain (`companion_chat_bits`); remembered and approval text is
//! selectable (`line_selection`).

const std = @import("std");
const palette = @import("palette");

const runtime = @import("runtime.zig");
const theme = @import("theme.zig");
const text_measure = @import("text_measure.zig");
const companion_ui = @import("companion.zig");
const companion_chat_bits = @import("companion_chat_bits.zig");
const companion_rules_panel = @import("companion_rules_panel.zig");
const companion_rules = @import("../state/companion_rules.zig");
const LineSelection = @import("line_selection.zig");
const composer_mentions = @import("../state/composer_mentions.zig");
const companion_roster = @import("../state/companion_roster.zig");
const chat_types = @import("../state/chat_types.zig");
const profiler = @import("../runtime/profiler.zig");

pub const MAX_EXTRAS: usize = 64;

pub const Kind = enum { crew, remembered, approval, self_tool, rule };

pub const Extra = struct {
    /// The item sits after this message's row.
    anchor: usize,
    kind: Kind,
    time: i64 = 0,
    /// Crew entry index, card index, or the remember row's message index.
    ref: usize,
};

const CREW_H_CSS: f32 = 40.0;
const REMEMBERED_H_CSS: f32 = 28.0;
const APPROVAL_H_CSS: f32 = 104.0;
const GAP_CSS: f32 = 8.0;
const MAX_W_CSS: f32 = 680.0;

pub fn height(kind: Kind) f32 {
    return theme.scaledUi(switch (kind) {
        .crew => CREW_H_CSS,
        .remembered, .self_tool, .rule => REMEMBERED_H_CSS,
        .approval => APPROVAL_H_CSS,
    });
}

// ---- building ---------------------------------------------------------------------

/// Message index whose row a timed item follows: the last message updated
/// at or before `time` (rows without a time take their predecessor's), the
/// first row for anything older, the last for anything newer or untimed.
pub fn anchorForTime(messages: anytype, time: i64) usize {
    if (messages.len == 0) return 0;
    if (time <= 0) return messages.len - 1;
    var anchor: ?usize = null;
    var any_time = false;
    for (messages, 0..) |message, index| {
        const at = message.updated_at_ms orelse {
            if (anchor != null and anchor.? + 1 == index) anchor = index;
            continue;
        };
        any_time = true;
        if (at <= time) anchor = index else break;
    }
    if (!any_time) return messages.len - 1;
    return anchor orelse 0;
}

/// Every inline item for a companion's thread, ordered by anchor then time.
pub fn buildExtras(
    messages: anytype,
    companion_id: []const u8,
    companion_thread_id: []const u8,
    crew: []const composer_mentions.CrewEntry,
    cards: []const composer_mentions.Card,
    out: *[MAX_EXTRAS]Extra,
) usize {
    var count: usize = 0;
    if (messages.len == 0) return 0;
    for (messages, 0..) |message, index| {
        if (count == out.len) break;
        const failed = if (message.tool_call_status) |status| status == .failed else false;
        // R9 rule tools first: their text may mention other tool names.
        if (companion_rules.parseToolRow(message.role == .system, message.author, message.body, failed) != null) {
            out[count] = .{ .anchor = index, .kind = .rule, .time = message.updated_at_ms orelse 0, .ref = index };
            count += 1;
            continue;
        }
        const remembered = composer_mentions.parseRemembered(message.role == .system, message.author, message.body, failed) != null;
        const self_tool = !remembered and composer_mentions.parseSelfTool(message.role == .system, message.author, message.body, failed) != null;
        if (!remembered and !self_tool) continue;
        out[count] = .{ .anchor = index, .kind = if (remembered) .remembered else .self_tool, .time = message.updated_at_ms orelse 0, .ref = index };
        count += 1;
    }
    for (crew, 0..) |*entry, index| {
        if (count == out.len) break;
        if (!entry.companion_id.eql(companion_id)) continue;
        const time = composer_mentions.crewStartedAt(entry);
        out[count] = .{ .anchor = anchorForTime(messages, time), .kind = .crew, .time = time, .ref = index };
        count += 1;
    }
    for (cards, 0..) |*card, index| {
        if (count == out.len) break;
        if (card.kind != .approval or !card.companion_id.eql(companion_id)) continue;
        // The thread's own approval is the composer's approval card.
        if (card.thread_id.eql(companion_thread_id)) continue;
        out[count] = .{ .anchor = anchorForTime(messages, card.created_at_ms), .kind = .approval, .time = card.created_at_ms, .ref = index };
        count += 1;
    }
    std.mem.sort(Extra, out[0..count], {}, struct {
        fn less(_: void, a: Extra, b: Extra) bool {
            if (a.anchor != b.anchor) return a.anchor < b.anchor;
            // A tool row's chip comes right after it, before timed cards.
            const a_row = a.kind == .remembered or a.kind == .self_tool or a.kind == .rule;
            const b_row = b.kind == .remembered or b.kind == .self_tool or b.kind == .rule;
            if (a_row != b_row) return a_row;
            return a.time < b.time;
        }
    }.less);
    return count;
}

/// Extra block height for the rows `[start, end)` (zero without items).
pub fn blockHeight(extras: []const Extra, start: usize, end: usize) f32 {
    var total: f32 = 0.0;
    for (extras) |extra| {
        if (extra.anchor < start or extra.anchor >= end) continue;
        total += theme.scaledUi(GAP_CSS) + height(extra.kind);
    }
    return total;
}

// ---- per-thread cache ----------------------------------------------------------------

const Cache = struct {
    thread: usize = 0,
    messages_len: usize = 0,
    revision: u64 = std.math.maxInt(u64),
    companion_index: usize = 0,
    extras: [MAX_EXTRAS]Extra = undefined,
    count: usize = 0,
    /// Hash of anchors and kinds: what the layout depends on.
    layout_hash: u64 = 0,
};

var cache: Cache = .{};

/// The companion whose own thread `thread` is, if any.
pub fn companionForThread(state: *runtime.AppState, thread: *const chat_types.ChatThread) ?usize {
    if (!state.isCompanionEnabled() or state.project_controller.projects.items.len == 0) return null;
    const project = state.currentProject();
    if (!std.mem.eql(u8, project.id, companion_roster.HOME_WORKSPACE_ID)) return null;
    return state.companion_roster.indexForThread(project.id, thread.local_thread_id);
}

/// Keeps the items' data (crew index, activity, cards) fresh in the
/// background; once per frame from the transcript pass, never per row.
pub fn refreshData(state: *runtime.AppState, thread: *const chat_types.ChatThread) void {
    const index = companionForThread(state, thread) orelse return;
    composer_mentions.refreshCompanionThreadData(state, state.companion_roster.entries[index].id.slice(), @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms)));
}

/// Items for the current thread when it is a companion's thread (cached per
/// thread, message count and data revision). Empty otherwise.
pub fn extrasFor(state: *runtime.AppState, thread: *const chat_types.ChatThread) []const Extra {
    const index = companionForThread(state, thread) orelse return &.{};
    const companion = &state.companion_roster.entries[index];
    const key_thread = @intFromPtr(thread);
    const revision = composer_mentions.extrasRevision();
    if (cache.thread != key_thread or cache.messages_len != thread.messages.items.len or cache.revision != revision or cache.companion_index != index) {
        cache.thread = key_thread;
        cache.messages_len = thread.messages.items.len;
        cache.revision = revision;
        cache.companion_index = index;
        cache.count = buildExtras(thread.messages.items, companion.id.slice(), companion.thread_id.slice(), composer_mentions.crewEntries(), composer_mentions.cards(), &cache.extras);
        // Only items inside the committed rows shape their layout; trailing
        // ones (after the newest row) are laid out below it, see `trailingStart`.
        var hasher = std.hash.Wyhash.init(0x51C0_77E5);
        const trailing = trailingStart(thread.messages.items.len);
        var in_rows: usize = 0;
        for (cache.extras[0..cache.count]) |extra| {
            if (extra.anchor >= trailing) continue;
            in_rows += 1;
            hasher.update(std.mem.asBytes(&extra.anchor));
            hasher.update(std.mem.asBytes(&extra.kind));
        }
        cache.layout_hash = if (in_rows == 0) 0 else hasher.final();
    }
    return cache.extras[0..cache.count];
}

/// Folded into the transcript layout's variant hash so rows relayout when
/// items appear, vanish or move.
pub fn layoutHash(state: *runtime.AppState) u64 {
    if (state.project_controller.projects.items.len == 0) return 0;
    const thread = state.currentThread();
    if (extrasFor(state, thread).len == 0) return 0;
    // Zero while every item trails the rows: no row relayout.
    return cache.layout_hash;
}

/// Items anchored at or after this message index are "trailing": they sit
/// after the newest committed row (crew opened since, the latest remember)
/// and move as rows commit, so they stay out of the rows' layout.
pub fn trailingStart(messages_len: usize) usize {
    return messages_len -| 1;
}

/// Extra height after the layout row covering `[start, end)`; trailing
/// items are excluded (see `trailingHeight`).
pub fn rowExtrasHeight(state: *runtime.AppState, thread: *const chat_types.ChatThread, start: usize, end: usize) f32 {
    return blockHeight(extrasFor(state, thread), start, @min(end, trailingStart(thread.messages.items.len)));
}

/// Height of the trailing items, laid out after the committed rows like the
/// pending slash command row; changing it never rebuilds the row layout.
pub fn trailingHeight(state: *runtime.AppState, thread: *const chat_types.ChatThread) f32 {
    if (thread.messages.items.len == 0) return 0.0;
    return blockHeight(extrasFor(state, thread), trailingStart(thread.messages.items.len), std.math.maxInt(usize));
}

/// Draws the trailing items from `content_y`; returns the y below them.
pub fn renderTrailing(state: *runtime.AppState, thread: *const chat_types.ChatThread, column: palette.Rect, content_y: f32, clip: palette.Rect, live: bool) f32 {
    const extras = extrasFor(state, thread);
    if (extras.len == 0 or thread.messages.items.len == 0) return content_y;
    const start = trailingStart(thread.messages.items.len);
    const h = blockHeight(extras, start, std.math.maxInt(usize));
    if (h <= 0.0) return content_y;
    renderBlock(state, extras, start, std.math.maxInt(usize), column, content_y + h, clip, live);
    return content_y + h;
}

// ---- R9: open a rule's source message ----------------------------------------------

/// Give up paging/laying out toward a message after this long.
const REVEAL_TIMEOUT_MS: i64 = 15_000;
/// The revealed message stays outlined this long (until the next frame after).
const REVEAL_HIGHLIGHT_MS: i64 = 2_500;

const Reveal = struct {
    pending: bool = false,
    workspace_id: companion_roster.Ref = .{},
    thread_id: companion_roster.Ref = .{},
    message_id: companion_roster.Ref = .{},
    requested_ms: i64 = 0,
    /// Thread (by address) and message index shown, outlined until `until_ms`.
    shown_thread: usize = 0,
    shown_index: usize = 0,
    until_ms: i64 = 0,
};

var reveal: Reveal = .{};

fn nowMs() i64 {
    return @intCast(@divTrunc(profiler.nowNs(), std.time.ns_per_ms));
}

/// Asks the transcript to scroll to and outline one message once its chat
/// shows (a rule's source link). Older pages load until it is found; if it
/// never is, the chat stays open and a notice says so.
pub fn requestReveal(workspace_id: []const u8, thread_id: []const u8, message_id: []const u8) void {
    reveal = .{ .pending = true, .requested_ms = nowMs() };
    reveal.workspace_id.set(workspace_id);
    reveal.thread_id.set(thread_id);
    reveal.message_id.set(message_id);
}

pub fn revealPending() bool {
    return reveal.pending;
}

/// Called by the active transcript each frame with its layout: the scroll
/// offset that centres the requested message, once it is loaded and laid
/// out; null otherwise (nothing pending, another chat, or still paging in).
pub fn revealScrollY(state: *runtime.AppState, thread: *const chat_types.ChatThread, estimated_height: f32, view_h: f32) ?f32 {
    if (!reveal.pending) return null;
    const timed_out = nowMs() - reveal.requested_ms > REVEAL_TIMEOUT_MS;
    const project = state.currentProject();
    if (!reveal.workspace_id.eql(project.id) or !reveal.thread_id.eql(thread.local_thread_id)) {
        // The chat never came up (or the user went elsewhere): drop it quietly.
        if (timed_out) reveal.pending = false;
        return null;
    }
    const index = for (thread.messages.items, 0..) |message, position| {
        if (message.message_id) |id| if (reveal.message_id.eql(id)) break position;
    } else {
        if (thread.persisted_message_offset > 0 and !timed_out) {
            // Not loaded yet: page older history in until it shows up.
            state.requestOlderCurrentThreadMessages();
            state.markDirty();
            return null;
        }
        reveal.pending = false;
        state.setSidebarNotice("Opened the chat. That message is no longer in it.");
        return null;
    };
    const item = revealLayoutItem(thread.transcript_layout_items.items, index) orelse {
        if (timed_out) {
            reveal.pending = false;
            state.setSidebarNotice("Opened the chat. Scroll up to find that message.");
            return null;
        }
        // Loaded but not laid out: ask for the whole history's layout.
        const mutable = state.currentThreadMutable();
        mutable.transcript_layout_requested_height = @max(mutable.transcript_layout_requested_height, estimated_height);
        state.markDirty();
        return null;
    };
    reveal.pending = false;
    reveal.shown_thread = @intFromPtr(thread);
    reveal.shown_index = index;
    reveal.until_ms = nowMs() + REVEAL_HIGHLIGHT_MS;
    const top = estimated_height + item.top;
    // Centre short rows; tall ones start a little below the top edge.
    const margin = theme.scaledUi(24.0);
    return @max(if (item.height + margin * 2.0 < view_h) top - (view_h - item.height) * 0.5 else top - margin, 0.0);
}

/// Layout row covering `message_index` (rows are stored newest first).
fn revealLayoutItem(items: []const chat_types.TranscriptLayoutItem, message_index: usize) ?chat_types.TranscriptLayoutItem {
    for (items) |item| {
        if (message_index >= item.message_index and message_index < item.group_end) return item;
    }
    return null;
}

/// Outlines the revealed message for a moment after `revealScrollY` scrolled to it.
pub fn drawRevealHighlight(state: *runtime.AppState, thread: *const chat_types.ChatThread, column: palette.Rect, scroll_y: f32, estimated_height: f32, clip: palette.Rect) void {
    if (reveal.until_ms == 0 or reveal.shown_thread != @intFromPtr(thread)) return;
    if (nowMs() > reveal.until_ms) {
        reveal.until_ms = 0;
        return;
    }
    const item = revealLayoutItem(thread.transcript_layout_items.items, reveal.shown_index) orelse return;
    const pad = theme.scaledUi(6.0);
    const rect = snap(.{ .x = column.x - pad, .y = column.y - scroll_y + estimated_height + item.top - pad, .w = column.w + pad * 2.0, .h = item.height + pad * 2.0 });
    const fill = theme.withAlpha(theme.accent(), 22);
    const stroke = theme.withAlpha(theme.accent(), 200);
    const width = @max(@round(theme.scaledUi(1.0)), 1.0) * 2.0;
    // Ring as four edges so it stays crisp when clipped.
    roundedClipped(state, rect, fill, theme.scaledUi(10.0), clip);
    rectClipped(state, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = width }, stroke, clip);
    rectClipped(state, .{ .x = rect.x, .y = rect.y + rect.h - width, .w = rect.w, .h = width }, stroke, clip);
    rectClipped(state, .{ .x = rect.x, .y = rect.y, .w = width, .h = rect.h }, stroke, clip);
    rectClipped(state, .{ .x = rect.x + rect.w - width, .y = rect.y, .w = width, .h = rect.h }, stroke, clip);
}

// ---- rendering -------------------------------------------------------------------

// ---- R8 compact live status (main view) -----------------------------------------

/// Thread (by address) whose running turn shows its tool rows; others fold
/// them under the compact status row.
var live_details_thread: usize = 0;

pub fn liveDetailsOpen(thread: *const chat_types.ChatThread) bool {
    return live_details_thread == @intFromPtr(thread);
}

pub fn toggleLiveDetails(thread: *const chat_types.ChatThread) void {
    live_details_thread = if (liveDetailsOpen(thread)) 0 else @intFromPtr(thread);
}

/// Selection over item text drawn this frame.
var text: LineSelection = .{};

/// Called once per workspace pass (with the header hit reset).
pub fn beginFrame(bounds: palette.Rect) void {
    text.beginFrame(bounds);
}

/// Area the Copy / Select all menu stays inside (the transcript).
pub fn setMenuBounds(bounds: palette.Rect) void {
    text.bounds = bounds;
}

/// Draws the items of the row ending at `row_bottom` (content coordinates on
/// screen), whose block takes the bottom `blockHeight` of that row. Items
/// off screen still register their buttons for keyboard focus.
pub fn renderBlock(state: *runtime.AppState, extras: []const Extra, start: usize, end: usize, column: palette.Rect, row_bottom: f32, clip: palette.Rect, live: bool) void {
    var y = row_bottom - blockHeight(extras, start, end);
    for (extras, 0..) |extra, extra_index| {
        if (extra.anchor < start or extra.anchor >= end) continue;
        y += theme.scaledUi(GAP_CSS);
        const rect = snap(.{ .x = column.x, .y = y, .w = @min(column.w, theme.scaledUi(MAX_W_CSS)), .h = height(extra.kind) });
        renderItem(state, extra, extra_index, rect, clip, live);
        y += rect.h;
    }
}

pub fn renderItem(state: *runtime.AppState, extra: Extra, extra_index: usize, rect: palette.Rect, clip: palette.Rect, live: bool) void {
    const visible = rect.y + rect.h > clip.y and rect.y < clip.y + clip.h;
    switch (extra.kind) {
        .crew => renderCrew(state, extra, rect, clip, visible, live),
        .remembered => renderRemembered(state, extra, extra_index, rect, clip, visible, live),
        .approval => renderApproval(state, extra, extra_index, rect, clip, visible, live),
        .self_tool => renderSelfTool(state, extra, extra_index, rect, clip, visible, live),
        .rule => renderRule(state, extra, extra_index, rect, clip, visible, live),
    }
}

/// R9 "📌 Rule saved · <scope> — <text>": a chip that opens the Rules tab.
fn renderRule(state: *runtime.AppState, extra: Extra, extra_index: usize, rect: palette.Rect, clip: palette.Rect, visible: bool, live: bool) void {
    if (state.project_controller.projects.items.len == 0) return;
    const messages = state.currentThread().messages.items;
    if (extra.ref >= messages.len) return;
    const message = messages[extra.ref];
    const call = companion_rules.parseToolRow(true, message.author, message.body, false) orelse return;
    const font = theme.scaledUi(13.0);
    const chip_label = companion_rules_panel.chipLabel(state, call, font, rect.w - theme.scaledUi(28.0));
    const chip = snap(.{ .x = rect.x, .y = rect.y, .w = @min(textWidth(font, chip_label) + theme.scaledUi(28.0), rect.w), .h = rect.h });
    companion_chat_bits.registerHit(.{ .rect = chip, .kind = .rule, .index = extra_index, .live = live, .clip = clip });
    if (!visible) return;
    const hovered = contains(intersect(chip, clip), state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    panelClipped(state, chip, theme.mix(theme.background(), theme.accent(), if (hovered) 0.16 else 0.1), theme.mix(theme.background(), theme.accent(), 0.3), chip.h * 0.5, clip);
    label(state, .{ .x = chip.x + theme.scaledUi(14.0), .y = chip.y + (chip.h - font * 1.4) * 0.5, .w = chip.w - theme.scaledUi(20.0), .h = font * 1.4 }, chip_label, if (hovered) theme.COLOR_WHITE else theme.mix(theme.COLOR_WHITE, theme.COLOR_TEXT_MUTED, 0.2), font, clip);
}

/// R5 "✏️ Updated personality" / "✏️ Renamed to X" / "✅ Setup done": a
/// chip that opens the Memory tab (or Edit for a new look).
fn renderSelfTool(state: *runtime.AppState, extra: Extra, extra_index: usize, rect: palette.Rect, clip: palette.Rect, visible: bool, live: bool) void {
    if (state.project_controller.projects.items.len == 0) return;
    const messages = state.currentThread().messages.items;
    if (extra.ref >= messages.len) return;
    const message = messages[extra.ref];
    const call = composer_mentions.parseSelfTool(true, message.author, message.body, false) orelse return;
    const chip_label = selfToolLabel(state, call);
    const font = theme.scaledUi(13.0);
    const chip = snap(.{ .x = rect.x, .y = rect.y, .w = @min(textWidth(font, chip_label) + theme.scaledUi(28.0), rect.w), .h = rect.h });
    companion_chat_bits.registerHit(.{ .rect = chip, .kind = .self_tool, .index = extra_index, .live = live, .clip = clip });
    if (!visible) return;
    const hovered = contains(intersect(chip, clip), state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    panelClipped(state, chip, theme.mix(theme.background(), theme.accent(), if (hovered) 0.16 else 0.1), theme.mix(theme.background(), theme.accent(), 0.3), chip.h * 0.5, clip);
    label(state, .{ .x = chip.x + theme.scaledUi(14.0), .y = chip.y + (chip.h - font * 1.4) * 0.5, .w = chip.w - theme.scaledUi(20.0), .h = font * 1.4 }, chip_label, if (hovered) theme.COLOR_WHITE else theme.mix(theme.COLOR_WHITE, theme.COLOR_TEXT_MUTED, 0.2), font, clip);
}

pub fn selfToolLabel(state: *runtime.AppState, call: composer_mentions.SelfToolCall) []const u8 {
    const arena = state.palette_frame_text_arena.allocator();
    const name = state.companion_roster.entries[companionIndex(state)].name.slice();
    return switch (call.tool) {
        .soul => "✏️ Updated personality",
        .user => std.fmt.allocPrint(arena, "✏️ Updated what {s} knows about you", .{name}) catch "✏️ Updated what it knows about you",
        .rename => blk: {
            var buf: [96]u8 = undefined;
            break :blk std.fmt.allocPrint(arena, "✏️ Renamed to {s}", .{composer_mentions.unescapeInto(call.name, &buf)}) catch "✏️ Renamed";
        },
        .look => "✏️ Changed look",
        .finish => "✅ Setup done",
    };
}

fn companionIndex(_: *runtime.AppState) usize {
    return @min(cache.companion_index, companion_roster.MAX_COMPANIONS - 1);
}

fn workspaceLabel(state: *runtime.AppState, workspace_id: []const u8) []const u8 {
    for (state.project_controller.projects.items) |*project| {
        if (std.mem.eql(u8, project.id, workspace_id)) return project.label;
    }
    return workspace_id;
}

const Status = struct { label: []const u8, color: [4]f32 };

fn crewStatus(attention: anytype) Status {
    return switch (attention) {
        .running => .{ .label = "working", .color = theme.success() },
        .approval => .{ .label = "needs you", .color = theme.warning() },
        .blocked, .failed => .{ .label = "blocked", .color = theme.danger() },
        .done => .{ .label = "done", .color = theme.accent() },
        .idle => .{ .label = "idle", .color = theme.COLOR_TEXT_SUBTLE },
    };
}

/// The whole card is a button that opens the crew chat.
fn renderCrew(state: *runtime.AppState, extra: Extra, rect: palette.Rect, clip: palette.Rect, visible: bool, live: bool) void {
    const crew = composer_mentions.crewEntries();
    if (extra.ref >= crew.len) return;
    const entry = &crew[extra.ref];
    companion_chat_bits.registerHit(.{ .rect = rect, .kind = .crew, .index = extra.ref, .live = live, .clip = clip });
    if (!visible) return;
    const hovered = contains(intersect(rect, clip), state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    const fill = theme.mix(theme.background(), theme.COLOR_WHITE, if (hovered) 0.08 else 0.05);
    panelClipped(state, rect, fill, theme.mix(theme.background(), theme.accent(), 0.25), rect.h * 0.3, clip);
    const avatar = theme.scaledUi(22.0);
    companion_ui.drawChipAvatar(state, state.companion_roster.entries[companionIndex(state)].appearance(), .{ .x = rect.x + theme.scaledUi(9.0), .y = rect.y + (rect.h - avatar) * 0.5, .w = avatar, .h = avatar }, clip);
    var x = rect.x + theme.scaledUi(9.0) + avatar + theme.scaledUi(8.0);
    const chip_font = theme.scaledUi(11.5);
    const chip_label = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "▤ {s}", .{workspaceLabel(state, entry.workspace_id.slice())}) catch "";
    const chip_w = textWidth(chip_font, chip_label) + theme.scaledUi(14.0);
    const chip_h = theme.scaledUi(20.0);
    const chip_rect = snap(.{ .x = x, .y = rect.y + (rect.h - chip_h) * 0.5, .w = chip_w, .h = chip_h });
    panelClipped(state, chip_rect, theme.mix(theme.background(), theme.COLOR_WHITE, 0.1), theme.mix(theme.background(), theme.COLOR_WHITE, 0.2), chip_h * 0.5, clip);
    label(state, .{ .x = chip_rect.x + theme.scaledUi(7.0), .y = chip_rect.y + (chip_h - chip_font * 1.4) * 0.5, .w = chip_w, .h = chip_font * 1.4 }, chip_label, theme.COLOR_TEXT_MUTED, chip_font, clip);
    x = chip_rect.x + chip_w + theme.scaledUi(8.0);
    const status = crewStatus(entry.attention);
    const status_font = theme.scaledUi(12.0);
    const status_w = textWidth(status_font, status.label);
    const status_x = rect.x + rect.w - theme.scaledUi(12.0) - status_w;
    const dot = theme.scaledUi(8.0);
    const font = theme.scaledUi(13.5);
    label(state, .{ .x = x, .y = rect.y + (rect.h - font * 1.4) * 0.5, .w = @max(status_x - dot - theme.scaledUi(16.0) - x, 0.0), .h = font * 1.4 }, entry.title.slice(), theme.COLOR_WHITE, font, clip);
    roundedClipped(state, .{ .x = status_x - dot - theme.scaledUi(6.0), .y = rect.y + (rect.h - dot) * 0.5, .w = dot, .h = dot }, status.color, dot * 0.5, clip);
    label(state, .{ .x = status_x, .y = rect.y + (rect.h - status_font * 1.4) * 0.5, .w = status_w + 1.0, .h = status_font * 1.4 }, status.label, theme.COLOR_TEXT_MUTED, status_font, clip);
}

/// "🧠 Remembered: topic → text · Undo", or struck-through "Forgotten: …".
fn renderRemembered(state: *runtime.AppState, extra: Extra, extra_index: usize, rect: palette.Rect, clip: palette.Rect, visible: bool, live: bool) void {
    if (state.project_controller.projects.items.len == 0) return;
    const messages = state.currentThread().messages.items;
    if (extra.ref >= messages.len) return;
    const message = messages[extra.ref];
    const remembered = composer_mentions.parseRemembered(true, message.author, message.body, false) orelse return;
    const forgotten = composer_mentions.isForgotten(remembered.memory_id);
    const arena = state.palette_frame_text_arena.allocator();
    var text_buf: [256]u8 = undefined;
    var topic_buf: [64]u8 = undefined;
    const value = composer_mentions.unescapeInto(remembered.text, &text_buf);
    const topic = composer_mentions.unescapeInto(remembered.topic, &topic_buf);
    const content = std.fmt.allocPrint(arena, "{s}{s}{s}", .{ topic, if (topic.len > 0) " → " else "", value }) catch value;
    const font = theme.scaledUi(13.0);
    const undo_label = "Undo";
    const undo_w = textWidth(font, undo_label) + theme.scaledUi(16.0);
    const undo_rect = snap(.{ .x = rect.x + rect.w - undo_w - theme.scaledUi(4.0), .y = rect.y + theme.scaledUi(3.0), .w = undo_w, .h = rect.h - theme.scaledUi(6.0) });
    if (!forgotten) companion_chat_bits.registerHit(.{ .rect = undo_rect, .kind = .undo, .index = extra_index, .live = live, .clip = clip });
    if (!visible) return;
    panelClipped(state, rect, theme.mix(theme.background(), theme.accent(), if (forgotten) 0.04 else 0.1), theme.mix(theme.background(), theme.accent(), 0.3), rect.h * 0.5, clip);
    const prefix = if (forgotten) "Forgotten:" else "🧠 Remembered:";
    const prefix_w = textWidth(font, prefix);
    const text_y = rect.y + (rect.h - font * 1.4) * 0.5;
    var x = rect.x + theme.scaledUi(12.0);
    label(state, .{ .x = x, .y = text_y, .w = prefix_w + 1.0, .h = font * 1.4 }, prefix, theme.COLOR_TEXT_MUTED, font, clip);
    x += prefix_w + theme.scaledUi(6.0);
    const content_right = if (forgotten) rect.x + rect.w - theme.scaledUi(12.0) else undo_rect.x - theme.scaledUi(6.0);
    const content_rect: palette.Rect = .{ .x = x, .y = text_y, .w = @max(content_right - x, 0.0), .h = font * 1.4 };
    selectable(state, blockFor(extra_index, 0), content_rect, content, if (forgotten) theme.COLOR_TEXT_SUBTLE else theme.COLOR_WHITE, font, clip);
    if (forgotten) {
        // Strike-through across the drawn text.
        const w = @min(textWidth(font, content), content_rect.w);
        const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
        rectClipped(state, .{ .x = x, .y = @round(text_y + font * 0.72), .w = w, .h = stroke }, theme.COLOR_TEXT_SUBTLE, clip);
    } else {
        const hovered = contains(intersect(undo_rect, clip), state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
        if (hovered) roundedClipped(state, undo_rect, theme.withAlpha(theme.COLOR_WHITE, 20), undo_rect.h * 0.5, clip);
        label(state, .{ .x = undo_rect.x + theme.scaledUi(8.0), .y = text_y, .w = undo_w, .h = font * 1.4 }, undo_label, theme.accent(), font, clip);
        const stroke = @max(@round(theme.scaledUi(1.0)), 1.0);
        rectClipped(state, .{ .x = undo_rect.x + theme.scaledUi(8.0), .y = @round(text_y + font * 1.25), .w = textWidth(font, undo_label), .h = stroke }, theme.accent(), clip);
    }
}

/// Approval card for a crew chat: title and command line (selectable), then
/// Approve / Deny / Open.
fn renderApproval(state: *runtime.AppState, extra: Extra, extra_index: usize, rect: palette.Rect, clip: palette.Rect, visible: bool, live: bool) void {
    const cards = composer_mentions.cards();
    if (extra.ref >= cards.len) return;
    const card = &cards[extra.ref];
    const pad = theme.scaledUi(14.0);
    const button_h = theme.scaledUi(28.0);
    const by = rect.y + rect.h - pad - button_h;
    var bx = rect.x + pad;
    const actions = [_]struct { kind: companion_chat_bits.HitKind, label: []const u8 }{
        .{ .kind = .approve, .label = "Approve" },
        .{ .kind = .deny, .label = "Deny" },
        .{ .kind = .open_chat, .label = "Open" },
    };
    var button_rects: [actions.len]palette.Rect = undefined;
    for (actions, 0..) |action, index| {
        const bw = textWidth(theme.scaledUi(13.0), action.label) + theme.scaledUi(24.0);
        button_rects[index] = snap(.{ .x = bx, .y = by, .w = bw, .h = button_h });
        companion_chat_bits.registerHit(.{ .rect = button_rects[index], .kind = action.kind, .index = extra_index, .live = live, .clip = clip });
        bx += bw + theme.scaledUi(8.0);
    }
    if (!visible) return;
    panelClipped(state, rect, theme.mix(theme.background(), theme.COLOR_WHITE, 0.04), theme.mix(theme.background(), theme.warning(), 0.5), theme.scaledUi(10.0), clip);
    const arena = state.palette_frame_text_arena.allocator();
    const title_font = theme.scaledUi(12.5);
    const body_font = theme.scaledUi(14.0);
    const dot = theme.scaledUi(7.0);
    var line_y = rect.y + pad;
    roundedClipped(state, .{ .x = rect.x + pad, .y = line_y + (title_font * 1.4 - dot) * 0.5, .w = dot, .h = dot }, theme.warning(), dot * 0.5, clip);
    const title = std.fmt.allocPrint(arena, "Approval · ▤ {s}{s}{s}", .{ workspaceLabel(state, card.workspace_id.slice()), if (card.title.len > 0) " " else "", card.title.slice() }) catch "Approval";
    const inner_x = rect.x + pad + dot + theme.scaledUi(8.0);
    selectable(state, blockFor(extra_index, 0), .{ .x = inner_x, .y = line_y, .w = rect.x + rect.w - pad - inner_x, .h = title_font * 1.4 }, title, theme.COLOR_TEXT_MUTED, title_font, clip);
    line_y += title_font * 1.4 + theme.scaledUi(4.0);
    selectable(state, blockFor(extra_index, 1), .{ .x = rect.x + pad, .y = line_y, .w = rect.w - pad * 2.0, .h = body_font * 1.4 }, card.summary.slice(), theme.COLOR_WHITE, body_font, clip);
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    for (actions, button_rects) |action, button_rect| {
        const hovered = contains(intersect(button_rect, clip), mx, my);
        const primary = action.kind == .approve;
        const base = theme.mix(theme.background(), theme.COLOR_WHITE, 0.08);
        const fill = if (primary) theme.mix(base, theme.accent(), if (hovered) 0.75 else 0.6) else theme.mix(base, theme.COLOR_WHITE, if (hovered) 0.08 else 0.0);
        const border = if (action.kind == .deny) theme.mix(theme.background(), theme.danger(), 0.6) else theme.mix(theme.background(), theme.COLOR_WHITE, 0.18);
        panelClipped(state, button_rect, fill, border, theme.scaledUi(7.0), clip);
        const font = theme.scaledUi(13.0);
        const w = textWidth(font, action.label);
        label(state, .{ .x = button_rect.x + (button_rect.w - w) * 0.5, .y = button_rect.y + (button_rect.h - font * 1.4) * 0.5, .w = w + 1.0, .h = font * 1.4 }, action.label, if (action.kind == .deny) theme.danger() else theme.COLOR_WHITE, font, clip);
    }
}

fn blockFor(extra_index: usize, line: u32) u32 {
    return @as(u32, @intCast(extra_index)) * 4 + line + 1;
}

// ---- actions ---------------------------------------------------------------------

/// Runs an item button from the chat's hit chain.
pub fn activate(state: *runtime.AppState, kind: companion_chat_bits.HitKind, index: usize) void {
    switch (kind) {
        .crew => {
            const crew = composer_mentions.crewEntries();
            if (index >= crew.len) return;
            const resolved = state.projectThreadIndexByLocalId(crew[index].workspace_id.slice(), crew[index].thread_id.slice()) orelse {
                state.setSidebarNotice("That chat is no longer available.");
                return;
            };
            state.selectThreadForProject(resolved.project_index, resolved.thread_index);
        },
        .undo => {
            if (index >= cache.count or cache.extras[index].kind != .remembered or state.project_controller.projects.items.len == 0) return;
            const messages = state.currentThread().messages.items;
            const ref = cache.extras[index].ref;
            if (ref >= messages.len) return;
            const remembered = composer_mentions.parseRemembered(true, messages[ref].author, messages[ref].body, false) orelse return;
            composer_mentions.undoRemember(state, state.companion_roster.entries[companionIndex(state)].id.slice(), remembered.memory_id);
        },
        .approve, .deny, .open_chat => {
            if (index >= cache.count or cache.extras[index].kind != .approval) return;
            const action: composer_mentions.CardAction = switch (kind) {
                .approve => .approve,
                .deny => .deny,
                else => .open,
            };
            composer_mentions.runCardAction(state, cache.extras[index].ref, action);
        },
        .live_status => if (state.project_controller.projects.items.len > 0) toggleLiveDetails(state.currentThread()),
        .rule => {
            companion_ui.openFullView(state, companionIndex(state), .rules);
            companion_rules_panel.showRules(state);
        },
        .self_tool => {
            if (index >= cache.count or cache.extras[index].kind != .self_tool or state.project_controller.projects.items.len == 0) return;
            const messages = state.currentThread().messages.items;
            const ref = cache.extras[index].ref;
            if (ref >= messages.len) return;
            const call = composer_mentions.parseSelfTool(true, messages[ref].author, messages[ref].body, false) orelse return;
            // A new look opens Edit; everything else is in the Memory tab.
            if (call.tool == .look) {
                companion_ui.openEditSheet(state);
            } else {
                companion_ui.openFullView(state, companionIndex(state), .memory);
                state.requestCompanionReads();
            }
        },
        else => {},
    }
    state.markDirty();
}

// ---- input (selection) ------------------------------------------------------------

/// Keeps pointer input away from transcript items while a composer popover
/// or menu floats over them.
fn overlayOpen(state: *runtime.AppState) bool {
    const composer = &state.composer_controller;
    return state.hasActiveFileSearch() or state.slashCommandPickerActive() or composer.model_picker.isOpen() or
        composer.directory_picker.isOpen() or composer.runtime_picker.isOpen() or composer.run_config_open;
}

pub fn handleMouseButton(state: *runtime.AppState, x: f32, y: f32, button: u8, down: bool, clicks: u8) bool {
    if (!text.ownsPointer() and (text.line_count == 0 or overlayOpen(state))) return false;
    return text.handleMouseButton(state, x, y, button, down, clicks);
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32, left_down: bool) bool {
    if (!left_down) text.dragging = false;
    return text.dragTo(state, x, y);
}

pub fn handleKey(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down) return false;
    return text.handleKey(state, event);
}

pub fn systemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (!text.ownsPointer() and overlayOpen(state)) return null;
    return text.systemCursorAt(x, y);
}

pub fn drawMenu(state: *runtime.AppState) void {
    text.drawMenu(state);
}

// ---- drawing helpers ---------------------------------------------------------------

fn selectable(state: *runtime.AppState, block: u32, rect: palette.Rect, value: []const u8, value_color: [4]f32, font: f32, clip: palette.Rect) void {
    if (rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    text.recordLine(state, block, snap(rect), value, font, intersect(rect, clip));
    label(state, rect, value, value_color, font, clip);
}

fn label(state: *runtime.AppState, rect: palette.Rect, value: []const u8, value_color: [4]f32, font: f32, clip: palette.Rect) void {
    if (rect.y + rect.h <= clip.y or rect.y >= clip.y + clip.h) return;
    const owned = state.palette_frame_text_arena.allocator().dupe(u8, value) catch return;
    state.palette_overlay_batch.roleText(state.allocator, snap(rect), owned, color(value_color), font, .ui, null, intersect(rect, clip)) catch {};
}

fn panelClipped(state: *runtime.AppState, rect: palette.Rect, fill: [4]f32, border: [4]f32, radius: f32, clip: palette.Rect) void {
    const clipped = intersect(rect, clip);
    if (clipped.w <= 0.0 or clipped.h <= 0.0) return;
    if (clipped.h < rect.h or clipped.w < rect.w) {
        roundedClipped(state, rect, fill, radius, clip);
        return;
    }
    state.palette_overlay_batch.panel(state.allocator, rect, color(fill), color(border), radius, @max(@round(theme.scaledUi(1.0)), 1.0)) catch {};
}

fn roundedClipped(state: *runtime.AppState, rect: palette.Rect, value: [4]f32, radius: f32, clip: palette.Rect) void {
    state.palette_overlay_batch.roundedRectClipped(state.allocator, rect, color(value), radius, clip) catch {};
}

fn rectClipped(state: *runtime.AppState, rect: palette.Rect, value: [4]f32, clip: palette.Rect) void {
    state.palette_overlay_batch.rectClipped(state.allocator, snap(rect), color(value), clip) catch {};
}

fn textWidth(font: f32, value: []const u8) f32 {
    return text_measure.textWidth(.ui, font, value);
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

// ---- tests ------------------------------------------------------------------------

const testing = std.testing;

const TestMessage = struct {
    role: @import("../db/types.zig").ChatRole,
    author: []const u8,
    body: []const u8,
    tool_call_status: ?@import("headless").provider_types.ToolCallStatus = null,
    updated_at_ms: ?i64 = null,
};

test "companion transcript items anchor after remember rows and at crew and approval times" {
    composer_mentions.reset();
    defer composer_mentions.reset();
    const messages = [_]TestMessage{
        .{ .role = .user, .author = "You", .body = "Get 0.4 out", .updated_at_ms = 100 },
        .{ .role = .assistant, .author = "Juniper", .body = "On it.", .updated_at_ms = 200 },
        .{ .role = .system, .author = "verde · remember", .body = "{\"text\":\"ships from release/0.4\",\"topic\":\"release\"}\n{\"memory_id\":\"a1b2c3d4e5f60718\"}", .updated_at_ms = 300 },
        .{ .role = .assistant, .author = "Juniper", .body = "Crew started.", .updated_at_ms = 500 },
    };
    composer_mentions.applyCrewJson(testing.allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"t1","title":"Fix CI","attention":"approval","created_at_ms":250,"updated_at_ms":900},
        \\{"companion_id":"cmp_other","workspace_id":"ws","thread_id":"t9","title":"Not ours","updated_at_ms":250}]}
    );
    composer_mentions.applyCardsJson(testing.allocator,
        \\{"cards":[{"kind":"approval","id":"c1","companion_id":"cmp_j","thread_id":"t1","workspace_id":"ws","turn_id":"tu","call_id":"ca","created_at_ms":600},
        \\{"kind":"approval","id":"c2","companion_id":"cmp_j","thread_id":"thr_j","created_at_ms":600}]}
    );
    var out: [MAX_EXTRAS]Extra = undefined;
    const count = buildExtras(&messages, "cmp_j", "thr_j", composer_mentions.crewEntries(), composer_mentions.cards(), &out);
    try testing.expectEqual(@as(usize, 3), count);
    // Crew opened at 250: after the 200 row.
    try testing.expectEqual(Kind.crew, out[0].kind);
    try testing.expectEqual(@as(usize, 1), out[0].anchor);
    // Remembered right after its tool row.
    try testing.expectEqual(Kind.remembered, out[1].kind);
    try testing.expectEqual(@as(usize, 2), out[1].anchor);
    // Crew approval at 600 follows the newest row; the thread's own approval is skipped.
    try testing.expectEqual(Kind.approval, out[2].kind);
    try testing.expectEqual(@as(usize, 3), out[2].anchor);
    try testing.expectEqual(@as(usize, 0), out[2].ref);
    // Layout rows grow by their items' block.
    try testing.expect(blockHeight(out[0..count], 1, 2) > height(.crew));
    try testing.expectEqual(@as(f32, 0.0), blockHeight(out[0..count], 0, 1));
    try testing.expectEqual(@as(usize, 0), anchorForTime(&messages, 50));
    try testing.expectEqual(@as(usize, 3), anchorForTime(&messages, 0));
}

test "companion transcript items: buttons dispatch, text is selectable, keyboard reaches them" {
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
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    state.project_controller.selected_index = 0;
    const thread = state.currentThreadMutable();
    try state.appendProjectedMessageToThread(thread, .system, "verde · remember", "{\"text\":\"ships from release/0.4\",\"topic\":\"release\"}\n{\"memory_id\":\"a1b2c3d4e5f60718\"}", null, &.{});
    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    roster.entries[0].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    roster.entries[0].thread_id.set(thread.local_thread_id);
    composer_mentions.applyCardsJson(allocator,
        \\{"cards":[{"kind":"approval","id":"c1","companion_id":"cmp_j","title":"Fix CI flake","summary":"Run mise run headless-test","thread_id":"t1","workspace_id":"ws","turn_id":"tu","call_id":"ca","created_at_ms":600}]}
    );
    try testing.expect(companionForThread(&state, thread) != null);
    const extras = extrasFor(&state, thread);
    try testing.expectEqual(@as(usize, 2), extras.len);

    const column: palette.Rect = .{ .x = 300, .y = 0, .w = 700, .h = 800 };
    const clip = column;
    companion_chat_bits.resetHits();
    beginFrame(column);
    renderBlock(&state, extras, 0, 1, column, 400.0, clip, true);
    // Remembered text and the approval's title and command are selectable.
    try testing.expectEqual(@as(usize, 3), text.line_count);
    try testing.expectEqualStrings("release → ships from release/0.4", text.lines[0].value());
    try testing.expectEqualStrings("Run mise run headless-test", text.lines[2].value());
    const box = text.lines[2].box();
    try testing.expectEqual(@as(?palette.platform.CursorShape, .text), systemCursorAt(&state, box.x + 2.0, box.y + 2.0));
    try testing.expect(handleMouseButton(&state, box.x + 2.0, box.y + 2.0, 1, true, 3));
    const copied = (try text.selectedTextAlloc(allocator)) orelse return error.TestExpectedEqual;
    defer allocator.free(copied);
    try testing.expectEqualStrings("Run mise run headless-test", copied);

    // Undo, Approve, Deny, Open are pointer targets and keyboard stops.
    const hits = companion_chat_bits.chipHits();
    try testing.expectEqual(@as(usize, 4), hits.len);
    try testing.expectEqual(companion_chat_bits.HitKind.undo, hits[0].kind);
    try testing.expect(companion_chat_bits.wantsPointerAt(hits[1].rect.x + 2.0, hits[1].rect.y + 2.0));

    // Click Approve.
    try testing.expect(companion_chat_bits.handleMouseButton(&state, hits[1].rect.x + 2.0, hits[1].rect.y + 2.0));
    var captured = composer_mentions.capturedRequests();
    try testing.expectEqualStrings(composer_mentions.METHOD_APPROVE, captured[captured.len - 1].method);
    try testing.expectEqualStrings("{\"turn_id\":\"tu\",\"call_id\":\"ca\",\"decision\":\"approve\"}", captured[captured.len - 1].paramsJson());

    // Keyboard: F6 from the composer lands on Undo; Enter undoes.
    state.composer_controller.focused = true;
    var f6: palette.event.KeyEvent = .{ .key = .f6 };
    try testing.expect(companion_chat_bits.handleKeyDown(&state, &f6));
    try testing.expectEqual(companion_chat_bits.HitKind.undo, companion_chat_bits.keyboardFocus().?.kind);
    var enter: palette.event.KeyEvent = .{ .key = .@"return" };
    try testing.expect(companion_chat_bits.handleKeyDown(&state, &enter));
    captured = composer_mentions.capturedRequests();
    try testing.expectEqualStrings(composer_mentions.METHOD_MEMORY_UNDO, captured[captured.len - 1].method);
    try testing.expect(composer_mentions.isForgotten("a1b2c3d4e5f60718"));

    // Forgotten: no Undo stop any more.
    companion_chat_bits.resetHits();
    beginFrame(column);
    renderBlock(&state, extrasFor(&state, thread), 0, 1, column, 400.0, clip, true);
    for (companion_chat_bits.chipHits()) |hit| try testing.expect(hit.kind != .undo);
}

test "self tool rows get their chip right after them" {
    composer_mentions.reset();
    defer composer_mentions.reset();
    const messages = [_]TestMessage{
        .{ .role = .assistant, .author = "Juniper", .body = "Nice to meet you." },
        .{ .role = .system, .author = "verde · update_soul", .body = "{\"append\":\"calm and concise\"}" },
        .{ .role = .system, .author = "verde · finish_setup", .body = "{\"summary\":\"done\"}", .tool_call_status = .failed },
    };
    var out: [MAX_EXTRAS]Extra = undefined;
    const count = buildExtras(&messages, "cmp_j", "thr_j", &.{}, &.{}, &out);
    // The failed finish_setup call gets no chip.
    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqual(Kind.self_tool, out[0].kind);
    try testing.expectEqual(@as(usize, 1), out[0].anchor);
}

test "companion composer: no project chip, Message <Name> placeholder, brain changes saved to the companion" {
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
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    state.project_controller.selected_index = 0;
    const thread = state.currentThreadMutable();
    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    roster.entries[0].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    roster.entries[0].thread_id.set(thread.local_thread_id);

    state.syncPaletteComposerControls();
    try testing.expectEqual(false, state.composer_controller.composer.showDirectoryToggle());
    try testing.expectEqualStrings("Message Juniper… (@ a workspace, chat or companion)", state.composer_controller.composer.placeholder_buffer.items);

    // A composer change of effort and Fast on a Codex companion thread.
    thread.provider = .codex;
    thread.reasoning_effort = .high;
    thread.fast_mode = .on;
    state.persistCompanionThreadBrain(companion_roster.HOME_WORKSPACE_ID, thread);
    try testing.expectEqualStrings("high", roster.entries[0].effort.slice());
    try testing.expectEqualStrings("fast", roster.entries[0].speed.slice());
    // The update went straight out (the sync pumps at once).
    const params = if (state.companion_sync.job) |job| job.params_json else state.companion_sync.queue[0].params_json;
    try testing.expect(std.mem.indexOf(u8, params, "\"effort\":\"high\"") != null);
    try testing.expect(std.mem.indexOf(u8, params, "\"speed\":\"fast\"") != null);
    // Unchanged: nothing more is sent.
    const before = state.companion_sync.queue_len;
    state.persistCompanionThreadBrain(companion_roster.HOME_WORKSPACE_ID, thread);
    try testing.expectEqual(before, state.companion_sync.queue_len);
}

test "trailing items stay out of the row layout hash; earlier ones shape it" {
    composer_mentions.reset();
    defer composer_mentions.reset();
    const messages = [_]TestMessage{
        .{ .role = .user, .author = "You", .body = "Go", .updated_at_ms = 100 },
        .{ .role = .assistant, .author = "Juniper", .body = "On it.", .updated_at_ms = 200 },
    };
    // A crew chat opened after the newest row: trailing.
    composer_mentions.applyCrewJson(testing.allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"t1","title":"Fix CI","created_at_ms":900,"updated_at_ms":900}]}
    );
    var out: [MAX_EXTRAS]Extra = undefined;
    const count = buildExtras(&messages, "cmp_j", "thr_j", composer_mentions.crewEntries(), composer_mentions.cards(), &out);
    try testing.expectEqual(@as(usize, 1), count);
    try testing.expectEqual(@as(usize, 1), out[0].anchor);
    try testing.expect(out[0].anchor >= trailingStart(messages.len));
    // It adds no height to the newest row; it is the trailing block.
    try testing.expectEqual(@as(f32, 0.0), blockHeight(out[0..count], 0, @min(messages.len, trailingStart(messages.len))));
    try testing.expect(blockHeight(out[0..count], trailingStart(messages.len), std.math.maxInt(usize)) > 0.0);
}

test "a trailing item appearing or moving leaves the transcript layout hash alone" {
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
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    state.project_controller.selected_index = 0;
    const thread = state.currentThreadMutable();
    try state.appendProjectedMessageToThread(thread, .user, "You", "Go", null, &.{});
    try state.appendProjectedMessageToThread(thread, .assistant, "Juniper", "On it.", null, &.{});
    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    roster.entries[0].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    roster.entries[0].thread_id.set(thread.local_thread_id);

    try testing.expectEqual(@as(u64, 0), layoutHash(&state));
    // A crew chat opens after the newest row: it trails, so no relayout.
    composer_mentions.applyCrewJson(allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"t1","title":"Fix CI","attention":"running","updated_at_ms":900}]}
    );
    try testing.expectEqual(@as(usize, 1), extrasFor(&state, thread).len);
    try testing.expectEqual(@as(u64, 0), layoutHash(&state));
    try testing.expect(trailingHeight(&state, thread) > 0.0);
    try testing.expectEqual(@as(f32, 0.0), rowExtrasHeight(&state, thread, 0, thread.messages.items.len));
    // Its status changes (and it stays after the newest row): still no relayout.
    composer_mentions.applyCrewJson(allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"t1","title":"Fix CI","attention":"done","updated_at_ms":950}]}
    );
    try testing.expectEqual(@as(u64, 0), layoutHash(&state));
}

test "R8: remembered and self-tool chips stay at their tool row through later turns" {
    composer_mentions.reset();
    defer composer_mentions.reset();
    const messages = [_]TestMessage{
        .{ .role = .user, .author = "You", .body = "Remember the release branch", .updated_at_ms = 100 },
        .{ .role = .assistant, .author = "Juniper", .body = "Sure.", .updated_at_ms = 110 },
        .{ .role = .system, .author = "verde · remember", .body = "{\"text\":\"release/0.4\"}\n{\"memory_id\":\"a1b2c3d4e5f60718\"}", .updated_at_ms = 120 },
        .{ .role = .system, .author = "verde · update_user", .body = "{\"append\":\"likes short answers\"}", .updated_at_ms = 130 },
        .{ .role = .assistant, .author = "Juniper", .body = "Saved.", .updated_at_ms = 140 },
        .{ .role = .user, .author = "You", .body = "Next task", .updated_at_ms = 500 },
        .{ .role = .assistant, .author = "Juniper", .body = "On it.", .updated_at_ms = 510 },
    };
    var out: [MAX_EXTRAS]Extra = undefined;
    const count = buildExtras(&messages, "cmp_j", "thr_j", &.{}, &.{}, &out);
    try testing.expectEqual(@as(usize, 2), count);
    // Each chip at its own tool row, in event order, not at the bottom.
    try testing.expectEqual(Kind.remembered, out[0].kind);
    try testing.expectEqual(@as(usize, 2), out[0].anchor);
    try testing.expectEqual(Kind.self_tool, out[1].kind);
    try testing.expectEqual(@as(usize, 3), out[1].anchor);
    for (out[0..count]) |extra| try testing.expect(extra.anchor < trailingStart(messages.len));
    // The same rows with the later turn still streaming (fewer committed rows) anchor identically.
    const streaming = buildExtras(messages[0..5], "cmp_j", "thr_j", &.{}, &.{}, &out);
    try testing.expectEqual(@as(usize, 2), streaming);
    try testing.expectEqual(@as(usize, 2), out[0].anchor);
    try testing.expectEqual(@as(usize, 3), out[1].anchor);
}

test "companion transcript R9 rule chips anchor at their tool rows, before timed cards" {
    composer_mentions.reset();
    defer composer_mentions.reset();
    const messages = [_]TestMessage{
        .{ .role = .user, .author = "You", .body = "For Richetech: manual checks only, no watch or crew link", .updated_at_ms = 100 },
        .{ .role = .system, .author = "verde · add_rule", .body = "{\"scope\":\"workspace\",\"workspace_id\":\"ws_rt\",\"text\":\"manual checks only (update_soul later)\"}", .updated_at_ms = 200 },
        .{ .role = .system, .author = "verde · remove_rule", .body = "{\"id\":\"rule_1\"}", .tool_call_status = .failed, .updated_at_ms = 250 },
        .{ .role = .assistant, .author = "Juniper", .body = "Saved: manual checks only.", .updated_at_ms = 300 },
    };
    composer_mentions.applyCardsJson(testing.allocator,
        \\{"cards":[{"kind":"approval","id":"c1","companion_id":"cmp_j","thread_id":"t1","workspace_id":"ws","turn_id":"tu","call_id":"ca","created_at_ms":220}]}
    );
    var out: [MAX_EXTRAS]Extra = undefined;
    const count = buildExtras(&messages, "cmp_j", "thr_j", composer_mentions.crewEntries(), composer_mentions.cards(), &out);
    try testing.expectEqual(@as(usize, 2), count);
    // The rule chip follows its own row (not a self-tool chip), the failed removal has none.
    try testing.expectEqual(Kind.rule, out[0].kind);
    try testing.expectEqual(@as(usize, 1), out[0].anchor);
    try testing.expectEqual(@as(usize, 1), out[0].ref);
    try testing.expectEqual(Kind.approval, out[1].kind);
    try testing.expectEqual(@as(usize, 1), out[1].anchor);
    try testing.expectEqual(height(.remembered), height(.rule));
}
