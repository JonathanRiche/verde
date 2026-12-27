//! Which Codex chat holds which chat key (daemon/chat_keys.zig).
//!
//! One `codex app-server` serves every chat and keeps a chat's MCP connection
//! open across turns, so a Codex chat gets one stable key instead of one per
//! turn. Codex forgets it whenever it unloads the chat, and Verde must then
//! send it again: this table keeps the plain keys of the running app-server,
//! in memory only. A key ends with its app-server, its chat or this table's
//! daemon, whichever is first. The end of one of Verde's own connections to
//! the app-server ends no key: every turn has a new one, and Codex still holds
//! the key.
//!
//! The key works only while the chat is running, for whatever the chat's agent
//! started, in any turn. One per turn would mean loading the chat anew each
//! time, which ends its background commands.
//!
//! `codex.zig` decides when a chat gets its key. Whether the agent of the
//! current turn really has one is reported per turn, in `Turn.outcome`.

const std = @import("std");
const chat_keys = @import("../daemon/chat_keys.zig");
const ServiceTier = @import("types.zig").ServiceTier;
const Mutex = @import("../platform/fair_mutex.zig").Mutex;

pub const Key = chat_keys.Key;
pub const Chat = chat_keys.Chat;

/// Whether a turn's agent can show the chat's key.
pub const Outcome = enum(u8) {
    /// Not settled yet. No tool call of the turn can come before it is.
    undecided,
    given,
    /// This Codex is too old for any key. Only what the installed Codex says of
    /// itself decides that, never a config file, a failure or a time limit:
    /// this is what makes a caller token count by itself, so nothing another
    /// agent can bring about may lead here.
    cannot,
    /// Everything else that left the agent without one.
    withheld,
};

/// The turn whose agent this thread is about to run. Only the daemon's turn
/// worker sets it, for as long as the provider runs, so a title, side reply,
/// slash command or any other session never sees one.
pub const Turn = struct {
    registry: *chat_keys.Registry,
    /// The registry's, and safe to use from any thread.
    allocator: std.mem.Allocator,
    chat: Chat,
    /// `chat_keys.Registry.noteAccess`, for a key that is yet to be made.
    supervised: bool = false,
    outcome: *std.atomic.Value(Outcome),
};

threadlocal var current_turn: ?Turn = null;

pub fn setTurn(turn: ?Turn) void {
    current_turn = turn;
}

pub fn currentTurn() ?Turn {
    return current_turn;
}

/// Where a key was sent: only a `verde` server that still has this address,
/// as seen from this folder, may be sent it again.
pub const Place = struct {
    url: []const u8,
    cwd: []const u8,

    pub fn dupe(self: Place, allocator: std.mem.Allocator) !Place {
        const url = try allocator.dupe(u8, self.url);
        errdefer allocator.free(url);
        return .{ .url = url, .cwd = try allocator.dupe(u8, self.cwd) };
    }

    pub fn free(self: Place, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        allocator.free(self.cwd);
    }

    fn eql(self: Place, other: Place) bool {
        return std.mem.eql(u8, self.url, other.url) and std.mem.eql(u8, self.cwd, other.cwd);
    }
};

/// A copy of a chat's key and place. Free with `deinit`.
pub const Held = struct {
    key: Key,
    place: Place,
    /// See `noteResume`.
    reloading_tier: ?ServiceTier,

    pub fn deinit(self: *Held, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, &self.key);
        self.place.free(allocator);
        self.* = undefined;
    }
};

const Entry = struct {
    next: ?*Entry,
    registry: *chat_keys.Registry,
    allocator: std.mem.Allocator,
    /// The app-server process (`Client.owned_server_generation`).
    server: u64,
    chat: Chat,
    /// Codex's own id of the chat. Null until `thread/start` answers.
    codex_thread: ?[]const u8,
    place: Place,
    key: Key,
    resumed_tier: ?ServiceTier = null,
    reloading_tier: ?ServiceTier = null,

    /// Ends the key too.
    fn destroy(self: *Entry) void {
        self.registry.forgetChat(self.allocator, self.chat);
        std.crypto.secureZero(u8, &self.key);
        const allocator = self.allocator;
        allocator.free(self.chat.workspace_id);
        allocator.free(self.chat.thread_id);
        if (self.codex_thread) |id| allocator.free(id);
        self.place.free(allocator);
        allocator.destroy(self);
    }
};

/// Taken before a registry's own lock and after everything else. Nothing here
/// calls out while holding it.
var mutex: Mutex = .{};
var entries: ?*Entry = null;

/// The key to send for a chat Codex is about to load: the one it had, if this
/// app-server knew this very conversation, else a new one that replaces it.
/// Null `codex_thread` is a conversation Codex has yet to start; follow up
/// with `bind`.
pub fn keyFor(turn: Turn, server: u64, codex_thread: ?[]const u8, place: Place) !Key {
    mutex.lock();
    defer mutex.unlock();
    if (codex_thread) |id| if (findLocked(turn, server, id)) |entry| {
        if (entry.place.eql(place)) return entry.key;
    };
    // One stable key per chat, one chat per conversation.
    removeLocked(.{ .chat = .{ .registry = turn.registry, .chat = turn.chat } });
    if (codex_thread) |id| removeLocked(.{ .codex_thread = id });

    const allocator = turn.allocator;
    const entry = try allocator.create(Entry);
    errdefer allocator.destroy(entry);
    const workspace_id = try allocator.dupe(u8, turn.chat.workspace_id);
    errdefer allocator.free(workspace_id);
    const thread_id = try allocator.dupe(u8, turn.chat.thread_id);
    errdefer allocator.free(thread_id);
    const bound: ?[]const u8 = if (codex_thread) |id| try allocator.dupe(u8, id) else null;
    errdefer if (bound) |id| allocator.free(id);
    const own_place = try place.dupe(allocator);
    errdefer own_place.free(allocator);
    entry.* = .{
        .next = entries,
        .registry = turn.registry,
        .allocator = allocator,
        .server = server,
        .chat = .{ .workspace_id = workspace_id, .thread_id = thread_id },
        .codex_thread = bound,
        .place = own_place,
        .key = try turn.registry.issueForChat(allocator, turn.chat),
    };
    turn.registry.noteAccess(turn.chat, turn.supervised);
    entries = entry;
    return entry.key;
}

/// Records the conversation Codex started with the key from `keyFor`.
pub fn bind(turn: Turn, server: u64, codex_thread: []const u8) !void {
    mutex.lock();
    defer mutex.unlock();
    removeLocked(.{ .codex_thread = codex_thread });
    var next = entries;
    while (next) |entry| : (next = entry.next) {
        if (entry.server != server or entry.codex_thread != null) continue;
        if (entry.registry != turn.registry or !entry.chat.eql(turn.chat)) continue;
        entry.codex_thread = try entry.allocator.dupe(u8, codex_thread);
        return;
    }
    return error.UnknownKey;
}

/// The key this app-server was given for a conversation. With a turn, only if
/// it is that chat's.
pub fn held(allocator: std.mem.Allocator, turn: ?Turn, server: u64, codex_thread: []const u8) !?Held {
    mutex.lock();
    defer mutex.unlock();
    const entry = findLocked(turn, server, codex_thread) orelse return null;
    return .{ .key = entry.key, .place = try entry.place.dupe(allocator), .reloading_tier = entry.reloading_tier };
}

/// Whether a conversation is one of the chats this app-server was given a key
/// for.
pub fn isChat(server: u64, codex_thread: []const u8) bool {
    mutex.lock();
    defer mutex.unlock();
    return findLocked(null, server, codex_thread) != null;
}

/// Remembers what an ordinary resume with this service tier did to a loaded
/// chat. Some Codex versions load it anew every time, others only when the
/// tier changes. One that did so twice for the same tier is taken to do it
/// always, and is then sent the key at once instead of being loaded twice.
pub fn noteResume(server: u64, codex_thread: []const u8, tier: ?ServiceTier, loaded_anew: bool) void {
    mutex.lock();
    defer mutex.unlock();
    const entry = findLocked(null, server, codex_thread) orelse return;
    entry.reloading_tier = if (loaded_anew and entry.resumed_tier == tier) tier else null;
    entry.resumed_tier = tier;
}

/// Whether a call that showed `key` was made by the conversation it was given
/// to, or by a sub-agent inside it. `codex_thread` and `codex_session` are what
/// Codex itself wrote in the call's `_meta`. True for a key of another
/// provider, which is not in this table.
pub fn isOwnCall(key: []const u8, codex_thread: ?[]const u8, codex_session: ?[]const u8) bool {
    mutex.lock();
    defer mutex.unlock();
    var next = entries;
    while (next) |entry| : (next = entry.next) {
        if (!std.mem.eql(u8, &entry.key, key)) continue;
        const own = entry.codex_thread orelse return false;
        for ([_]?[]const u8{ codex_thread, codex_session }) |named|
            if (named) |id| if (std.mem.eql(u8, id, own)) return true;
        return false;
    }
    return true;
}

/// The chat is gone, or its Codex turned out not to have the key.
pub fn forgetChat(registry: *chat_keys.Registry, chat: Chat) void {
    mutex.lock();
    defer mutex.unlock();
    removeLocked(.{ .chat = .{ .registry = registry, .chat = chat } });
}

pub fn forgetConversation(codex_thread: []const u8) void {
    mutex.lock();
    defer mutex.unlock();
    removeLocked(.{ .codex_thread = codex_thread });
}

/// The app-server ended, and with it everything that knew a key.
pub fn forgetAll() void {
    mutex.lock();
    defer mutex.unlock();
    removeLocked(.all);
}

/// Call before `registry` goes away.
pub fn forgetRegistry(registry: *chat_keys.Registry) void {
    mutex.lock();
    defer mutex.unlock();
    removeLocked(.{ .registry = registry });
}

/// The chats of `registry` that hold a key. Strings live in `arena`.
pub fn chatsAlloc(arena: std.mem.Allocator, registry: *chat_keys.Registry) ![]Chat {
    mutex.lock();
    defer mutex.unlock();
    var chats: std.ArrayList(Chat) = .empty;
    var next = entries;
    while (next) |entry| : (next = entry.next) {
        if (entry.registry != registry) continue;
        try chats.append(arena, .{
            .workspace_id = try arena.dupe(u8, entry.chat.workspace_id),
            .thread_id = try arena.dupe(u8, entry.chat.thread_id),
        });
    }
    return chats.items;
}

fn findLocked(turn: ?Turn, server: u64, codex_thread: []const u8) ?*Entry {
    var next = entries;
    while (next) |entry| : (next = entry.next) {
        if (entry.server != server) continue;
        if (!std.mem.eql(u8, entry.codex_thread orelse continue, codex_thread)) continue;
        if (turn) |value| if (entry.registry != value.registry or !entry.chat.eql(value.chat)) return null;
        return entry;
    }
    return null;
}

const Match = union(enum) {
    all,
    registry: *chat_keys.Registry,
    chat: struct { registry: *chat_keys.Registry, chat: Chat },
    codex_thread: []const u8,

    fn covers(self: Match, entry: *const Entry) bool {
        return switch (self) {
            .all => true,
            .registry => |registry| entry.registry == registry,
            .chat => |value| entry.registry == value.registry and entry.chat.eql(value.chat),
            .codex_thread => |id| if (entry.codex_thread) |own| std.mem.eql(u8, own, id) else false,
        };
    }
};

fn removeLocked(match: Match) void {
    var link: *?*Entry = &entries;
    while (link.*) |entry| {
        if (match.covers(entry)) {
            link.* = entry.next;
            entry.destroy();
        } else link = &entry.next;
    }
}

/// What the MCP layer hands the daemon as `chat_key`: the key, and which Codex
/// conversation Codex says called. Both parts come from the transport and the
/// client, never from tool arguments.
pub const Shown = struct {
    key: []const u8,
    codex_thread: ?[]const u8 = null,
    codex_session: ?[]const u8 = null,

    const SEPARATOR = ' ';
    const MAX_ID_LEN = 64;

    /// `meta` is the call's `_meta`. Only an id that Codex could have made is
    /// passed on.
    pub fn writeAlloc(allocator: std.mem.Allocator, key: []const u8, meta: std.json.Value) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s} {s} {s}", .{ key, metaId(meta, "threadId"), metaId(meta, "sessionId") });
    }

    /// Slices of `text`. A bare key names no conversation.
    pub fn parse(text: []const u8) Shown {
        var parts = std.mem.splitScalar(u8, text, SEPARATOR);
        return .{ .key = parts.first(), .codex_thread = nonEmpty(parts.next()), .codex_session = nonEmpty(parts.next()) };
    }

    fn nonEmpty(text: ?[]const u8) ?[]const u8 {
        const value = text orelse return null;
        return if (value.len == 0) null else value;
    }

    fn metaId(meta: std.json.Value, name: []const u8) []const u8 {
        if (meta != .object) return "";
        const value = meta.object.get(name) orelse return "";
        if (value != .string or value.string.len > MAX_ID_LEN) return "";
        for (value.string) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return "";
        return value.string;
    }
};

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const TestDaemon = struct {
    registry: chat_keys.Registry = .{},
    outcome: std.atomic.Value(Outcome) = .init(.undecided),

    fn turn(self: *TestDaemon, thread_id: []const u8) Turn {
        return .{ .registry = &self.registry, .allocator = testing.allocator, .chat = .{ .workspace_id = "ws", .thread_id = thread_id }, .outcome = &self.outcome };
    }
    fn deinit(self: *TestDaemon) void {
        forgetRegistry(&self.registry);
        self.registry.deinit(testing.allocator);
    }
    fn always(_: void, _: std.mem.Allocator, _: Chat, _: ?[]const u8) error{OutOfMemory}!?[]const u8 {
        return "running";
    }
    fn good(self: *TestDaemon, key: *const Key) !bool {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        return try self.registry.resolve(arena_state.allocator(), key, {}, always) != null;
    }
};

const here: Place = .{ .url = "http://127.0.0.1:1/mcp", .cwd = "/repo" };

test "a Codex chat keeps its key for as long as its app-server knows it" {
    var daemon: TestDaemon = .{};
    defer daemon.deinit();
    const boss = daemon.turn("boss");
    const first = try keyFor(boss, 1, null, here);
    try testing.expect(try held(testing.allocator, boss, 1, "c-boss") == null);
    try bind(boss, 1, "c-boss");
    try testing.expectEqual(first, try keyFor(boss, 1, "c-boss", here));
    {
        var again = (try held(testing.allocator, boss, 1, "c-boss")).?;
        defer again.deinit(testing.allocator);
        try testing.expectEqual(first, again.key);
        try testing.expectEqualStrings(here.url, again.place.url);
    }
    // Another chat neither gets it nor disturbs it.
    const other = try keyFor(daemon.turn("other"), 1, "c-other", here);
    try testing.expect(!std.mem.eql(u8, &first, &other));
    try testing.expect(try held(testing.allocator, daemon.turn("other"), 1, "c-boss") == null);
    try testing.expect(try daemon.good(&first) and try daemon.good(&other));

    // A new conversation, address, folder or app-server means a new key, and
    // the end of the old one.
    var last = first;
    for ([_]struct { u64, ?[]const u8, Place }{
        .{ 1, null, here },
        .{ 1, "c-boss2", here },
        .{ 1, "c-boss2", .{ .url = "http://127.0.0.1:2/mcp", .cwd = "/repo" } },
        .{ 1, "c-boss2", .{ .url = here.url, .cwd = "/else" } },
        .{ 2, "c-boss2", here },
    }) |step| {
        const next = try keyFor(boss, step[0], step[1], step[2]);
        try testing.expect(!std.mem.eql(u8, &last, &next));
        try testing.expect(!try daemon.good(&last) and try daemon.good(&next));
        last = next;
    }
    // A conversation that changes hands takes no key along.
    const taken = try keyFor(daemon.turn("third"), 2, "c-boss2", here);
    try testing.expect(!try daemon.good(&last) and try daemon.good(&taken));

    forgetAll();
    try testing.expect(!try daemon.good(&taken) and !try daemon.good(&other));
    try testing.expect(entries == null);
}

test "a key ends with its chat and its daemon" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var one: TestDaemon = .{};
    defer one.deinit();
    var two: TestDaemon = .{};
    const kept = try keyFor(one.turn("a"), 1, "c-a", here);
    const gone = try keyFor(one.turn("b"), 1, "c-b", here);
    _ = try keyFor(two.turn("a"), 1, "c-two", here);
    forgetChat(&one.registry, .{ .workspace_id = "ws", .thread_id = "b" });
    try testing.expect(!try one.good(&gone) and try one.good(&kept));
    const chats = try chatsAlloc(arena_state.allocator(), &one.registry);
    try testing.expectEqual(@as(usize, 1), chats.len);
    try testing.expectEqualStrings("a", chats[0].thread_id);
    // It knows how the turn ran that it was made for.
    var low = one.turn("low");
    low.supervised = true;
    const low_key = try keyFor(low, 1, "c-low", here);
    try testing.expect((try one.registry.named(arena_state.allocator(), &low_key)).?.supervised);
    try testing.expect(!(try one.registry.named(arena_state.allocator(), &kept)).?.supervised);
    two.deinit();
    try testing.expect(try one.good(&kept));
    for ([_][]const u8{ "c-a", "c-low" }) |conversation| forgetConversation(conversation);
    try testing.expect(entries == null and !try one.good(&kept));
}

test "only the conversation that was given a key, or its sub-agents, may show it" {
    var daemon: TestDaemon = .{};
    defer daemon.deinit();
    const boss = daemon.turn("boss");
    const key = try keyFor(boss, 1, null, here);
    // Codex has not even said which conversation it is.
    try testing.expect(!isOwnCall(&key, "c-boss", "c-boss"));
    try bind(boss, 1, "c-boss");
    try testing.expect(isOwnCall(&key, "c-boss", null));
    try testing.expect(isOwnCall(&key, "c-child", "c-boss"));
    for ([_][2]?[]const u8{ .{ null, null }, .{ "c-peer", null }, .{ "c-peer", "c-peer" }, .{ null, "c-peer" } }) |call|
        try testing.expect(!isOwnCall(&key, call[0], call[1]));
    // Other providers' keys are none of this table's business.
    const foreign: Key = @splat('f');
    try testing.expect(isOwnCall(&foreign, null, null));
}

test "a shown key carries what Codex says about the caller, and nothing odd" {
    const allocator = testing.allocator;
    const key = chat_keys.PREFIX ++ comptime @as([64]u8, @splat('a'));
    const cases = [_]struct { []const u8, ?[]const u8, ?[]const u8 }{
        .{ "{\"threadId\":\"019b-a\",\"sessionId\":\"019b-b\"}", "019b-a", "019b-b" },
        .{ "{\"threadId\":\"019b-a\"}", "019b-a", null },
        .{ "{\"sessionId\":\"019b-b\"}", null, "019b-b" },
        .{ "{\"threadId\":\"a c-boss\",\"sessionId\":7}", null, null },
        .{ "{\"threadId\":\"" ++ comptime @as([65]u8, @splat('a')) ++ "\"}", null, null },
        .{ "null", null, null },
    };
    for (cases) |case| {
        const meta = try std.json.parseFromSlice(std.json.Value, allocator, case[0], .{});
        defer meta.deinit();
        const text = try Shown.writeAlloc(allocator, key, meta.value);
        defer allocator.free(text);
        const shown = Shown.parse(text);
        try testing.expectEqualStrings(key, shown.key);
        try testing.expectEqualDeep(case[1], shown.codex_thread);
        try testing.expectEqualDeep(case[2], shown.codex_session);
    }
    try testing.expectEqualDeep(Shown{ .key = key }, Shown.parse(key));
}
