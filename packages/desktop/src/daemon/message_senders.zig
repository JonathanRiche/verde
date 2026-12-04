//! Who sent a stored message, when it was not the human (contract R6):
//! `message_senders(message_id → kind, companion_id, name)`. A side table
//! created at store open (no schema version bump), written when a companion's
//! proven tool call sends a prompt, steers a turn, or queues a prompt, and
//! deleted with its thread. Rows without an entry are the user's ("You").

const std = @import("std");
const zqlite = @import("zqlite");

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists message_senders (
    \\ message_id text primary key,
    \\ workspace_id text not null,
    \\ thread_id text not null,
    \\ kind text not null,
    \\ companion_id text not null default '',
    \\ name text not null default '',
    \\ created_at_ms integer not null default 0
    \\);
    \\create index if not exists message_senders_thread_idx on message_senders(workspace_id, thread_id);
;

/// Wire shape (`sender` on stored messages, steer events and the tail).
pub const Sender = struct {
    kind: []const u8 = "companion",
    companion_id: []const u8,
    name: []const u8,
};

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

pub fn record(conn: zqlite.Conn, message_id: []const u8, workspace_id: []const u8, thread_id: []const u8, sender: Sender, now_ms: i64) !void {
    try conn.exec(
        "insert into message_senders(message_id,workspace_id,thread_id,kind,companion_id,name,created_at_ms) values(?,?,?,?,?,?,?) " ++
            "on conflict(message_id) do update set kind=excluded.kind,companion_id=excluded.companion_id,name=excluded.name",
        .{ message_id, workspace_id, thread_id, sender.kind, sender.companion_id, sender.name, now_ms },
    );
}

pub fn find(conn: zqlite.Conn, arena: std.mem.Allocator, message_id: []const u8) !?Sender {
    var row = (try conn.row("select kind, companion_id, name from message_senders where message_id=?", .{message_id})) orelse return null;
    defer row.deinit();
    return .{
        .kind = try arena.dupe(u8, row.text(0)),
        .companion_id = try arena.dupe(u8, row.text(1)),
        .name = try arena.dupe(u8, row.text(2)),
    };
}

/// SQL column (for a `messages` row aliased `messages`) that yields the
/// sender as a JSON object, or null.
pub const SENDER_JSON_COLUMN =
    "(select json_object('kind',s.kind,'companion_id',s.companion_id,'name',s.name) from message_senders s where s.message_id = messages.message_id)";

/// Parses `SENDER_JSON_COLUMN` into an owned sender.
pub fn parseColumnAlloc(allocator: std.mem.Allocator, json: ?[]const u8) !?Sender {
    const text = json orelse return null;
    const parsed = std.json.parseFromSlice(Sender, allocator, text, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const kind = try allocator.dupe(u8, parsed.value.kind);
    errdefer allocator.free(kind);
    const companion_id = try allocator.dupe(u8, parsed.value.companion_id);
    errdefer allocator.free(companion_id);
    return .{ .kind = kind, .companion_id = companion_id, .name = try allocator.dupe(u8, parsed.value.name) };
}

pub fn free(allocator: std.mem.Allocator, sender: Sender) void {
    allocator.free(sender.kind);
    allocator.free(sender.companion_id);
    allocator.free(sender.name);
}

pub fn purgeThread(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !void {
    try conn.exec("delete from message_senders where workspace_id=? and thread_id=?", .{ workspace_id, thread_id });
}

fn tableExists(conn: zqlite.Conn, name: []const u8) !bool {
    var row = (try conn.row("select 1 from sqlite_master where type='table' and name=?", .{name})) orelse return false;
    row.deinit();
    return true;
}

/// Labels older user rows, but only where the store proves a companion sent
/// them: the turn's task origin names a parent thread, a `chat_links` row
/// links that parent to the turn's thread in the Companions workspace, and
/// the parent is a companion's current thread or one of its earlier
/// conversations (archived threads whose working directory is its folder).
/// Returns how many rows were labeled.
pub fn backfill(conn: zqlite.Conn, home_workspace_id: []const u8, now_ms: i64) !usize {
    for ([_][]const u8{ "chat_task_origins", "chat_turns", "chat_links", "companions", "threads", "workspaces" }) |table| {
        if (!try tableExists(conn, table)) return 0;
    }
    const before = blk: {
        var row = (try conn.row("select count(*) from message_senders", .{})).?;
        defer row.deinit();
        break :blk row.int(0);
    };
    try conn.exec(
        \\insert or ignore into message_senders(message_id,workspace_id,thread_id,kind,companion_id,name,created_at_ms)
        \\select t.user_message_id, t.workspace_id, t.local_thread_id, 'companion', c.id, c.name, ?2
        \\from chat_task_origins o
        \\join chat_turns t on t.turn_id = o.task_id
        \\join chat_links l on l.parent_thread_id = o.parent_thread_id
        \\  and l.workspace_id = t.workspace_id and l.local_thread_id = t.local_thread_id
        \\  and coalesce(l.parent_workspace_id, l.workspace_id) = ?1
        \\join companions c on c.thread_id = o.parent_thread_id or exists (
        \\  select 1 from threads pt join workspaces pw on pw.id = pt.workspace_id
        \\  where pw.workspace_id = ?1 and pt.local_thread_id = o.parent_thread_id
        \\    and substr(pt.cwd, length(pt.cwd) - length('/companions/' || c.id) + 1) = '/companions/' || c.id
        \\)
        \\where t.user_message_id is not null and t.user_message_id <> ''
    , .{ home_workspace_id, now_ms });
    var row = (try conn.row("select count(*) from message_senders", .{})).?;
    defer row.deinit();
    return @intCast(row.int(0) - before);
}
