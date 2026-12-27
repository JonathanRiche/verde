//! A key that proves which chat an agent's tool call comes from.
//!
//! The daemon gives the agent process of a running turn a random key, on the
//! chat's own `verde` MCP connection (`X-Verde-Chat-Key`), and the MCP layer
//! hands it back in the daemon field `chat_key`. Only that transport may
//! supply it: tool arguments never do. It says nothing about companions, so
//! it is not a `caller_token`, and only code that opts in reads it.
//!
//! Two kinds, both good only while a turn of the chat is running:
//! - a turn key, new each turn, for agents that start a process or session
//!   per turn (`issueForTurn`, `endTurn`);
//! - a chat key that stays the same across turns, for an agent whose
//!   connection outlives them (`issueForChat`, `forgetChat`). It is good
//!   only while the chat is running, but in every turn: a command left over
//!   from an earlier turn can show it again in a later one. It never names
//!   another chat, and it does not say which turn used it.
//!
//! Only hashes are kept, in memory, so a restarted daemon knows none.
//! The plain key is returned once. Never put it in a prompt, a command line,
//! an environment, a log, the store or a reply; `secret_text.zig` is the
//! safety net for text an agent wrote.

const std = @import("std");
const Mutex = @import("../platform/fair_mutex.zig").Mutex;
const secret_pieces = @import("secret_pieces.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const Hash = [Sha256.digest_length]u8;

pub const HEADER = "X-Verde-Chat-Key";
/// The daemon request field the MCP layer copies the header into.
pub const FIELD = "chat_key";
pub const PREFIX = "vck1_";
const SECRET_BYTES = 32;
pub const KEY_LEN = PREFIX.len + SECRET_BYTES * 2;
pub const Key = [KEY_LEN]u8;

pub const Chat = @import("caller_token.zig").Caller;

/// What a key names. `turn_id` is the turn a turn key was made for. A chat
/// key proves no turn, so it is null there: never log, limit or approve by a
/// guess at it.
pub const Live = struct { chat: Chat, turn_id: ?[]const u8 };

const Owner = struct {
    chat: Chat,
    /// Null for a chat key.
    turn_id: ?[]const u8,
    /// `noteAccess`.
    supervised: bool = false,
    /// Finds the key in text where its beginning was cut off.
    probes: secret_pieces.Probes(SECRET_BYTES * 2) = @splat(0),

    fn deinit(self: Owner, allocator: std.mem.Allocator) void {
        allocator.free(self.chat.workspace_id);
        allocator.free(self.chat.thread_id);
        if (self.turn_id) |id| allocator.free(id);
    }

    fn dupe(self: Owner, allocator: std.mem.Allocator) error{OutOfMemory}!Owner {
        const workspace_id = try allocator.dupe(u8, self.chat.workspace_id);
        errdefer allocator.free(workspace_id);
        const thread_id = try allocator.dupe(u8, self.chat.thread_id);
        errdefer allocator.free(thread_id);
        return .{
            .chat = .{ .workspace_id = workspace_id, .thread_id = thread_id },
            .turn_id = if (self.turn_id) |id| try allocator.dupe(u8, id) else null,
            .supervised = self.supervised,
        };
    }
};

pub const Registry = struct {
    /// Only the lock of `secret_pieces` is taken while it is held.
    mutex: Mutex = .{},
    owners: std.AutoHashMapUnmanaged(Hash, Owner) = .empty,

    pub fn deinit(self: *Registry, allocator: std.mem.Allocator) void {
        var owners = self.owners.valueIterator();
        while (owners.next()) |owner| {
            secret_pieces.forget(&owner.probes);
            owner.deinit(allocator);
        }
        self.owners.deinit(allocator);
        self.* = undefined;
    }

    /// A key for one turn. Pair with `endTurn`.
    pub fn issueForTurn(self: *Registry, allocator: std.mem.Allocator, chat: Chat, turn_id: []const u8) !Key {
        return self.issue(allocator, .{ .chat = chat, .turn_id = turn_id });
    }

    /// The chat's stable key, replacing any earlier one. The caller must hold
    /// on to it for as long as the agent's connection lives; it cannot be
    /// asked for again. Pair with `forgetChat`.
    pub fn issueForChat(self: *Registry, allocator: std.mem.Allocator, chat: Chat) !Key {
        return self.issue(allocator, .{ .chat = chat, .turn_id = null });
    }

    pub fn endTurn(self: *Registry, allocator: std.mem.Allocator, chat: Chat, turn_id: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.removeLocked(allocator, .{ .chat = chat, .turn_id = turn_id });
    }

    /// Ends the chat's stable key. Turn keys end with their turn.
    pub fn forgetChat(self: *Registry, allocator: std.mem.Allocator, chat: Chat) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.removeLocked(allocator, .{ .chat = chat, .turn_id = null });
    }

    /// The chat, and turn if known, behind `text`, or null for anything that proves
    /// nothing: not a key, not one of ours, or no such turn running.
    ///
    /// `liveTurn(context, arena, chat, turn_id)` answers from the caller's own
    /// turn state: the id of the chat's running turn, only `turn_id` when that
    /// is set. It is called without this registry's lock. Strings live in
    /// `arena`.
    pub fn resolve(
        self: *Registry,
        arena: std.mem.Allocator,
        text: []const u8,
        context: anytype,
        comptime liveTurn: fn (@TypeOf(context), std.mem.Allocator, Chat, ?[]const u8) error{OutOfMemory}!?[]const u8,
    ) error{OutOfMemory}!?Live {
        if (!isKey(text)) return null;
        const owner = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            const found = self.owners.get(hashOf(text)) orelse return null;
            break :blk try found.dupe(arena);
        };
        if (try liveTurn(context, arena, owner.chat, owner.turn_id) == null) return null;
        return .{ .chat = owner.chat, .turn_id = owner.turn_id };
    }

    /// The chat a key was made for, also when it isn't at work: this proves
    /// nothing about a turn. `supervised` is how the chat's last turn with the
    /// key ran. Null for a key that is not one of ours any more.
    pub fn named(self: *Registry, arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?struct { chat: Chat, supervised: bool } {
        if (!isKey(text)) return null;
        self.mutex.lock();
        defer self.mutex.unlock();
        const found = self.owners.get(hashOf(text)) orelse return null;
        return .{ .chat = (try found.dupe(arena)).chat, .supervised = found.supervised };
    }

    /// Remembers with the chat's keys how the turn runs that has them now: what
    /// the agent still does after the turn, it does with no more than that.
    pub fn noteAccess(self: *Registry, chat: Chat, supervised: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var owners = self.owners.valueIterator();
        while (owners.next()) |owner| if (owner.chat.eql(chat)) {
            owner.supervised = supervised;
        };
    }

    fn issue(self: *Registry, allocator: std.mem.Allocator, owner: Owner) !Key {
        if (owner.chat.workspace_id.len == 0 or owner.chat.thread_id.len == 0) return error.InvalidChat;
        if (owner.turn_id) |id| if (id.len == 0) return error.InvalidTurn;
        var secret: [SECRET_BYTES]u8 = undefined;
        defer std.crypto.secureZero(u8, &secret);
        try std.Io.Threaded.global_single_threaded.io().randomSecure(&secret);
        const key: Key = (PREFIX ++ std.fmt.bytesToHex(secret, .lower)).*;
        var kept = try owner.dupe(allocator);
        errdefer kept.deinit(allocator);
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.owners.ensureUnusedCapacity(allocator, 1);
        self.removeLocked(allocator, owner);
        kept.probes = secret_pieces.remember(SECRET_BYTES * 2, key[PREFIX.len..]);
        self.owners.putAssumeCapacityNoClobber(hashOf(&key), kept);
        return key;
    }

    fn removeLocked(self: *Registry, allocator: std.mem.Allocator, owner: Owner) void {
        var entries = self.owners.iterator();
        while (entries.next()) |entry| {
            const kept = entry.value_ptr.*;
            if (!kept.chat.eql(owner.chat)) continue;
            const same_turn = if (kept.turn_id) |a| if (owner.turn_id) |b| std.mem.eql(u8, a, b) else false else owner.turn_id == null;
            if (!same_turn) continue;
            const hash = entry.key_ptr.*;
            secret_pieces.forget(&kept.probes);
            kept.deinit(allocator);
            _ = self.owners.remove(hash);
            // At most one key per owner.
            return;
        }
    }
};

fn hashOf(text: []const u8) Hash {
    var hash: Hash = undefined;
    Sha256.hash(text, &hash, .{});
    return hash;
}

/// Whether `text` has the shape of a key.
pub fn isKey(text: []const u8) bool {
    if (text.len != KEY_LEN or !std.mem.startsWith(u8, text, PREFIX)) return false;
    for (text[PREFIX.len..]) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

/// Stands in for the daemon's turn state.
const TestTurns = struct {
    const Turn = struct { chat: Chat, turn_id: []const u8, live: bool = true };
    turns: []const Turn,

    fn liveTurn(self: TestTurns, _: std.mem.Allocator, chat: Chat, turn_id: ?[]const u8) error{OutOfMemory}!?[]const u8 {
        for (self.turns) |turn| {
            if (!turn.live or !turn.chat.eql(chat)) continue;
            if (turn_id) |id| if (!std.mem.eql(u8, id, turn.turn_id)) continue;
            return turn.turn_id;
        }
        return null;
    }
};

const alpha: Chat = .{ .workspace_id = "ws", .thread_id = "alpha" };
const beta: Chat = .{ .workspace_id = "ws", .thread_id = "beta" };

test "a turn key names its own chat and turn while that turn runs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry: Registry = .{};
    defer registry.deinit(testing.allocator);

    const alpha_key = try registry.issueForTurn(testing.allocator, alpha, "a1");
    const beta_key = try registry.issueForTurn(testing.allocator, beta, "b1");
    try testing.expect(isKey(&alpha_key) and !std.mem.eql(u8, &alpha_key, &beta_key));
    const both: TestTurns = .{ .turns = &.{ .{ .chat = alpha, .turn_id = "a1" }, .{ .chat = beta, .turn_id = "b1" } } };
    const a = (try registry.resolve(arena, &alpha_key, both, TestTurns.liveTurn)).?;
    const b = (try registry.resolve(arena, &beta_key, both, TestTurns.liveTurn)).?;
    try testing.expect(a.chat.eql(alpha) and b.chat.eql(beta));
    try testing.expectEqualStrings("a1", a.turn_id.?);
    try testing.expectEqualStrings("b1", b.turn_id.?);

    // The turn is over although nobody told the registry yet; a later turn of
    // the same chat does not revive the key.
    const later: TestTurns = .{ .turns = &.{ .{ .chat = alpha, .turn_id = "a1", .live = false }, .{ .chat = alpha, .turn_id = "a2" } } };
    try testing.expect((try registry.resolve(arena, &alpha_key, later, TestTurns.liveTurn)) == null);
    const next_key = try registry.issueForTurn(testing.allocator, alpha, "a2");
    try testing.expectEqualStrings("a2", (try registry.resolve(arena, &next_key, later, TestTurns.liveTurn)).?.turn_id.?);

    // Told, it is gone for good; the other keys are untouched.
    registry.endTurn(testing.allocator, alpha, "a1");
    try testing.expect((try registry.resolve(arena, &alpha_key, both, TestTurns.liveTurn)) == null);
    try testing.expect((try registry.resolve(arena, &beta_key, both, TestTurns.liveTurn)) != null);
    try testing.expect((try registry.resolve(arena, &next_key, later, TestTurns.liveTurn)) != null);
}

test "a chat key works in every turn of its chat and never between them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry: Registry = .{};
    defer registry.deinit(testing.allocator);

    const key = try registry.issueForChat(testing.allocator, alpha);
    const turn_key = try registry.issueForTurn(testing.allocator, alpha, "a1");
    for ([_][]const u8{ "a1", "a2" }) |turn_id| {
        const running: TestTurns = .{ .turns = &.{ .{ .chat = beta, .turn_id = "b1" }, .{ .chat = alpha, .turn_id = turn_id } } };
        const live = (try registry.resolve(arena, &key, running, TestTurns.liveTurn)).?;
        try testing.expect(live.chat.eql(alpha));
        // Any of its turns may be the one that shows it.
        try testing.expect(live.turn_id == null);
    }
    const idle: TestTurns = .{ .turns = &.{ .{ .chat = beta, .turn_id = "b1" }, .{ .chat = alpha, .turn_id = "a2", .live = false } } };
    try testing.expect((try registry.resolve(arena, &key, idle, TestTurns.liveTurn)) == null);
    try testing.expect((try registry.named(arena, &key)).?.chat.eql(alpha));
    try testing.expect((try registry.named(arena, PREFIX)) == null);

    const running: TestTurns = .{ .turns = &.{.{ .chat = alpha, .turn_id = "a1" }} };
    // The end of a turn is not the end of the chat's key, nor the reverse.
    registry.endTurn(testing.allocator, alpha, "a1");
    try testing.expect((try registry.resolve(arena, &turn_key, running, TestTurns.liveTurn)) == null);
    try testing.expect((try registry.resolve(arena, &key, running, TestTurns.liveTurn)) != null);
    // One stable key per chat: a new one replaces it.
    const replaced = try registry.issueForChat(testing.allocator, alpha);
    try testing.expect((try registry.resolve(arena, &key, running, TestTurns.liveTurn)) == null);
    try testing.expect((try registry.resolve(arena, &replaced, running, TestTurns.liveTurn)) != null);
    registry.forgetChat(testing.allocator, alpha);
    try testing.expect((try registry.resolve(arena, &replaced, running, TestTurns.liveTurn)) == null);
    try testing.expectEqual(@as(u32, 0), registry.owners.count());
}

test "nothing but an issued key resolves and the registry holds no plain key" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry: Registry = .{};
    defer registry.deinit(testing.allocator);
    var other: Registry = .{};
    defer other.deinit(testing.allocator);

    const key = try registry.issueForTurn(testing.allocator, alpha, "a1");
    const running: TestTurns = .{ .turns = &.{.{ .chat = alpha, .turn_id = "a1" }} };
    // Another daemon's key, a cut, padded or upper-cased one, and junk.
    const foreign = try other.issueForTurn(testing.allocator, alpha, "a1");
    var upper = key;
    _ = std.ascii.upperString(upper[PREFIX.len..], key[PREFIX.len..]);
    const padded = try std.fmt.allocPrint(arena, " {s}", .{&key});
    const stripped = key[PREFIX.len..];
    const same_case = std.mem.eql(u8, &upper, &key);
    for ([_][]const u8{ &foreign, key[0 .. KEY_LEN - 1], padded, stripped, "", PREFIX, "vct1.a.b.c" }) |text|
        try testing.expect((try registry.resolve(arena, text, running, TestTurns.liveTurn)) == null);
    if (!same_case) try testing.expect((try registry.resolve(arena, &upper, running, TestTurns.liveTurn)) == null);
    try testing.expectError(error.InvalidChat, registry.issueForChat(testing.allocator, .{ .workspace_id = "ws", .thread_id = "" }));
    try testing.expectError(error.InvalidTurn, registry.issueForTurn(testing.allocator, alpha, ""));

    var owners = registry.owners.iterator();
    while (owners.next()) |entry| {
        try testing.expect(std.mem.indexOf(u8, entry.key_ptr, key[PREFIX.len..][0..32]) == null);
        try testing.expect(std.mem.indexOf(u8, entry.value_ptr.turn_id.?, PREFIX) == null);
    }
}
