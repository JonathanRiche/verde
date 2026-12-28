//! Companion ↔ crew exchanges: which transcript rows of a companion's own chat
//! were said to another chat. The daemon decides and puts `crew_exchange:
//! {id, name, thread_id}` on stored messages and on the running turn's tail;
//! the GUI keeps it here by message id, like `message_senders`, so rows look it
//! up without a new owned field on every message copy. Nothing in the GUI
//! judges by wording. Bounded; filled from worker and render threads.

const std = @import("std");
const state_sync = @import("sync.zig");
const companion_roster = @import("companion_roster.zig");
const message_senders = @import("message_senders.zig");

pub const Name = companion_roster.Text(96);

pub const Exchange = struct {
    /// Hash of the turn id: the exchange's lasting identity.
    key: u64 = 0,
    /// The other chat's title or companion name; "" when unknown.
    name: Name = .{},
};

/// The running turn of a chat, while the daemon reports it as an exchange.
pub const Live = struct {
    exchange: Exchange,
    /// Hash of the prompt row's message id.
    prompt: u64,
};

const MAX_ROWS: usize = 65_536;

var mutex: state_sync.Mutex = .{};
/// Message id hash → exchange key.
var rows: std.AutoHashMapUnmanaged(u64, u64) = .empty;
var names: std.AutoHashMapUnmanaged(u64, Name) = .empty;
/// Local thread id hash → running exchange.
var live_turns: std.AutoHashMapUnmanaged(u64, Live) = .empty;
/// Bumped on every change: folding rows relayouts the transcript.
var revision: u64 = 0;

pub fn hashId(id: []const u8) u64 {
    return std.hash.Wyhash.hash(0xC4E3_EC0A, id);
}

pub fn currentRevision() u64 {
    mutex.lock();
    defer mutex.unlock();
    return revision;
}

/// An exchange as the daemon writes it, or null.
pub fn parse(value: ?std.json.Value) ?Exchange {
    const raw = value orelse return null;
    if (raw != .object) return null;
    const id = raw.object.get("id") orelse return null;
    if (id != .string or id.string.len == 0) return null;
    var exchange: Exchange = .{ .key = hashId(id.string) };
    if (raw.object.get("name")) |name| if (name == .string) exchange.name.set(name.string);
    return exchange;
}

/// Records a stored message's JSON `crew_exchange`; a missing one unmarks it.
pub fn noteJson(message_id: []const u8, value: ?std.json.Value) void {
    set(message_id, parse(value));
}

/// `noteJson` for a decoded protocol message (`?store.CrewExchange`).
pub fn note(message_id: []const u8, value: anytype) void {
    const raw = value orelse return set(message_id, null);
    var exchange: Exchange = .{ .key = hashId(raw.id) };
    exchange.name.set(raw.name);
    set(message_id, exchange);
}

fn set(message_id: []const u8, exchange: ?Exchange) void {
    if (message_id.len == 0) return;
    const page = std.heap.page_allocator;
    const id = hashId(message_id);
    mutex.lock();
    defer mutex.unlock();
    const mark = exchange orelse {
        if (rows.remove(id)) revision +%= 1;
        return;
    };
    const known = rows.get(id);
    if (known == null or known.? != mark.key) {
        if (rows.count() >= MAX_ROWS) {
            rows.clearRetainingCapacity();
            names.clearRetainingCapacity();
        }
        rows.put(page, id, mark.key) catch return;
        revision +%= 1;
    }
    if (names.getPtr(mark.key)) |name| {
        if (name.eql(mark.name.slice())) return;
        name.* = mark.name;
    } else names.put(page, mark.key, mark.name) catch return;
    revision +%= 1;
}

/// Exchange of the row `message_id` in the chat `thread_id`: its stored mark,
/// or the running exchange whose prompt it is.
pub fn get(thread_id: []const u8, message_id: ?[]const u8) ?Exchange {
    const id = hashId(message_id orelse return null);
    mutex.lock();
    defer mutex.unlock();
    if (rows.get(id)) |key| return .{ .key = key, .name = names.get(key) orelse .{} };
    const running = live_turns.get(hashId(thread_id)) orelse return null;
    return if (running.prompt == id) running.exchange else null;
}

/// What the other chat is called when `message_id` belongs to an exchange, ""
/// when nobody may know. For whichever chat the row is in.
pub fn nameFor(message_id: ?[]const u8) ?Name {
    const id = hashId(message_id orelse return null);
    mutex.lock();
    defer mutex.unlock();
    if (rows.get(id)) |key| return names.get(key) orelse .{};
    var running = live_turns.valueIterator();
    while (running.next()) |turn| if (turn.prompt == id) return turn.exchange.name;
    return null;
}

/// Whether a stored row belongs to an exchange, whichever chat it is in.
pub fn marked(message_id: ?[]const u8) bool {
    const id = hashId(message_id orelse return false);
    mutex.lock();
    defer mutex.unlock();
    return rows.contains(id);
}

/// Whether an agent sent a user row, also in an exchange that still runs or
/// failed. What another chat sent is not the human's to send again.
pub fn sentByAgent(author: []const u8, message_id: ?[]const u8) bool {
    return std.mem.eql(u8, author, "Agent") or std.mem.startsWith(u8, author, "Agent \u{00B7} ") or
        message_senders.get(message_id) != null or marked(message_id);
}

pub fn live(thread_id: []const u8) ?Live {
    mutex.lock();
    defer mutex.unlock();
    return live_turns.get(hashId(thread_id));
}

/// True when nothing is marked anywhere (the common case; saves the row scan).
pub fn isEmpty() bool {
    mutex.lock();
    defer mutex.unlock();
    return rows.count() == 0 and live_turns.count() == 0;
}

/// Follows a running turn's `chat.turn.tail` result. The field going away
/// means the human stepped in: everything shows again.
pub fn noteTail(thread_id: []const u8, result: std.json.ObjectMap) void {
    const exchange = parse(result.get("crew_exchange")) orelse return endTurn(thread_id);
    const prompt = result.get("user_message_id") orelse return endTurn(thread_id);
    if (prompt != .string) return endTurn(thread_id);
    const next: Live = .{ .exchange = exchange, .prompt = hashId(prompt.string) };
    mutex.lock();
    defer mutex.unlock();
    const slot = live_turns.getOrPut(std.heap.page_allocator, hashId(thread_id)) catch return;
    if (slot.found_existing and slot.value_ptr.prompt == next.prompt and
        slot.value_ptr.exchange.key == exchange.key and slot.value_ptr.exchange.name.eql(exchange.name.slice())) return;
    slot.value_ptr.* = next;
    revision +%= 1;
}

/// The chat's turn ended (its stored rows carry their own marks) or stopped
/// being an exchange.
pub fn endTurn(thread_id: []const u8) void {
    mutex.lock();
    defer mutex.unlock();
    if (live_turns.remove(hashId(thread_id))) revision +%= 1;
}

/// Forgets everything (tests).
pub fn reset() void {
    const page = std.heap.page_allocator;
    mutex.lock();
    defer mutex.unlock();
    rows.clearAndFree(page);
    names.clearAndFree(page);
    live_turns.clearAndFree(page);
    revision +%= 1;
}

test "stored rows keep their exchange until the daemon unmarks them" {
    reset();
    defer reset();
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"id":"t1","name":"Connections crew","thread_id":"crew"},null,{"name":"no id"}]
    , .{});
    defer parsed.deinit();
    noteJson("turn:t1:user", parsed.value.array.items[0]);
    noteJson("turn:t1:msg:1", parsed.value.array.items[1]);
    noteJson("turn:t1:msg:2", parsed.value.array.items[2]);
    const found = get("thread", "turn:t1:user") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("Connections crew", found.name.slice());
    try std.testing.expect(marked("turn:t1:user"));
    try std.testing.expectEqualStrings("Connections crew", nameFor("turn:t1:user").?.slice());
    try std.testing.expect(nameFor("turn:t1:msg:1") == null);
    try std.testing.expect(get("thread", "turn:t1:msg:1") == null);
    try std.testing.expect(get("thread", "turn:t1:msg:2") == null);
    try std.testing.expect(get("thread", null) == null);
    const before = currentRevision();
    noteJson("turn:t1:user", parsed.value.array.items[0]);
    try std.testing.expectEqual(before, currentRevision());
    noteJson("turn:t1:user", null);
    try std.testing.expect(get("thread", "turn:t1:user") == null);
    try std.testing.expect(currentRevision() != before);
}

test "a running exchange lasts while the tail reports it" {
    reset();
    defer reset();
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"user_message_id":"u1","crew_exchange":{"id":"t1","name":"Moss"}},{"user_message_id":"u1","crew_exchange":null}]
    , .{});
    defer parsed.deinit();
    noteTail("thread", parsed.value.array.items[0].object);
    try std.testing.expectEqualStrings("Moss", (get("thread", "u1") orelse return error.TestExpectedEqual).name.slice());
    try std.testing.expect(get("other", "u1") == null);
    try std.testing.expect(!marked("u1"));
    noteTail("thread", parsed.value.array.items[1].object);
    try std.testing.expect(live("thread") == null);
    try std.testing.expect(get("thread", "u1") == null);
}
