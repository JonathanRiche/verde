//! Folding a companion's exchanges with other chats into one transcript line,
//! "Juniper → Connections crew · 14:05". Which rows belong to an exchange comes
//! from the daemon (`state/crew_exchanges.zig`); this groups the loaded rows,
//! names and times the line, and keeps whether it is open by turn, so new
//! messages and older pages never change it.

const std = @import("std");

const store_protocol = @import("headless").store;
const runtime = @import("runtime.zig");
const chat_types = @import("../state/chat_types.zig");
const crew_exchanges = @import("../state/crew_exchanges.zig");
const schedules_sync = @import("../state/schedules_sync.zig");

pub const Group = struct {
    key: u64,
    name: crew_exchanges.Name,
    /// First row of the exchange that is loaded: the line sits there.
    head: usize,
    /// Has the reply to the other chat.
    replied: bool = false,
    /// The turn still runs.
    live: bool = false,
    /// Time of the reply, else of the incoming row.
    at_ms: ?i64 = null,
};

const NONE: u32 = std.math.maxInt(u32);

/// The last chat's rows, grouped.
const Index = struct {
    signature: u64 = 0,
    thread: usize = 0,
    messages_len: usize = 0,
    revision: u64 = 0,
    /// Per message: its group, or `NONE`.
    rows: std.ArrayList(u32) = .empty,
    groups: std.ArrayList(Group) = .empty,
    layout_hash: u64 = 0,
};

var index: Index = .{};

fn signatureOf(thread: *const chat_types.ChatThread) u64 {
    var hasher = std.hash.Wyhash.init(crew_exchanges.currentRevision());
    const address = @intFromPtr(thread);
    hasher.update(std.mem.asBytes(&address));
    for (thread.messages.items) |*message| {
        // Ids are adopted in place when a turn is saved.
        const id = message.message_id orelse "";
        const id_ptr = @intFromPtr(id.ptr);
        hasher.update(std.mem.asBytes(&id_ptr));
        hasher.update(std.mem.asBytes(&id.len));
    }
    return hasher.final();
}

fn build(thread: *const chat_types.ChatThread) !void {
    const page = std.heap.page_allocator;
    index.rows.clearRetainingCapacity();
    index.groups.clearRetainingCapacity();
    index.layout_hash = 0;
    const messages = thread.messages.items;
    const running = crew_exchanges.live(thread.local_thread_id);
    try index.rows.ensureTotalCapacity(page, messages.len);
    for (messages, 0..) |*message, at| {
        const exchange = crew_exchanges.get(thread.local_thread_id, message.message_id) orelse {
            index.rows.appendAssumeCapacity(NONE);
            continue;
        };
        // An exchange's rows are close together: look from the newest group.
        var position = index.groups.items.len;
        while (position > 0) : (position -= 1) {
            if (index.groups.items[position - 1].key == exchange.key) break;
        }
        if (position == 0) {
            try index.groups.append(page, .{ .key = exchange.key, .name = exchange.name, .head = at });
            position = index.groups.items.len;
        }
        const group = &index.groups.items[position - 1];
        index.rows.appendAssumeCapacity(@intCast(position - 1));
        if (running) |turn| group.live = turn.exchange.key == group.key;
        if (message.role == .assistant and !group.live) {
            group.replied = true;
            group.at_ms = message.updated_at_ms orelse group.at_ms;
        } else if (group.at_ms == null) group.at_ms = message.updated_at_ms;
    }
    if (index.groups.items.len == 0) return;
    // Rows are laid out from the newest up, so places count from the end: older
    // pages keep them unless they bring an earlier row of the same exchange.
    var hasher = std.hash.Wyhash.init(0xC4E3_F01D);
    for (index.rows.items, 0..) |row, at| {
        if (row == NONE) continue;
        const group = index.groups.items[row];
        if (group.head != at) continue;
        const from_end = messages.len - at;
        hasher.update(std.mem.asBytes(&from_end));
        hasher.update(std.mem.asBytes(&group.key));
    }
    const revision = crew_exchanges.currentRevision();
    hasher.update(std.mem.asBytes(&revision));
    index.layout_hash = hasher.final();
}

fn rebuild(thread: *const chat_types.ChatThread, signature: u64) bool {
    index.thread = 0;
    build(thread) catch return false;
    index.signature = signature;
    index.messages_len = thread.messages.items.len;
    index.revision = crew_exchanges.currentRevision();
    index.thread = @intFromPtr(thread);
    return index.groups.items.len > 0;
}

/// Row lookups run many times a frame, so they only compare the cheap part;
/// `layoutHash` checks every row once a frame.
fn current(thread: *const chat_types.ChatThread) bool {
    if (crew_exchanges.isEmpty()) return false;
    if (index.thread == @intFromPtr(thread) and index.messages_len == thread.messages.items.len and
        index.revision == crew_exchanges.currentRevision()) return index.groups.items.len > 0;
    return rebuild(thread, signatureOf(thread));
}

/// Folded into the transcript layout's variant hash.
pub fn layoutHash(thread: *const chat_types.ChatThread) u64 {
    if (crew_exchanges.isEmpty()) return 0;
    const signature = signatureOf(thread);
    const same = index.thread == @intFromPtr(thread) and index.signature == signature and
        index.messages_len == thread.messages.items.len;
    if (!same and !rebuild(thread, signature)) return 0;
    return index.layout_hash;
}

/// The exchange the committed row `message_index` belongs to. Valid until the
/// transcript changes.
pub fn groupOf(thread: *const chat_types.ChatThread, message_index: usize) ?*const Group {
    if (!current(thread) or message_index >= index.rows.items.len) return null;
    const row = index.rows.items[message_index];
    return if (row == NONE) null else &index.groups.items[row];
}

/// Same exchange, or both in none: only such neighbours share a tool group.
pub fn sameGroup(thread: *const chat_types.ChatThread, a: usize, b: usize) bool {
    return groupOf(thread, a) == groupOf(thread, b);
}

/// The running exchange, once its incoming row (and so its line) is loaded.
pub fn liveGroup(thread: *const chat_types.ChatThread) ?*const Group {
    if (!current(thread)) return null;
    var position = index.groups.items.len;
    while (position > 0) {
        position -= 1;
        if (index.groups.items[position].live) return &index.groups.items[position];
    }
    return null;
}

/// Whether a row of the running turn folds with its exchange: texts and tool
/// calls. Notices, changed files, steers and tools the human acts on stay.
pub fn foldsLiveRow(event: *const chat_types.PendingTimelineEvent) bool {
    return event.role == .assistant or
        (event.role != .user and store_protocol.foldsAsTool(event.author, event.body, event.tool_call_id != null or event.tool_call_kind != null));
}

fn cardKey(key: u64) u64 {
    return std.hash.Wyhash.hash(key, "crew_exchange");
}

pub fn isOpen(state: *runtime.AppState, key: u64) bool {
    return state.isCardExpanded(cardKey(key));
}

/// How the layout shows the committed row `message_index`.
pub fn rowKind(state: *runtime.AppState, thread: *const chat_types.ChatThread, message_index: usize) chat_types.ExchangeRow {
    const group = groupOf(thread, message_index) orelse return .none;
    const head = group.head == message_index;
    if (isOpen(state, group.key)) return if (head) .open_head else .none;
    return if (head) .folded_head else .folded;
}

pub fn toggle(state: *runtime.AppState, key: u64) void {
    state.setCardExpanded(cardKey(key), !isOpen(state, key));
    // Rows appear or vanish, so no single row can be patched.
    state.pending_card_toggle_layout_patch = null;
    state.markDirty();
}

pub fn label(buf: []u8, group: *const Group, companion: []const u8) []const u8 {
    const other = if (group.name.isEmpty()) "another chat" else group.name.slice();
    const from = if (group.replied) companion else other;
    const to = if (group.replied) other else companion;
    return std.fmt.bufPrint(buf, "{s} \u{2192} {s}", .{ from, to }) catch other;
}

const MONTHS = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// "14:05" today, "Dec 26, 14:05" before; "" without a time.
pub fn timeText(buf: []u8, at_ms: ?i64, now_ms: i64) []const u8 {
    const at = schedules_sync.localStamp(at_ms orelse return "") orelse return "";
    const now = schedules_sync.localStamp(now_ms) orelse return "";
    if (at.month == now.month and at.day == now.day and now_ms - at_ms.? < std.time.ms_per_day) {
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ at.hour, at.minute }) catch "";
    }
    return std.fmt.bufPrint(buf, "{s} {d}, {d:0>2}:{d:0>2}", .{ MONTHS[at.month - 1], at.day, at.hour, at.minute }) catch "";
}

test "the line names who spoke last and when" {
    var buf: [128]u8 = undefined;
    var group: Group = .{ .key = 1, .name = .{}, .head = 0, .replied = true };
    try std.testing.expectEqualStrings("Juniper \u{2192} another chat", label(&buf, &group, "Juniper"));
    group.name.set("Connections crew");
    try std.testing.expectEqualStrings("Juniper \u{2192} Connections crew", label(&buf, &group, "Juniper"));
    group.replied = false;
    try std.testing.expectEqualStrings("Connections crew \u{2192} Juniper", label(&buf, &group, "Juniper"));
    const now: i64 = 1_792_430_000_000;
    try std.testing.expectEqual(@as(usize, 5), timeText(&buf, now, now).len);
    try std.testing.expect(timeText(&buf, now - 40 * std.time.ms_per_day, now).len > 5);
    try std.testing.expectEqualStrings("", timeText(&buf, null, now));
}
