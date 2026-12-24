//! Chats that only the person, the chat itself and the companion that owns it
//! may read through Verde. The mark is off for every chat: nothing sets it yet,
//! and no tool, command or client can. Until something does, every read answers
//! as it always did: whether any chat is private is kept in memory (`inUse`),
//! and while none is, nobody looks at the table. A store in trouble then costs
//! an agent nothing for a mark that nobody uses.
//!
//! Once a chat is private and the store can't say which one (it is in trouble,
//! or already closed because the daemon ends), an agent's read is refused. What
//! an agent did stays done: its answer loses its text and never turns into an
//! error.
//!
//! `mayRead` is the one rule. Requests go through `Hidden`: it holds every id
//! that names a chat this reader may not read, refuses a read that asks for one
//! and blanks what a list says about one. Text the daemon itself carries to
//! another agent asks `mayRead` first.
//!
//! Who is asking is decided as for approvals: an agent has to prove which chat
//! it is, or it is nobody's owner. Anything without an agent's marks is the
//! person.
//!
//! What gets round it: files on disk (the store, provider sessions, what the
//! chat wrote), a program that uses Verde's sockets without the marks, an older
//! MCP bridge or CLI that sends none, a terminal, screenshot or web page that
//! shows the chat, text another chat already has, and what a paired machine
//! keeps of a chat it runs here.
//!
//! A side ledger like `chat_starters`. An older daemon keeps the rows but does
//! not know them: while it runs, agents can read these chats. `reconcile` finds
//! the ones it moved or deleted.

const std = @import("std");
const zqlite = @import("zqlite");
const headless = @import("headless");
const chat_origins = @import("chat_origins.zig");
const chat_starters = @import("chat_starters.zig");

const log = std.log.scoped(.chat_private);
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Chat = chat_starters.Chat;

pub const REFUSAL_CODE = "access_denied";
pub const REFUSAL = "This chat is private. Only the person, the chat itself and the companion that owns it can read it.";
pub const TITLE = @import("request_caller.zig").PRIVATE_TITLE;
/// Stands in for what a private chat reports to a chat that may not read it.
pub const REPORT = "This chat is private, so its text is not shown here. The person can read it in Verde.";

/// Stands next to what is left of an answer that could not be checked.
pub const UNCHECKED = "Verde can't tell right now which chats are private, so this answer has no text. If it is no error, what you asked for was done.";
pub const NOTE_FIELD = "private_note";

/// Daemon-made param of `chat.thread.list`: a JSON list of `searchKeyAlloc`.
/// Whether a search finds a chat already says what is in it, so the search
/// leaves these out before it cuts a page.
pub const SKIP_FIELD = "_hidden_chats";

const SQL: [:0]const u8 =
    \\create table if not exists chat_private (
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ since_ms integer not null,
    \\ primary key(workspace_id, local_thread_id)
    \\);
;

/// What this process knows of its store. The daemon opens one, so one answer is
/// enough. It outlives the store: a private chat stays private while the daemon
/// ends. It never goes back from `some`, which only costs a look.
///
/// `unknown` is a table that could not be read when the store opened. Nothing
/// sets a mark yet, so it counts as none. Once something does, it has to count
/// as `some` until the table can be read.
const Known = enum(u8) { unknown, none, some };
var known: std.atomic.Value(Known) = .init(.unknown);

/// Whether to look at the marks at all.
pub fn inUse() bool {
    return known.load(.acquire) == .some;
}

/// Whether this process opened the store and found no mark. Not the opposite of
/// `inUse`: a process without the store has to ask the daemon.
pub fn seenNone() bool {
    return known.load(.acquire) == .none;
}

/// Tests share one process, and each opens stores of its own.
pub fn forgetSeenForTest(as: enum { unknown, none }) void {
    known.store(if (as == .none) .none else .unknown, .release);
}

/// Once per store, before anybody asks. A mark that can't be read is no reason
/// not to open the store.
pub fn initialize(conn: zqlite.Conn) void {
    const found = prepare(conn) catch |err| {
        log.warn("private chats not read, so none is hidden: {s}", .{@errorName(err)});
        if (!inUse()) known.store(.unknown, .release);
        return;
    };
    if (!found and !inUse()) known.store(.none, .release);
}

fn prepare(conn: zqlite.Conn) !bool {
    try conn.execNoArgs(SQL);
    if (!try any(conn)) return false;
    known.store(.some, .release);
    reconcile(conn) catch |err| log.warn("private chats not followed: {s}", .{@errorName(err)});
    return true;
}

pub fn set(conn: zqlite.Conn, chat: Chat, now_ms: i64) !void {
    if (chat.workspace_id.len == 0 or chat.thread_id.len == 0) return error.InvalidParams;
    // First, so that nobody reads between the two.
    known.store(.some, .release);
    try conn.exec("insert or ignore into chat_private(workspace_id,local_thread_id,since_ms) values(?,?,?)", .{ chat.workspace_id, chat.thread_id, now_ms });
}

pub fn clear(conn: zqlite.Conn, chat: Chat) !void {
    try conn.exec("delete from chat_private where workspace_id=? and local_thread_id=?", .{ chat.workspace_id, chat.thread_id });
}

pub fn isPrivate(conn: zqlite.Conn, chat: Chat) !bool {
    var row = (try conn.row("select 1 from chat_private where workspace_id=? and local_thread_id=?", .{ chat.workspace_id, chat.thread_id })) orelse return false;
    row.deinit();
    return true;
}

/// Whether any chat is private at all.
pub fn any(conn: zqlite.Conn) !bool {
    var row = (try conn.row("select 1 from chat_private limit 1", .{})) orelse return false;
    row.deinit();
    return true;
}

/// With a chat's own move. One that is missed is caught up by `reconcile`.
pub fn move(conn: zqlite.Conn, from: Chat, to_workspace_id: []const u8) !void {
    if (!inUse()) return;
    try conn.exec("update or replace chat_private set workspace_id=? where workspace_id=? and local_thread_id=?", .{ to_workspace_id, from.workspace_id, from.thread_id });
}

/// After chats were deleted or moved in bulk, or by a daemon that does not know
/// this table. A mark goes with its chat to wherever that lives now, and ends
/// only when the chat and its turns are gone.
pub fn reconcile(conn: zqlite.Conn) !void {
    if (!inUse() or !try any(conn)) return;
    const gone = comptime chat_starters.goneSql("chat_private", "workspace_id", "local_thread_id");
    try conn.execNoArgs("insert or ignore into chat_private select w.workspace_id,t.local_thread_id,chat_private.since_ms " ++
        "from chat_private join threads t on t.local_thread_id=chat_private.local_thread_id join workspaces w on w.id=t.workspace_id where " ++ gone);
    try conn.execNoArgs("delete from chat_private where " ++ gone);
}

// ---- the rule ---------------------------------------------------------------

pub const Reader = union(enum) {
    person,
    /// An agent that did not prove which chat it is.
    unproven_agent,
    chat: Chat,
};

/// Whether `reader` may read `chat` through Verde. Caller holds the store mutex
/// or a read view.
pub fn mayRead(conn: zqlite.Conn, arena: Allocator, reader: Reader, chat: Chat) !bool {
    if (reader == .person or !inUse() or !try isPrivate(conn, chat)) return true;
    const own = switch (reader) {
        .person => unreachable,
        .unproven_agent => return false,
        .chat => |value| value,
    };
    if (own.eql(chat)) return true;
    const companion = (try chat_origins.companionTalkingIn(conn, arena, own)) orelse return false;
    const owner = (try chat_origins.chainOf(conn, arena, chat)).owner() orelse return false;
    return std.mem.eql(u8, owner, companion);
}

/// `mayRead` for text the daemon carries along with something else, which must
/// not fail with it: false when it can't tell.
pub fn mayBeTold(conn: zqlite.Conn, arena: Allocator, reader: Reader, chat: Chat) bool {
    return mayRead(conn, arena, reader, chat) catch |err| {
        log.warn("private chat not checked: {s}", .{@errorName(err)});
        return false;
    };
}

// ---- requests ---------------------------------------------------------------

/// What a reader may not read, by every id a request or an answer names it with.
pub const Hidden = struct {
    chats: []const Chat,
    ids: std.StringHashMapUnmanaged(void) = .empty,

    /// Null when nothing is hidden from `reader`.
    pub fn load(conn: zqlite.Conn, arena: Allocator, reader: Reader) !?Hidden {
        if (reader == .person or !inUse() or !try any(conn)) return null;
        var marked: std.ArrayList(Chat) = .empty;
        {
            var rows = try conn.rows("select workspace_id,local_thread_id from chat_private", .{});
            defer rows.deinit();
            while (rows.next()) |row| try marked.append(arena, .{ .workspace_id = try arena.dupe(u8, row.text(0)), .thread_id = try arena.dupe(u8, row.text(1)) });
            if (rows.err) |err| return err;
        }
        var chats: std.ArrayList(Chat) = .empty;
        for (marked.items) |chat| if (!try mayRead(conn, arena, reader, chat)) try chats.append(arena, chat);
        if (chats.items.len == 0) return null;
        var self: Hidden = .{ .chats = chats.items };
        for (self.chats) |chat| {
            try self.add(arena, chat.thread_id);
            var rows = try conn.rows(
                \\select t.provider_thread_id from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=?1 and t.local_thread_id=?2
                \\union select turn_id from chat_turns where workspace_id=?1 and local_thread_id=?2
                \\union select task_id from chat_tasks where workspace_id=?1 and local_thread_id=?2
                \\union select id from companion_decisions where workspace_id=?1 and thread_id=?2
                // A schedule that opens a new chat names its maker nowhere else.
                // Its parent says who made one that has no proven maker.
                \\union select id from schedules where (maker_workspace_id=?1 and maker_thread_id=?2)
                \\ or (maker_thread_id is null and coalesce(parent_workspace_id,workspace_id)=?1 and parent_thread_id=?2)
            , .{ chat.workspace_id, chat.thread_id });
            defer rows.deinit();
            while (rows.next()) |row| if (row.nullableText(0)) |id| try self.add(arena, try arena.dupe(u8, id));
            if (rows.err) |err| return err;
        }
        return self;
    }

    /// Another id of a hidden chat, such as a turn that only runs so far.
    pub fn add(self: *Hidden, arena: Allocator, id: []const u8) !void {
        if (id.len > 0) try self.ids.put(arena, id, {});
    }

    pub fn contains(self: Hidden, chat: Chat) bool {
        for (self.chats) |hidden| if (hidden.eql(chat)) return true;
        return false;
    }

    /// Whether `text` is one of the ids, alone or as part of a longer one such
    /// as `turn:<turn id>` or `<chat id>#2`.
    fn names(self: Hidden, text: []const u8) bool {
        if (text.len == 0 or text.len > MAX_ID_BYTES) return false;
        if (self.ids.contains(text)) return true;
        var start: usize = 0;
        while (true) {
            var end = start;
            while (std.mem.findAnyPos(u8, text, end, ID_BREAKS)) |at| : (end = at + 1) if (self.ids.contains(text[start..at])) return true;
            if (start > 0 and self.ids.contains(text[start..])) return true;
            start = (std.mem.findAnyPos(u8, text, start, ID_BREAKS) orelse return false) + 1;
        }
    }

    /// Whether to refuse the request: a read that asks for a hidden chat.
    pub fn refuses(self: Hidden, method: []const u8, params: Value) bool {
        return isRead(method) and self.asksFor(params);
    }

    fn asksFor(self: Hidden, value: Value) bool {
        switch (value) {
            .string => |text| return self.names(text),
            .array => |items| for (items.items) |item| if (self.asksFor(item)) return true,
            .object => |object| for (object.keys(), object.values()) |key, item| {
                if (!isOneOf(key, &CONTENT_KEYS) and self.asksFor(item)) return true;
            },
            else => {},
        }
        return false;
    }

    /// For `SKIP_FIELD`.
    pub fn searchSkipAlloc(self: Hidden, arena: Allocator) ![]const u8 {
        const keys = try arena.alloc([]const u8, self.chats.len);
        for (keys, self.chats) |*key, chat| key.* = try std.fmt.allocPrint(arena, "{s} {s}", .{ chat.workspace_id, chat.thread_id });
        return std.json.Stringify.valueAlloc(arena, keys, .{});
    }

    /// `response` without anything of a hidden chat but its ids, state and
    /// numbers. Allocated with `allocator`.
    pub fn blankAlloc(self: Hidden, allocator: Allocator, arena: Allocator, response: []const u8) ![]u8 {
        var value = try std.json.parseFromSliceLeaky(Value, arena, response, .{ .parse_numbers = false });
        try self.blank(arena, &value, false);
        return std.json.Stringify.valueAlloc(allocator, value, .{});
    }

    fn blank(self: Hidden, arena: Allocator, value: *Value, hidden: bool) error{OutOfMemory}!void {
        switch (value.*) {
            .array => |items| for (items.items) |*item| try self.blank(arena, item, hidden),
            .object => |*object| {
                const whole = hidden or self.isAbout(object.*);
                const parent = !whole and self.namesParent(object.*);
                for (object.keys(), object.values()) |key, *item| {
                    if (whole or self.names(key)) {
                        switch (item.*) {
                            .string => |text| if (!keepsText(key) and !(std.mem.eql(u8, key, "owner") and self.names(text))) {
                                item.* = .{ .string = if (isOneOf(key, &TITLE_KEYS)) TITLE else "" };
                            },
                            .array => item.* = .{ .array = .init(arena) },
                            .object => try self.blank(arena, item, true),
                            else => {},
                        }
                    } else if (parent and std.mem.startsWith(u8, key, "parent_") and item.* == .string and !keepsText(key)) {
                        item.* = .{ .string = TITLE };
                    } else try self.blank(arena, item, false);
                }
                if (whole and !hidden) try object.put(arena, "private", .{ .bool = true });
            },
            else => {},
        }
    }

    /// Whether an object tells about a hidden chat. One that only points to it,
    /// as a companion does to its conversation, does not.
    fn isAbout(self: Hidden, object: std.json.ObjectMap) bool {
        if (object.contains("look") and object.contains("shape")) return false;
        for (object.keys(), object.values()) |key, item| switch (item) {
            .string => |text| if (!isOneOf(key, &CONTENT_KEYS) and !startsWithAny(key, &POINTER_KEYS) and self.names(text)) return true,
            // `{thread: {...}, draft: "..."}`
            .object => |inner| if (isOneOf(key, &.{ "thread", "chat", "turn", "target" }) and self.isAbout(inner)) return true,
            else => {},
        };
        return false;
    }

    fn namesParent(self: Hidden, object: std.json.ObjectMap) bool {
        for (object.keys(), object.values()) |key, item|
            if (item == .string and std.mem.startsWith(u8, key, "parent_") and self.names(item.string)) return true;
        return false;
    }
};

/// Whether a request is for reading. A message to a chat, or a mark on it,
/// reads nothing and works as before.
pub fn isRead(method: []const u8) bool {
    if (startsWithAny(method, &.{ "lease.", "daemon." })) return false;
    return !headless.isMutatingMethod(method) or startsWithAny(method, &.{ "chat.rewind.", "git.changes.", "provider.thread.sync" });
}

/// `response` without any text, for what is already done when nobody can say
/// what in it is private: ids, state, numbers and `note` stay. Allocated with
/// `allocator`.
pub fn withoutTextAlloc(allocator: Allocator, arena: Allocator, response: []const u8, note: []const u8) error{OutOfMemory}![]u8 {
    var value = std.json.parseFromSliceLeaky(Value, arena, response, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => .null,
    };
    if (value != .object) value = .{ .object = .empty };
    const envelope = &value.object;
    const nothing: Hidden = .{ .chats = &.{} };
    for (envelope.keys(), envelope.values()) |key, *item| {
        if (isOneOf(key, &.{ "id", "jsonrpc", "ok", "error" })) continue;
        switch (item.*) {
            .object => try nothing.blank(arena, item, true),
            .array => item.* = .{ .array = .init(arena) },
            .string => item.* = .{ .string = "" },
            else => {},
        }
    }
    const failure = if (envelope.getPtr("error")) |found| (if (found.* == .object) &found.object else null) else null;
    if (failure) |object| {
        const code = object.get("code") orelse .null;
        object.* = .empty;
        try object.put(arena, "code", code);
        try object.put(arena, "message", .{ .string = note });
    } else {
        const result = try envelope.getOrPut(arena, "result");
        if (!result.found_existing or result.value_ptr.* != .object) result.value_ptr.* = .{ .object = .empty };
        try result.value_ptr.object.put(arena, NOTE_FIELD, .{ .string = note });
    }
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

const MAX_ID_BYTES = 512;
const ID_BREAKS = ":#";
const TITLE_KEYS = [_][]const u8{ "title", "thread_title", "name", "owner_title" };
/// What people and agents wrote. An id in there names nothing.
const CONTENT_KEYS = [_][]const u8{ "body", "text", "prompt", "title", "thread_title", "summary", "description", "draft", "query", "content" };
const POINTER_KEYS = [_][]const u8{ "parent_", "selected_", "active_", "companion_thread" };
/// What a chat is doing, not what it says.
const STATE_KEYS = [_][]const u8{
    "id",        "status",   "state",   "kind",      "type",             "source",    "topic",       "classification",
    "attention", "provider", "harness", "model_ref", "reasoning_effort", "fast_mode", "access_mode", "owner_kind",
};

fn keepsText(key: []const u8) bool {
    // Agents keep their own copy of the talk under this one.
    if (std.mem.eql(u8, key, "provider_thread_id")) return false;
    return std.mem.endsWith(u8, key, "_id") or isOneOf(key, &STATE_KEYS);
}

fn isOneOf(key: []const u8, list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, key, item)) return true;
    return false;
}

fn startsWithAny(text: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |prefix| if (std.mem.startsWith(u8, text, prefix)) return true;
    return false;
}

// ---- tests ------------------------------------------------------------------

const companions = @import("companions.zig");

fn testChat(id: []const u8) Chat {
    return .{ .workspace_id = "ws", .thread_id = id };
}

test "a mark is off until set, and follows its chat until that is deleted" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    try env.addWorkspace("ws");
    try env.addWorkspace("elsewhere");
    for ([_][]const u8{ "a", "c" }) |id| try env.addThread("ws", id);
    // One the app may still drop from the state it writes.
    _ = try env.store.upsertThread(.{
        .mutation = .{ .request_key = "b", .client_id = "test" },
        .workspace_id = "ws",
        .thread = .{ .local_thread_id = "b", .title = "b", .committed = false },
    });
    try std.testing.expect(!try any(env.store.conn));
    try std.testing.expect(!try isPrivate(env.store.conn, testChat("a")));
    try std.testing.expectError(error.InvalidParams, set(env.store.conn, testChat(""), 1));

    for ([_][]const u8{ "a", "b", "c" }) |id| try set(env.store.conn, testChat(id), 1);
    try env.restart();
    const conn = env.store.conn;
    for ([_][]const u8{ "a", "b", "c" }) |id| try std.testing.expect(try isPrivate(conn, testChat(id)));
    try clear(conn, testChat("c"));
    try std.testing.expect(!try isPrivate(conn, testChat("c")));

    _ = try env.store.moveThread(.{
        .mutation = .{ .request_key = "move", .client_id = "test" },
        .workspace_id = "ws",
        .local_thread_id = "a",
        .target_workspace_id = "elsewhere",
    });
    const moved: Chat = .{ .workspace_id = "elsewhere", .thread_id = "a" };
    try std.testing.expect(try isPrivate(conn, moved) and !try isPrivate(conn, testChat("a")));

    // An older daemon moves a chat without knowing the mark.
    try conn.execNoArgs("update threads set workspace_id=(select id from workspaces where workspace_id='ws') where local_thread_id='a'");
    try reconcile(conn);
    try std.testing.expect(!try isPrivate(conn, moved) and try isPrivate(conn, testChat("a")));

    // A write of the whole state keeps the marks of the chats it keeps.
    const revision = try env.store.storeRevision();
    _ = try env.store.replaceSnapshot(.{
        .mutation = .{ .request_key = "whole", .expected_store_revision = revision, .client_id = "test" },
        .snapshot = .{ .store_revision = revision, .workspaces = &.{.{ .workspace_id = "ws", .label = "ws", .path = "ws", .threads = &.{.{ .local_thread_id = "a", .title = "A" }} }} },
    });
    try std.testing.expect(try isPrivate(conn, testChat("a")) and !try isPrivate(conn, testChat("b")));

    // While a turn of a deleted chat can still be read, the mark stays.
    try conn.execNoArgs(
        \\insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider) values('t','ws','a','completed',1,'codex');
        \\delete from threads;
    );
    try reconcile(conn);
    try std.testing.expect(try isPrivate(conn, testChat("a")));
    try conn.execNoArgs("delete from chat_turns");
    try reconcile(conn);
    try std.testing.expect(!try any(conn));

    // A deleted companion takes the mark on her conversation with her.
    const wren = (try env.create(.{ .name = "Wren" })).companion;
    try set(conn, .{ .workspace_id = companions.HOME_WORKSPACE_ID, .thread_id = wren.thread_id }, 1);
    _ = try companions.delete(&env.store, std.testing.io, arena, env.pref, wren.id);
    try std.testing.expect(!try any(conn));
}

test "only the person, the chat itself and the companion that owns it may read it" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    const wren = (try env.create(.{ .name = "Wren" })).companion;
    const otto = (try env.create(.{ .name = "Otto" })).companion;
    for ([_][]const u8{ "crew", "secret", "boss", "linked" }) |id| try env.addThread("ws", id);
    const her: Chat = .{ .workspace_id = companions.HOME_WORKSPACE_ID, .thread_id = wren.thread_id };
    try chat_starters.record(conn, testChat("crew"), .{ .starter = her, .companion_id = wren.id, .started_at_ms = 1 });
    try chat_starters.record(conn, testChat("secret"), .{ .starter = testChat("crew"), .started_at_ms = 1 });
    try @import("chat_links.zig").linkAcross(conn, arena, companions.HOME_WORKSPACE_ID, wren.thread_id, "ws", "linked");
    const fresh = (try companions.newConversation(&env.store, std.testing.io, arena, env.pref, wren.id, 5)).companion;

    const readers = [_]Reader{
        .person,
        .unproven_agent,
        .{ .chat = testChat("secret") },
        .{ .chat = her },
        .{ .chat = .{ .workspace_id = companions.HOME_WORKSPACE_ID, .thread_id = fresh.thread_id } },
        .{ .chat = .{ .workspace_id = companions.HOME_WORKSPACE_ID, .thread_id = otto.thread_id } },
        // The crew chat that started it is not its owner, and neither is a chat of the same name.
        .{ .chat = testChat("crew") },
        .{ .chat = .{ .workspace_id = "elsewhere", .thread_id = "secret" } },
    };
    for (readers) |reader| try std.testing.expect(try mayRead(conn, arena, reader, testChat("secret")));
    for (readers) |reader| try std.testing.expect(try Hidden.load(conn, arena, reader) == null);
    try set(conn, testChat("secret"), 1);
    for (readers, [_]bool{ true, false, true, true, true, false, false, false }) |reader, allowed| {
        try std.testing.expectEqual(allowed, try mayRead(conn, arena, reader, testChat("secret")));
        try std.testing.expectEqual(allowed, try Hidden.load(conn, arena, reader) == null);
        // Other chats stay as open as they were.
        try std.testing.expect(try mayRead(conn, arena, reader, testChat("boss")));
    }
    // A link, proven or not, owns nothing.
    try set(conn, testChat("linked"), 1);
    try std.testing.expect(!try mayRead(conn, arena, .{ .chat = her }, testChat("linked")));
    try std.testing.expect(try mayRead(conn, arena, .person, testChat("linked")));
    // Broken chain: nobody above the break owns it.
    try conn.execNoArgs("delete from threads where local_thread_id='crew'");
    try chat_starters.forgetDeleted(conn);
    try std.testing.expect(!try mayRead(conn, arena, .{ .chat = her }, testChat("secret")));
    try std.testing.expect(try mayRead(conn, arena, .{ .chat = testChat("secret") }, testChat("secret")));
}

test "a hidden chat is refused by any of its ids and blanked wherever it is named" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hidden: Hidden = .{ .chats = &.{testChat("secret")} };
    for ([_][]const u8{ "secret", "turn-1", "sess-9" }) |id| try hidden.add(arena, id);

    const Case = struct { method: []const u8, params: []const u8, refused: bool };
    for ([_]Case{
        .{ .method = "chat.thread.get", .params = "{\"local_thread_id\":\"secret\"}", .refused = true },
        .{ .method = "chat.thread.get", .params = "{\"local_thread_id\":\"secret-2\"}", .refused = false },
        .{ .method = "chat.turn.tail", .params = "{\"turn_id\":\"turn-1\"}", .refused = true },
        .{ .method = "chat.tasks.watch", .params = "{\"task_ids\":[\"x\",\"turn-1\"]}", .refused = true },
        .{ .method = "provider.thread.read", .params = "{\"provider_thread_id\":\"sess-9\"}", .refused = true },
        .{ .method = "git.changes.summary", .params = "{\"scope\":{\"thread_id\":\"secret\"}}", .refused = true },
        .{ .method = "chat.rewind.apply", .params = "{\"local_thread_id\":\"secret\"}", .refused = true },
        // What people search for or write is no id.
        .{ .method = "chat.thread.list", .params = "{\"query\":\"secret\"}", .refused = false },
        // Sending it something reads nothing.
        .{ .method = "chat.turn.start", .params = "{\"local_thread_id\":\"secret\",\"prompt\":\"hi\"}", .refused = false },
        .{ .method = "lease.check", .params = "{\"owner\":\"secret\"}", .refused = false },
    }) |case| {
        const params = try std.json.parseFromSliceLeaky(Value, arena, case.params, .{});
        try std.testing.expectEqual(case.refused, hidden.refuses(case.method, params));
    }

    const blanked = struct {
        fn of(h: Hidden, a: Allocator, text: []const u8) ![]const u8 {
            return h.blankAlloc(a, a, text);
        }
    }.of;
    // Nothing about it: the same values, also numbers no float can hold.
    const other = "{\"items\":[{\"local_thread_id\":\"open\",\"title\":\"about secret\",\"n\":12345678901234567890,\"x\":1.50,\"e\":null}]}";
    try std.testing.expectEqualStrings(other, try blanked(hidden, arena, other));
    const cases = [_][2][]const u8{
        .{
            "{\"threads\":[{\"local_thread_id\":\"secret\",\"title\":\"Tulips\",\"status\":\"running\",\"draft\":\"tulip\",\"messages\":[{\"body\":\"tulip\"}],\"provider_thread_id\":\"sess-9\",\"pinned\":true}]}",
            "{\"threads\":[{\"local_thread_id\":\"secret\",\"title\":\"Private chat\",\"status\":\"running\",\"draft\":\"\",\"messages\":[],\"provider_thread_id\":\"\",\"pinned\":true,\"private\":true}]}",
        },
        .{ "{\"id\":\"turn:turn-1#2\",\"summary\":\"tulip\"}", "{\"id\":\"turn:turn-1#2\",\"summary\":\"\",\"private\":true}" },
        .{ "{\"thread\":{\"local_thread_id\":\"secret\",\"title\":\"Tulips\"},\"note\":\"tulip\"}", "{\"thread\":{\"local_thread_id\":\"secret\",\"title\":\"Private chat\"},\"note\":\"\",\"private\":true}" },
        // A map keyed by the id, and a child that only names it as its parent.
        .{ "{\"drafts\":{\"secret\":\"tulip\",\"open\":\"rose\"}}", "{\"drafts\":{\"secret\":\"\",\"open\":\"rose\"}}" },
        .{
            "{\"local_thread_id\":\"open\",\"title\":\"Roses\",\"parent_thread_id\":\"secret\",\"parent_title\":\"Tulips\"}",
            "{\"local_thread_id\":\"open\",\"title\":\"Roses\",\"parent_thread_id\":\"secret\",\"parent_title\":\"Private chat\"}",
        },
        .{ "{\"name\":\"Wren\",\"look\":\"x\",\"shape\":\"y\",\"thread_id\":\"secret\"}", "{\"name\":\"Wren\",\"look\":\"x\",\"shape\":\"y\",\"thread_id\":\"secret\"}" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], try blanked(hidden, arena, case[0]));
    try std.testing.expectEqualStrings("[\"ws secret\"]", try hidden.searchSkipAlloc(arena));
}

test "a table that can't be read hides nothing and does not keep the store shut" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    try env.addWorkspace("ws");
    try env.addWorkspace("elsewhere");
    try env.addThread("ws", "a");
    for ([_]bool{ false, true }) |from_start| {
        // A view that can't be answered stands for a broken table.
        try env.store.conn.execNoArgs(if (from_start) "select 1" else "drop table chat_private; create view chat_private as select * from no_such_table");
        forgetSeenForTest(if (from_start) .unknown else .none);
        if (from_start) try env.restart();
        const conn = env.store.conn;
        if (any(conn)) |_| return error.TestExpectedError else |_| {}
        try std.testing.expect(!inUse());
        try std.testing.expectEqual(!from_start, seenNone());
        try std.testing.expect(try mayRead(conn, arena, .unproven_agent, testChat("a")));
        try std.testing.expect(try Hidden.load(conn, arena, .unproven_agent) == null);
        // Nor does it stop a move or a save of the whole state.
        _ = try env.store.moveThread(.{
            .mutation = .{ .request_key = if (from_start) "back" else "move", .client_id = "test" },
            .workspace_id = if (from_start) "elsewhere" else "ws",
            .local_thread_id = "a",
            .target_workspace_id = if (from_start) "ws" else "elsewhere",
        });
        const revision = try env.store.storeRevision();
        _ = try env.store.replaceSnapshot(.{
            .mutation = .{ .request_key = if (from_start) "save-2" else "save-1", .expected_store_revision = revision, .client_id = "test" },
            .snapshot = .{ .store_revision = revision, .workspaces = &.{
                .{ .workspace_id = "ws", .label = "ws", .path = "ws", .threads = if (from_start) &.{.{ .local_thread_id = "a", .title = "A" }} else &.{} },
                .{ .workspace_id = "elsewhere", .label = "elsewhere", .path = "elsewhere", .threads = if (from_start) &.{} else &.{.{ .local_thread_id = "a", .title = "A" }} },
            } },
        });
    }
    // Once a chat is private a check that fails says no.
    known.store(.some, .release);
    defer forgetSeenForTest(.none);
    if (mayRead(env.store.conn, arena, .unproven_agent, testChat("a"))) |_| return error.TestExpectedError else |_| {}
    try std.testing.expect(!mayBeTold(env.store.conn, arena, .unproven_agent, testChat("a")));
    try std.testing.expect(mayBeTold(env.store.conn, arena, .person, testChat("a")));
}

test "an answer without text keeps its outcome" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"turn_id\":\"t-1\",\"status\":\"running\",\"prompt\":\"tulip\",\"n\":12345678901234567890,\"rows\":[{\"body\":\"tulip\"}]}}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"turn_id\":\"t-1\",\"status\":\"running\",\"prompt\":\"\",\"n\":12345678901234567890,\"rows\":[],\"private_note\":\"why\"}}",
        },
        .{ "{\"id\":3,\"error\":{\"code\":\"conflict\",\"message\":\"tulip\",\"data\":{\"title\":\"tulip\"}}}", "{\"id\":3,\"error\":{\"code\":\"conflict\",\"message\":\"why\"}}" },
        .{ "{\"ok\":true,\"result\":\"tulip\"}", "{\"ok\":true,\"result\":{\"private_note\":\"why\"}}" },
        .{ "tulip", "{\"result\":{\"private_note\":\"why\"}}" },
    }) |case| try std.testing.expectEqualStrings(case[1], try withoutTextAlloc(arena, arena, case[0], "why"));
}
