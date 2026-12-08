//! Who sent a stored message, when it was not the human (contract R6):
//! `message_senders(message_id → kind, companion_id, name)`. A side table
//! created at store open (no schema version bump), written when a companion's
//! proven tool call sends a prompt, steers a turn, or queues a prompt, and
//! deleted with its thread. Rows without an entry are the user's ("You").
//!
//! Kind `routine` marks the prompt a scheduled routine run delivered: the
//! daemon stamps it when the scheduler starts (or steers) the run whose id is
//! that schedule's own `pending_run_id`, and backfills older runs from the
//! turn id it minted (`schedule:<schedule_id>:<fire>`) plus its envelope. The
//! wire shape is `{kind:"routine", schedule_id, name}`; `name` is the
//! schedule's current name, or "" once the schedule was deleted.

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

pub const ROUTINE_KIND = "routine";

/// Wire shape (`sender` on stored messages, steer events and the tail).
pub const Sender = struct {
    kind: []const u8 = "companion",
    companion_id: []const u8,
    name: []const u8,
    /// Kind `routine` only: the schedule that fired.
    schedule_id: []const u8 = "",

    pub fn isRoutine(self: Sender) bool {
        return std.mem.eql(u8, self.kind, ROUTINE_KIND);
    }

    /// Companion senders keep their pre-routine JSON (`kind`, `companion_id`,
    /// `name`); routine senders are `{kind, schedule_id, name}`.
    pub fn jsonStringify(self: Sender, s: anytype) !void {
        try s.beginObject();
        try s.objectField("kind");
        try s.write(self.kind);
        if (self.isRoutine()) {
            try s.objectField("schedule_id");
            try s.write(self.schedule_id);
        } else {
            try s.objectField("companion_id");
            try s.write(self.companion_id);
        }
        try s.objectField("name");
        try s.write(self.name);
        try s.endObject();
    }
};

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
    if (!try columnExists(conn, "schedule_id")) {
        try conn.execNoArgs("alter table message_senders add column schedule_id text not null default ''");
        // Once, with the column: runs from then on are stamped live, so a
        // later client-chosen `schedule:` id is never labeled after the fact.
        _ = try backfillRoutines(conn);
    }
}

pub fn record(conn: zqlite.Conn, message_id: []const u8, workspace_id: []const u8, thread_id: []const u8, sender: Sender, now_ms: i64) !void {
    try conn.exec(
        "insert into message_senders(message_id,workspace_id,thread_id,kind,companion_id,name,created_at_ms,schedule_id) values(?,?,?,?,?,?,?,?) " ++
            "on conflict(message_id) do update set kind=excluded.kind,companion_id=excluded.companion_id,name=excluded.name,schedule_id=excluded.schedule_id",
        .{ message_id, workspace_id, thread_id, sender.kind, sender.companion_id, sender.name, now_ms, sender.schedule_id },
    );
}

pub fn find(conn: zqlite.Conn, arena: std.mem.Allocator, message_id: []const u8) !?Sender {
    var row = (try conn.row("select kind, companion_id, name, schedule_id from message_senders where message_id=?", .{message_id})) orelse return null;
    defer row.deinit();
    return .{
        .kind = try arena.dupe(u8, row.text(0)),
        .companion_id = try arena.dupe(u8, row.text(1)),
        .name = try arena.dupe(u8, row.text(2)),
        .schedule_id = try arena.dupe(u8, row.text(3)),
    };
}

/// The routine sender for a run the scheduler is delivering right now: the
/// run id must be a schedule's own `pending_run_id` (the scheduler claims it
/// before it starts or steers the run), so a client cannot mint one by
/// choosing a `schedule:` turn or steer id. Strings live in `arena`.
pub fn routineForPendingRun(conn: zqlite.Conn, arena: std.mem.Allocator, run_id: []const u8) !?Sender {
    if (!std.mem.startsWith(u8, run_id, "schedule:")) return null;
    if (!try tableExists(conn, "schedules")) return null;
    var row = (try conn.row("select id, name from schedules where pending_run_id=?", .{run_id})) orelse return null;
    defer row.deinit();
    return .{
        .kind = ROUTINE_KIND,
        .companion_id = "",
        .schedule_id = try arena.dupe(u8, row.text(0)),
        .name = try arena.dupe(u8, row.text(1)),
    };
}

/// SQL column (for a `messages` row aliased `messages`) that yields the
/// sender as a JSON object, or null. A routine's name is its schedule's
/// current name ("" once the schedule was deleted).
pub const SENDER_JSON_COLUMN =
    "(select case when s.kind = 'routine' then json_object('kind',s.kind,'schedule_id',s.schedule_id,'name'," ++
    "coalesce((select sc.name from schedules sc where sc.id = s.schedule_id),'')) " ++
    "else json_object('kind',s.kind,'companion_id',s.companion_id,'name',s.name) end " ++
    "from message_senders s where s.message_id = messages.message_id)";

/// Parses `SENDER_JSON_COLUMN` into an owned sender.
pub fn parseColumnAlloc(allocator: std.mem.Allocator, json: ?[]const u8) !?Sender {
    const text = json orelse return null;
    const Wire = struct { kind: []const u8 = "companion", companion_id: []const u8 = "", name: []const u8 = "", schedule_id: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Wire, allocator, text, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    return try dupe(allocator, .{ .kind = parsed.value.kind, .companion_id = parsed.value.companion_id, .name = parsed.value.name, .schedule_id = parsed.value.schedule_id });
}

/// An owned copy of `sender` (release with `free`).
pub fn dupe(allocator: std.mem.Allocator, sender: Sender) !Sender {
    const kind = try allocator.dupe(u8, sender.kind);
    errdefer allocator.free(kind);
    const companion_id = try allocator.dupe(u8, sender.companion_id);
    errdefer allocator.free(companion_id);
    const schedule_id = try allocator.dupe(u8, sender.schedule_id);
    errdefer allocator.free(schedule_id);
    return .{ .kind = kind, .companion_id = companion_id, .schedule_id = schedule_id, .name = try allocator.dupe(u8, sender.name) };
}

pub fn free(allocator: std.mem.Allocator, sender: Sender) void {
    allocator.free(sender.kind);
    allocator.free(sender.companion_id);
    allocator.free(sender.schedule_id);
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

fn columnExists(conn: zqlite.Conn, name: []const u8) !bool {
    var rows = try conn.rows("pragma table_info(message_senders)", .{});
    defer rows.deinit();
    var exists = false;
    while (rows.next()) |row| {
        if (std.mem.eql(u8, row.text(1), name)) exists = true;
    }
    if (rows.err) |err| return err;
    return exists;
}

/// Labels routine runs stored before the daemon stamped them. Proof is the
/// daemon's own records together: a turn whose id the scheduler minted
/// (`schedule:<schedule_id>:<fire>`), its stored user row (the turn's
/// `user_message_id`), and that row opening with the scheduler's envelope for
/// the same schedule id. Steered runs (`turn:<t>:steer:schedule:<id>:<fire>`)
/// need the same envelope. A user's own message that merely quotes the
/// markup has neither id, so it stays the user's. Runs once, when the
/// `schedule_id` column is added. Returns rows labeled.
pub fn backfillRoutines(conn: zqlite.Conn) !usize {
    for ([_][]const u8{ "chat_turns", "messages", "threads", "workspaces" }) |table| {
        if (!try tableExists(conn, table)) return 0;
    }
    const before = try countSenders(conn);
    // `sid` is the schedule id between "schedule:" and the next ':'.
    try conn.execNoArgs(
        \\insert or ignore into message_senders(message_id,workspace_id,thread_id,kind,companion_id,name,created_at_ms,schedule_id)
        \\select t.user_message_id, t.workspace_id, t.local_thread_id, 'routine', '', '', t.started_at_ms, r.sid
        \\from (select turn_id, substr(turn_id, 10, instr(substr(turn_id, 10), ':') - 1) as sid
        \\      from chat_turns where turn_id like 'schedule:%:%') r
        \\join chat_turns t on t.turn_id = r.turn_id
        \\join workspaces w on w.workspace_id = t.workspace_id
        \\join threads th on th.workspace_id = w.id and th.local_thread_id = t.local_thread_id
        \\join messages m on m.thread_id = th.id and m.message_id = t.user_message_id
        \\where length(r.sid) > 0 and m.role = 0
        \\  and substr(m.body, 1, length('<verde_schedule id="' || r.sid || '"')) = '<verde_schedule id="' || r.sid || '"'
    );
    try conn.execNoArgs(
        \\insert or ignore into message_senders(message_id,workspace_id,thread_id,kind,companion_id,name,created_at_ms,schedule_id)
        \\select m.message_id, w.workspace_id, th.local_thread_id, 'routine', '', '', coalesce(m.created_at_ms, 0), r.sid
        \\from (select id, substr(rest, 1, instr(rest, ':') - 1) as sid
        \\      from (select id, substr(message_id, instr(message_id, ':steer:schedule:') + 16) as rest
        \\            from messages where message_id like 'turn:%:steer:schedule:%')) r
        \\join messages m on m.id = r.id
        \\join threads th on th.id = m.thread_id
        \\join workspaces w on w.id = th.workspace_id
        \\where length(r.sid) > 0
        \\  and substr(m.body, 1, length('<verde_schedule id="' || r.sid || '"')) = '<verde_schedule id="' || r.sid || '"'
    );
    return @intCast(try countSenders(conn) - before);
}

fn countSenders(conn: zqlite.Conn) !i64 {
    var row = (try conn.row("select count(*) from message_senders", .{})).?;
    defer row.deinit();
    return row.int(0);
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
