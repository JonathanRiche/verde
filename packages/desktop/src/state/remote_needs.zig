//! What needs the user on paired machines: each host's open questions and
//! companion cards, as `remote_companion_sync` reads them, and the answer that
//! is on its way to one of them. A host that can't be read keeps what it last
//! said, marked stale, so nothing disappears and nothing stale can be answered.
//! A machine reached over two profiles counts once. UI thread only.

const std = @import("std");
const roster_mod = @import("companion_roster.zig");
const composer_mentions = @import("composer_mentions.zig");
const questions = @import("questions.zig");
const answer_mod = @import("remote_needs_answer.zig");

const Allocator = std.mem.Allocator;
const page = std.heap.page_allocator;
const Id = roster_mod.Text(64);

pub const MAX_QUESTIONS: usize = 64;

pub const Host = struct {
    profile_id: Id = .{},
    runtime_id: Id = .{},
    label: roster_mod.Name = .{},
    online: bool = false,
    /// What the host can do, from its handshake, until a refusal says otherwise.
    has_questions: bool = false,
    has_delegation: bool = false,
    has_needs: bool = true,
    questions_loaded: bool = false,
    needs_loaded: bool = false,
    /// The last read failed.
    questions_failed: bool = false,
    needs_failed: bool = false,
    question_arena: ?*std.heap.ArenaAllocator = null,
    questions: []questions.Card = &.{},
    cards: []composer_mentions.Card = &.{},

    /// What is shown may be out of date, so nothing in it can be answered.
    pub fn stale(self: *const Host) bool {
        return !self.online or self.questions_failed or self.needs_failed;
    }
    /// True once both lists this host has were read.
    pub fn loaded(self: *const Host) bool {
        return (self.needs_loaded or !self.has_needs) and (self.questions_loaded or !self.has_questions);
    }
    /// Names the machine in keys: its runtime id, or the profile before that is known.
    pub fn machine(self: *const Host) []const u8 {
        return if (self.runtime_id.isEmpty()) self.profile_id.slice() else self.runtime_id.slice();
    }
    fn labelText(self: *const Host) []const u8 {
        return if (self.label.isEmpty()) self.profile_id.slice() else self.label.slice();
    }

    fn free(self: *Host) void {
        self.freeQuestions();
        if (self.cards.len > 0) page.free(self.cards);
        self.* = .{};
    }
    fn freeQuestions(self: *Host) void {
        if (self.question_arena) |arena| {
            arena.deinit();
            page.destroy(arena);
        }
        self.question_arena = null;
        self.questions = &.{};
    }
};

/// A companion card's identity in the inbox; its host's machine is part of it.
pub fn cardKey(slot: *const Host, card: *const composer_mentions.Card) u64 {
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(1, slot.machine()), std.mem.asBytes(&composer_mentions.cardKey(card)));
}

pub const State = struct {
    hosts: [roster_mod.MAX_REMOTE_HOSTS]Host = @as([roster_mod.MAX_REMOTE_HOSTS]Host, @splat(.{})),
    count: usize = 0,
    local_runtime_id: Id = .{},
    /// Bumped whenever something above changed.
    revision: u64 = 0,
    answer: answer_mod.Answer = .{},

    pub fn deinit(self: *State) void {
        for (self.hosts[0..self.count]) |*item| item.free();
        self.answer.deinit();
        self.* = .{};
    }

    pub fn host(self: *State, profile_id: []const u8) ?*Host {
        for (self.hosts[0..self.count]) |*slot| if (slot.profile_id.eql(profile_id)) return slot;
        return null;
    }

    pub const Handshake = struct { runtime_id: []const u8, label: []const u8, online: bool, questions: bool = false, delegation: bool = false };

    /// What the connection says about a host. An offline one keeps the
    /// abilities its lists were read with.
    pub fn noteHost(self: *State, profile_id: []const u8, said: Handshake) void {
        const slot = self.host(profile_id) orelse added: {
            if (self.count == self.hosts.len) return;
            const slot = &self.hosts[self.count];
            slot.* = .{};
            slot.profile_id.set(profile_id);
            self.count += 1;
            break :added slot;
        };
        if (said.runtime_id.len > 0 and !slot.runtime_id.eql(said.runtime_id)) {
            // Another machine now answers there: what the old one said is gone.
            const known = !slot.runtime_id.isEmpty();
            if (known) {
                const profile = slot.profile_id;
                slot.free();
                slot.profile_id = profile;
                self.answer.dropProfile(profile_id);
            }
            slot.runtime_id.set(said.runtime_id);
            self.revision +%= 1;
        }
        const changed = slot.online != said.online or (said.online and (slot.has_questions != said.questions or slot.has_delegation != said.delegation));
        slot.label.set(said.label);
        slot.online = said.online;
        if (said.online) {
            slot.has_questions = said.questions;
            slot.has_delegation = said.delegation;
        }
        if (changed) self.revision +%= 1;
    }

    /// The device was unpaired or lost its access.
    pub fn drop(self: *State, profile_id: []const u8) void {
        for (self.hosts[0..self.count], 0..) |*slot, index| {
            if (!slot.profile_id.eql(profile_id)) continue;
            slot.free();
            std.mem.copyForwards(Host, self.hosts[index .. self.count - 1], self.hosts[index + 1 .. self.count]);
            self.count -= 1;
            self.hosts[self.count] = .{};
            self.revision +%= 1;
            break;
        }
        self.answer.dropProfile(profile_id);
    }

    /// Whether the slot stands for its machine: not this one, and of several
    /// routes to it the best.
    pub fn shown(self: *const State, index: usize) bool {
        const slot = &self.hosts[index];
        if (slot.runtime_id.isEmpty()) return true;
        if (self.local_runtime_id.eql(slot.runtime_id.slice())) return false;
        for (self.hosts[0..self.count], 0..) |*other, at| {
            if (at == index or !other.runtime_id.eql(slot.runtime_id.slice())) continue;
            const mine = rank(slot);
            const theirs = rank(other);
            if (theirs > mine or (theirs == mine and at < index)) return false;
        }
        return true;
    }

    fn rank(slot: *const Host) u8 {
        return @as(u8, if (slot.online) 2 else 0) + @intFromBool(slot.loaded());
    }

    /// Takes a `chat.question.list` result. A card this app can't read is left
    /// out; the others still show.
    pub fn applyQuestions(self: *State, profile_id: []const u8, result: std.json.Value) !void {
        const slot = self.host(profile_id) orelse return;
        const items = if (result == .object) result.object.get("items") orelse return error.Unreadable else return error.Unreadable;
        if (items != .array) return error.Unreadable;
        const arena = try page.create(std.heap.ArenaAllocator);
        arena.* = .init(page);
        errdefer {
            arena.deinit();
            page.destroy(arena);
        }
        const a = arena.allocator();
        const machine = try a.dupe(u8, slot.machine());
        const profile = try a.dupe(u8, profile_id);
        const label = try a.dupe(u8, slot.labelText());
        var open: std.ArrayList(questions.Card) = .empty;
        next: for (items.array.items) |item| {
            if (open.items.len == MAX_QUESTIONS) break;
            var card = std.json.parseFromValueLeaky(questions.Card, a, item, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch continue;
            if (card.status != .open) continue;
            for (open.items) |*known| if (std.mem.eql(u8, known.id, card.id)) continue :next;
            card.host_id = profile;
            card.runtime_id = machine;
            card.host_label = label;
            try open.append(a, card);
        }
        std.mem.sort(questions.Card, open.items, {}, questions.Card.before);
        slot.freeQuestions();
        slot.question_arena = arena;
        slot.questions = open.items;
        slot.questions_loaded = true;
        slot.questions_failed = false;
        self.revision +%= 1;
    }

    /// Takes a `companion.needs_you.list` result.
    pub fn applyCards(self: *State, profile_id: []const u8, result: std.json.Value) !void {
        const slot = self.host(profile_id) orelse return;
        if (result != .object or result.object.get("cards") == null) return error.Unreadable;
        const read = try page.alloc(composer_mentions.Card, composer_mentions.MAX_CARDS);
        defer page.free(read);
        const kept = try page.dupe(composer_mentions.Card, read[0..composer_mentions.readCards(result, slot.has_questions, read)]);
        if (slot.cards.len > 0) page.free(slot.cards);
        slot.cards = kept;
        slot.needs_loaded = true;
        slot.needs_failed = false;
        self.revision +%= 1;
    }

    pub const List = enum { questions, needs };

    /// The host doesn't know the list: it is older than it.
    pub fn noteUnsupported(self: *State, profile_id: []const u8, list: List) void {
        const slot = self.host(profile_id) orelse return;
        switch (list) {
            .questions => slot.has_questions = false,
            .needs => {
                slot.has_needs = false;
                slot.needs_failed = false;
            },
        }
        self.revision +%= 1;
    }

    pub fn noteFailed(self: *State, profile_id: []const u8, list: List) void {
        const slot = self.host(profile_id) orelse return;
        switch (list) {
            .questions => slot.questions_failed = true,
            .needs => slot.needs_failed = true,
        }
        self.revision +%= 1;
    }

    /// Whether the host has nothing to show, so it can be asked less often.
    pub fn isEmpty(self: *State, profile_id: []const u8) bool {
        const slot = self.host(profile_id) orelse return true;
        return slot.questions.len == 0 and slot.cards.len == 0;
    }

    pub fn find(self: *const State, key: u64) ?questions.Card {
        for (self.hosts[0..self.count], 0..) |*slot, index| {
            if (!self.shown(index)) continue;
            for (slot.questions) |card| if (card.key() == key) return card;
        }
        return null;
    }

    /// The host that shows the card, for whether it may be answered now.
    pub fn hostOf(self: *const State, card: questions.Card) ?*const Host {
        const profile = card.host_id orelse return null;
        for (self.hosts[0..self.count]) |*slot| if (slot.profile_id.eql(profile)) return slot;
        return null;
    }

    pub fn questionCount(self: *const State) usize {
        var count: usize = 0;
        for (self.hosts[0..self.count], 0..) |*slot, index| if (self.shown(index)) {
            count += slot.questions.len;
        };
        return count;
    }

    /// The host took the answer: its card goes at once, not with the next list.
    pub fn retire(self: *State, key: u64) void {
        for (self.hosts[0..self.count]) |*slot| {
            for (slot.questions, 0..) |card, index| if (card.key() == key) {
                std.mem.copyForwards(questions.Card, slot.questions[index .. slot.questions.len - 1], slot.questions[index + 1 ..]);
                slot.questions.len -= 1;
                break;
            };
            for (slot.cards, 0..) |*card, index| if (cardKey(slot, card) == key) {
                const kept = page.alloc(composer_mentions.Card, slot.cards.len - 1) catch break;
                @memcpy(kept[0..index], slot.cards[0..index]);
                @memcpy(kept[index..], slot.cards[index + 1 ..]);
                page.free(slot.cards);
                slot.cards = kept;
                break;
            };
        }
        self.revision +%= 1;
    }

    /// Sends an answer or a question's button to the machine it came from.
    pub fn submit(self: *State, card: questions.Card, params_json: []const u8, now_ms: i64) !void {
        const slot = self.hostOf(card) orelse return error.UnknownHost;
        if (slot.stale()) return error.HostUnavailable;
        try self.answer.begin(slot.profile_id.slice(), card.key(), "chat.question.answer", params_json, now_ms);
    }

    /// Runs a companion card's button on its machine. `key` names the card.
    pub fn act(self: *State, profile_id: []const u8, key: u64, card: *const composer_mentions.Card, action: composer_mentions.CardAction, now_ms: i64) !void {
        const slot = self.host(profile_id) orelse return error.UnknownHost;
        if (slot.stale()) return error.HostUnavailable;
        const request = (try composer_mentions.cardRequestAlloc(page, card, action)) orelse return error.InvalidAction;
        defer page.free(request.params_json);
        try self.answer.begin(profile_id, key, request.method, request.params_json, now_ms);
    }
};

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

fn applyText(state: *State, profile: []const u8, which: State.List, text: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    switch (which) {
        .questions => try state.applyQuestions(profile, parsed.value),
        .needs => try state.applyCards(profile, parsed.value),
    }
}

const ONE =
    \\{"items":[{"id":"dec","thread_id":"t","workspace_id":"w","turn_id":"u","title":"New","status":"open","created_at_ms":20,"questions":[],"host_id":"forged","runtime_id":"forged"},
    \\{"id":"old","thread_id":"t","workspace_id":"w","turn_id":"u","title":"Old","status":"open","created_at_ms":10,"questions":[]},
    \\{"id":"later","thread_id":"t","workspace_id":"w","turn_id":"u","title":"X","status":"from-tomorrow","questions":[]},
    \\{"id":"gone","thread_id":"t","workspace_id":"w","turn_id":"u","title":"X","status":"snoozed","questions":[]}]}
;

test "paired needs: one machine over two profiles counts once, and this machine never" {
    var state: State = .{};
    defer state.deinit();
    state.local_runtime_id.set("rt-here");
    for ([_][2][]const u8{ .{ "ssh", "rt-l" }, .{ "relay", "rt-l" }, .{ "loop", "rt-here" } }) |route| {
        state.noteHost(route[0], .{ .runtime_id = route[1], .label = "Lightning", .online = true, .questions = true });
        try applyText(&state, route[0], .questions, ONE);
    }
    try testing.expectEqual(@as(usize, 2), state.questionCount());
    const card = state.hosts[0].questions[0];
    // Oldest first, and the machine is this app's word, not the host's.
    try testing.expectEqualStrings("old", card.id);
    try testing.expectEqualStrings("rt-l", card.runtime_id.?);
    try testing.expectEqualStrings("ssh", state.find(card.key()).?.host_id.?);
    // The same id on another machine is another card.
    var here = card;
    here.runtime_id = null;
    here.host_id = null;
    try testing.expect(here.key() != card.key());
    // The route that still works stands for the machine.
    state.noteHost("ssh", .{ .runtime_id = "rt-l", .label = "Lightning", .online = false });
    try testing.expectEqualStrings("relay", state.find(card.key()).?.host_id.?);
    state.drop("relay");
    try testing.expectEqualStrings("ssh", state.find(card.key()).?.host_id.?);
    try testing.expect(state.hostOf(card).?.stale());
}

test "paired needs: a failed read keeps the cards but nothing can be answered" {
    var state: State = .{};
    defer state.deinit();
    state.noteHost("p", .{ .runtime_id = "rt", .label = "Lightning", .online = true, .questions = true });
    try applyText(&state, "p", .questions, ONE);
    const card = state.hosts[0].questions[0];
    state.noteFailed("p", .questions);
    try testing.expectEqual(@as(usize, 2), state.questionCount());
    try testing.expectError(error.HostUnavailable, state.submit(card, "{}", 0));
    try applyText(&state, "p", .questions, ONE);
    try state.submit(state.hosts[0].questions[0], "{}", 0);
    try testing.expect(state.answer.needsProfile("p"));
    // Another machine under the same profile: nothing of the old one stays, including a pending answer.
    state.noteHost("p", .{ .runtime_id = "rt-new", .label = "Lightning", .online = true, .questions = true });
    try testing.expectEqual(@as(usize, 0), state.questionCount());
    try testing.expect(!state.answer.needsProfile("p"));
}

test "paired needs: decisions show as cards only on a host without questions" {
    var state: State = .{};
    defer state.deinit();
    const cards =
        \\{"cards":[{"kind":"decision","id":"d","companion_id":"c"},{"kind":"approval","id":"approval:t:1","companion_id":"c"},{"kind":"blocked","id":"b"},{"kind":"budget","id":"x"}]}
    ;
    state.noteHost("new", .{ .runtime_id = "a", .label = "A", .online = true, .questions = true });
    state.noteHost("old", .{ .runtime_id = "b", .label = "B", .online = true });
    try applyText(&state, "new", .needs, cards);
    try applyText(&state, "old", .needs, cards);
    try testing.expectEqual(@as(usize, 1), state.hosts[0].cards.len);
    try testing.expectEqual(@as(usize, 2), state.hosts[1].cards.len);
    try testing.expect(!state.hosts[0].loaded() and state.hosts[1].loaded());
}
