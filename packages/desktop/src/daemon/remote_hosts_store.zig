//! Durable side tables for companion remote host tasks, links, deliveries,
//! per-companion host access restrictions, and destination actor audit.
//!
//! All tables are created at store open without bumping the SQLite schema
//! version (matching `chat_task_origins` and `message_senders`). Older binaries
//! on the same database ignore these tables safely.

const std = @import("std");
const zqlite = @import("zqlite");
const ApprovalSummary = @import("headless").provider_types.ApprovalSummary;
const protocol = @import("headless").protocol;

pub const MAX_SEND_RETRY_ATTEMPTS: i64 = 3;
pub const SEND_RETRY_WINDOW_MS: i64 = 60 * 1000;
pub const UNREACHABLE_THRESHOLD_MS: i64 = 60 * 1000;

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists remote_tasks (
    \\ turn_id text primary key,
    \\ runtime_id text not null,
    \\ instance_id text not null default '',
    \\ profile_id text not null,
    \\ host_label text not null,
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ title text not null default '',
    \\ parent_workspace_id text not null,
    \\ parent_thread_id text not null,
    \\ companion_id text not null,
    \\ state text not null,
    \\ summary text not null default '',
    \\ approval_json text,
    \\ remote_revision integer not null default 0,
    \\ attempts integer not null default 0,
    \\ last_error text not null default '',
    \\ prompt_json text,
    \\ unreachable_since_ms integer,
    \\ revision integer not null default 0,
    \\ created_at_ms integer not null,
    \\ updated_at_ms integer not null
    \\);
    \\create index if not exists remote_tasks_state_idx on remote_tasks(state, updated_at_ms);
    \\create index if not exists remote_tasks_parent_idx on remote_tasks(parent_workspace_id, parent_thread_id, updated_at_ms);
    \\create index if not exists remote_tasks_host_idx on remote_tasks(runtime_id, state);
    \\create table if not exists remote_links (
    \\ link_id text primary key,
    \\ parent_workspace_id text not null,
    \\ parent_thread_id text not null,
    \\ companion_id text not null,
    \\ runtime_id text not null,
    \\ host_label text not null,
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ title text not null default '',
    \\ provider text not null default '',
    \\ hidden integer not null default 0,
    \\ delivery_enabled integer not null default 1,
    \\ created_at_ms integer not null,
    \\ updated_at_ms integer not null,
    \\ unique(parent_workspace_id, parent_thread_id, runtime_id, workspace_id, local_thread_id)
    \\);
    \\create index if not exists remote_links_parent_idx on remote_links(parent_workspace_id, parent_thread_id, hidden);
    \\create table if not exists remote_deliveries (
    \\ task_id text not null,
    \\ link_id text not null,
    \\ revision integer not null,
    \\ status text not null,
    \\ summary text not null,
    \\ host_label text not null,
    \\ runtime_id text not null,
    \\ workspace_id text not null,
    \\ local_thread_id text not null,
    \\ title text not null default '',
    \\ approval_json text,
    \\ delivered integer not null default 0,
    \\ parent_turn_id text,
    \\ primary key (task_id, link_id, revision)
    \\);
    \\create index if not exists remote_deliveries_pending_idx on remote_deliveries(delivered);
    \\create table if not exists companion_host_access (
    \\ companion_id text primary key,
    \\ mode text not null default 'all',
    \\ updated_at_ms integer not null default 0
    \\);
    \\create table if not exists companion_host_access_ids (
    \\ companion_id text not null,
    \\ runtime_id text not null,
    \\ primary key (companion_id, runtime_id)
    \\);
    \\create table if not exists companion_remote_scope_workspaces (
    \\ companion_id text not null,
    \\ runtime_id text not null,
    \\ workspace_id text not null,
    \\ primary key (companion_id, runtime_id, workspace_id)
    \\);
    \\create table if not exists remote_message_actors (
    \\ message_id text primary key,
    \\ workspace_id text not null,
    \\ thread_id text not null,
    \\ turn_id text not null default '',
    \\ device_id text not null,
    \\ on_behalf_kind text not null default '',
    \\ on_behalf_name text not null default '',
    \\ origin_runtime_id text not null default '',
    \\ origin_label text not null default '',
    \\ created_at_ms integer not null
    \\);
    \\create index if not exists remote_message_actors_thread_idx on remote_message_actors(workspace_id, thread_id);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
    try ensureOptionalColumn(conn, "companion_access_requests", "runtime_id", "alter table companion_access_requests add column runtime_id text");
    try ensureOptionalColumn(conn, "companion_rules", "runtime_id", "alter table companion_rules add column runtime_id text");
}

fn ensureOptionalColumn(conn: zqlite.Conn, table_name: []const u8, col_name: []const u8, alter_sql: [:0]const u8) !void {
    var pragma_buf: [128]u8 = undefined;
    const pragma_sql = std.fmt.bufPrintSentinel(&pragma_buf, "pragma table_info({s})", .{table_name}, 0) catch return;
    var rows = try conn.rows(pragma_sql, .{});
    var any = false;
    var exists = false;
    while (rows.next()) |row| {
        any = true;
        if (std.mem.eql(u8, row.text(1), col_name)) exists = true;
    }
    const err = rows.err;
    rows.deinit();
    if (err) |e| return e;
    if (!any or exists) return;
    try conn.execNoArgs(alter_sql);
}

// ---- Remote task states ---------------------------------------------------------

pub const TaskState = enum {
    sending,
    running,
    waiting_approval,
    blocked,
    completed,
    failed,
    canceled,
    unreachable_state,
    access_revoked,
    lost,

    pub fn wireName(self: TaskState) []const u8 {
        return switch (self) {
            .sending => "sending",
            .running => "running",
            .waiting_approval => "waiting_approval",
            .blocked => "blocked",
            .completed => "completed",
            .failed => "failed",
            .canceled => "canceled",
            .unreachable_state => "unreachable",
            .access_revoked => "access_revoked",
            .lost => "lost",
        };
    }

    pub fn parse(text: []const u8) ?TaskState {
        if (std.mem.eql(u8, text, "sending")) return .sending;
        if (std.mem.eql(u8, text, "running")) return .running;
        if (std.mem.eql(u8, text, "waiting_approval")) return .waiting_approval;
        if (std.mem.eql(u8, text, "blocked")) return .blocked;
        if (std.mem.eql(u8, text, "completed")) return .completed;
        if (std.mem.eql(u8, text, "failed")) return .failed;
        if (std.mem.eql(u8, text, "canceled") or std.mem.eql(u8, text, "cancelled") or std.mem.eql(u8, text, "aborted")) return .canceled;
        if (std.mem.eql(u8, text, "unreachable")) return .unreachable_state;
        if (std.mem.eql(u8, text, "access_revoked")) return .access_revoked;
        if (std.mem.eql(u8, text, "lost")) return .lost;
        return null;
    }

    pub fn isTerminal(self: TaskState) bool {
        return switch (self) {
            .completed, .failed, .canceled, .access_revoked, .lost => true,
            .sending, .running, .waiting_approval, .blocked, .unreachable_state => false,
        };
    }

    /// Whether the turn may be waiting for an approval as far as this machine
    /// can tell. Out of contact it cannot, so the answer is yes. `sending` and
    /// `running` are what it last heard, a few seconds old at most.
    pub fn mayBeWaiting(self: TaskState) bool {
        return switch (self) {
            .waiting_approval, .unreachable_state, .access_revoked, .lost => true,
            .sending, .running, .blocked, .completed, .failed, .canceled => false,
        };
    }

    pub fn shouldDeliver(self: TaskState) bool {
        return switch (self) {
            .waiting_approval, .blocked, .completed, .failed, .canceled, .access_revoked, .lost => true,
            .sending, .running, .unreachable_state => false,
        };
    }
};

/// Maps a remote daemon's `chat.tasks.watch` / `chat.tasks.get` or
/// `chat.turn.tail` / `chat.turn.list` status onto our canonical `TaskState`.
pub fn mapRemoteStatus(
    remote_status: []const u8,
    has_approval: bool,
    is_error_result: bool,
    status_message: []const u8,
) TaskState {
    if (has_approval or std.mem.eql(u8, remote_status, "input_required") or std.mem.eql(u8, remote_status, "waiting_approval")) {
        return .waiting_approval;
    }
    if (std.mem.eql(u8, remote_status, "blocked")) return .blocked;
    if (std.mem.eql(u8, remote_status, "working") or std.mem.eql(u8, remote_status, "running") or std.mem.eql(u8, remote_status, "accepted")) {
        return .running;
    }
    if (std.mem.eql(u8, remote_status, "cancelled") or std.mem.eql(u8, remote_status, "canceled") or std.mem.eql(u8, remote_status, "aborted")) {
        return .canceled;
    }
    if (std.mem.eql(u8, remote_status, "failed") or std.mem.eql(u8, remote_status, "interrupted")) {
        return .failed;
    }
    if (std.mem.eql(u8, remote_status, "completed")) {
        if (is_error_result) {
            // `chat.tasks.writeTask` maps blocked-with-result or failed to
            // status="completed" with result.isError=true; check if blocked or failed.
            if (std.mem.startsWith(u8, status_message, "blocked:") or std.mem.indexOf(u8, status_message, "blocked") != null) {
                // Keep caller's distinction when explicitly tagged; default error result is failed.
                return .failed;
            }
            return .failed;
        }
        return .completed;
    }
    return .running;
}

// ---- Remote task & link CRUD ----------------------------------------------------

pub const RemoteTask = struct {
    turn_id: []const u8,
    runtime_id: []const u8,
    instance_id: []const u8,
    profile_id: []const u8,
    host_label: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    title: []const u8,
    parent_workspace_id: []const u8,
    parent_thread_id: []const u8,
    companion_id: []const u8,
    state: []const u8,
    summary: []const u8,
    approval_json: ?[]const u8 = null,
    remote_revision: i64 = 0,
    attempts: i64 = 0,
    last_error: []const u8 = "",
    prompt_json: ?[]const u8 = null,
    unreachable_since_ms: ?i64 = null,
    revision: i64 = 0,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
};

pub const NewRemoteTask = struct {
    turn_id: []const u8,
    runtime_id: []const u8,
    instance_id: []const u8,
    profile_id: []const u8,
    host_label: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    title: []const u8,
    parent_workspace_id: []const u8,
    parent_thread_id: []const u8,
    companion_id: []const u8,
    prompt_json: ?[]const u8 = null,
    now_ms: i64,
};

pub fn computeRemoteLinkId(
    allocator: std.mem.Allocator,
    parent_workspace_id: []const u8,
    parent_thread_id: []const u8,
    runtime_id: []const u8,
    child_workspace_id: []const u8,
    child_thread_id: []const u8,
) ![]u8 {
    const identity = try std.json.Stringify.valueAlloc(
        allocator,
        .{ parent_workspace_id, parent_thread_id, runtime_id, child_workspace_id, child_thread_id },
        .{},
    );
    defer allocator.free(identity);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    return std.fmt.allocPrint(allocator, "rlink:{s}", .{std.fmt.bytesToHex(digest, .lower)});
}

pub const UpsertRemoteLink = struct {
    parent_workspace_id: []const u8,
    parent_thread_id: []const u8,
    companion_id: []const u8,
    runtime_id: []const u8,
    host_label: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    title: []const u8,
    provider: []const u8,
    now_ms: i64,
};

pub fn upsertRemoteLink(conn: zqlite.Conn, allocator: std.mem.Allocator, link: UpsertRemoteLink) ![]u8 {
    const id = try computeRemoteLinkId(
        allocator,
        link.parent_workspace_id,
        link.parent_thread_id,
        link.runtime_id,
        link.workspace_id,
        link.local_thread_id,
    );
    errdefer allocator.free(id);
    try conn.exec(
        \\insert into remote_links(link_id,parent_workspace_id,parent_thread_id,companion_id,runtime_id,host_label,workspace_id,local_thread_id,title,provider,hidden,delivery_enabled,created_at_ms,updated_at_ms)
        \\values(?,?,?,?,?,?,?,?,?,?,0,1,?,?)
        \\on conflict(parent_workspace_id,parent_thread_id,runtime_id,workspace_id,local_thread_id)
        \\do update set hidden=0,delivery_enabled=1,host_label=excluded.host_label,
        \\ title=case when excluded.title<>'' then excluded.title else remote_links.title end,
        \\ provider=case when excluded.provider<>'' then excluded.provider else remote_links.provider end,
        \\ updated_at_ms=excluded.updated_at_ms
    , .{
        id,
        link.parent_workspace_id,
        link.parent_thread_id,
        link.companion_id,
        link.runtime_id,
        link.host_label,
        link.workspace_id,
        link.local_thread_id,
        link.title,
        link.provider,
        link.now_ms,
        link.now_ms,
    });
    return id;
}

/// Inserts a `remote_tasks` row in state `sending` BEFORE sending `chat.turn.start` to B.
/// Returns `true` if newly inserted, `false` if a row for `turn_id` already exists (idempotent retry).
pub fn insertSendingTask(conn: zqlite.Conn, task: NewRemoteTask) !bool {
    try conn.exec(
        \\insert or ignore into remote_tasks(
        \\ turn_id,runtime_id,instance_id,profile_id,host_label,workspace_id,local_thread_id,title,
        \\ parent_workspace_id,parent_thread_id,companion_id,state,summary,approval_json,
        \\ remote_revision,attempts,last_error,prompt_json,unreachable_since_ms,revision,created_at_ms,updated_at_ms
        \\) values(?,?,?,?,?,?,?,?,?,?,?,'sending','',null,0,1,'',?,null,0,?,?)
    , .{
        task.turn_id,
        task.runtime_id,
        task.instance_id,
        task.profile_id,
        task.host_label,
        task.workspace_id,
        task.local_thread_id,
        task.title,
        task.parent_workspace_id,
        task.parent_thread_id,
        task.companion_id,
        task.prompt_json,
        task.now_ms,
        task.now_ms,
    });
    return conn.changes() > 0;
}

/// Deletes a `sending` row when the send failed fast before reaching B (e.g. `host_offline` at send time).
pub fn deleteSendingTask(conn: zqlite.Conn, turn_id: []const u8) !void {
    try conn.exec("delete from remote_tasks where turn_id=? and state='sending'", .{turn_id});
}

pub fn findRemoteTask(conn: zqlite.Conn, arena: std.mem.Allocator, turn_id: []const u8) !?RemoteTask {
    var row = (try conn.row(
        \\select turn_id,runtime_id,instance_id,profile_id,host_label,workspace_id,local_thread_id,title,
        \\ parent_workspace_id,parent_thread_id,companion_id,state,summary,approval_json,
        \\ remote_revision,attempts,last_error,prompt_json,unreachable_since_ms,revision,created_at_ms,updated_at_ms
        \\from remote_tasks where turn_id=?
    , .{turn_id})) orelse return null;
    defer row.deinit();
    return try readTaskRow(arena, row);
}

/// The turn id sent to the other machine for a send that names its own id.
///
/// Turn ids on that machine are not secrets, and naming one there that already
/// exists answers as if this companion had started it. So the id a companion
/// picks never leaves as it is: this one depends on who sent it, stays the
/// same for a retry, and cannot name a turn anyone else started.
pub fn derivedTurnId(arena: std.mem.Allocator, companion_id: []const u8, supplied: []const u8) error{OutOfMemory}![]const u8 {
    const identity = std.json.Stringify.valueAlloc(arena, .{ companion_id, supplied }, .{}) catch return error.OutOfMemory;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    return std.fmt.allocPrint(arena, "remote-turn-{s}", .{std.fmt.bytesToHex(digest, .lower)});
}

/// The companion's own task for an id it supplied, or got back from a send.
/// Tasks from before ids were derived are stored under the supplied id.
pub fn findOwnRemoteTask(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, turn_id: []const u8) !?RemoteTask {
    for ([_][]const u8{ turn_id, try derivedTurnId(arena, companion_id, turn_id) }) |id| {
        const task = (try findRemoteTask(conn, arena, id)) orelse continue;
        if (std.mem.eql(u8, task.companion_id, companion_id)) return task;
    }
    return null;
}

pub fn listActiveRemoteTasks(conn: zqlite.Conn, arena: std.mem.Allocator) ![]RemoteTask {
    var out: std.ArrayList(RemoteTask) = .empty;
    var rows = try conn.rows(
        \\select turn_id,runtime_id,instance_id,profile_id,host_label,workspace_id,local_thread_id,title,
        \\ parent_workspace_id,parent_thread_id,companion_id,state,summary,approval_json,
        \\ remote_revision,attempts,last_error,prompt_json,unreachable_since_ms,revision,created_at_ms,updated_at_ms
        \\from remote_tasks
        \\where state in ('sending','running','waiting_approval','blocked','unreachable')
        \\order by created_at_ms asc, rowid asc
    , .{});
    defer rows.deinit();
    while (rows.next()) |row| try out.append(arena, try readTaskRow(arena, row));
    if (rows.err) |err| return err;
    return out.items;
}

pub fn countActiveRemoteTasks(conn: zqlite.Conn) !usize {
    var row = (try conn.row(
        "select count(*) from remote_tasks where state in ('sending','running','waiting_approval','blocked','unreachable')",
        .{},
    )) orelse return 0;
    defer row.deinit();
    return @intCast(@max(0, row.int(0)));
}

/// Task states of a remote child that is still working.
const TASK_WORKING_SQL = "k.state in ('sending','running','waiting_approval','blocked','unreachable')";
const LATEST_TASK_JOIN_SQL =
    "join remote_tasks k on k.turn_id=(select turn_id from remote_tasks where runtime_id=l.runtime_id and workspace_id=l.workspace_id and local_thread_id=l.local_thread_id and parent_thread_id=l.parent_thread_id order by created_at_ms desc, rowid desc limit 1)";
/// One (workspace, parent) row per working remote child, for
/// `chat_links.orchestratingChats`.
pub const WORKING_REMOTE_PARENTS_SQL = "select l.parent_workspace_id ws,l.parent_thread_id parent from remote_links l " ++
    LATEST_TASK_JOIN_SQL ++ " where l.hidden=0 and " ++ TASK_WORKING_SQL;

pub fn activeRemoteChildCount(conn: zqlite.Conn, parent_workspace_id: []const u8, parent_thread_id: []const u8, batch_turn: ?[]const u8) !usize {
    var row = (try conn.row("select (select count(*) from remote_links l " ++ LATEST_TASK_JOIN_SQL ++
        " where l.parent_workspace_id=?1 and l.parent_thread_id=?2 and l.hidden=0 and l.delivery_enabled=1 and " ++ TASK_WORKING_SQL ++
        \\)
        \\+ (select count(*) from remote_deliveries d join remote_links l on l.link_id=d.link_id
        \\ where l.parent_workspace_id=?1 and l.parent_thread_id=?2 and l.delivery_enabled=1 and d.delivered=0
        \\ and (?3 is null or d.parent_turn_id is null or d.parent_turn_id<>?3))
    , .{ parent_workspace_id, parent_thread_id, batch_turn })) orelse return 0;
    defer row.deinit();
    return @intCast(@max(0, row.int(0)));
}

fn readTaskRow(arena: std.mem.Allocator, row: anytype) !RemoteTask {
    return .{
        .turn_id = try arena.dupe(u8, row.text(0)),
        .runtime_id = try arena.dupe(u8, row.text(1)),
        .instance_id = try arena.dupe(u8, row.text(2)),
        .profile_id = try arena.dupe(u8, row.text(3)),
        .host_label = try arena.dupe(u8, row.text(4)),
        .workspace_id = try arena.dupe(u8, row.text(5)),
        .local_thread_id = try arena.dupe(u8, row.text(6)),
        .title = try arena.dupe(u8, row.text(7)),
        .parent_workspace_id = try arena.dupe(u8, row.text(8)),
        .parent_thread_id = try arena.dupe(u8, row.text(9)),
        .companion_id = try arena.dupe(u8, row.text(10)),
        .state = try arena.dupe(u8, row.text(11)),
        .summary = try arena.dupe(u8, row.text(12)),
        .approval_json = if (row.nullableText(13)) |v| try arena.dupe(u8, v) else null,
        .remote_revision = row.int(14),
        .attempts = row.int(15),
        .last_error = try arena.dupe(u8, row.text(16)),
        .prompt_json = if (row.nullableText(17)) |v| try arena.dupe(u8, v) else null,
        .unreachable_since_ms = row.nullableInt(18),
        .revision = row.int(19),
        .created_at_ms = row.int(20),
        .updated_at_ms = row.int(21),
    };
}

pub const TransitionUpdate = struct {
    turn_id: []const u8,
    state: TaskState,
    summary: []const u8,
    approval_json: ?[]const u8 = null,
    remote_revision: ?i64 = null,
    last_error: ?[]const u8 = null,
    clear_unreachable: bool = true,
    now_ms: i64,
};

/// Transitions a remote task and enqueues at most one delivery per
/// `(task_id, link_id, status, summary)` transition when the link is active;
/// for approvals, at most one per request.
/// Returns `true` if a delivery was enqueued or state changed.
pub fn transitionTask(conn: zqlite.Conn, update: TransitionUpdate) !bool {
    const state_name = update.state.wireName();
    try conn.execNoArgs("savepoint remote_task_transition");
    errdefer conn.execNoArgs("rollback to remote_task_transition; release remote_task_transition") catch {};

    // Never reopen a terminal task (section 4: old terminal rows stay terminal).
    var existing = (try conn.row("select state, summary, approval_json, revision, remote_revision from remote_tasks where turn_id=?", .{update.turn_id})) orelse {
        try conn.execNoArgs("release remote_task_transition");
        return false;
    };
    const old_state_name = existing.text(0);
    const old_summary = existing.text(1);
    const old_approval = existing.nullableText(2);
    const old_rev = existing.int(3);
    const old_remote_rev = existing.int(4);
    const was_terminal = if (TaskState.parse(old_state_name)) |s| s.isTerminal() else false;
    const same_state = std.mem.eql(u8, old_state_name, state_name);
    const same_summary = std.mem.eql(u8, old_summary, update.summary);
    const same_approval = if (old_approval == null and update.approval_json == null)
        true
    else if (old_approval != null and update.approval_json != null)
        std.mem.eql(u8, old_approval.?, update.approval_json.?)
    else
        false;
    existing.deinit();

    if (was_terminal) {
        try conn.execNoArgs("release remote_task_transition");
        return false;
    }

    const next_remote_rev = update.remote_revision orelse old_remote_rev;
    if (same_state and same_summary and same_approval) {
        // Still clear unreachable_since_ms and bump remote_revision if contact succeeded.
        if (update.clear_unreachable or next_remote_rev != old_remote_rev) {
            try conn.exec(
                "update remote_tasks set unreachable_since_ms=case when ? then null else unreachable_since_ms end, remote_revision=?, updated_at_ms=? where turn_id=?",
                .{ update.clear_unreachable, next_remote_rev, update.now_ms, update.turn_id },
            );
        }
        try conn.execNoArgs("release remote_task_transition");
        return false;
    }

    const next_rev = old_rev + 1;
    const clear_prompt = update.state != .sending;
    try conn.exec(
        \\update remote_tasks set
        \\ state=?, summary=?, approval_json=?, remote_revision=?,
        \\ last_error=coalesce(?, last_error),
        \\ prompt_json=case when ? then null else prompt_json end,
        \\ unreachable_since_ms=case when ? then null else unreachable_since_ms end,
        \\ revision=?, updated_at_ms=?
        \\where turn_id=?
    , .{
        state_name,
        update.summary,
        update.approval_json,
        next_remote_rev,
        update.last_error,
        clear_prompt,
        update.clear_unreachable,
        next_rev,
        update.now_ms,
        update.turn_id,
    });

    // Null when there is no request to go by; then the text decides.
    const request_delivered = try approvalRequestDelivered(conn, update);
    if (update.state.shouldDeliver() and !(request_delivered orelse false)) {
        try conn.exec(
            \\insert or ignore into remote_deliveries(
            \\ task_id,link_id,revision,status,summary,host_label,runtime_id,workspace_id,local_thread_id,title,approval_json
            \\)
            \\select t.turn_id, l.link_id, t.revision, t.state, t.summary, t.host_label, t.runtime_id, t.workspace_id, t.local_thread_id, t.title, t.approval_json
            \\from remote_tasks t
            \\join remote_links l on l.parent_workspace_id=t.parent_workspace_id and l.parent_thread_id=t.parent_thread_id
            \\ and l.runtime_id=t.runtime_id and l.workspace_id=t.workspace_id and l.local_thread_id=t.local_thread_id
            \\where t.turn_id=? and l.delivery_enabled=1
            \\and (? or not exists(
            \\ select 1 from remote_deliveries d
            \\ where d.task_id=t.turn_id and d.link_id=l.link_id and d.status=t.state and d.summary=t.summary
            \\))
        , .{ update.turn_id, request_delivered != null });
    }

    try conn.execNoArgs("release remote_task_transition");
    return true;
}

/// Whether an earlier delivery of this task told about the same approval
/// request; null when `update` names none.
fn approvalRequestDelivered(conn: zqlite.Conn, update: TransitionUpdate) !?bool {
    if (update.state != .waiting_approval) return null;
    const request = approvalRequestKey(update.approval_json) orelse return null;
    var rows = try conn.rows("select approval_json from remote_deliveries where task_id=? and status='waiting_approval'", .{update.turn_id});
    defer rows.deinit();
    while (rows.next()) |row| {
        const earlier = approvalRequestKey(row.nullableText(0)) orelse continue;
        if (std.mem.eql(u8, &earlier, &request)) return true;
    }
    if (rows.err) |err| return err;
    return false;
}

/// Records an unreachable observation for a non-terminal remote task.
/// Keeps last known state until `UNREACHABLE_THRESHOLD_MS` elapses; once past
/// the threshold, moves state to `unreachable` (no delivery spam, 1 needs-you card).
/// Returns `true` when the task transitioned to `unreachable`.
pub fn noteTaskUnreachable(conn: zqlite.Conn, turn_id: []const u8, now_ms: i64, last_error: []const u8) !bool {
    var row = (try conn.row("select state, unreachable_since_ms from remote_tasks where turn_id=?", .{turn_id})) orelse return false;
    const state_name = row.text(0);
    const since = row.nullableInt(1);
    const is_term = if (TaskState.parse(state_name)) |s| s.isTerminal() else true;
    const already_unreachable = std.mem.eql(u8, state_name, "unreachable");
    row.deinit();
    if (is_term) return false;

    const first_since = since orelse now_ms;
    if (since == null) {
        try conn.exec("update remote_tasks set unreachable_since_ms=?, last_error=?, updated_at_ms=? where turn_id=?", .{ first_since, last_error, now_ms, turn_id });
    }
    if (!already_unreachable and now_ms - first_since >= UNREACHABLE_THRESHOLD_MS) {
        try conn.exec(
            "update remote_tasks set state='unreachable', last_error=?, updated_at_ms=? where turn_id=?",
            .{ last_error, now_ms, turn_id },
        );
        return true;
    }
    return false;
}

/// Increments send attempt count for a `sending` task. Returns `true` if retry
/// is still within bounds (`attempts < MAX_SEND_RETRY_ATTEMPTS` and within `SEND_RETRY_WINDOW_MS`),
/// or `false` if exhausted (caller should mark `failed` and deliver once).
pub fn bumpSendAttempt(conn: zqlite.Conn, turn_id: []const u8, now_ms: i64, last_error: []const u8) !bool {
    var row = (try conn.row("select attempts, created_at_ms from remote_tasks where turn_id=? and state='sending'", .{turn_id})) orelse return false;
    const attempts = row.int(0);
    const created_at = row.int(1);
    row.deinit();
    if (attempts >= MAX_SEND_RETRY_ATTEMPTS or now_ms - created_at >= SEND_RETRY_WINDOW_MS) {
        return false;
    }
    try conn.exec(
        "update remote_tasks set attempts=attempts+1, last_error=?, updated_at_ms=? where turn_id=? and state='sending'",
        .{ last_error, now_ms, turn_id },
    );
    return true;
}

/// Marks every non-terminal remote task for a host (`runtime_id` or `profile_id`)
/// as `access_revoked` (or `lost` on `instance_id` change), delivering once per task.
pub fn failOpenTasksForHost(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    runtime_id: ?[]const u8,
    profile_id: ?[]const u8,
    state: TaskState,
    summary: []const u8,
    now_ms: i64,
) !usize {
    var turn_ids: std.ArrayList([]const u8) = .empty;
    {
        var rows = if (runtime_id) |rid|
            try conn.rows("select turn_id from remote_tasks where runtime_id=? and state in ('sending','running','waiting_approval','blocked','unreachable')", .{rid})
        else if (profile_id) |pid|
            try conn.rows("select turn_id from remote_tasks where profile_id=? and state in ('sending','running','waiting_approval','blocked','unreachable')", .{pid})
        else
            return 0;
        defer rows.deinit();
        while (rows.next()) |row| try turn_ids.append(arena, try arena.dupe(u8, row.text(0)));
        if (rows.err) |err| return err;
    }
    var changed: usize = 0;
    for (turn_ids.items) |tid| {
        if (try transitionTask(conn, .{
            .turn_id = tid,
            .state = state,
            .summary = summary,
            .last_error = state.wireName(),
            .now_ms = now_ms,
        })) {
            changed += 1;
        }
    }
    return changed;
}

/// Whether the companion has linked this remote chat (cleared links count).
pub fn companionHasLink(conn: zqlite.Conn, companion_id: []const u8, runtime_id: []const u8, workspace_id: []const u8, local_thread_id: []const u8) !bool {
    const row = (try conn.row(
        "select 1 from remote_links where companion_id=? and runtime_id=? and workspace_id=? and local_thread_id=? limit 1",
        .{ companion_id, runtime_id, workspace_id, local_thread_id },
    )) orelse return false;
    row.deinit();
    return true;
}

/// Clears (hides and disables delivery on) remote links matching `link_id` or
/// all terminal remote links when `link_id == null` and `completed_only == true`.
pub fn clearRemoteLinks(conn: zqlite.Conn, parent_workspace_id: []const u8, parent_thread_id: []const u8, link_id: ?[]const u8, completed_only: bool) !void {
    return clearRemoteLinksForHost(conn, parent_workspace_id, parent_thread_id, null, link_id, completed_only);
}

fn hasDecisionsTable(conn: zqlite.Conn) bool {
    var row = (conn.row("select 1 from sqlite_master where type='table' and name='companion_decisions'", .{}) catch return false) orelse return false;
    row.deinit();
    return true;
}

/// Clears remote links optionally filtered to a single `runtime_id`.
pub fn clearRemoteLinksForHost(
    conn: zqlite.Conn,
    parent_workspace_id: []const u8,
    parent_thread_id: []const u8,
    runtime_id_filter: ?[]const u8,
    link_id: ?[]const u8,
    completed_only: bool,
) !void {
    const sql =
        \\update remote_links set hidden=1, delivery_enabled=0
        \\where parent_workspace_id=? and parent_thread_id=? and (? is null or runtime_id=?) and (? is null or link_id=?)
        \\and (not ? or coalesce((select state from remote_tasks where runtime_id=remote_links.runtime_id and workspace_id=remote_links.workspace_id and local_thread_id=remote_links.local_thread_id and parent_thread_id=remote_links.parent_thread_id order by created_at_ms desc, rowid desc limit 1), 'completed') in ('completed','failed','canceled','access_revoked','lost'))
    ;
    const args = .{ parent_workspace_id, parent_thread_id, runtime_id_filter, runtime_id_filter, link_id, link_id, completed_only };
    // A chat whose decision still waits for the user stays, as in `chat_links.clear`.
    if (completed_only and hasDecisionsTable(conn)) {
        try conn.exec(sql ++
            \\ and not exists(select 1 from companion_decisions d where d.origin_kind='crew' and d.status in ('open','clarifying')
            \\ and d.companion_id=remote_links.companion_id and d.runtime_id=remote_links.runtime_id and d.workspace_id=remote_links.workspace_id and d.thread_id=remote_links.local_thread_id)
        , args);
    } else try conn.exec(sql, args);
    try conn.exec(
        "update remote_deliveries set delivered=1 where delivered=0 and link_id in (select link_id from remote_links where parent_workspace_id=? and parent_thread_id=? and hidden=1)",
        .{ parent_workspace_id, parent_thread_id },
    );
}

/// Writes remote link objects into an already-open JSON array (`links`).
/// Each entry has the same fields as local `chat_links.writeLinks` plus
/// `host: { runtime_id, label }`.
pub fn writeRemoteLinkItems(
    conn: zqlite.Conn,
    s: *std.json.Stringify,
    parent_workspace_id: []const u8,
    parent_thread_id: []const u8,
    runtime_id_filter: ?[]const u8,
    include_hidden: bool,
) !void {
    var rows = try conn.rows(
        \\select l.link_id, l.workspace_id, l.local_thread_id, l.title, l.provider, l.runtime_id, l.host_label, l.hidden,
        \\ coalesce(k.state, 'idle'), coalesce(k.summary, ''), k.turn_id, coalesce(k.updated_at_ms, l.updated_at_ms),
        \\ coalesce(k.created_at_ms, l.created_at_ms, 0)
        \\from remote_links l
        \\left join remote_tasks k on k.turn_id=(
        \\ select turn_id from remote_tasks
        \\ where runtime_id=l.runtime_id and workspace_id=l.workspace_id and local_thread_id=l.local_thread_id and parent_thread_id=l.parent_thread_id
        \\ order by created_at_ms desc, rowid desc limit 1
        \\)
        \\where l.parent_workspace_id=? and l.parent_thread_id=? and (? is null or l.runtime_id=?) and (? or l.hidden=0)
        \\order by coalesce(k.updated_at_ms, l.updated_at_ms) desc, l.link_id
    , .{ parent_workspace_id, parent_thread_id, runtime_id_filter, runtime_id_filter, include_hidden });
    defer rows.deinit();
    while (rows.next()) |row| {
        const title = row.text(3);
        const provider = row.text(4);
        try s.write(.{
            .link_id = row.text(0),
            .workspace_id = row.text(1),
            .parent_workspace_id = parent_workspace_id,
            .parent_thread_id = parent_thread_id,
            .local_thread_id = row.text(2),
            .title = if (title.len > 0) title else row.text(2),
            .provider = if (provider.len > 0) provider else "unknown",
            .status = row.text(8),
            .summary = row.text(9),
            .turn_id = row.nullableText(10),
            .started_at_ms = row.int(12),
            .updated_at_ms = row.int(11),
            .hidden = row.int(7) != 0,
            .host = .{
                .runtime_id = row.text(5),
                .label = row.text(6),
            },
        });
    }
    if (rows.err) |err| return err;
}

/// Writes the MCP task representation for a `remote_tasks` row (with `host: { runtime_id, label }`).
/// Returns the task's revision or `error.ResourceNotFound`.
pub fn writeRemoteTask(conn: zqlite.Conn, allocator: std.mem.Allocator, s: *std.json.Stringify, task_id: []const u8) !u64 {
    var row = (try conn.row(
        \\select state, summary, revision, approval_json, runtime_id, host_label, workspace_id, local_thread_id,
        \\ strftime('%Y-%m-%dT%H:%M:%fZ', created_at_ms/1000.0, 'unixepoch'),
        \\ strftime('%Y-%m-%dT%H:%M:%fZ', updated_at_ms/1000.0, 'unixepoch')
        \\from remote_tasks where turn_id=?
    , .{task_id})) orelse return error.ResourceNotFound;
    defer row.deinit();
    const state = row.text(0);
    const working = std.mem.eql(u8, state, "sending") or std.mem.eql(u8, state, "running") or std.mem.eql(u8, state, "unreachable");
    const approval = std.mem.eql(u8, state, "waiting_approval");
    const cancelled = std.mem.eql(u8, state, "canceled");
    const failed = std.mem.eql(u8, state, "failed") or std.mem.eql(u8, state, "access_revoked") or std.mem.eql(u8, state, "lost") or std.mem.eql(u8, state, "blocked");
    try s.beginObject();
    try s.objectField("taskId");
    try s.write(task_id);
    try s.objectField("status");
    try s.write(if (working) "working" else if (approval) "input_required" else if (cancelled) "cancelled" else if (failed) "failed" else "completed");
    try s.objectField("statusMessage");
    try s.write(row.text(1));
    try s.objectField("remoteState");
    try s.write(state);
    try s.objectField("workspace_id");
    try s.write(row.text(6));
    try s.objectField("local_thread_id");
    try s.write(row.text(7));
    try s.objectField("host");
    try s.write(.{ .runtime_id = row.text(4), .label = row.text(5) });
    try s.objectField("createdAt");
    try s.write(row.text(8));
    try s.objectField("lastUpdatedAt");
    try s.write(row.text(9));
    // A row from before answers were checked on their way in can be too deep.
    if (row.nullableText(3)) |approval_json| if (!protocol.tooDeep(approval_json)) {
        if (std.json.parseFromSlice(std.json.Value, allocator, approval_json, .{})) |parsed| {
            defer parsed.deinit();
            try s.objectField("inputRequests");
            try s.write(parsed.value);
        } else |_| {}
    };
    if (!working and !approval) {
        try s.objectField("result");
        try s.write(.{
            .content = .{.{ .type = "text", .text = row.text(1) }},
            .isError = failed or cancelled,
        });
    }
    try s.endObject();
    return @intCast(@max(0, row.int(2)));
}

/// Startup recovery for remote deliveries (mirrors local `chat_deliveries` recovery).
pub fn recoverDeliveries(conn: zqlite.Conn) !void {
    try conn.execNoArgs("update remote_deliveries set delivered=1 where delivered=2");
    try conn.execNoArgs("update remote_links set delivery_enabled=0 where hidden=1");
    try conn.execNoArgs("update remote_deliveries set delivered=1 where delivered=0 and link_id in (select link_id from remote_links where delivery_enabled=0)");
}

/// Removes remote links, tasks, deliveries, and restrictions when a companion is deleted.
pub fn purgeCompanion(conn: zqlite.Conn, companion_id: []const u8) !void {
    try conn.exec("delete from remote_deliveries where task_id in (select turn_id from remote_tasks where companion_id=?)", .{companion_id});
    try conn.exec("delete from remote_tasks where companion_id=?", .{companion_id});
    try conn.exec("delete from remote_links where companion_id=?", .{companion_id});
    try conn.exec("delete from companion_host_access where companion_id=?", .{companion_id});
    try conn.exec("delete from companion_host_access_ids where companion_id=?", .{companion_id});
    try conn.exec("delete from companion_remote_scope_workspaces where companion_id=?", .{companion_id});
}

/// Removes remote links, tasks, and deliveries when a parent thread is purged.
pub fn purgeParentThread(conn: zqlite.Conn, parent_workspace_id: []const u8, parent_thread_id: []const u8) !void {
    try conn.exec(
        "delete from remote_deliveries where task_id in (select turn_id from remote_tasks where parent_workspace_id=? and parent_thread_id=?)",
        .{ parent_workspace_id, parent_thread_id },
    );
    try conn.exec("delete from remote_tasks where parent_workspace_id=? and parent_thread_id=?", .{ parent_workspace_id, parent_thread_id });
    try conn.exec("delete from remote_links where parent_workspace_id=? and parent_thread_id=?", .{ parent_workspace_id, parent_thread_id });
}

// ---- Remote delivery formatting -------------------------------------------------

/// Formats the notification envelope delivered to the parent conversation on A.
/// Always names the host (`on <host_label>`), includes `host.runtime_id`,
/// `workspace_id`, `local_thread_id`, `turn_id`, and for approvals `call_id` + tool/command.
pub fn formatRemoteDeliveryAlloc(
    arena: std.mem.Allocator,
    host_label: []const u8,
    runtime_id: []const u8,
    workspace_id: []const u8,
    local_thread_id: []const u8,
    turn_id: []const u8,
    title: []const u8,
    status: []const u8,
    summary: []const u8,
    approval_json: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const display_title = if (title.len > 0) title else local_thread_id;
    const verb = if (std.mem.eql(u8, status, "waiting_approval"))
        "needs approval"
    else if (std.mem.eql(u8, status, "access_revoked"))
        "lost host access (access_revoked)"
    else
        status;

    try w.print("[Verde remote child update]\nChat \"{s}\" on {s} {s}", .{ display_title, host_label, verb });
    if (summary.len > 0) {
        try w.print(": {s}", .{summary});
    }
    try w.print(
        "\nhost.runtime_id={s} host.label={s} workspace_id={s} local_thread_id={s} turn_id={s} status={s}",
        .{ runtime_id, host_label, workspace_id, local_thread_id, turn_id, status },
    );
    if (std.mem.eql(u8, status, "waiting_approval")) {
        if (extractApprovalDetails(arena, approval_json)) |details| {
            try w.print("\ncall_id={s}", .{details.call_id});
            if (details.message.len > 0) {
                try w.print("\napproval_request: {s}", .{details.message});
            }
        }
    }
    return out.toOwnedSlice();
}

pub const ApprovalDetails = struct {
    call_id: []const u8,
    title: []const u8,
    message: []const u8,
    /// As the other machine prepared it; an older Verde didn't.
    card: ?ApprovalSummary = null,
    /// Title and body in one text, the same for both shapes.
    full_text: []const u8,
};

/// Tells one approval request of a turn from the next, whichever shape the
/// host reports it in. The id alone is not enough: some providers ask twice
/// under one id. Null when the host names no request.
pub fn approvalRequestKey(approval_json: ?[]const u8) ?[32]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const details = extractApprovalDetails(arena_state.allocator(), approval_json) orelse return null;
    if (details.call_id.len == 0) return null;
    var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
    hasher.update(details.call_id);
    hasher.update(&.{0});
    hasher.update(details.full_text);
    const digest = hasher.finalResult();
    return std.fmt.bytesToHex(digest[0..16].*, .lower);
}

pub fn extractApprovalDetails(arena: std.mem.Allocator, approval_json: ?[]const u8) ?ApprovalDetails {
    const raw = approval_json orelse return null;
    if (raw.len == 0) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch return null;
    if (parsed != .object) return null;
    // Shape 1: `inputRequests` map from chat.tasks.get/watch: { "<call_id>": { "method": ..., "params": { "message": ... } } }
    // Shape 2: direct { "call_id": "...", "title": "...", "body": "..." }
    if (parsed.object.get("call_id")) |cid| {
        if (cid == .string and cid.string.len > 0) {
            const title = if (parsed.object.get("title")) |t| (if (t == .string) t.string else "Approval needed") else "Approval needed";
            const body = if (parsed.object.get("body")) |b| (if (b == .string) b.string else "") else "";
            const request = parsed.object.get("request") orelse std.json.Value.null;
            const card = if (request == .object) readCard(arena, request.object.get("card")) else null;
            const full_text = std.fmt.allocPrint(arena, "{s}\n{s}", .{ title, body }) catch return null;
            return .{ .call_id = cid.string, .title = title, .message = body, .card = card, .full_text = full_text };
        }
    }
    var it = parsed.object.iterator();
    if (it.next()) |entry| {
        const call_id = entry.key_ptr.*;
        var msg: []const u8 = "";
        var card: ?ApprovalSummary = null;
        if (entry.value_ptr.* == .object) {
            if (entry.value_ptr.object.get("params")) |p| {
                if (p == .object) {
                    if (p.object.get("message")) |m| {
                        if (m == .string) msg = m.string;
                    }
                    if (p.object.get("_meta")) |meta| if (meta == .object) {
                        card = readCard(arena, meta.object.get("verde/card"));
                    };
                }
            }
        }
        const first_line = if (std.mem.indexOfScalar(u8, msg, '\n')) |nl| msg[0..nl] else msg;
        return .{
            .call_id = call_id,
            .title = if (first_line.len > 0) first_line else "Tool approval needed",
            .message = msg,
            .card = card,
            .full_text = msg,
        };
    }
    return null;
}

fn readCard(arena: std.mem.Allocator, value: ?std.json.Value) ?ApprovalSummary {
    return std.json.parseFromValueLeaky(ApprovalSummary, arena, value orelse return null, .{ .ignore_unknown_fields = true }) catch null;
}

// ---- Per-companion host_access & host-qualified workspace scope -----------------

pub const HostAccessMode = enum {
    all,
    selected,
    none,

    pub fn wireName(self: HostAccessMode) []const u8 {
        return @tagName(self);
    }

    pub fn parse(text: []const u8) ?HostAccessMode {
        if (std.mem.eql(u8, text, "all")) return .all;
        if (std.mem.eql(u8, text, "selected")) return .selected;
        if (std.mem.eql(u8, text, "none")) return .none;
        return null;
    }
};

pub const HostAccessPolicy = struct {
    mode: HostAccessMode = .all,
    runtime_ids: []const []const u8 = &.{},

    pub fn allowsHost(self: HostAccessPolicy, runtime_id: []const u8) bool {
        return switch (self.mode) {
            .all => true,
            .none => false,
            .selected => blk: {
                for (self.runtime_ids) |rid| {
                    if (std.mem.eql(u8, rid, runtime_id)) break :blk true;
                }
                break :blk false;
            },
        };
    }
};

pub fn loadHostAccess(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8) !HostAccessPolicy {
    const mode: HostAccessMode = blk: {
        var row = (try conn.row("select mode from companion_host_access where companion_id=?", .{companion_id})) orelse break :blk .all;
        defer row.deinit();
        break :blk HostAccessMode.parse(row.text(0)) orelse .all;
    };
    if (mode != .selected) return .{ .mode = mode, .runtime_ids = &.{} };
    var ids: std.ArrayList([]const u8) = .empty;
    var rows = try conn.rows("select runtime_id from companion_host_access_ids where companion_id=? order by runtime_id", .{companion_id});
    defer rows.deinit();
    while (rows.next()) |row| try ids.append(arena, try arena.dupe(u8, row.text(0)));
    if (rows.err) |err| return err;
    return .{ .mode = mode, .runtime_ids = ids.items };
}

pub fn setHostAccess(
    conn: zqlite.Conn,
    companion_id: []const u8,
    mode: HostAccessMode,
    runtime_ids: []const []const u8,
    now_ms: i64,
) !void {
    try conn.exec(
        "insert into companion_host_access(companion_id,mode,updated_at_ms) values(?,?,?) on conflict(companion_id) do update set mode=excluded.mode, updated_at_ms=excluded.updated_at_ms",
        .{ companion_id, mode.wireName(), now_ms },
    );
    try conn.exec("delete from companion_host_access_ids where companion_id=?", .{companion_id});
    if (mode == .selected) {
        for (runtime_ids) |rid| {
            if (rid.len == 0) continue;
            try conn.exec("insert or ignore into companion_host_access_ids(companion_id,runtime_id) values(?,?)", .{ companion_id, rid });
        }
    }
}

/// Checks if a scope-`selected` companion is allowed to act on remote workspace
/// `(runtime_id, workspace_id)`. Consumes a one-time grant (`allowed_once`) when
/// `consume_once` is true.
pub fn remoteWorkspaceAllowed(
    conn: zqlite.Conn,
    companion_id: []const u8,
    companion_scope: []const u8,
    runtime_id: []const u8,
    workspace_id: []const u8,
    consume_once: bool,
) !bool {
    if (!std.mem.eql(u8, companion_scope, "selected")) return true;
    // Permanent host-qualified workspace grant?
    if (try conn.row(
        "select 1 from companion_remote_scope_workspaces where companion_id=? and runtime_id=? and workspace_id=?",
        .{ companion_id, runtime_id, workspace_id },
    )) |row| {
        row.deinit();
        return true;
    }
    // Unconsumed one-time host-qualified grant?
    if (consume_once) {
        try conn.exec(
            "update companion_access_requests set consumed=1 where rowid=(select rowid from companion_access_requests where companion_id=? and runtime_id=? and workspace_id=? and status='allowed_once' and consumed=0 limit 1)",
            .{ companion_id, runtime_id, workspace_id },
        );
        if (conn.changes() > 0) return true;
    } else {
        if (try conn.row(
            "select 1 from companion_access_requests where companion_id=? and runtime_id=? and workspace_id=? and status='allowed_once' and consumed=0 limit 1",
            .{ companion_id, runtime_id, workspace_id },
        )) |row| {
            row.deinit();
            return true;
        }
    }
    return false;
}

pub fn addRemoteWorkspaceGrant(conn: zqlite.Conn, companion_id: []const u8, runtime_id: []const u8, workspace_id: []const u8) !void {
    try conn.exec(
        "insert or ignore into companion_remote_scope_workspaces(companion_id,runtime_id,workspace_id) values(?,?,?)",
        .{ companion_id, runtime_id, workspace_id },
    );
}

// ---- Destination actor audit (Phase 6, on B) ------------------------------------

pub const RemoteMessageActor = struct {
    message_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
    turn_id: []const u8 = "",
    device_id: []const u8,
    on_behalf_kind: []const u8 = "",
    on_behalf_name: []const u8 = "",
    origin_runtime_id: []const u8 = "",
    origin_label: []const u8 = "",
    created_at_ms: i64,
};

pub fn recordRemoteMessageActor(conn: zqlite.Conn, actor: RemoteMessageActor) !void {
    try conn.exec(
        \\insert into remote_message_actors(message_id,workspace_id,thread_id,turn_id,device_id,on_behalf_kind,on_behalf_name,origin_runtime_id,origin_label,created_at_ms)
        \\values(?,?,?,?,?,?,?,?,?,?)
        \\on conflict(message_id) do update set device_id=excluded.device_id,on_behalf_kind=excluded.on_behalf_kind,
        \\ on_behalf_name=excluded.on_behalf_name,origin_runtime_id=excluded.origin_runtime_id,origin_label=excluded.origin_label
    , .{
        actor.message_id,
        actor.workspace_id,
        actor.thread_id,
        actor.turn_id,
        actor.device_id,
        actor.on_behalf_kind,
        actor.on_behalf_name,
        actor.origin_runtime_id,
        actor.origin_label,
        actor.created_at_ms,
    });
}

// ---- Tests ----------------------------------------------------------------------

test "remote hosts store: task state machine, delivery deduplication, and terminal immutability" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);

    const a = std.testing.allocator;
    const link_id = try upsertRemoteLink(conn, a, .{
        .parent_workspace_id = "verde-companions",
        .parent_thread_id = "cmp-thread-1",
        .companion_id = "cmp_1",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .host_label = "lightning",
        .workspace_id = "ws-remote",
        .local_thread_id = "rt-1",
        .title = "Fix flaky test",
        .provider = "codex",
        .now_ms = 1000,
    });
    defer a.free(link_id);

    // Idempotent insert in `sending`
    try std.testing.expect(try insertSendingTask(conn, .{
        .turn_id = "turn-1",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = "11111111111111111111111111111111",
        .profile_id = "prof-1",
        .host_label = "lightning",
        .workspace_id = "ws-remote",
        .local_thread_id = "rt-1",
        .title = "Fix flaky test",
        .parent_workspace_id = "verde-companions",
        .parent_thread_id = "cmp-thread-1",
        .companion_id = "cmp_1",
        .prompt_json = "{\"prompt\":\"fix it\"}",
        .now_ms = 1000,
    }));
    try std.testing.expect(!try insertSendingTask(conn, .{
        .turn_id = "turn-1",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = "11111111111111111111111111111111",
        .profile_id = "prof-1",
        .host_label = "lightning",
        .workspace_id = "ws-remote",
        .local_thread_id = "rt-1",
        .title = "Fix flaky test",
        .parent_workspace_id = "verde-companions",
        .parent_thread_id = "cmp-thread-1",
        .companion_id = "cmp_1",
        .prompt_json = "{\"prompt\":\"fix it\"}",
        .now_ms = 1001,
    }));

    // Transition sending -> running clears prompt_json and produces no delivery
    try std.testing.expect(try transitionTask(conn, .{ .turn_id = "turn-1", .state = .running, .summary = "", .now_ms = 1100 }));
    var del_count = (try conn.row("select count(*) from remote_deliveries", .{})).?;
    try std.testing.expectEqual(@as(i64, 0), del_count.int(0));
    del_count.deinit();

    // Unreachable threshold: under 60s stays running, past 60s becomes unreachable with 0 deliveries
    try std.testing.expect(!try noteTaskUnreachable(conn, "turn-1", 10_000, "offline"));
    try std.testing.expect(!try noteTaskUnreachable(conn, "turn-1", 69_999, "offline"));
    try std.testing.expect(try noteTaskUnreachable(conn, "turn-1", 70_000, "offline"));
    try std.testing.expect(!try noteTaskUnreachable(conn, "turn-1", 80_000, "offline"));
    var del_unreach = (try conn.row("select count(*) from remote_deliveries", .{})).?;
    try std.testing.expectEqual(@as(i64, 0), del_unreach.int(0));
    del_unreach.deinit();

    // Reconnect and complete -> 1 delivery, and terminal row stays terminal
    try std.testing.expect(try transitionTask(conn, .{ .turn_id = "turn-1", .state = .completed, .summary = "All tests green", .now_ms = 90_000 }));
    try std.testing.expect(!try transitionTask(conn, .{ .turn_id = "turn-1", .state = .failed, .summary = "late noise", .now_ms = 91_000 }));
    var del_done = (try conn.row("select count(*) from remote_deliveries where task_id='turn-1' and status='completed'", .{})).?;
    try std.testing.expectEqual(@as(i64, 1), del_done.int(0));
    del_done.deinit();
}

test "remote hosts store: an id a companion picks finds only its own tasks" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const derived = try derivedTurnId(arena, "cmp_1", "fix-ci");
    try std.testing.expectEqualStrings(derived, try derivedTurnId(arena, "cmp_1", "fix-ci"));
    try std.testing.expect(!std.mem.eql(u8, derived, try derivedTurnId(arena, "cmp_2", "fix-ci")));
    try std.testing.expect(!std.mem.eql(u8, derived, try derivedTurnId(arena, "cmp_1", derived)));
    // The two parts cannot be shifted into each other.
    try std.testing.expect(!std.mem.eql(u8, try derivedTurnId(arena, "cmp_1", "2-x"), try derivedTurnId(arena, "cmp_12", "-x")));

    // One sent now, one from before ids were derived, both of the same companion.
    for ([_][]const u8{ derived, "old-turn" }) |id| try std.testing.expect(try insertSendingTask(conn, .{
        .turn_id = id,
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = "",
        .profile_id = "prof-1",
        .host_label = "lightning",
        .workspace_id = "ws-remote",
        .local_thread_id = "rt-1",
        .title = "Fix CI",
        .parent_workspace_id = "verde-companions",
        .parent_thread_id = "cmp-thread-1",
        .companion_id = "cmp_1",
        .prompt_json = "{}",
        .now_ms = 1000,
    }));
    try std.testing.expectEqualStrings(derived, (try findOwnRemoteTask(conn, arena, "cmp_1", "fix-ci")).?.turn_id);
    try std.testing.expectEqualStrings(derived, (try findOwnRemoteTask(conn, arena, "cmp_1", derived)).?.turn_id);
    try std.testing.expectEqualStrings("old-turn", (try findOwnRemoteTask(conn, arena, "cmp_1", "old-turn")).?.turn_id);
    for ([_][]const u8{ "fix-ci", derived, "old-turn" }) |id|
        try std.testing.expect(try findOwnRemoteTask(conn, arena, "cmp_2", id) == null);
}

test "remote hosts store: send retry bounds and status mapping" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    try std.testing.expect(try insertSendingTask(conn, .{
        .turn_id = "retry-1",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = "",
        .profile_id = "prof-1",
        .host_label = "zod",
        .workspace_id = "ws-1",
        .local_thread_id = "t-1",
        .title = "Task",
        .parent_workspace_id = "verde-companions",
        .parent_thread_id = "p-1",
        .companion_id = "cmp_1",
        .now_ms = 1000,
    }));
    // Initial insert is attempt 1; bumps 2 and 3 succeed, 4th exceeds MAX_SEND_RETRY_ATTEMPTS=3.
    try std.testing.expect(try bumpSendAttempt(conn, "retry-1", 5_000, "timeout"));
    try std.testing.expect(try bumpSendAttempt(conn, "retry-1", 10_000, "timeout"));
    try std.testing.expect(!try bumpSendAttempt(conn, "retry-1", 15_000, "timeout"));

    // Status mapping
    try std.testing.expectEqual(TaskState.running, mapRemoteStatus("working", false, false, ""));
    try std.testing.expectEqual(TaskState.waiting_approval, mapRemoteStatus("input_required", false, false, ""));
    try std.testing.expectEqual(TaskState.waiting_approval, mapRemoteStatus("working", true, false, ""));
    try std.testing.expectEqual(TaskState.blocked, mapRemoteStatus("blocked", false, false, "waiting"));
    try std.testing.expectEqual(TaskState.completed, mapRemoteStatus("completed", false, false, "done"));
    try std.testing.expectEqual(TaskState.failed, mapRemoteStatus("completed", false, true, "error"));
    try std.testing.expectEqual(TaskState.canceled, mapRemoteStatus("cancelled", false, false, ""));
    try std.testing.expectEqual(TaskState.canceled, mapRemoteStatus("aborted", false, false, ""));
}

test "remote hosts store: host_access and host-qualified workspace grants" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(
        \\create table companion_access_requests (
        \\ id text primary key,
        \\ companion_id text not null,
        \\ workspace_id text not null,
        \\ reason text not null default '',
        \\ status text not null default 'pending',
        \\ open_params_json text,
        \\ consumed integer not null default 0,
        \\ created_at_ms integer not null,
        \\ resolved_at_ms integer
        \\);
    );
    try initialize(conn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Default host_access is `all`
    const def = try loadHostAccess(conn, arena, "cmp_1");
    try std.testing.expectEqual(HostAccessMode.all, def.mode);
    try std.testing.expect(def.allowsHost("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));

    // Selected hosts
    try setHostAccess(conn, "cmp_1", .selected, &.{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}, 100);
    const sel = try loadHostAccess(conn, arena, "cmp_1");
    try std.testing.expectEqual(HostAccessMode.selected, sel.mode);
    try std.testing.expect(sel.allowsHost("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(!sel.allowsHost("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"));

    // None
    try setHostAccess(conn, "cmp_1", .none, &.{}, 200);
    const none = try loadHostAccess(conn, arena, "cmp_1");
    try std.testing.expect(!none.allowsHost("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));

    // Scope `selected` remote workspace check + allowed_once consumption
    try std.testing.expect(!try remoteWorkspaceAllowed(conn, "cmp_1", "selected", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "ws-r", true));
    try conn.exec(
        "insert into companion_access_requests(id,companion_id,workspace_id,runtime_id,status,consumed,created_at_ms) values('req_1','cmp_1','ws-r','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','allowed_once',0,300)",
        .{},
    );
    // First open consumes allowed_once; second is refused
    try std.testing.expect(try remoteWorkspaceAllowed(conn, "cmp_1", "selected", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "ws-r", true));
    try std.testing.expect(!try remoteWorkspaceAllowed(conn, "cmp_1", "selected", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "ws-r", true));

    // Permanent grant stays allowed
    try addRemoteWorkspaceGrant(conn, "cmp_1", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "ws-r");
    try std.testing.expect(try remoteWorkspaceAllowed(conn, "cmp_1", "selected", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "ws-r", true));
    try std.testing.expect(!try remoteWorkspaceAllowed(conn, "cmp_1", "selected", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "ws-r", true));
}

test "a stored request that is nested too deep is left out of the task" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try initialize(conn);
    try std.testing.expect(try insertSendingTask(conn, .{
        .turn_id = "turn-1",
        .runtime_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .instance_id = "11111111111111111111111111111111",
        .profile_id = "prof-1",
        .host_label = "lightning",
        .workspace_id = "ws-remote",
        .local_thread_id = "rt-1",
        .title = "Fix flaky test",
        .parent_workspace_id = "verde-companions",
        .parent_thread_id = "cmp-thread-1",
        .companion_id = "cmp_1",
        .prompt_json = "{}",
        .now_ms = 1000,
    }));
    for ([_][]const u8{ "{\"c1\":{}}", "{\"c1\":" ++ protocol.TEST_DEEP_JSON ++ "}" }, [_]bool{ true, false }) |approval_json, shown| {
        try conn.exec("update remote_tasks set state='waiting_approval', approval_json=? where turn_id='turn-1'", .{approval_json});
        var writer: std.Io.Writer.Allocating = .init(arena);
        var s: std.json.Stringify = .{ .writer = &writer.writer };
        _ = try writeRemoteTask(conn, arena, &s, "turn-1");
        try std.testing.expectEqual(shown, std.mem.indexOf(u8, writer.written(), "\"inputRequests\":{\"c1\"") != null);
    }
}

test "a paired machine's request keeps the text it prepared, and an older one has none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        \\{"c1":{"method":"elicitation/create","params":{"message":"Codex wants to run a command\n{}","_meta":{"verde/card":{"text":"make all","cut":true}}}}}
        ,
        \\{"call_id":"c1","title":"Codex wants to run a command","body":"{}","request":{"kind":"command","card":{"text":"make all","cut":true}}}
        ,
    }) |json| {
        const details = extractApprovalDetails(arena, json).?;
        try std.testing.expectEqualStrings("c1", details.call_id);
        try std.testing.expectEqualStrings("Codex wants to run a command", details.title);
        try std.testing.expectEqualStrings("make all", details.card.?.text);
        try std.testing.expect(details.card.?.cut);
    }
    for ([_][]const u8{
        \\{"c1":{"method":"elicitation/create","params":{"message":"Run\nmake all","_meta":{"verde/card":null}}}}
        ,
        \\{"c1":{"method":"elicitation/create","params":{"message":"Run\nmake all"}}}
        ,
        \\{"call_id":"c1","title":"Run","body":"make all"}
        ,
    }) |json| try std.testing.expect(extractApprovalDetails(arena, json).?.card == null);
}
