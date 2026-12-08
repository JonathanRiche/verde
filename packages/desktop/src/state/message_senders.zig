//! R6 sender attribution: which companion sent a transcript row (a prompt it
//! sent with `send_chat_message` / `open_chat`, or a steer). The daemon puts
//! an optional `sender: {kind:"companion", companion_id, name}` on stored
//! messages, steer/message tail events, and the tail's `user_sender`. The
//! GUI keeps them in this side table keyed by message id, so transcript rows
//! (committed or pending) look them up without a new owned field on every
//! message copy. Bounded; filled from worker and render threads.
//!
//! Routine runs (daemon sender kind `routine`) are kept by the exact prompt
//! body, because the transcript renderer sees role and body only: a body is
//! drawn as a routine run only when the daemon marked a row with that body as
//! one, never because it merely contains the `<verde_schedule>` markup.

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

/// A daemon-proven routine run: the schedule's current name ("" once the
/// schedule was deleted).
pub const Routine = struct {
    name: companion_roster.Text(96) = .{},
};

var routines: std.AutoHashMapUnmanaged(u64, Routine) = .empty;

/// Records `body` as a routine run's prompt when `sender` (a JSON `sender`
/// or `user_sender`) is a daemon `routine` sender; ignores anything else.
pub fn noteRoutineJson(sender: ?std.json.Value, body: []const u8) void {
    const value = sender orelse return;
    if (value != .object or body.len == 0) return;
    const kind = value.object.get("kind") orelse return;
    if (kind != .string or !std.mem.eql(u8, kind.string, "routine")) return;
    var entry: Routine = .{};
    if (value.object.get("name")) |name| if (name == .string) entry.name.set(name.string);
    putRoutine(body, entry);
}

pub fn putRoutine(body: []const u8, entry: Routine) void {
    const page = std.heap.page_allocator;
    mutex.lock();
    defer mutex.unlock();
    if (routines.count() >= MAX_ENTRIES) routines.clearAndFree(page);
    routines.put(page, bodyKey(body), entry) catch {};
}

/// The routine run whose prompt is exactly `body`, if the daemon marked one.
pub fn routineForBody(body: []const u8) ?Routine {
    mutex.lock();
    defer mutex.unlock();
    return routines.get(bodyKey(body));
}

fn bodyKey(body: []const u8) u64 {
    return std.hash.Wyhash.hash(0x5eed_7a11, body);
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
    routines.clearAndFree(page);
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

test "routine runs are kept by their exact body; other senders and bodies are not" {
    reset();
    defer reset();
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"kind":"routine","schedule_id":"sch-1","name":"Morning check"},{"kind":"companion","companion_id":"cmp_j","name":"Juniper"},{"kind":"routine","schedule_id":"sch-2","name":""}]
    , .{});
    defer parsed.deinit();
    noteRoutineJson(parsed.value.array.items[0], "<verde_schedule id=\"sch-1\" name=\"Morning check\">x</verde_schedule>\n\nSay hi.");
    noteRoutineJson(parsed.value.array.items[1], "hello");
    noteRoutineJson(parsed.value.array.items[2], "gone");
    noteRoutineJson(null, "nothing");
    const found = routineForBody("<verde_schedule id=\"sch-1\" name=\"Morning check\">x</verde_schedule>\n\nSay hi.") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("Morning check", found.name.slice());
    try std.testing.expectEqualStrings("", (routineForBody("gone") orelse return error.TestExpectedEqual).name.slice());
    try std.testing.expect(routineForBody("hello") == null);
    try std.testing.expect(routineForBody("<verde_schedule id=\"sch-1\" name=\"Morning check\">x</verde_schedule>\n\nSay bye.") == null);
    // A routine sender is not a companion sender.
    noteJson("turn:schedule:sch-1:5:user", parsed.value.array.items[0]);
    try std.testing.expect(get("turn:schedule:sch-1:5:user") == null);
}
