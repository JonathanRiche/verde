//! Which chat really wrote a message that an agent sent.
//!
//! `chat_task_origins` holds the parent an agent named, and most name none.
//! Here is only what the daemon proved: the chat whose key or token came with
//! the message (`provenAgent` in sessionizer.zig). It says who wrote, and
//! nothing else: it never links a chat, makes it a parent, or lets it do more.
//!
//! The name is never stored. It is looked up whenever it is shown, so it follows
//! a chat that is renamed, and ends when that chat becomes private or is
//! deleted. It is shown in `crew_exchange.name` only: `messages.author` stays
//! "Agent", because the desktop saves whole chats back as it was shown them.
//!
//! A side ledger like `chat_starters`, which creates it, moves it and cleans it
//! up. No schema version bump, ignored by older daemons.

const std = @import("std");
const zqlite = @import("zqlite");
const chat_links = @import("chat_links.zig");
const chat_private = @import("chat_private.zig");
const chat_starters = @import("chat_starters.zig");

const Allocator = std.mem.Allocator;
pub const Chat = chat_starters.Chat;

/// Author of a stored message from an agent. Older ones, and those whose sender
/// only named a parent, may say that parent's title after it.
pub const AGENT = "Agent";
pub const AGENT_TITLED = AGENT ++ " \u{00B7} ";

/// `workspace_id` and `thread_id` name the chat that got the message. A client may
/// choose a message's id, so only the three together say which message it is.
const SQL: [:0]const u8 =
    \\create table if not exists message_askers (
    \\ message_id text not null,
    \\ workspace_id text not null,
    \\ thread_id text not null,
    \\ asker_workspace_id text not null,
    \\ asker_thread_id text not null,
    \\ primary key(message_id, workspace_id, thread_id)
    \\) without rowid;
    \\create index if not exists message_askers_chat_idx on message_askers(asker_workspace_id, asker_thread_id);
    \\create index if not exists message_askers_receiver_idx on message_askers(workspace_id, thread_id);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SQL);
}

/// The first row stands, so nobody can claim a message later.
pub fn record(conn: zqlite.Conn, message_id: []const u8, receiver: Chat, asker: Chat) !void {
    if (message_id.len == 0 or receiver.workspace_id.len == 0 or receiver.thread_id.len == 0 or asker.workspace_id.len == 0 or asker.thread_id.len == 0) return error.InvalidParams;
    try conn.exec("insert or ignore into message_askers(message_id,workspace_id,thread_id,asker_workspace_id,asker_thread_id) values(?,?,?,?,?)", .{ message_id, receiver.workspace_id, receiver.thread_id, asker.workspace_id, asker.thread_id });
}

/// Null when nobody was proven to have sent it. Both ids are empty when that chat
/// was deleted since: then it is nobody's message, and not one of the parent it
/// may have named. Strings live in `arena`.
pub fn find(conn: zqlite.Conn, arena: Allocator, message_id: []const u8, receiver: Chat) !?Chat {
    var row = (try conn.row("select asker_workspace_id,asker_thread_id from message_askers where message_id=? and workspace_id=? and thread_id=?", .{ message_id, receiver.workspace_id, receiver.thread_id })) orelse return null;
    defer row.deinit();
    return .{ .workspace_id = try arena.dupe(u8, row.text(0)), .thread_id = try arena.dupe(u8, row.text(1)) };
}

/// Whether nobody but its owner may learn about `chat`. One that can't be
/// checked counts as private.
pub fn isHidden(conn: zqlite.Conn, chat: Chat) bool {
    return chat_private.inUse() and (chat_private.isPrivate(conn, chat) catch true);
}

/// What to call `chat` where another chat's messages are shown. Null when it is
/// gone, private or has no title. Transcripts are read by agents too, and what
/// is kept for one reader must not depend on who came first, so a private chat
/// has no name here for anybody.
pub fn nameOf(conn: zqlite.Conn, arena: Allocator, chat: Chat) !?[]const u8 {
    if (isHidden(conn, chat)) return null;
    var row = (try conn.row(
        "select t.title from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?",
        .{ chat.workspace_id, chat.thread_id },
    )) orelse return null;
    defer row.deinit();
    const title = std.mem.trim(u8, row.text(0), &std.ascii.whitespace);
    return if (title.len == 0) null else try arena.dupe(u8, title);
}

/// The chat behind a message's agent marks, as its receiver should be told.
pub const Envelope = struct {
    /// Null for a private or deleted sender.
    from_thread: ?[]const u8 = null,
    /// The receiver works for the sender.
    is_parent: bool = false,
    /// The final reply of this turn is delivered to the sender.
    sender_hears: bool = false,
    /// It is delivered to some parent.
    parent_hears: bool = false,
};

/// For a message that a chat was proven to have sent, and the turn it starts.
/// Strings live in `arena`.
pub fn envelope(conn: zqlite.Conn, arena: Allocator, message_id: []const u8, turn_id: []const u8, receiver: Chat) !Envelope {
    const asker: Chat = (try find(conn, arena, message_id, receiver)) orelse .{ .workspace_id = "", .thread_id = "" };
    // A parent hears of a turn by the same rules as `chat_deliveries` rows are made.
    var row = (try conn.row(
        "select coalesce(max(asks),0), coalesce(max(asks and hears),0), coalesce(max(hears),0) from (select " ++
            chat_links.PARENT_WORKSPACE_SQL ++ "=?4 and l.parent_thread_id=?5 as asks, l.delivery_enabled=1 and " ++ chat_links.ORIGIN_MATCHES_SQL ++
            " as hears from chat_links l, (select ?3 as task_id) t where l.workspace_id=?1 and l.local_thread_id=?2 and l.hidden=0)",
        .{ receiver.workspace_id, receiver.thread_id, turn_id, asker.workspace_id, asker.thread_id },
    )) orelse return error.Unexpected;
    defer row.deinit();
    return .{
        .from_thread = if (asker.thread_id.len == 0 or isHidden(conn, asker)) null else asker.thread_id,
        .is_parent = row.int(0) != 0,
        .sender_hears = row.int(1) != 0,
        .parent_hears = row.int(2) != 0,
    };
}

// ---- chats that move or go, called by chat_starters.zig -----------------------

pub fn move(conn: zqlite.Conn, from: Chat, to_workspace_id: []const u8) !void {
    try conn.exec("update or replace message_askers set workspace_id=? where workspace_id=? and thread_id=?", .{ to_workspace_id, from.workspace_id, from.thread_id });
    try conn.exec("update message_askers set asker_workspace_id=? where asker_workspace_id=? and asker_thread_id=?", .{ to_workspace_id, from.workspace_id, from.thread_id });
}

/// A chat created later under the same id must not get these messages.
pub fn forget(conn: zqlite.Conn, chat: Chat) !void {
    try conn.exec("delete from message_askers where workspace_id=? and thread_id=?", .{ chat.workspace_id, chat.thread_id });
    try conn.exec("update message_askers set asker_workspace_id='',asker_thread_id='' where asker_workspace_id=? and asker_thread_id=?", .{ chat.workspace_id, chat.thread_id });
}

/// `forget` for chats deleted in bulk.
pub fn forgetDeleted(conn: zqlite.Conn) !void {
    try conn.execNoArgs("delete from message_askers where " ++ comptime chat_starters.goneSql("message_askers", "workspace_id", "thread_id"));
    try conn.execNoArgs("update message_askers set asker_workspace_id='',asker_thread_id='' where asker_thread_id<>'' and " ++
        comptime chat_starters.goneSql("message_askers", "asker_workspace_id", "asker_thread_id"));
}

// ---- tests ------------------------------------------------------------------

const companions = @import("companions.zig");

test "a message keeps the first proven asker, whose name follows the chat until it is private or gone" {
    var env: companions.TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const arena = env.arena();
    for ([_][]const u8{ "ws", "far", "new" }) |id| try env.addWorkspace(id);
    try env.addThread("far", "crew");
    try env.addThread("ws", "reader");
    const conn = env.store.conn;
    const reader: Chat = .{ .workspace_id = "ws", .thread_id = "reader" };
    const crew: Chat = .{ .workspace_id = "far", .thread_id = "crew" };

    try std.testing.expect(try find(conn, arena, "m", reader) == null);
    try std.testing.expectError(error.InvalidParams, record(conn, "m", reader, .{ .workspace_id = "far", .thread_id = "" }));
    try record(conn, "m", reader, crew);
    try record(conn, "m", reader, .{ .workspace_id = "ws", .thread_id = "thief" });
    try std.testing.expect((try find(conn, arena, "m", reader)).?.eql(crew));
    // The same message id in another chat is another message.
    try std.testing.expect(try find(conn, arena, "m", .{ .workspace_id = "new", .thread_id = "reader" }) == null);
    try std.testing.expect(try find(conn, arena, "m", .{ .workspace_id = "ws", .thread_id = "other" }) == null);

    try conn.execNoArgs("update threads set title=' Connections crew ' where local_thread_id='crew'");
    try std.testing.expectEqualStrings("Connections crew", (try nameOf(conn, arena, crew)).?);
    try conn.execNoArgs("update threads set title=' ' where local_thread_id='crew'");
    try std.testing.expect(try nameOf(conn, arena, crew) == null);
    try conn.execNoArgs("update threads set title='Connections crew' where local_thread_id='crew'");
    // The same id in another workspace is another chat.
    try std.testing.expect(try nameOf(conn, arena, .{ .workspace_id = "ws", .thread_id = "crew" }) == null);

    defer chat_private.forgetSeenForTest(.none);
    try chat_private.set(conn, crew, 1);
    try std.testing.expect(try nameOf(conn, arena, crew) == null);
    const hidden = try envelope(conn, arena, "m", "t", .{ .workspace_id = "ws", .thread_id = "reader" });
    try std.testing.expect(hidden.from_thread == null and !hidden.is_parent and !hidden.sender_hears and !hidden.parent_hears);
    try chat_private.clear(conn, crew);

    _ = try env.store.moveThread(.{
        .mutation = .{ .request_key = "move", .client_id = "test" },
        .workspace_id = "far",
        .local_thread_id = "crew",
        .target_workspace_id = "new",
    });
    const moved = (try find(conn, arena, "m", reader)).?;
    try std.testing.expectEqualStrings("new", moved.workspace_id);
    try std.testing.expectEqualStrings("Connections crew", (try nameOf(conn, arena, moved)).?);
    try chat_starters.forgetDeleted(conn);
    try std.testing.expect(try find(conn, arena, "m", reader) != null);

    try chat_starters.forget(conn, moved);
    try std.testing.expectEqualStrings("", (try find(conn, arena, "m", reader)).?.thread_id);
    try std.testing.expect((try envelope(conn, arena, "m", "t", .{ .workspace_id = "ws", .thread_id = "reader" })).from_thread == null);
    // Another chat with the reader's id going does not touch the reader's.
    try chat_starters.forget(conn, .{ .workspace_id = "new", .thread_id = "reader" });
    try std.testing.expect(try find(conn, arena, "m", reader) != null);
    // It goes along when its receiver moves.
    try move(conn, reader, "new");
    try std.testing.expect(try find(conn, arena, "m", reader) == null);
    try move(conn, .{ .workspace_id = "new", .thread_id = "reader" }, "ws");
    try std.testing.expect(try find(conn, arena, "m", reader) != null);
    // The same when chats go in bulk; what a deleted chat got goes with it.
    try record(conn, "to-gone", .{ .workspace_id = "ws", .thread_id = "deleted" }, .{ .workspace_id = "ws", .thread_id = "reader" });
    try record(conn, "from-gone", reader, .{ .workspace_id = "new", .thread_id = "deleted" });
    try chat_starters.forgetDeleted(conn);
    try std.testing.expect(try find(conn, arena, "to-gone", .{ .workspace_id = "ws", .thread_id = "deleted" }) == null);
    try std.testing.expectEqualStrings("", (try find(conn, arena, "from-gone", reader)).?.thread_id);
}
