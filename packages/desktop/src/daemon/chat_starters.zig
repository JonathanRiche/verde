//! Which chat really started which chat.
//!
//! `chat_links` and `chat_task_origins` say who a chat reports to, and any
//! agent can write those by naming a parent. This ledger holds only what the
//! daemon proved: a row is written when a call that proved its chat (see
//! approval_policy.zig) created the chat, or made the schedule that opened it
//! (`schedules.Maker`). The first row stands, so nobody can
//! take a chat over later, and a chat that already existed (or that nobody
//! proved starting) never gets one.
//!
//! A companion keeps its identity across conversations, and each conversation
//! is a new chat, so a row also names the companion that was talking.
//!
//! A side ledger like `chat_task_origins`: created at store open, no schema
//! version bump, ignored by older daemons. It is keyed by text ids, not the
//! `threads` row, because snapshot writes delete and reinsert those rows.

const std = @import("std");
const zqlite = @import("zqlite");
const chat_origins = @import("chat_origins.zig");
const message_askers = @import("message_askers.zig");

pub const SQL: [:0]const u8 =
    \\create table if not exists chat_starters (
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ starter_workspace_id text not null,
    \\ starter_thread_id text not null,
    \\ started_at_ms integer not null,
    \\ starter_companion_id text,
    \\ primary key(workspace_id, local_thread_id)
    \\);
;

pub const Chat = @import("caller_token.zig").Caller;

pub const Start = struct {
    starter: Chat,
    /// The companion whose current conversation `starter` was.
    companion_id: ?[]const u8 = null,
    started_at_ms: i64,
};

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SQL);
    // Development builds made the table before it had this column.
    var row = try conn.row("select 1 from pragma_table_info('chat_starters') where name='starter_companion_id'", .{});
    if (row) |*found| found.deinit() else try conn.execNoArgs("alter table chat_starters add column starter_companion_id text");
    try chat_origins.createTables(conn);
    try message_askers.initialize(conn);
}

/// Whether the daemon knows nothing of `chat` yet, so a create call really
/// creates it. Ask before writing the thread, under the same store lock. A
/// turn counts: the desktop may run one before its thread row is saved.
pub fn isNew(conn: zqlite.Conn, chat: Chat) !bool {
    var row = (try conn.row(
        \\select exists(select 1 from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=?1 and t.local_thread_id=?2)
        \\ or exists(select 1 from chat_turns where workspace_id=?1 and local_thread_id=?2)
    , .{ chat.workspace_id, chat.thread_id })) orelse return error.Unexpected;
    defer row.deinit();
    return row.int(0) == 0;
}

/// Records that `start.starter`, proven to be the caller, created `chat`.
/// Call only right after creating a chat that `isNew` reported. Write once.
pub fn record(conn: zqlite.Conn, chat: Chat, start: Start) !void {
    const starter = start.starter;
    if (chat.workspace_id.len == 0 or chat.thread_id.len == 0 or starter.workspace_id.len == 0 or starter.thread_id.len == 0 or chat.eql(starter)) return error.InvalidParams;
    try conn.exec(
        "insert or ignore into chat_starters(workspace_id,local_thread_id,starter_workspace_id,starter_thread_id,started_at_ms,starter_companion_id) values(?,?,?,?,?,?)",
        .{ chat.workspace_id, chat.thread_id, starter.workspace_id, starter.thread_id, start.started_at_ms, start.companion_id },
    );
}

/// The proven starter of `chat`, or null. Strings live in `arena`.
pub fn starterOf(conn: zqlite.Conn, arena: std.mem.Allocator, chat: Chat) !?Start {
    var row = (try conn.row(
        "select starter_workspace_id,starter_thread_id,started_at_ms,starter_companion_id from chat_starters where workspace_id=? and local_thread_id=?",
        .{ chat.workspace_id, chat.thread_id },
    )) orelse return null;
    defer row.deinit();
    return .{
        .starter = .{ .workspace_id = try arena.dupe(u8, row.text(0)), .thread_id = try arena.dupe(u8, row.text(1)) },
        .started_at_ms = row.int(2),
        .companion_id = if (row.nullableText(3)) |id| try arena.dupe(u8, id) else null,
    };
}

/// A chat moved to another workspace keeps its proof, on both sides. A row
/// left at the destination key belongs to a chat that is gone.
pub fn move(conn: zqlite.Conn, from: Chat, to_workspace_id: []const u8) !void {
    try conn.exec(
        "update or replace chat_starters set workspace_id=? where workspace_id=? and local_thread_id=?",
        .{ to_workspace_id, from.workspace_id, from.thread_id },
    );
    try conn.exec(
        "update chat_starters set starter_workspace_id=? where starter_workspace_id=? and starter_thread_id=?",
        .{ to_workspace_id, from.workspace_id, from.thread_id },
    );
    try chat_origins.move(conn, from, to_workspace_id);
    try message_askers.move(conn, from, to_workspace_id);
}

/// Drops every row that names a deleted chat, as the one started or as the
/// starter: a chat created later under the same id must not inherit it.
pub fn forget(conn: zqlite.Conn, chat: Chat) !void {
    try chat_origins.starterLeaves(conn, chat);
    try conn.exec(
        "delete from chat_starters where (workspace_id=?1 and local_thread_id=?2) or (starter_workspace_id=?1 and starter_thread_id=?2)",
        .{ chat.workspace_id, chat.thread_id },
    );
    try chat_origins.forget(conn, chat);
    try message_askers.forget(conn, chat);
}

/// SQL: whether the chat these columns name is one that `isNew` would report.
pub fn goneSql(comptime table: []const u8, comptime workspace: []const u8, comptime thread: []const u8) [:0]const u8 {
    return "(not exists(select 1 from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=" ++ table ++ "." ++ workspace ++
        " and t.local_thread_id=" ++ table ++ "." ++ thread ++ ") and not exists(select 1 from chat_turns k where k.workspace_id=" ++ table ++ "." ++ workspace ++
        " and k.local_thread_id=" ++ table ++ "." ++ thread ++ "))";
}

/// `forget` for chats deleted in bulk.
pub fn forgetDeleted(conn: zqlite.Conn) !void {
    try chat_origins.deletedStartersLeave(conn);
    try conn.execNoArgs("delete from chat_starters where " ++ comptime (goneSql("chat_starters", "workspace_id", "local_thread_id") ++
        " or " ++ goneSql("chat_starters", "starter_workspace_id", "starter_thread_id")));
    try chat_origins.forgetDeleted(conn);
    try message_askers.forgetDeleted(conn);
}

test "the first proven starter stands and moves with its chat" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(
        \\create table workspaces(id integer primary key,workspace_id text);
        \\create table threads(workspace_id integer,local_thread_id text);
        \\create table chat_turns(workspace_id text,local_thread_id text);
        \\insert into workspaces values(1,'ws');
        \\insert into threads values(1,'old');
        \\insert into chat_turns values('ws','unsaved');
    );
    try initialize(conn);
    try initialize(conn);

    const child: Chat = .{ .workspace_id = "ws", .thread_id = "child" };
    const parent: Chat = .{ .workspace_id = "home", .thread_id = "parent" };
    // An existing chat, or one that already ran, is not new.
    try std.testing.expect(!try isNew(conn, .{ .workspace_id = "ws", .thread_id = "old" }));
    try std.testing.expect(!try isNew(conn, .{ .workspace_id = "ws", .thread_id = "unsaved" }));
    try std.testing.expect(try isNew(conn, .{ .workspace_id = "other", .thread_id = "old" }));
    try std.testing.expect(try isNew(conn, child));

    try std.testing.expect(try starterOf(conn, arena, child) == null);
    try record(conn, child, .{ .starter = parent, .companion_id = "cmp", .started_at_ms = 7 });
    try record(conn, child, .{ .starter = .{ .workspace_id = "home", .thread_id = "thief" }, .started_at_ms = 8 });
    const start = (try starterOf(conn, arena, child)).?;
    try std.testing.expect(start.starter.eql(parent));
    try std.testing.expectEqual(@as(i64, 7), start.started_at_ms);
    try std.testing.expectEqualStrings("cmp", start.companion_id.?);
    try std.testing.expect(try starterOf(conn, arena, .{ .workspace_id = "other", .thread_id = "child" }) == null);
    try std.testing.expectError(error.InvalidParams, record(conn, child, .{ .starter = child, .started_at_ms = 9 }));

    try move(conn, child, "ws2");
    try move(conn, parent, "home2");
    try std.testing.expect(try starterOf(conn, arena, child) == null);
    const moved = (try starterOf(conn, arena, .{ .workspace_id = "ws2", .thread_id = "child" })).?;
    try std.testing.expect(moved.starter.eql(.{ .workspace_id = "home2", .thread_id = "parent" }));
}

test "a deleted chat leaves no starter row behind, on either side" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(
        \\create table workspaces(id integer primary key,workspace_id text);
        \\create table threads(workspace_id integer,local_thread_id text);
        \\create table chat_turns(workspace_id text,local_thread_id text);
        \\insert into workspaces values(1,'ws');
        \\insert into threads values(1,'boss'),(1,'a'),(1,'b'),(1,'c');
        \\insert into chat_turns values('ws','unsaved');
    );
    try initialize(conn);
    const chat = struct {
        fn at(id: []const u8) Chat {
            return .{ .workspace_id = "ws", .thread_id = id };
        }
    }.at;
    try record(conn, chat("a"), .{ .starter = chat("boss"), .started_at_ms = 1 });
    try record(conn, chat("b"), .{ .starter = chat("a"), .started_at_ms = 1 });
    // A chat may run its first turn before its thread row is saved.
    try record(conn, chat("c"), .{ .starter = chat("unsaved"), .started_at_ms = 1 });
    try forgetDeleted(conn);
    for ([_][]const u8{ "a", "b", "c" }) |id| try std.testing.expect(try starterOf(conn, arena, chat(id)) != null);

    // "a" was started and is a starter; both rows go, whichever way it goes.
    try forget(conn, chat("a"));
    try std.testing.expect(try starterOf(conn, arena, chat("a")) == null);
    try std.testing.expect(try starterOf(conn, arena, chat("b")) == null);
    try conn.execNoArgs("delete from threads where local_thread_id='c'; delete from chat_turns");
    try record(conn, chat("a"), .{ .starter = chat("boss"), .started_at_ms = 2 });
    try record(conn, chat("b"), .{ .starter = chat("gone"), .started_at_ms = 2 });
    try forgetDeleted(conn);
    try std.testing.expect(try starterOf(conn, arena, chat("a")) != null);
    for ([_][]const u8{ "b", "c" }) |id| try std.testing.expect(try starterOf(conn, arena, chat(id)) == null);
}

test "a table from before the companion column gets it and keeps its rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(
        \\create table chat_starters(workspace_id text not null,local_thread_id text not null,starter_workspace_id text not null,
        \\ starter_thread_id text not null,started_at_ms integer not null,primary key(workspace_id,local_thread_id));
        \\insert into chat_starters values('ws','old','ws','boss',1);
    );
    try initialize(conn);
    try initialize(conn);
    const boss: Chat = .{ .workspace_id = "ws", .thread_id = "boss" };
    const child: Chat = .{ .workspace_id = "ws", .thread_id = "child" };
    try record(conn, child, .{ .starter = boss, .companion_id = "cmp", .started_at_ms = 2 });
    try std.testing.expectEqualStrings("cmp", (try starterOf(conn, arena, child)).?.companion_id.?);
    const old = (try starterOf(conn, arena, .{ .workspace_id = "ws", .thread_id = "old" })).?;
    try std.testing.expect(old.starter.eql(boss) and old.companion_id == null);
}
