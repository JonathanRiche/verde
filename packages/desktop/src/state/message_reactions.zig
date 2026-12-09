//! R8 message reactions: `reactions: [{emoji, count, mine, reactors:[{kind,
//! companion_id?, name?}]}]` on stored messages (`chat.message.list`, the
//! thread fetch) and `reaction` tail events, kept in a side table keyed by
//! message id like `message_senders`. The user's own toggles apply
//! optimistically until the daemon's copy arrives. Bounded; filled from
//! worker and render threads.

const std = @import("std");
const state_sync = @import("sync.zig");
const companion_roster = @import("companion_roster.zig");

/// The emoji the picker offers (the daemon's allowed set).
pub const PICKER = [_][]const u8{ "👍", "❤️", "😂", "🎉", "👀", "✅", "🙏", "🔥" };

pub const MAX_PER_MESSAGE: usize = 8;
pub const MAX_REACTORS: usize = 4;
const MAX_MESSAGES: usize = 2048;

pub const Reactor = struct {
    companion_id: companion_roster.Text(64) = .{},
    name: companion_roster.Name = .{},
};

pub const Reaction = struct {
    emoji: companion_roster.Text(64) = .{},
    count: u32 = 0,
    mine: bool = false,
    /// Companion reactors (shown by avatar).
    reactors: [MAX_REACTORS]Reactor = @as([MAX_REACTORS]Reactor, @splat(.{})),
    reactor_count: usize = 0,
};

pub const Reactions = struct {
    items: [MAX_PER_MESSAGE]Reaction = @as([MAX_PER_MESSAGE]Reaction, @splat(.{})),
    count: usize = 0,

    pub fn slice(self: *const Reactions) []const Reaction {
        return self.items[0..self.count];
    }
};

var mutex: state_sync.Mutex = .{};
var map: std.StringHashMapUnmanaged(Reactions) = .empty;
/// Bumped on every change (relayouts rows that gain or lose a strip).
var revision: u64 = 0;

pub fn currentRevision() u64 {
    mutex.lock();
    defer mutex.unlock();
    return revision;
}

/// Replaces `message_id`'s reactions from a JSON `reactions` array; an empty
/// or missing array clears them only when `clear_missing`.
pub fn noteJson(message_id: []const u8, value: ?std.json.Value, clear_missing: bool) void {
    if (message_id.len == 0) return;
    const list = value orelse {
        if (clear_missing) set(message_id, .{});
        return;
    };
    if (list != .array) return;
    var reactions: Reactions = .{};
    for (list.array.items) |item| {
        if (item != .object or reactions.count == MAX_PER_MESSAGE) continue;
        const object = item.object;
        const emoji = object.get("emoji") orelse continue;
        if (emoji != .string or emoji.string.len == 0) continue;
        var reaction: Reaction = .{};
        reaction.emoji.set(emoji.string);
        if (object.get("count")) |count| if (count == .integer and count.integer > 0) {
            reaction.count = @intCast(@min(count.integer, std.math.maxInt(u32)));
        };
        if (object.get("mine")) |mine| reaction.mine = mine == .bool and mine.bool;
        if (object.get("reactors")) |reactors| if (reactors == .array) for (reactors.array.items) |reactor| {
            if (reactor != .object or reaction.reactor_count == MAX_REACTORS) continue;
            const kind = reactor.object.get("kind") orelse continue;
            if (kind != .string or !std.mem.eql(u8, kind.string, "companion")) continue;
            var entry: Reactor = .{};
            if (reactor.object.get("companion_id")) |id| if (id == .string) entry.companion_id.set(id.string);
            if (reactor.object.get("name")) |name| if (name == .string) entry.name.set(name.string);
            reaction.reactors[reaction.reactor_count] = entry;
            reaction.reactor_count += 1;
        };
        if (reaction.count == 0) reaction.count = @intCast(@max(reaction.reactor_count + @intFromBool(reaction.mine), 1));
        reactions.items[reactions.count] = reaction;
        reactions.count += 1;
    }
    set(message_id, reactions);
}

pub fn get(message_id: ?[]const u8) Reactions {
    const id = message_id orelse return .{};
    mutex.lock();
    defer mutex.unlock();
    return map.get(id) orelse .{};
}

/// The user's toggle, applied locally at once: adds `emoji` as theirs or
/// removes their own. Returns the new state (`true` = now reacted).
pub fn toggleMine(message_id: []const u8, emoji: []const u8) bool {
    var reactions = get(message_id);
    for (reactions.items[0..reactions.count], 0..) |*reaction, index| {
        if (!reaction.emoji.eql(emoji)) continue;
        if (reaction.mine) {
            reaction.mine = false;
            reaction.count -|= 1;
            if (reaction.count == 0) {
                std.mem.copyForwards(Reaction, reactions.items[index .. reactions.count - 1], reactions.items[index + 1 .. reactions.count]);
                reactions.count -= 1;
            }
            set(message_id, reactions);
            return false;
        }
        reaction.mine = true;
        reaction.count += 1;
        set(message_id, reactions);
        return true;
    }
    if (reactions.count == MAX_PER_MESSAGE) return false;
    var reaction: Reaction = .{ .count = 1, .mine = true };
    reaction.emoji.set(emoji);
    reactions.items[reactions.count] = reaction;
    reactions.count += 1;
    set(message_id, reactions);
    return true;
}

fn set(message_id: []const u8, reactions: Reactions) void {
    const page = std.heap.page_allocator;
    mutex.lock();
    defer mutex.unlock();
    revision +%= 1;
    if (map.getPtr(message_id)) |existing| {
        existing.* = reactions;
        return;
    }
    if (reactions.count == 0) return;
    if (map.count() >= MAX_MESSAGES) clearLocked();
    const key = page.dupe(u8, message_id) catch return;
    map.put(page, key, reactions) catch page.free(key);
}

pub fn reset() void {
    mutex.lock();
    defer mutex.unlock();
    clearLocked();
    revision +%= 1;
}

fn clearLocked() void {
    const page = std.heap.page_allocator;
    var keys = map.keyIterator();
    while (keys.next()) |key| page.free(key.*);
    map.clearAndFree(page);
}

test "reactions parse from the wire and the user's toggle is idempotent" {
    reset();
    defer reset();
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\[{"emoji":"👍","count":2,"mine":true,"reactors":[{"kind":"user"},{"kind":"companion","companion_id":"cmp_j","name":"Juniper"}]},{"emoji":"🎉","count":1,"mine":false,"reactors":[{"kind":"companion","companion_id":"cmp_o","name":"Otto"}]}]
    , .{});
    defer parsed.deinit();
    noteJson("turn:t1:msg:1", parsed.value, true);
    var reactions = get("turn:t1:msg:1");
    try std.testing.expectEqual(@as(usize, 2), reactions.count);
    try std.testing.expectEqualStrings("👍", reactions.items[0].emoji.slice());
    try std.testing.expectEqual(@as(u32, 2), reactions.items[0].count);
    try std.testing.expect(reactions.items[0].mine);
    try std.testing.expectEqual(@as(usize, 1), reactions.items[0].reactor_count);
    try std.testing.expectEqualStrings("cmp_j", reactions.items[0].reactors[0].companion_id.slice());

    // Clicking my own 👍 removes it; again adds it back (no doubling).
    try std.testing.expect(!toggleMine("turn:t1:msg:1", "👍"));
    reactions = get("turn:t1:msg:1");
    try std.testing.expectEqual(@as(u32, 1), reactions.items[0].count);
    try std.testing.expect(!reactions.items[0].mine);
    try std.testing.expect(toggleMine("turn:t1:msg:1", "👍"));
    try std.testing.expectEqual(@as(u32, 2), get("turn:t1:msg:1").items[0].count);
    // A new emoji: a new chip; removing it drops the chip.
    try std.testing.expect(toggleMine("turn:t1:msg:1", "🔥"));
    try std.testing.expectEqual(@as(usize, 3), get("turn:t1:msg:1").count);
    try std.testing.expect(!toggleMine("turn:t1:msg:1", "🔥"));
    try std.testing.expectEqual(@as(usize, 2), get("turn:t1:msg:1").count);
    // The daemon's copy replaces the optimistic one.
    noteJson("turn:t1:msg:1", null, true);
    try std.testing.expectEqual(@as(usize, 0), get("turn:t1:msg:1").count);
}
