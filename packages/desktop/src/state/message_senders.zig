//! R6 sender attribution: which companion sent a transcript row (a prompt it
//! sent with `send_chat_message` / `open_chat`, or a steer). The daemon puts
//! an optional `sender: {kind:"companion", companion_id, name}` on stored
//! messages, steer/message tail events, and the tail's `user_sender`. The
//! GUI keeps them in this side table keyed by message id, so transcript rows
//! (committed or pending) look them up without a new owned field on every
//! message copy. Bounded; filled from worker and render threads.

const std = @import("std");
const state_sync = @import("sync.zig");
const companion_roster = @import("companion_roster.zig");

pub const Sender = struct {
    companion_id: companion_roster.Text(64) = .{},
    /// The name stored with the row; the roster's current name wins.
    name: companion_roster.Name = .{},
};

const MAX_ENTRIES: usize = 4096;

var mutex: state_sync.Mutex = .{};
var map: std.StringHashMapUnmanaged(Sender) = .empty;

/// Records `sender` (a JSON `sender` object) for `message_id`; ignores
/// anything that is not a companion sender.
pub fn noteJson(message_id: []const u8, sender: ?std.json.Value) void {
    const value = sender orelse return;
    if (value != .object or message_id.len == 0) return;
    const kind = value.object.get("kind") orelse return;
    if (kind != .string or !std.mem.eql(u8, kind.string, "companion")) return;
    var entry: Sender = .{};
    if (value.object.get("companion_id")) |id| if (id == .string) entry.companion_id.set(id.string);
    if (value.object.get("name")) |name| if (name == .string) entry.name.set(name.string);
    if (entry.companion_id.isEmpty() and entry.name.isEmpty()) return;
    put(message_id, entry);
}

pub fn put(message_id: []const u8, entry: Sender) void {
    const page = std.heap.page_allocator;
    mutex.lock();
    defer mutex.unlock();
    if (map.getPtr(message_id)) |existing| {
        existing.* = entry;
        return;
    }
    if (map.count() >= MAX_ENTRIES) clearLocked();
    const key = page.dupe(u8, message_id) catch return;
    map.put(page, key, entry) catch page.free(key);
}

pub fn get(message_id: ?[]const u8) ?Sender {
    const id = message_id orelse return null;
    mutex.lock();
    defer mutex.unlock();
    return map.get(id);
}

/// Forgets everything (tests).
pub fn reset() void {
    mutex.lock();
    defer mutex.unlock();
    clearLocked();
}

fn clearLocked() void {
    const page = std.heap.page_allocator;
    var keys = map.keyIterator();
    while (keys.next()) |key| page.free(key.*);
    map.clearAndFree(page);
}

test "companion senders are kept by message id; others are ignored" {
    reset();
    defer reset();
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"kind":"companion","companion_id":"cmp_j","name":"Juniper"},{"kind":"user"},null]
    , .{});
    defer parsed.deinit();
    noteJson("turn:t1:steer:1", parsed.value.array.items[0]);
    noteJson("turn:t1:user", parsed.value.array.items[1]);
    noteJson("turn:t1:msg:1", parsed.value.array.items[2]);
    const found = get("turn:t1:steer:1") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("cmp_j", found.companion_id.slice());
    try std.testing.expectEqualStrings("Juniper", found.name.slice());
    try std.testing.expect(get("turn:t1:user") == null);
    try std.testing.expect(get("turn:t1:msg:1") == null);
    try std.testing.expect(get(null) == null);
}
