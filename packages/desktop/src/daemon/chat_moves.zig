//! The workspaces a chat was moved out of. A client that has not heard of the
//! move still names the old one when it sends or saves; without this, the
//! daemon takes that for a new chat and creates it there a second time.
//! A side ledger like `chat_starters`: created at store open, no schema
//! version bump, ignored by older daemons, keyed by text ids.

const std = @import("std");
const zqlite = @import("zqlite");

pub const SQL: [:0]const u8 =
    \\create table if not exists chat_moves (
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ moved_at_ms integer not null,
    \\ primary key(workspace_id, local_thread_id)
    \\);
;

/// How long a moved chat nothing was sent in stays although a window leaves it
/// out of its saves. After that an empty one goes like any other.
pub const UNSENT_KEPT_MS: i64 = 24 * std.time.ms_per_hour;

/// Moves of chats that are deleted by now are of no use any more.
pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SQL ++ "delete from chat_moves where local_thread_id not in (select local_thread_id from threads where local_thread_id is not null);");
}

/// With the chat's own move. Back in a workspace, it is no longer gone from it.
pub fn record(conn: zqlite.Conn, from_workspace_id: []const u8, thread_id: []const u8, to_workspace_id: []const u8, now_ms: i64) !void {
    try conn.exec("insert or replace into chat_moves(workspace_id,local_thread_id,moved_at_ms) values(?,?,?)", .{ from_workspace_id, thread_id, now_ms });
    try forget(conn, to_workspace_id, thread_id);
}

pub fn forget(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !void {
    try conn.exec("delete from chat_moves where workspace_id=? and local_thread_id=?", .{ workspace_id, thread_id });
}

/// The `threads` row of a chat that was moved out of `workspace_id`, in the
/// workspace it is in now. Null for any other chat, also a deleted one.
pub fn rowElsewhere(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !?i64 {
    {
        const moved = (try conn.row("select 1 from chat_moves where workspace_id=? and local_thread_id=?", .{ workspace_id, thread_id })) orelse return null;
        moved.deinit();
    }
    const row = (try conn.row(
        "select t.id from threads t join workspaces w on w.id=t.workspace_id where t.local_thread_id=?2 and w.workspace_id<>?1 order by t.id desc limit 1",
        .{ workspace_id, thread_id },
    )) orelse return null;
    defer row.deinit();
    return row.int(0);
}

test "moved chats: a workspace is left until the chat is back or deleted" {
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(
        \\create table workspaces(id integer primary key,workspace_id text);
        \\create table threads(id integer primary key,workspace_id integer,local_thread_id text);
        \\insert into workspaces values(1,'a'),(2,'b'),(3,'c');
        \\insert into threads values(7,3,'chat'),(8,2,'other');
    );
    try initialize(conn);
    try record(conn, "a", "chat", "b", 1);
    try record(conn, "b", "chat", "c", 2);
    try std.testing.expectEqual(@as(?i64, 7), try rowElsewhere(conn, "a", "chat"));
    try std.testing.expectEqual(@as(?i64, 7), try rowElsewhere(conn, "b", "chat"));
    try std.testing.expectEqual(@as(?i64, null), try rowElsewhere(conn, "c", "chat"));
    // Never moved, only named alike.
    try std.testing.expectEqual(@as(?i64, null), try rowElsewhere(conn, "a", "other"));

    try record(conn, "c", "chat", "a", 3);
    try conn.execNoArgs("update threads set workspace_id=1 where id=7");
    try std.testing.expectEqual(@as(?i64, null), try rowElsewhere(conn, "a", "chat"));
    try std.testing.expectEqual(@as(?i64, 7), try rowElsewhere(conn, "c", "chat"));

    try conn.execNoArgs("delete from threads where id=7");
    try std.testing.expectEqual(@as(?i64, null), try rowElsewhere(conn, "c", "chat"));
    try initialize(conn);
    const left = (try conn.row("select count(*) from chat_moves", .{})).?;
    defer left.deinit();
    try std.testing.expectEqual(@as(i64, 0), left.int(0));
}
