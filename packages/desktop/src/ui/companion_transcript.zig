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
//!   `update_rule` / `remove_rule` tool row.
//!
//! R10: every self-change chip (self tools, rules, and the Remembered
//! chip's label) opens a "what changed" popover over the transcript
//! (`companion_change_detail`); the chip's old action is a button in it.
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
const wrapped_lines = @import("wrapped_lines.zig");
const companion_ui = @import("companion.zig");
const companion_chat_bits = @import("companion_chat_bits.zig");
const companion_rules_panel = @import("companion_rules_panel.zig");
const companion_rules = @import("../state/companion_rules.zig");
const companion_change_detail = @import("companion_change_detail.zig");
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

/// Lines a crew approval shows of its request.
const APPROVAL_LINES: usize = 3;
const APPROVAL_LINE_H_CSS: f32 = 20.0;

/// Room for the request's lines. Without the width: only a short single line
/// is known to need one.
fn itemHeight(extra: Extra) f32 {
    const base = height(extra.kind);
    const cards = composer_mentions.cards();
    if (extra.kind != .approval or extra.ref >= cards.len) return base;
    const summary = cards[extra.ref].summary.slice();
    if (summary.len <= 60 and std.mem.indexOfScalar(u8, summary, '\n') == null) return base;
    return base + theme.scaledUi(APPROVAL_LINE_H_CSS) * @as(f32, APPROVAL_LINES - 1);
}

pub fn height(kind: Kind) f32 {
    return theme.scaledUi(switch (kind) {
        .crew => CREW_H_CSS,
        .remembered, .self_tool, .rule => REMEMBERED_H_CSS,
        .approval => APPROVAL_H_CSS,
    });
}

// ---- building ---------------------------------------------------------------------

/// Message index whose row a timed item follows: the last message updated
/// at or before `time` (untimed non-user rows inside that same turn take
/// their predecessor's time, but untimed user prompts never pull older items
/// across a new turn boundary), the first row for anything older, the last
/// for anything newer or untimed.
pub fn anchorForTime(messages: anytype, time: i64) usize {
    if (messages.len == 0) return 0;
    if (time <= 0) return messages.len - 1;
    var anchor: ?usize = null;
    var any_time = false;
    var can_extend_untimed = false;
    for (messages, 0..) |message, index| {
        const at = message.updated_at_ms orelse {
            if (message.role == .user) {
                // A fresh user prompt starts a new turn; never drag older
                // timed cards past it while its timestamp is pending.
                can_extend_untimed = false;
            } else if (can_extend_untimed and anchor != null and anchor.? + 1 == index) {
                anchor = index;
            }
            continue;
        };
        any_time = true;
        if (at <= time) {
            anchor = index;
            can_extend_untimed = true;
        } else {
            break;
        }
    }
    if (!any_time) return messages.len - 1;
    return anchor orelse 0;
}

fn openChatAnchor(messages: anytype, thread_id: []const u8) ?usize {
    if (thread_id.len == 0) return null;
    for (messages, 0..) |message, index| {
        const failed = if (message.tool_call_status) |status| status == .failed else false;
        if (composer_mentions.openChatMatchesThread(message.role == .system, message.author, message.body, failed, thread_id)) {
            return index;
        }
    }
    return null;
}

fn firstTimedMessageMs(messages: anytype) ?i64 {
    for (messages) |message| {
        if (message.updated_at_ms) |at| return at;
    }
    return null;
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
    return buildExtrasWithOffset(messages, 0, companion_id, companion_thread_id, crew, cards, out);
}

/// Like `buildExtras`, also accounting for unloaded older history pages
/// (`persisted_message_offset > 0`) so crew cards created in older unloaded
/// turns stay on their own page instead of jumping onto a newer turn.
pub fn buildExtrasWithOffset(
    messages: anytype,
    persisted_message_offset: usize,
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
    const first_timed_ms = firstTimedMessageMs(messages);
    for (crew, 0..) |*entry, index| {
        if (count == out.len) break;
        if (!entry.companion_id.eql(companion_id)) continue;
        // Finished links remain in Crew history rather than accumulating at
        // the conversation tail when their original timestamps are unknown.
        if (entry.attention == .done or entry.attention == .idle) continue;
        const time = composer_mentions.crewStartedAt(entry);
        const anchor = if (openChatAnchor(messages, entry.thread_id.slice())) |tool_anchor|
            tool_anchor
        else blk: {
            // Older unloaded history owns crew chats created before this page;
            // keep them in Needs you / Crew until the user pages back to them.
            if (persisted_message_offset > 0 and time > 0) {
                if (first_timed_ms) |first_ms| {
                    if (time < first_ms) continue;
                }
            }
            break :blk anchorForTime(messages, time);
        };
        out[count] = .{ .anchor = anchor, .kind = .crew, .time = time, .ref = index };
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
        total += theme.scaledUi(GAP_CSS) + itemHeight(extra);
    }
    return total;
}

// ---- per-thread cache ----------------------------------------------------------------

const Cache = struct {
    thread: usize = 0,
    messages_len: usize = 0,
    messages_sig: u64 = 0,
    persisted_offset: usize = 0,
    revision: u64 = std.math.maxInt(u64),
    companion_index: usize = 0,
    extras: [MAX_EXTRAS]Extra = undefined,
    count: usize = 0,
    /// Hash of anchors and kinds: what the layout depends on.
    layout_hash: u64 = 0,
};

var cache: Cache = .{};

fn messagesSignature(messages: []const chat_types.ChatMessage) u64 {
    var hasher = std.hash.Wyhash.init(0x7A1E_51A9);
    for (messages) |message| {
        const role_tag: u8 = @backingInt(message.role);
        const status_tag: u8 = if (message.tool_call_status) |status| @backingInt(status) + 1 else 0;
        const has_time: u8 = @intFromBool(message.updated_at_ms != null);
        const ts: i64 = message.updated_at_ms orelse 0;
        hasher.update(&.{ role_tag, status_tag, has_time });
        hasher.update(std.mem.asBytes(&ts));
    }
    return hasher.final();
}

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
/// thread, message content/timestamps, paging offset and data revision).
pub fn extrasFor(state: *runtime.AppState, thread: *const chat_types.ChatThread) []const Extra {
    const index = companionForThread(state, thread) orelse return &.{};
    const companion = &state.companion_roster.entries[index];
    const key_thread = @intFromPtr(thread);
    const revision = composer_mentions.extrasRevision();
    const messages_sig = messagesSignature(thread.messages.items);
    if (cache.thread != key_thread or
        cache.messages_len != thread.messages.items.len or
        cache.messages_sig != messages_sig or
        cache.persisted_offset != thread.persisted_message_offset or
        cache.revision != revision or
        cache.companion_index != index)
    {
        cache.thread = key_thread;
        cache.messages_len = thread.messages.items.len;
        cache.messages_sig = messages_sig;
        cache.persisted_offset = thread.persisted_message_offset;
        cache.revision = revision;
        cache.companion_index = index;
        cache.count = buildExtrasWithOffset(
            thread.messages.items,
            thread.persisted_message_offset,
            companion.id.slice(),
            companion.thread_id.slice(),
            composer_mentions.crewEntries(),
            composer_mentions.cards(),
            &cache.extras,
        );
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
            hasher.update(std.mem.asBytes(&itemHeight(extra)));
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
    companion_change_detail.beginFrame();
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
        const rect = snap(.{ .x = column.x, .y = y, .w = @min(column.w, theme.scaledUi(MAX_W_CSS)), .h = itemHeight(extra) });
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

/// R9 "📌 Rule saved · <scope> — <text>": a chip that shows what changed (R10).
fn renderRule(state: *runtime.AppState, extra: Extra, extra_index: usize, rect: palette.Rect, clip: palette.Rect, visible: bool, live: bool) void {
    if (state.project_controller.projects.items.len == 0) return;
    const messages = state.currentThread().messages.items;
    if (extra.ref >= messages.len) return;
    const message = messages[extra.ref];
    const call = companion_rules.parseToolRow(true, message.author, message.body, false) orelse return;
    const font = theme.scaledUi(13.0);
    const chip_label = companion_rules_panel.chipLabel(state, call, font, rect.w - theme.scaledUi(28.0));
    const chip = chipRect(rect, chip_label);
    companion_chat_bits.registerHit(.{ .rect = chip, .kind = .rule, .index = extra_index, .live = live, .clip = clip });
    if (!visible) return;
    const hovered = pointerOver(state, chip, clip);
    companion_change_detail.chipHint(state, chip, hovered, .rule, extra_index);
    const lit = hovered or companion_change_detail.isOpenFor(.rule, extra_index);
    drawChip(state, chip, chip_label, hovered, lit, clip);
}

/// A one-line chip's pill inside `rect`, as wide as its label.
pub fn chipRect(rect: palette.Rect, chip_label: []const u8) palette.Rect {
    return snap(.{ .x = rect.x, .y = rect.y, .w = @min(textWidth(theme.scaledUi(13.0), chip_label) + theme.scaledUi(28.0), rect.w), .h = rect.h });
}

pub fn drawChip(state: *runtime.AppState, chip: palette.Rect, chip_label: []const u8, hovered: bool, lit: bool, clip: palette.Rect) void {
    const font = theme.scaledUi(13.0);
    panelClipped(state, chip, theme.mix(theme.background(), theme.accent(), if (hovered or lit) 0.16 else 0.1), theme.mix(theme.background(), theme.accent(), 0.3), chip.h * 0.5, clip);
    label(state, .{ .x = chip.x + theme.scaledUi(14.0), .y = chip.y + (chip.h - font * 1.4) * 0.5, .w = chip.w - theme.scaledUi(20.0), .h = font * 1.4 }, chip_label, if (hovered) theme.COLOR_WHITE else theme.mix(theme.COLOR_WHITE, theme.COLOR_TEXT_MUTED, 0.2), font, clip);
}

pub fn pointerOver(state: *const runtime.AppState, chip: palette.Rect, clip: palette.Rect) bool {
    return contains(intersect(chip, clip), state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
}

/// R5 "✏️ Updated personality" / "✏️ Renamed to X" / "✅ Setup done": a
/// chip that shows what changed (R10); "Setup done" opens the Memory tab.
fn renderSelfTool(state: *runtime.AppState, extra: Extra, extra_index: usize, rect: palette.Rect, clip: palette.Rect, visible: bool, live: bool) void {
    if (state.project_controller.projects.items.len == 0) return;
    const messages = state.currentThread().messages.items;
    if (extra.ref >= messages.len) return;
    const message = messages[extra.ref];
    const call = composer_mentions.parseSelfTool(true, message.author, message.body, false) orelse return;
    const chip_label = selfToolLabel(state, call);
    const chip = chipRect(rect, chip_label);
    companion_chat_bits.registerHit(.{ .rect = chip, .kind = .self_tool, .index = extra_index, .live = live, .clip = clip });
    if (!visible) return;
    const hovered = pointerOver(state, chip, clip);
    if (call.tool != .finish) companion_change_detail.chipHint(state, chip, hovered, .self_tool, extra_index);
    const lit = hovered or companion_change_detail.isOpenFor(.self_tool, extra_index);
    drawChip(state, chip, chip_label, hovered, lit, clip);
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
        .forget => "🧹 Forgot a memory",
        .autonomy => "✏️ Changed autonomy",
        .scope => "✏️ Changed where it works",
        .create_skill, .update_skill, .remove_skill => blk: {
            const verb = switch (call.tool) {
                .create_skill => "Created",
                .remove_skill => "Removed",
                else => "Updated",
            };
            var buf: [96]u8 = undefined;
            const skill = composer_mentions.unescapeInto(call.name, &buf);
            if (skill.len == 0) break :blk std.fmt.allocPrint(arena, "🧩 {s} a skill", .{verb}) catch "🧩 Changed a skill";
            break :blk std.fmt.allocPrint(arena, "🧩 {s} skill: {s}", .{ verb, skill }) catch "🧩 Changed a skill";
        },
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
    const fill = if (hovered) theme.ui.surfaceControlHover() else theme.ui.surfaceControl();
    panelClipped(state, rect, fill, if (hovered) theme.ui.borderControlHover() else theme.ui.borderSubtle(), theme.scaledUi(theme.ui.RADIUS_MD), clip);
    const avatar = theme.scaledUi(22.0);
    companion_ui.drawChipAvatar(state, state.companion_roster.entries[companionIndex(state)].appearance(), .{ .x = rect.x + theme.scaledUi(9.0), .y = rect.y + (rect.h - avatar) * 0.5, .w = avatar, .h = avatar }, clip);
    var x = rect.x + theme.scaledUi(9.0) + avatar + theme.scaledUi(8.0);
    const chip_font = theme.scaledUi(11.5);
    const chip_label = std.fmt.allocPrint(state.palette_frame_text_arena.allocator(), "▤ {s}", .{if (!entry.host_label.isEmpty()) entry.host_label.slice() else workspaceLabel(state, entry.workspace_id.slice())}) catch "";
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
    const prefix = if (forgotten) "Forgotten:" else "🧠 Remembered:";
    const prefix_w = textWidth(font, prefix);
    // R10: the label is the chip's "what changed" button (the text stays selectable).
    const change_rect = snap(.{ .x = rect.x + theme.scaledUi(3.0), .y = rect.y + theme.scaledUi(3.0), .w = prefix_w + theme.scaledUi(18.0), .h = rect.h - theme.scaledUi(6.0) });
    companion_chat_bits.registerHit(.{ .rect = change_rect, .kind = .change, .index = extra_index, .live = live, .clip = clip });
    if (!forgotten) companion_chat_bits.registerHit(.{ .rect = undo_rect, .kind = .undo, .index = extra_index, .live = live, .clip = clip });
    if (!visible) return;
    panelClipped(state, rect, theme.mix(theme.background(), theme.accent(), if (forgotten) 0.04 else 0.1), theme.mix(theme.background(), theme.accent(), 0.3), rect.h * 0.5, clip);
    const change_hovered = contains(intersect(change_rect, clip), state.transcript_controller.palette_mouse_x, state.transcript_controller.palette_mouse_y);
    companion_change_detail.chipHint(state, change_rect, change_hovered, .change, extra_index);
    if (change_hovered or companion_change_detail.isOpenFor(.change, extra_index)) roundedClipped(state, change_rect, theme.withAlpha(theme.COLOR_WHITE, 20), change_rect.h * 0.5, clip);
    const text_y = rect.y + (rect.h - font * 1.4) * 0.5;
    var x = rect.x + theme.scaledUi(12.0);
    label(state, .{ .x = x, .y = text_y, .w = prefix_w + 1.0, .h = font * 1.4 }, prefix, if (change_hovered) theme.COLOR_WHITE else theme.COLOR_TEXT_MUTED, font, clip);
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

/// Approval card for a crew chat: title and request (selectable), then
/// Approve / Deny / Open. No Approve when the card leaves something out.
fn renderApproval(state: *runtime.AppState, extra: Extra, extra_index: usize, rect: palette.Rect, clip: palette.Rect, visible: bool, live: bool) void {
    const cards = composer_mentions.cards();
    if (extra.ref >= cards.len) return;
    const card = &cards[extra.ref];
    const pad = theme.scaledUi(14.0);
    const button_h = theme.scaledUi(28.0);
    const by = rect.y + rect.h - pad - button_h;
    var bx = rect.x + pad;
    const arena = state.palette_frame_text_arena.allocator();
    const body_font = theme.scaledUi(14.0);
    const line_h = theme.scaledUi(APPROVAL_LINE_H_CSS);
    const room: usize = if (rect.h > height(.approval) + line_h * 0.5) APPROVAL_LINES else 1;
    const request: wrapped_lines.Short = wrapped_lines.shortAlloc(arena, .ui, body_font, card.summary.slice(), rect.w - pad * 2.0, room) catch .{ .lines = &.{}, .cut = true };
    const actions = [_]struct { kind: companion_chat_bits.HitKind, label: []const u8 }{
        .{ .kind = .approve, .label = "Approve" },
        .{ .kind = .deny, .label = "Deny" },
        .{ .kind = .open_chat, .label = "View details" },
    };
    var button_rects: [actions.len]palette.Rect = undefined;
    for (actions, 0..) |action, index| {
        button_rects[index] = .{};
        if (action.kind == .approve and (request.cut or !composer_mentions.cardOffers(card, .approve))) continue;
        const bw = textWidth(theme.scaledUi(13.0), action.label) + theme.scaledUi(24.0);
        button_rects[index] = snap(.{ .x = bx, .y = by, .w = bw, .h = button_h });
        companion_chat_bits.registerHit(.{ .rect = button_rects[index], .kind = action.kind, .index = extra_index, .live = live, .clip = clip });
        bx += bw + theme.scaledUi(8.0);
    }
    if (!visible) return;
    panelClipped(state, rect, theme.ui.surfaceElevated(), theme.mix(theme.ui.dividerColor(), theme.warning(), 0.55), theme.scaledUi(theme.ui.RADIUS_MD), clip);
    const title_font = theme.scaledUi(12.5);
    const dot = theme.scaledUi(7.0);
    var line_y = rect.y + pad;
    roundedClipped(state, .{ .x = rect.x + pad, .y = line_y + (title_font * 1.4 - dot) * 0.5, .w = dot, .h = dot }, theme.warning(), dot * 0.5, clip);
    const title = std.fmt.allocPrint(arena, "Approval · ▤ {s}{s}{s}", .{ workspaceLabel(state, card.workspace_id.slice()), if (card.title.len > 0) " " else "", card.title.slice() }) catch "Approval";
    const inner_x = rect.x + pad + dot + theme.scaledUi(8.0);
    selectable(state, blockFor(extra_index, 0), .{ .x = inner_x, .y = line_y, .w = rect.x + rect.w - pad - inner_x, .h = title_font * 1.4 }, title, theme.COLOR_TEXT_MUTED, title_font, clip);
    line_y += title_font * 1.4 + theme.scaledUi(4.0);
    for (request.lines, 1..) |line, nth| {
        selectable(state, blockFor(extra_index, @intCast(nth)), .{ .x = rect.x + pad, .y = line_y, .w = rect.w - pad * 2.0, .h = body_font * 1.4 }, line, theme.COLOR_WHITE, body_font, clip);
        line_y += line_h;
    }
    const mx = state.transcript_controller.palette_mouse_x;
    const my = state.transcript_controller.palette_mouse_y;
    for (actions, button_rects) |action, button_rect| {
        if (button_rect.w <= 0) continue;
        const hovered = contains(intersect(button_rect, clip), mx, my);
        const primary = action.kind == .approve;
        const base = theme.mix(theme.background(), theme.COLOR_WHITE, 0.08);
        const fill = if (primary) theme.mix(base, theme.accent(), if (hovered) 0.75 else 0.6) else theme.mix(base, theme.COLOR_WHITE, if (hovered) 0.08 else 0.0);
        const border = if (action.kind == .deny) theme.mix(theme.background(), theme.danger(), 0.6) else theme.mix(theme.background(), theme.COLOR_WHITE, 0.18);
        panelClipped(state, button_rect, fill, border, theme.scaledUi(theme.ui.RADIUS_SM), clip);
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
            const entry = &crew[index];
            if (state.openRemoteChat(entry.host_runtime_id.slice(), entry.host_label.slice(), entry.workspace_id.slice(), entry.thread_id.slice(), entry.title.slice())) return;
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
            if (cache.revision != composer_mentions.extrasRevision() or index >= cache.count or cache.extras[index].kind != .approval) return;
            const action: composer_mentions.CardAction = switch (kind) {
                .approve => .approve,
                .deny => .deny,
                else => .open,
            };
            composer_mentions.runCardAction(state, cache.extras[index].ref, action);
        },
        .live_status => if (state.project_controller.projects.items.len > 0) toggleLiveDetails(state.currentThread()),
        .rule, .change => toggleChangeDetail(state, kind, index),
        .self_tool => {
            if (index >= cache.count or cache.extras[index].kind != .self_tool or state.project_controller.projects.items.len == 0) return;
            const messages = state.currentThread().messages.items;
            const ref = cache.extras[index].ref;
            if (ref >= messages.len) return;
            const call = composer_mentions.parseSelfTool(true, messages[ref].author, messages[ref].body, false) orelse return;
            // R10: self changes show what changed; "Setup done" still opens the Memory tab.
            if (call.tool != .finish) {
                toggleChangeDetail(state, kind, index);
            } else {
                companion_ui.openFullView(state, companionIndex(state), .memory);
                state.requestCompanionReads();
            }
        },
        else => {},
    }
    state.markDirty();
}

/// Opens (or closes) the R10 "what changed" popover for a chip.
fn toggleChangeDetail(state: *runtime.AppState, kind: companion_chat_bits.HitKind, index: usize) void {
    if (index >= cache.count or state.project_controller.projects.items.len == 0) return;
    const extra = cache.extras[index];
    const thread = state.currentThread();
    const messages = thread.messages.items;
    if (extra.ref >= messages.len) return;
    const message = messages[extra.ref];
    const companion = &state.companion_roster.entries[companionIndex(state)];
    var title: []const u8 = "Change";
    var secondary: companion_change_detail.Secondary = .none;
    var is_forget = false;
    switch (extra.kind) {
        .self_tool => {
            const call = composer_mentions.parseSelfTool(true, message.author, message.body, false) orelse return;
            title = selfToolLabel(state, call);
            is_forget = call.tool == .forget;
            secondary = switch (call.tool) {
                .look => .edit_look,
                .soul, .user, .rename, .forget, .finish => .memory,
                .autonomy, .scope => .none,
                .create_skill, .update_skill, .remove_skill => .skills,
            };
        },
        .rule => {
            const call = companion_rules.parseToolRow(true, message.author, message.body, false) orelse return;
            title = companion_rules_panel.chipLabel(state, call, theme.scaledUi(13.0), theme.scaledUi(MAX_W_CSS));
            secondary = .rules;
        },
        .remembered => {
            title = "🧠 Remembered";
            secondary = .memory;
        },
        else => return,
    }
    var chip: palette.Rect = .{};
    var clip: palette.Rect = .{};
    for (companion_chat_bits.chipHits()) |hit| {
        if (hit.kind != kind or hit.index != index) continue;
        chip = hit.rect;
        clip = hit.clip orelse .{};
        break;
    }
    companion_change_detail.toggle(state, .{
        .hit_kind = kind,
        .extra_index = index,
        .thread = @intFromPtr(thread),
        .message_index = extra.ref,
        .title = title,
        .secondary = secondary,
        .is_forget = is_forget,
        .companion_id = companion.id.slice(),
        .workspace_id = state.currentProject().id,
        .thread_id = thread.local_thread_id,
        .body = message.body,
        .tool_call_id = message.tool_call_id orelse "",
        .chip = chip,
        .clip = clip,
    });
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
    if (companion_change_detail.handleMouseButton(state, x, y, button, down, clicks)) return true;
    if (!text.ownsPointer() and (text.line_count == 0 or overlayOpen(state))) return false;
    return text.handleMouseButton(state, x, y, button, down, clicks);
}

pub fn handleMouseMotion(state: *runtime.AppState, x: f32, y: f32, left_down: bool) bool {
    if (companion_change_detail.handleMouseMotion(state, x, y, left_down)) return true;
    if (!left_down) text.dragging = false;
    return text.dragTo(state, x, y);
}

pub fn handleKey(state: *runtime.AppState, event: *const palette.event.KeyEvent) bool {
    if (!event.down) return false;
    if (companion_change_detail.handleKey(state, event)) return true;
    return text.handleKey(state, event);
}

pub fn systemCursorAt(state: *runtime.AppState, x: f32, y: f32) ?palette.platform.CursorShape {
    if (companion_change_detail.systemCursorAt(x, y)) |cursor| return cursor;
    if (!text.ownsPointer() and overlayOpen(state)) return null;
    return text.systemCursorAt(x, y);
}

pub fn drawMenu(state: *runtime.AppState) void {
    // The R10 popover floats over the items; the item text menu above it.
    companion_change_detail.draw(state);
    text.drawMenu(state);
}

/// Wheel over the R10 popover scrolls it, not the transcript.
pub fn handleWheel(state: *runtime.AppState, x: f32, y: f32, wheel_y: f32) bool {
    return companion_change_detail.handleWheel(state, x, y, wheel_y);
}

// ---- drawing helpers ---------------------------------------------------------------

/// Draws a single selectable transcript line backed by this module's text
/// selection and right-click Copy menu (used by inline answered question rows).
pub fn drawSelectableLine(state: *runtime.AppState, block: u32, rect: palette.Rect, value: []const u8, value_color: [4]f32, font: f32, clip: palette.Rect) void {
    selectable(state, block, rect, value, value_color, font, clip);
}

/// Selects a drawn line from the keyboard.
pub fn selectLine(state: *runtime.AppState, block: u32) bool {
    return text.selectBlock(state, block);
}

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

    // The Remembered label (R10 what changed), Undo, Approve, Deny, Open are pointer targets and keyboard stops.
    const hits = companion_chat_bits.chipHits();
    try testing.expectEqual(@as(usize, 5), hits.len);
    try testing.expectEqual(companion_chat_bits.HitKind.change, hits[0].kind);
    try testing.expectEqual(companion_chat_bits.HitKind.undo, hits[1].kind);
    try testing.expect(companion_chat_bits.wantsPointerAt(hits[2].rect.x + 2.0, hits[2].rect.y + 2.0));

    // Click Approve.
    try testing.expect(companion_chat_bits.handleMouseButton(&state, hits[2].rect.x + 2.0, hits[2].rect.y + 2.0));
    var captured = composer_mentions.capturedRequests();
    try testing.expectEqualStrings(composer_mentions.METHOD_APPROVE, captured[captured.len - 1].method);
    try testing.expectEqualStrings("{\"turn_id\":\"tu\",\"call_id\":\"ca\",\"decision\":\"approve\"}", captured[captured.len - 1].paramsJson());

    // Keyboard: F6 from the composer lands on the Remembered label, Tab on Undo; Enter undoes.
    state.composer_controller.focused = true;
    var f6: palette.event.KeyEvent = .{ .key = .f6 };
    try testing.expect(companion_chat_bits.handleKeyDown(&state, &f6));
    try testing.expectEqual(companion_chat_bits.HitKind.change, companion_chat_bits.keyboardFocus().?.kind);
    var tab: palette.event.KeyEvent = .{ .key = .tab };
    try testing.expect(companion_chat_bits.handleKeyDown(&state, &tab));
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

test "companion transcript items: trailing items stay out of the row layout hash" {
    composer_mentions.reset();
    defer composer_mentions.reset();
    const messages = [_]TestMessage{
        .{ .role = .user, .author = "You", .body = "Go", .updated_at_ms = 100 },
        .{ .role = .assistant, .author = "Juniper", .body = "On it.", .updated_at_ms = 200 },
    };
    // A crew chat opened after the newest row: trailing.
    composer_mentions.applyCrewJson(testing.allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"t1","title":"Fix CI","attention":"running","created_at_ms":900,"updated_at_ms":900}]}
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

test "companion transcript items: completed crew leaves the trailing layout" {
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
    try testing.expectEqual(@as(usize, 0), extrasFor(&state, thread).len);
    try testing.expectEqual(@as(f32, 0), trailingHeight(&state, thread));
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

// ---- R10: change-chip detail ---------------------------------------------------

const companion_changes = @import("../state/companion_changes.zig");

fn r10Fixture(allocator: std.mem.Allocator, state: *runtime.AppState) !*chat_types.ChatThread {
    for (state.project_controller.projects.items) |*project| project.deinit(allocator);
    state.project_controller.projects.clearRetainingCapacity();
    try state.project_controller.projects.append(allocator, try runtime.Project.init(allocator, companion_roster.HOME_WORKSPACE_ID, "Companions", "/tmp/companions", 0));
    state.project_controller.selected_index = 0;
    const thread = state.currentThreadMutable();
    try state.appendProjectedMessageToThread(thread, .assistant, "Juniper", "Sure, more casual from now on.", null, &.{});
    // 1: a recorded R10 change (result carries change_id).
    try state.appendProjectedMessageToThread(thread, .system, "verde · update_soul", "{\"replace\":\"casual teammate\"}\n{\"companion_id\":\"cmp_j\",\"file\":\"SOUL.md\",\"change_id\":\"chg_00000000000000a1\"}", null, &.{});
    // 2: a legacy self change (no change_id, no tool call id).
    try state.appendProjectedMessageToThread(thread, .system, "verde · update_user", "{\"append\":\"Prefers short answers\"}", null, &.{});
    // 3: a legacy remember with a tool call id (looked up by tool call).
    try state.appendProjectedMessageToThread(thread, .system, "verde · remember", "{\"text\":\"ships from release/0.4\",\"topic\":\"release\"}\n{\"memory_id\":\"a1b2c3d4e5f60718\"}", null, &.{});
    thread.messages.items[3].tool_call_id = try allocator.dupe(u8, "call_rem");
    // 4: a rule change.
    try state.appendProjectedMessageToThread(thread, .system, "verde · add_rule", "{\"scope\":\"global\",\"text\":\"manual checks only\"}\n{\"rule\":{\"id\":\"rule_1\",\"scope\":\"global\",\"text\":\"manual checks only\",\"scope_label\":\"Everywhere\"},\"created\":true,\"change_id\":\"chg_00000000000000b2\"}", null, &.{});
    try state.appendProjectedMessageToThread(thread, .assistant, "Juniper", "Done.", null, &.{});
    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    roster.entries[0].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    roster.entries[0].thread_id.set(thread.local_thread_id);
    return thread;
}

/// One transcript pass: item block, then the popover (as `chat_panel` does).
fn r10Pass(state: *runtime.AppState, thread: *const chat_types.ChatThread, column: palette.Rect) void {
    companion_chat_bits.resetHits();
    beginFrame(column);
    _ = state.palette_frame_text_arena.reset(.retain_capacity);
    renderBlock(state, extrasFor(state, thread), 0, thread.messages.items.len, column, 700.0, column, true);
    drawMenu(state);
}

fn r10Hit(kind: companion_chat_bits.HitKind) ?companion_chat_bits.Hit {
    for (companion_chat_bits.chipHits()) |hit| if (hit.kind == kind) return hit;
    return null;
}

fn r10HasLine(value: []const u8) bool {
    for (companion_change_detail.recordedLines()) |*line| if (std.mem.eql(u8, line.value(), value)) return true;
    return false;
}

fn r10State(allocator: std.mem.Allocator, storage: anytype) !runtime.AppState {
    const app_config = @import("../app/config.zig");
    return runtime.AppState.init(allocator, storage, app_config.AppConfig{ .companion_enabled = true }, .{ .gl_texture_uploads_enabled = false, .browser_textures_enabled = false });
}

test "companion change chips are buttons: click opens the detail without moving the transcript" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try r10State(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    companion_changes.reset();
    defer companion_changes.reset();
    companion_changes.captureRequests(true);
    companion_change_detail.reset();
    defer companion_change_detail.reset();
    defer text.reset();
    const thread = try r10Fixture(allocator, &state);
    const column: palette.Rect = .{ .x = 300, .y = 0, .w = 700, .h = 800 };

    r10Pass(&state, thread, column);
    // Every self-change chip is a pointer target: personality, user, Remembered's label, rule.
    var self_tools: usize = 0;
    for (companion_chat_bits.chipHits()) |hit| {
        if (hit.kind == .self_tool) self_tools += 1;
    }
    try testing.expectEqual(@as(usize, 2), self_tools);
    const change = r10Hit(.change) orelse return error.TestExpectedEqual;
    const rule = r10Hit(.rule) orelse return error.TestExpectedEqual;
    try testing.expect(companion_chat_bits.wantsPointerAt(change.rect.x + 2.0, change.rect.y + 2.0));
    try testing.expect(companion_chat_bits.wantsPointerAt(rule.rect.x + 2.0, rule.rect.y + 2.0));

    const scroll_before = state.transcript_controller.pending_scroll_px;
    const hash_before = layoutHash(&state);
    const rows_before = rowExtrasHeight(&state, thread, 0, thread.messages.items.len);
    const trailing_before = trailingHeight(&state, thread);

    // Click the personality chip: the recorded change is fetched by id.
    const soul = companion_chat_bits.chipHits()[0];
    try testing.expectEqual(companion_chat_bits.HitKind.self_tool, soul.kind);
    try testing.expect(companion_chat_bits.handleMouseButton(&state, soul.rect.x + 2.0, soul.rect.y + 2.0));
    try testing.expect(companion_change_detail.isOpenFor(.self_tool, soul.index));
    const captured = companion_changes.capturedRequests();
    try testing.expectEqual(@as(usize, 1), captured.len);
    try testing.expectEqualStrings(companion_changes.METHOD_GET, captured[0].method);
    try testing.expectEqualStrings("{\"companion_id\":\"cmp_j\",\"change_id\":\"chg_00000000000000a1\"}", captured[0].paramsJson());

    r10Pass(&state, thread, column);
    try testing.expect(r10HasLine("Loading what changed…"));
    // The popover floats: no scroll request and no layout change.
    try testing.expectEqual(scroll_before, state.transcript_controller.pending_scroll_px);
    try testing.expectEqual(hash_before, layoutHash(&state));
    try testing.expectEqual(rows_before, rowExtrasHeight(&state, thread, 0, thread.messages.items.len));
    try testing.expectEqual(trailing_before, trailingHeight(&state, thread));
    const panel = companion_change_detail.lastPanel() orelse return error.TestExpectedEqual;
    try testing.expect(panel.y >= soul.rect.y + soul.rect.h);
    // Over the popover the cursor is its own, not the chips' beneath.
    try testing.expectEqual(@as(?palette.platform.CursorShape, .pointer), systemCursorAt(&state, companion_change_detail.lastButton(.close).?.x + 2.0, companion_change_detail.lastButton(.close).?.y + 2.0));

    // Clicking the chip again closes it.
    try testing.expect(handleMouseButton(&state, soul.rect.x + 2.0, soul.rect.y + 2.0, 1, true, 1));
    try testing.expect(!companion_change_detail.isOpen());
    try testing.expect(handleMouseButton(&state, soul.rect.x + 2.0, soul.rect.y + 2.0, 1, false, 1));
    try testing.expectEqual(scroll_before, state.transcript_controller.pending_scroll_px);
}

test "companion change detail renders replace lines, legacy text and redacted state" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try r10State(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    companion_changes.reset();
    defer companion_changes.reset();
    companion_changes.captureRequests(true);
    companion_change_detail.reset();
    defer companion_change_detail.reset();
    defer text.reset();
    const thread = try r10Fixture(allocator, &state);
    const column: palette.Rect = .{ .x = 300, .y = 0, .w = 700, .h = 800 };
    r10Pass(&state, thread, column);

    // Replace: a −/+ pair under the daemon's summary.
    const soul = companion_chat_bits.chipHits()[0];
    activate(&state, .self_tool, soul.index);
    companion_changes.complete("chg_00000000000000a1", false,
        \\{"change":{"id":"chg_00000000000000a1","tool":"update_soul","target":"soul","op":"replace","created_at_ms":1,"summary":"Changed 1 line in SOUL.md",
        \\"detail":{"file":"SOUL.md","before_bytes":6,"after_bytes":15,"truncated":false,"hunks":[{"kind":"remove","text":"formal"},{"kind":"add","text":"casual teammate"}]}}}
    , "", false);
    r10Pass(&state, thread, column);
    try testing.expect(r10HasLine("Changed 1 line in SOUL.md"));
    try testing.expect(r10HasLine("formal"));
    try testing.expect(r10HasLine("casual teammate"));
    // Selectable: an I-beam over a line, and a triple-click selects it for copy.
    var line_box: palette.Rect = .{};
    for (companion_change_detail.recordedLines()) |*line| if (std.mem.eql(u8, line.value(), "casual teammate")) {
        line_box = line.box();
    };
    try testing.expectEqual(@as(?palette.platform.CursorShape, .text), systemCursorAt(&state, line_box.x + 2.0, line_box.y + 2.0));
    try testing.expect(handleMouseButton(&state, line_box.x + 2.0, line_box.y + 2.0, 1, true, 3));
    try testing.expect(handleMouseButton(&state, line_box.x + 2.0, line_box.y + 2.0, 1, false, 3));
    r10Pass(&state, thread, column);
    // Escape clears the selection first, then closes.
    var escape: palette.event.KeyEvent = .{ .key = .escape };
    try testing.expect(handleKey(&state, &escape));
    try testing.expect(companion_change_detail.isOpen());
    try testing.expect(handleKey(&state, &escape));
    try testing.expect(!companion_change_detail.isOpen());

    // Legacy (no change_id, no tool call): honest text plus the requested change, no request sent.
    r10Pass(&state, thread, column);
    const before = companion_changes.capturedRequests().len;
    const user = companion_chat_bits.chipHits()[1];
    try testing.expectEqual(companion_chat_bits.HitKind.self_tool, user.kind);
    activate(&state, .self_tool, user.index);
    try testing.expectEqual(before, companion_changes.capturedRequests().len);
    r10Pass(&state, thread, column);
    try testing.expect(r10HasLine("Requested change"));
    try testing.expect(r10HasLine("Prefers short answers"));
    var legacy_seen = false;
    for (companion_change_detail.recordedLines()) |*line| {
        if (std.mem.startsWith(u8, line.value(), "Details weren't recorded")) legacy_seen = true;
    }
    try testing.expect(legacy_seen);

    // A click outside closes it (and swallows its release).
    try testing.expect(handleMouseButton(&state, 5.0, 790.0, 1, true, 1));
    try testing.expect(!companion_change_detail.isOpen());
    try testing.expect(handleMouseButton(&state, 5.0, 790.0, 1, false, 1));

    // Remembered by tool call; the daemon says it was later forgotten.
    r10Pass(&state, thread, column);
    const remembered = r10Hit(.change) orelse return error.TestExpectedEqual;
    activate(&state, .change, remembered.index);
    const captured = companion_changes.capturedRequests();
    try testing.expectEqualStrings(companion_changes.METHOD_FOR_TOOL, captured[captured.len - 1].method);
    try testing.expect(std.mem.indexOf(u8, captured[captured.len - 1].paramsJson(), "\"tool_call_id\":\"call_rem\"") != null);
    companion_changes.complete("tool:call_rem", true, "{\"change\":{\"id\":\"chg_c\",\"created_at_ms\":1,\"summary\":\"Remembered a fact\",\"unavailable\":\"redacted\"}}", "", false);
    r10Pass(&state, thread, column);
    try testing.expect(r10HasLine(companion_changes.REDACTED_TEXT));
    // No Copy for an unavailable change; Open Memory and Close remain.
    try testing.expect(companion_change_detail.lastButton(.copy) == null);
    try testing.expect(companion_change_detail.lastButton(.secondary) != null);
}

test "companion change detail: an older daemon (method_not_found) shows the legacy text, keyboard opens and closes" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try r10State(allocator, &storage);
    defer {
        state.lifecycle.clearDirty();
        state.deinit();
    }
    composer_mentions.reset();
    defer composer_mentions.reset();
    companion_changes.reset();
    defer companion_changes.reset();
    companion_changes.captureRequests(true);
    companion_change_detail.reset();
    defer companion_change_detail.reset();
    defer text.reset();
    const thread = try r10Fixture(allocator, &state);
    const column: palette.Rect = .{ .x = 300, .y = 0, .w = 700, .h = 800 };
    r10Pass(&state, thread, column);

    // F6 from the composer, Tab to the rule chip, Enter opens its detail.
    state.composer_controller.focused = true;
    var f6: palette.event.KeyEvent = .{ .key = .f6 };
    try testing.expect(companion_chat_bits.handleKeyDown(&state, &f6));
    var tab: palette.event.KeyEvent = .{ .key = .tab };
    while (companion_chat_bits.keyboardFocus().?.kind != .rule) try testing.expect(companion_chat_bits.handleKeyDown(&state, &tab));
    var enter: palette.event.KeyEvent = .{ .key = .@"return" };
    try testing.expect(companion_chat_bits.handleKeyDown(&state, &enter));
    try testing.expect(companion_change_detail.isOpenFor(.rule, companion_chat_bits.keyboardFocus().?.index));
    companion_changes.complete("chg_00000000000000b2", false, null, "method_not_found", false);
    r10Pass(&state, thread, column);
    var legacy_seen = false;
    for (companion_change_detail.recordedLines()) |*line| {
        if (std.mem.startsWith(u8, line.value(), "Details weren't recorded")) legacy_seen = true;
    }
    try testing.expect(legacy_seen);
    try testing.expect(r10HasLine("manual checks only"));
    // The keyboard is inside: Tab moves between its buttons, Escape closes and keeps the chip focused.
    try testing.expect(handleKey(&state, &tab));
    var escape: palette.event.KeyEvent = .{ .key = .escape };
    try testing.expect(handleKey(&state, &escape));
    try testing.expect(!companion_change_detail.isOpen());
    try testing.expectEqual(companion_chat_bits.HitKind.rule, companion_chat_bits.keyboardFocus().?.kind);
    // Escape again leaves the chips for the composer.
    try testing.expect(companion_chat_bits.handleKeyDown(&state, &escape));
    try testing.expect(companion_chat_bits.keyboardFocus() == null);
}

test "old blocked crew cards stay on their historical turns across fresh prompts, send failures, live updates, and daemon restart" {
    composer_mentions.reset();
    defer composer_mentions.reset();
    const t_turn1_user: i64 = 1_796_700_000_000;
    const t_turn1_reply: i64 = 1_796_700_002_000;
    const t_turn2_user: i64 = 1_796_710_000_000;
    const t_turn2_reply: i64 = 1_796_710_002_000;
    const t_restart: i64 = 1_796_763_500_000;
    const t_fresh_1: i64 = 1_796_763_600_000;
    const t_fail: i64 = 1_796_763_605_000;
    const t_fresh_2: i64 = 1_796_763_610_000;
    const t_new_crew: i64 = 1_796_763_620_000;

    // Reproduce the exact post-restart sequence: two historical turns, then
    // fresh user prompt + CodexRpcFailed + second fresh user prompt while
    // those fresh rows are still untimed in-memory (pre-reload).
    const untimed_tail = [_]TestMessage{
        .{ .role = .user, .author = "You", .body = "Fix mobile companion and Android", .updated_at_ms = t_turn1_user },
        .{ .role = .system, .author = "verde · open_chat", .body = "{\"title\":\"RELEASE BLOCKER\"}\n{\"local_thread_id\":\"cli-thread-1796700001000-aaaaaaaa\"}", .updated_at_ms = t_turn1_user + 1000 },
        .{ .role = .assistant, .author = "Juniper", .body = "Started mobile and Android crew chats.", .updated_at_ms = t_turn1_reply },
        .{ .role = .user, .author = "You", .body = "Checkpoint and run desktop UX plan", .updated_at_ms = t_turn2_user },
        .{ .role = .assistant, .author = "Juniper", .body = "Started desktop UX crew chat.", .updated_at_ms = t_turn2_reply },
        .{ .role = .user, .author = "You", .body = "Looks like its restarted", .updated_at_ms = null },
        .{ .role = .system, .author = "System", .body = "CodexRpcFailed", .updated_at_ms = null },
        .{ .role = .user, .author = "You", .body = "looks likes its been restarted", .updated_at_ms = null },
    };
    // Three old blocked crew chats whose updated_at_ms jumped to daemon restart:
    //  - c1 has an open_chat row in the transcript and created_at_ms from the new daemon,
    //  - c2 omits created_at_ms (older daemon) and relies on its minted thread id timestamp,
    //  - c3 has created_at_ms after turn 2's reply (so it used to slide past untimed prompts).
    composer_mentions.applyCrewJson(testing.allocator,
        \\{"crew":[
        \\ {"companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796700001000-aaaaaaaa","title":"RELEASE BLOCKER: mobile companion stuck","attention":"blocked","created_at_ms":1796700001000,"updated_at_ms":1796763500000},
        \\ {"companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796700001500-bbbbbbbb","title":"Android: full-size companion","attention":"blocked","updated_at_ms":1796763500000},
        \\ {"companion_id":"cmp_j","workspace_id":"ws","thread_id":"legacy-crew-3","title":"Checkpoint finished Verde work","attention":"blocked","created_at_ms":1796710002500,"updated_at_ms":1796763500000}
        \\]}
    );
    composer_mentions.applyCardsJson(testing.allocator,
        \\{"cards":[
        \\ {"kind":"blocked","id":"b1","companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796700001000-aaaaaaaa","title":"RELEASE BLOCKER","summary":"usage limit","created_at_ms":1796763500000},
        \\ {"kind":"blocked","id":"b2","companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796700001500-bbbbbbbb","title":"Android","summary":"usage limit","created_at_ms":1796763500000},
        \\ {"kind":"blocked","id":"b3","companion_id":"cmp_j","workspace_id":"ws","thread_id":"legacy-crew-3","title":"Checkpoint","summary":"usage limit","created_at_ms":1796763500000}
        \\]}
    );

    var out: [MAX_EXTRAS]Extra = undefined;
    const count = buildExtras(&untimed_tail, "cmp_j", "thr_j", composer_mentions.crewEntries(), composer_mentions.cards(), &out);
    try testing.expectEqual(@as(usize, 3), count);
    // All 3 old blocked crew cards remain at their historical turns (indices 1, 1, 4),
    // never dragged across the fresh user prompts into trailingStart (index 7).
    try testing.expectEqual(@as(usize, 1), out[0].anchor);
    try testing.expectEqual(@as(usize, 1), out[1].anchor);
    try testing.expectEqual(@as(usize, 4), out[2].anchor);
    for (out[0..count]) |extra| {
        try testing.expect(extra.anchor < 5);
        try testing.expect(extra.anchor < trailingStart(untimed_tail.len));
    }
    try testing.expectEqual(@as(f32, 0.0), blockHeight(out[0..count], trailingStart(untimed_tail.len), std.math.maxInt(usize)));
    // The crew stays in history without leaking any private blockers to Needs you.
    try testing.expectEqual(@as(usize, 0), composer_mentions.cards().len);

    // After reload (fresh prompts + CodexRpcFailed have timestamps) AND a live
    // status update plus a genuine NEW crew chat opened during the fresh prompt:
    const reloaded = [_]TestMessage{
        untimed_tail[0],
        untimed_tail[1],
        untimed_tail[2],
        untimed_tail[3],
        untimed_tail[4],
        .{ .role = .user, .author = "You", .body = "Looks like its restarted", .updated_at_ms = t_fresh_1 },
        .{ .role = .system, .author = "System", .body = "CodexRpcFailed", .updated_at_ms = t_fail },
        .{ .role = .user, .author = "You", .body = "looks likes its been restarted", .updated_at_ms = t_fresh_2 },
    };
    _ = t_restart;
    composer_mentions.applyCrewJson(testing.allocator,
        \\{"crew":[
        \\ {"companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796700001000-aaaaaaaa","title":"RELEASE BLOCKER: mobile companion stuck","attention":"blocked","created_at_ms":1796700001000,"updated_at_ms":1796763625000},
        \\ {"companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796700001500-bbbbbbbb","title":"Android: full-size companion","attention":"blocked","updated_at_ms":1796763625000},
        \\ {"companion_id":"cmp_j","workspace_id":"ws","thread_id":"legacy-crew-3","title":"Checkpoint finished Verde work","attention":"blocked","created_at_ms":1796710002500,"updated_at_ms":1796763625000},
        \\ {"companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796763620000-cccccccc","title":"Resume interrupted crew","attention":"running","created_at_ms":1796763620000,"updated_at_ms":1796763620000}
        \\]}
    );
    _ = t_new_crew;
    const with_new = buildExtras(&reloaded, "cmp_j", "thr_j", composer_mentions.crewEntries(), composer_mentions.cards(), &out);
    try testing.expectEqual(@as(usize, 4), with_new);
    try testing.expectEqual(@as(usize, 1), out[0].anchor);
    try testing.expectEqual(@as(usize, 1), out[1].anchor);
    try testing.expectEqual(@as(usize, 4), out[2].anchor);
    // Only the genuine new crew chat anchors at the fresh user prompt (trailing).
    try testing.expectEqual(trailingStart(reloaded.len), out[3].anchor);
    try testing.expectEqual(@as(usize, 3), out[3].ref);
    try testing.expect(blockHeight(out[0..with_new], trailingStart(reloaded.len), std.math.maxInt(usize)) > 0.0);
}

test "companion transcript cache invalidates on in-place timestamp reload and respects unloaded history pages" {
    const storage_mod = @import("../state/storage.zig");
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buf);
    var storage = try storage_mod.Storage.initWithPrefPath(allocator, path_buf[0..path_len]);
    defer storage.deinit();
    var state = try r10State(allocator, &storage);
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
    const roster = &state.companion_roster;
    roster.loaded = true;
    roster.count = 1;
    roster.entries[0].id.set("cmp_j");
    roster.entries[0].name.set("Juniper");
    roster.entries[0].home_workspace_id.set(companion_roster.HOME_WORKSPACE_ID);
    roster.entries[0].thread_id.set(thread.local_thread_id);

    // Local appendMessageToThread stamps fresh user/system messages automatically.
    try state.appendProjectedMessageToThread(thread, .user, "You", "Old prompt", null, &.{});
    thread.messages.items[0].updated_at_ms = 1_796_700_000_000;
    try state.appendProjectedMessageToThread(thread, .assistant, "Juniper", "Old reply", null, &.{});
    thread.messages.items[1].updated_at_ms = 1_796_700_001_000;
    try state.appendMessageToThread(thread, .user, "You", "looks likes its been restarted", null, &.{});
    try testing.expect(thread.messages.items[2].updated_at_ms != null);

    composer_mentions.applyCrewJson(allocator,
        \\{"crew":[{"companion_id":"cmp_j","workspace_id":"ws","thread_id":"cli-thread-1796700000500-aaaaaaaa","title":"Old blocked","attention":"blocked","created_at_ms":1796700000500,"updated_at_ms":1796763500000}]}
    );
    // Anchored at turn 0, NOT trailing after the fresh user prompt.
    var extras = extrasFor(&state, thread);
    try testing.expectEqual(@as(usize, 1), extras.len);
    try testing.expectEqual(@as(usize, 0), extras[0].anchor);
    try testing.expectEqual(@as(f32, 0.0), trailingHeight(&state, thread));

    // In-place timestamp update (same messages.len) invalidates the cache.
    thread.messages.items[0].updated_at_ms = 1_796_750_000_000;
    thread.messages.items[1].updated_at_ms = 1_796_750_001_000;
    thread.persisted_message_offset = 10;
    extras = extrasFor(&state, thread);
    // Older unloaded history owns the crew card from 1796700000500; hidden on this newer page.
    try testing.expectEqual(@as(usize, 0), extras.len);
    // Once the user pages all history in, the card appears again at its historical anchor.
    thread.persisted_message_offset = 0;
    extras = extrasFor(&state, thread);
    try testing.expectEqual(@as(usize, 1), extras.len);
    try testing.expectEqual(@as(usize, 0), extras[0].anchor);
}
