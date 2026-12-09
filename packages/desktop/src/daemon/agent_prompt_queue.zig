//! Durable copy of the prompts agents queue behind a busy chat (contract
//! R6). The daemon still schedules them from memory; this table lets a
//! restarted daemon re-submit the ones that never started, so a companion's
//! queued prompt (and its sender) is not lost. Rows are removed when the
//! prompt starts, fails for good, or its turn id is consumed.

const std = @import("std");
const zqlite = @import("zqlite");

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists agent_prompt_queue (
    \\ turn_id text primary key,
    \\ params_json text not null,
    \\ created_at_ms integer not null
    \\);
;

/// Queued prompts older than this are dropped instead of re-submitted.
pub const MAX_AGE_MS: i64 = 24 * std.time.ms_per_hour;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

pub fn remember(conn: zqlite.Conn, turn_id: []const u8, params_json: []const u8, now_ms: i64) !void {
    try conn.exec(
        "insert into agent_prompt_queue(turn_id,params_json,created_at_ms) values(?,?,?) on conflict(turn_id) do nothing",
        .{ turn_id, params_json, now_ms },
    );
}

pub fn forget(conn: zqlite.Conn, turn_id: []const u8) !void {
    try conn.exec("delete from agent_prompt_queue where turn_id=?", .{turn_id});
}

pub const Pending = struct { turn_id: []const u8, params_json: []const u8 };

/// Rows to re-submit after a restart, oldest first. Drops expired rows and
/// rows whose turn already reached the turn ledger.
pub fn takePending(conn: zqlite.Conn, arena: std.mem.Allocator, now_ms: i64) ![]Pending {
    try conn.exec("delete from agent_prompt_queue where created_at_ms < ?", .{now_ms - MAX_AGE_MS});
    try conn.execNoArgs("delete from agent_prompt_queue where turn_id in (select turn_id from chat_turns)");
    var out: std.ArrayList(Pending) = .empty;
    var rows = try conn.rows("select turn_id, params_json from agent_prompt_queue order by created_at_ms, rowid", .{});
    defer rows.deinit();
    while (rows.next()) |row| try out.append(arena, .{ .turn_id = try arena.dupe(u8, row.text(0)), .params_json = try arena.dupe(u8, row.text(1)) });
    if (rows.err) |err| return err;
    return out.items;
}

test "agent prompt queue keeps pending prompts and drops started or stale ones" {
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    try conn.execNoArgs("create table chat_turns (turn_id text primary key)");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const now: i64 = 10 * MAX_AGE_MS;
    try remember(conn, "t-old", "{}", now - MAX_AGE_MS - 1);
    try remember(conn, "t-started", "{}", now - 2);
    try remember(conn, "t-pending", "{\"turn_id\":\"t-pending\"}", now - 1);
    try remember(conn, "t-pending", "{\"ignored\":true}", now);
    try remember(conn, "t-forgotten", "{}", now);
    try forget(conn, "t-forgotten");
    try conn.execNoArgs("insert into chat_turns values('t-started')");
    const pending = try takePending(conn, arena, now);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqualStrings("t-pending", pending[0].turn_id);
    try std.testing.expectEqualStrings("{\"turn_id\":\"t-pending\"}", pending[0].params_json);
}

test "queued turns retain insertion order when acceptance timestamps tie" {
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    try conn.execNoArgs("create table chat_turns (turn_id text primary key)");
    try remember(conn, "z-older", "{}", 100);
    try remember(conn, "a-later", "{}", 100);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const pending = try takePending(conn, arena_state.allocator(), 101);
    try std.testing.expectEqual(@as(usize, 2), pending.len);
    try std.testing.expectEqualStrings("z-older", pending[0].turn_id);
    try std.testing.expectEqualStrings("a-later", pending[1].turn_id);
}
