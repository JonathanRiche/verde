//! The chats in which a command such as `/review` ran in Codex. A command is no
//! turn, so nothing else would say that Codex worked for a chat that only ever
//! had commands. A side ledger like `chat_starters`: created at store open, no
//! schema version bump, ignored by older daemons.

const std = @import("std");
const zqlite = @import("zqlite");

/// Not kept for chats that are deleted by now.
pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(
        \\create table if not exists codex_commands (
        \\ local_thread_id text not null,
        \\ workspace_id text not null,
        \\ primary key(local_thread_id, workspace_id)
        \\) without rowid;
        \\delete from codex_commands where local_thread_id not in (select local_thread_id from threads where local_thread_id is not null);
    );
}

pub fn remember(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !void {
    try conn.exec("insert or ignore into codex_commands(local_thread_id,workspace_id) values(?1,?2)", .{ thread_id, workspace_id });
}

/// Also for a chat that was moved to another workspace since. With `whole` for
/// any chat of this workspace.
pub fn ran(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8, whole: bool) !bool {
    const row = (try conn.row(
        "select 1 from codex_commands where local_thread_id=?1 or (?2 and workspace_id=?3) limit 1",
        .{ thread_id, @as(i64, @intFromBool(whole)), workspace_id },
    )) orelse return false;
    row.deinit();
    return true;
}

test "commands in Codex: a chat keeps the mark when it moves and loses it when deleted" {
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs("create table threads(local_thread_id text); insert into threads values('chat'),('other')");
    try initialize(conn);
    try std.testing.expect(!try ran(conn, "ws", "chat", true));
    for (0..2) |_| try remember(conn, "ws", "chat");
    try std.testing.expect(try ran(conn, "ws", "chat", false));
    try std.testing.expect(try ran(conn, "elsewhere", "chat", false));
    try std.testing.expect(!try ran(conn, "ws", "other", false));
    try std.testing.expect(try ran(conn, "ws", "other", true));
    try std.testing.expect(!try ran(conn, "elsewhere", "other", true));
    try conn.execNoArgs("delete from threads where local_thread_id='chat'");
    try initialize(conn);
    try std.testing.expect(!try ran(conn, "ws", "chat", true));
}
