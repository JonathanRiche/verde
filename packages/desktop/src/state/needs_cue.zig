//! "Moss asks: Map size": which questions are new to the person at this
//! desktop. A machine's first list only says what was already waiting. After
//! that each question is announced once, whichever way its machine is reached
//! and however often the connection drops. UI thread only.

const std = @import("std");
const roster_mod = @import("companion_roster.zig");
const questions = @import("questions.zig");

const MAX_MACHINES: usize = 2 * roster_mod.MAX_REMOTE_HOSTS + 1;
const MAX_FRESH: usize = 32;

pub const Item = struct {
    key: u64,
    /// The companion's name, or the chat's for a question of a plain chat.
    who: roster_mod.Text(96) = .{},
    title: roster_mod.Text(160) = .{},
    /// The desktop notification went out.
    announced: bool = false,
};

pub const State = struct {
    seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    machines: [MAX_MACHINES]u64 = undefined,
    machine_count: usize = 0,
    fresh: [MAX_FRESH]Item = undefined,
    fresh_count: usize = 0,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.seen.deinit(allocator);
        self.* = .{};
    }

    /// Takes a machine's list as just read ("" is this one).
    pub fn observe(self: *State, allocator: std.mem.Allocator, machine: []const u8, cards: []const questions.Card) void {
        const primed = self.prime(machine);
        for (cards) |card| {
            const entry = self.seen.getOrPut(allocator, card.key()) catch return;
            if (entry.found_existing) continue;
            if (!primed or (card.quiet orelse false) or self.fresh_count == MAX_FRESH) continue;
            var item: Item = .{ .key = card.key() };
            item.who.set(whoAsks(card));
            item.title.set(card.title);
            self.fresh[self.fresh_count] = item;
            self.fresh_count += 1;
        }
    }

    /// True when the machine's list had been read before.
    fn prime(self: *State, machine: []const u8) bool {
        const id = std.hash.Wyhash.hash(0, machine);
        for (self.machines[0..self.machine_count]) |known| if (known == id) return true;
        // Forgetting the oldest only means it is read silently once more.
        if (self.machine_count == MAX_MACHINES) {
            std.mem.copyForwards(u64, self.machines[0 .. MAX_MACHINES - 1], self.machines[1..]);
            self.machine_count -= 1;
        }
        self.machines[self.machine_count] = id;
        self.machine_count += 1;
        return false;
    }

    /// Drops what `keep` no longer wants announced: answered or on screen.
    pub fn retain(self: *State, context: anytype, comptime keep: fn (@TypeOf(context), u64) bool) bool {
        var count: usize = 0;
        for (self.fresh[0..self.fresh_count]) |item| {
            if (!keep(context, item.key)) continue;
            self.fresh[count] = item;
            count += 1;
        }
        defer self.fresh_count = count;
        return count != self.fresh_count;
    }

    pub fn items(self: *const State) []const Item {
        return self.fresh[0..self.fresh_count];
    }

    /// Hides the cue only: the questions stay in the inbox and the count.
    pub fn dismiss(self: *State) void {
        self.fresh_count = 0;
    }

    /// What the desktop notification says about questions it hasn't named yet.
    pub fn takeAnnouncement(self: *State, buf: []u8) ?[]const u8 {
        var first: ?*Item = null;
        var count: usize = 0;
        for (self.fresh[0..self.fresh_count]) |*item| {
            if (item.announced) continue;
            item.announced = true;
            if (first == null) first = item;
            count += 1;
        }
        return textFor(buf, first orelse return null, count);
    }

    pub fn text(self: *const State, buf: []u8) ?[]const u8 {
        return if (self.fresh_count == 0) null else textFor(buf, &self.fresh[0], self.fresh_count);
    }
};

fn textFor(buf: []u8, item: *const Item, count: usize) []const u8 {
    if (count > 1) return std.fmt.bufPrint(buf, "{d} new questions need you", .{count}) catch "New questions need you";
    return std.fmt.bufPrint(buf, "{s} asks: {s}", .{ item.who.slice(), item.title.slice() }) catch "A new question needs you";
}

/// A companion speaks for itself and its crew; a plain chat goes by its name.
fn whoAsks(card: questions.Card) []const u8 {
    if (card.companion_name) |name| if (name.len > 0) return name;
    if (card.source) |source| if (source.title.len > 0) return source.title;
    return "A chat";
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

fn testCard(id: []const u8, machine: ?[]const u8) questions.Card {
    return .{ .id = id, .thread_id = "t", .workspace_id = "w", .turn_id = "u", .title = "Map size", .status = .open, .companion_name = "Moss", .questions = &.{}, .runtime_id = machine, .host_id = machine };
}

test "needs cue: a machine's first list is silent, later questions cue once across reconnects" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    var buf: [256]u8 = undefined;
    const old = testCard("old", null);
    state.observe(testing.allocator, "", &.{old});
    try testing.expect(state.text(&buf) == null);
    state.observe(testing.allocator, "", &.{ old, testCard("new", null) });
    try testing.expectEqualStrings("Moss asks: Map size", state.text(&buf).?);
    try testing.expectEqualStrings("Moss asks: Map size", state.takeAnnouncement(&buf).?);
    try testing.expect(state.takeAnnouncement(&buf) == null);
    // Dismissed, gone and back: not a new question.
    state.dismiss();
    state.observe(testing.allocator, "", &.{});
    state.observe(testing.allocator, "", &.{ old, testCard("new", null) });
    try testing.expect(state.text(&buf) == null);
    // Another machine primes on its own, and the same id there is its own.
    state.observe(testing.allocator, "rt", &.{testCard("remote", "rt")});
    try testing.expect(state.text(&buf) == null);
    state.observe(testing.allocator, "rt", &.{ testCard("remote", "rt"), testCard("new", "rt"), testCard("x", "rt"), testCard("y", "rt") });
    try testing.expectEqualStrings("3 new questions need you", state.text(&buf).?);
}

test "needs cue: a quiet question makes no cue, a plain chat goes by its name" {
    var state: State = .{};
    defer state.deinit(testing.allocator);
    var buf: [256]u8 = undefined;
    state.observe(testing.allocator, "", &.{});
    var quiet = testCard("quiet", null);
    quiet.quiet = true;
    state.observe(testing.allocator, "", &.{quiet});
    try testing.expect(state.text(&buf) == null);
    quiet.quiet = false;
    state.observe(testing.allocator, "", &.{quiet});
    try testing.expect(state.text(&buf) == null);
    var chat = testCard("chat", null);
    chat.companion_name = null;
    chat.source = .{ .title = "Fix the parser" };
    state.observe(testing.allocator, "", &.{chat});
    try testing.expectEqualStrings("Fix the parser asks: Map size", state.text(&buf).?);
    const Gone = struct {
        fn keep(_: void, _: u64) bool {
            return false;
        }
    };
    try testing.expect(state.retain({}, Gone.keep));
    try testing.expect(!state.retain({}, Gone.keep) and state.items().len == 0);
}
