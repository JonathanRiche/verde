//! Durable orchestration links, task state, and parent notification outbox.
const std = @import("std");
const zqlite = @import("zqlite");
const store_protocol = @import("headless").store_protocol;
const companions = @import("companions.zig");
const remote_hosts_store = @import("remote_hosts_store.zig");

fn hasRemoteLinksTable(conn: zqlite.Conn) bool {
    var row = (conn.row("select 1 from sqlite_master where type='table' and name='remote_links'", .{}) catch return false) orelse return false;
    row.deinit();
    return true;
}

/// Which parent asked for each delegated task. A side ledger created at store
/// open (like the access and push tables) rather than a chat_tasks column, so
/// no schema version bump strands older binaries on the same database.
/// Tasks without a row (human or recovered turns) notify every linked parent.
pub const ORIGINS_SQL: [:0]const u8 =
    \\create table if not exists chat_task_origins (
    \\ task_id text primary key references chat_tasks(task_id) on delete cascade,
    \\ parent_thread_id text not null
    \\);
;

/// Delegated tasks whose own turn finished while the chat still had linked
/// children working (an orchestrator that dispatched workers and yielded).
/// The task stays `running` (MCP `working`) and its parent is not woken by
/// the interim reply; the chat's wrap-up once its crew settles completes it.
/// A side ledger like `chat_task_origins`, so no schema version bump.
pub const HOLDS_SQL: [:0]const u8 =
    \\create table if not exists chat_task_holds (
    \\ task_id text primary key references chat_tasks(task_id) on delete cascade,
    \\ held_at_ms integer not null
    \\);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(ORIGINS_SQL);
    try conn.execNoArgs(HOLDS_SQL);
    try ensureParentWorkspaceColumn(conn);
}

/// Cross-workspace parents (the machine Companion delegating into any
/// workspace) record their own workspace here. Additive and nullable: NULL
/// means "same workspace as the child", which is every row older binaries
/// write, so no schema version bump is needed.
fn ensureParentWorkspaceColumn(conn: zqlite.Conn) !void {
    var rows = try conn.rows("pragma table_info(chat_links)", .{});
    defer rows.deinit();
    var exists = false;
    var any = false;
    while (rows.next()) |row| {
        any = true;
        if (std.mem.eql(u8, row.text(1), "parent_workspace_id")) exists = true;
    }
    if (rows.err) |err| return err;
    if (!any or exists) return;
    try conn.execNoArgs("alter table chat_links add column parent_workspace_id text");
}

/// SQL expression (alias `l`) for the workspace that owns a link's parent.
pub const PARENT_WORKSPACE_SQL = "coalesce(l.parent_workspace_id,l.workspace_id)";

/// Record the parent whose message started `task`; only that parent hears
/// its outcome, so work a shared child does for others stays out of it.
pub fn setOrigin(conn: zqlite.Conn, task: []const u8, parent: []const u8) !void {
    try conn.exec("insert or ignore into chat_task_origins(task_id,parent_thread_id) values(?,?)", .{ task, parent });
    try supersedeHeldTasks(conn, task, parent);
}

/// A resumed turn continues the delegated work it was blocked on, so it
/// reports to whichever parent asked for the thread's previous task.
pub fn inheritOrigin(conn: zqlite.Conn, task: []const u8, workspace: []const u8, child: []const u8) !void {
    try conn.exec(
        \\insert or ignore into chat_task_origins(task_id,parent_thread_id)
        \\select ?,o.parent_thread_id from chat_tasks k join chat_task_origins o on o.task_id=k.task_id
        \\where k.workspace_id=? and k.local_thread_id=? and k.task_id<>?
        \\and k.created_at_ms=(select max(created_at_ms) from chat_tasks where workspace_id=? and local_thread_id=? and task_id<>?)
        \\limit 1
    , .{ task, workspace, child, task, workspace, child, task });
}

/// SQL predicate (aliases `t` task, `l` link): the link's parent may hear
/// about the task.
pub const ORIGIN_MATCHES_SQL =
    "(not exists(select 1 from chat_task_origins o where o.task_id=t.task_id) " ++
    "or exists(select 1 from chat_task_origins o where o.task_id=t.task_id and o.parent_thread_id=l.parent_thread_id))";

pub fn link(conn: zqlite.Conn, allocator: std.mem.Allocator, workspace: []const u8, parent: []const u8, child: []const u8) !void {
    return linkAcross(conn, allocator, workspace, parent, workspace, child);
}

/// Links `child` (in `child_workspace`) under `parent` (in `parent_workspace`).
/// Same-workspace links keep the original NULL parent workspace so older
/// binaries read them unchanged.
pub fn linkAcross(conn: zqlite.Conn, allocator: std.mem.Allocator, parent_workspace: []const u8, parent: []const u8, child_workspace: []const u8, child: []const u8) !void {
    const same_workspace = std.mem.eql(u8, parent_workspace, child_workspace);
    if (parent.len == 0 or child.len == 0 or parent_workspace.len == 0 or child_workspace.len == 0) return error.InvalidParams;
    if (same_workspace and std.mem.eql(u8, parent, child)) return error.InvalidParams;
    // Both ends must be durable threads.
    const thread_sql = "select count(*) from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?";
    inline for (.{ .{ parent_workspace, parent }, .{ child_workspace, child } }) |end| {
        var count = (try conn.row(thread_sql, .{ end[0], end[1] })) orelse return error.InvalidParams;
        defer count.deinit();
        if (count.int(0) != 1) return error.InvalidParams;
    }
    // Refuse cycles, including indirect and cross-workspace ones, before
    // accepting delegation: the parent must not already descend from the child.
    var cycle = (try conn.row(
        \\with recursive descendants(ws,id) as (
        \\ select l.workspace_id,l.local_thread_id from chat_links l where
    ++ " " ++ PARENT_WORKSPACE_SQL ++
        \\=? and l.parent_thread_id=?
        \\ union select l.workspace_id,l.local_thread_id from chat_links l join descendants d on
    ++ " " ++ PARENT_WORKSPACE_SQL ++
        \\=d.ws and l.parent_thread_id=d.id
        \\) select count(*) from descendants where ws=? and id=?
    , .{ child_workspace, child, parent_workspace, parent })).?;
    defer cycle.deinit();
    if (cycle.int(0) != 0) return error.InvalidParams;
    const identity = if (same_workspace)
        try std.json.Stringify.valueAlloc(allocator, .{ child_workspace, parent, child }, .{})
    else
        try std.json.Stringify.valueAlloc(allocator, .{ child_workspace, parent, child, parent_workspace }, .{});
    defer allocator.free(identity);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(identity, &digest, .{});
    const id = try std.fmt.allocPrint(allocator, "link:{s}", .{std.fmt.bytesToHex(digest, .lower)});
    defer allocator.free(id);
    const parent_workspace_value: ?[]const u8 = if (same_workspace) null else parent_workspace;
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id) values(?,?,?,?,?) on conflict(workspace_id,parent_thread_id,local_thread_id) do update set hidden=0,delivery_enabled=1,parent_workspace_id=excluded.parent_workspace_id", .{ id, child_workspace, parent, child, parent_workspace_value });
}

/// Finds the workspace holding `parent`: the hinted (child's) workspace when
/// the parent lives there, otherwise the single workspace that owns that
/// thread id. Lets a machine-wide parent such as the Companion delegate into
/// any workspace without callers naming its home.
pub fn resolveParentWorkspace(conn: zqlite.Conn, allocator: std.mem.Allocator, hint_workspace: []const u8, parent: []const u8) !?[]u8 {
    const in_hint = blk: {
        var row = (try conn.row("select 1 from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?", .{ hint_workspace, parent })) orelse break :blk false;
        row.deinit();
        break :blk true;
    };
    if (in_hint) return try allocator.dupe(u8, hint_workspace);
    var rows = try conn.rows("select w.workspace_id from threads t join workspaces w on w.id=t.workspace_id where t.local_thread_id=? and w.archived=0 limit 2", .{parent});
    defer rows.deinit();
    var found: ?[]u8 = null;
    errdefer if (found) |value| allocator.free(value);
    var count: usize = 0;
    while (rows.next()) |row| {
        count += 1;
        if (count == 1) found = try allocator.dupe(u8, row.text(0));
    }
    if (rows.err) |err| return err;
    if (count != 1) {
        if (found) |value| allocator.free(value);
        return null;
    }
    return found;
}

/// The link id joining `parent` and `child`, if linked.
pub fn linkId(conn: zqlite.Conn, allocator: std.mem.Allocator, parent_workspace: []const u8, parent: []const u8, child_workspace: []const u8, child: []const u8) !?[]u8 {
    var row = (try conn.row("select link_id from chat_links l where l.workspace_id=? and l.parent_thread_id=? and l.local_thread_id=? and " ++ PARENT_WORKSPACE_SQL ++ "=?", .{ child_workspace, parent, child, parent_workspace })) orelse return null;
    defer row.deinit();
    return try allocator.dupe(u8, row.text(0));
}

pub fn createTask(conn: zqlite.Conn, task: []const u8, workspace: []const u8, child: []const u8, owner: []const u8, now: i64) !void {
    try conn.exec("insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,created_at_ms,updated_at_ms) values(?,?,?,?,?,?) on conflict(task_id) do nothing", .{ task, workspace, child, owner, now, now });
    var existing = (try conn.row("select workspace_id,local_thread_id,owner from chat_tasks where task_id=?", .{task})).?;
    defer existing.deinit();
    if (!std.mem.eql(u8, existing.text(0), workspace) or !std.mem.eql(u8, existing.text(1), child) or !std.mem.eql(u8, existing.text(2), owner)) return error.InvalidParams;
}

/// Keeps `task` open while the chat's linked children still work: records
/// the interim reply as the task's status message and result, without the
/// terminal status that would wake its parent.
pub fn holdTask(conn: zqlite.Conn, task: []const u8, summary: []const u8, result: ?[]const u8, now: i64) !void {
    try updateTask(conn, task, "running", summary, null, result, now);
    try conn.exec("insert or ignore into chat_task_holds(task_id,held_at_ms) values(?,?)", .{ task, now });
}

/// The newest delegated task held open on a chat, if any.
pub fn heldTask(conn: zqlite.Conn, allocator: std.mem.Allocator, workspace: []const u8, child: []const u8) !?[]u8 {
    var row = (try conn.row(
        \\select k.task_id from chat_task_holds h join chat_tasks k on k.task_id=h.task_id
        \\where k.workspace_id=? and k.local_thread_id=? order by k.created_at_ms desc,k.rowid desc limit 1
    , .{ workspace, child })) orelse return null;
    defer row.deinit();
    return try allocator.dupe(u8, row.text(0));
}

/// The chat's crew settled: publish its wrap-up as the held task's outcome,
/// which is the single done event its parent hears for the whole run.
pub fn settleHeldTasks(conn: zqlite.Conn, allocator: std.mem.Allocator, workspace: []const u8, child: []const u8, status: []const u8, summary: []const u8, result: ?[]const u8, now: i64) !usize {
    var ids: std.ArrayList([]u8) = .empty;
    defer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }
    {
        var rows = try conn.rows("select h.task_id from chat_task_holds h join chat_tasks k on k.task_id=h.task_id where k.workspace_id=? and k.local_thread_id=? order by k.created_at_ms,k.rowid", .{ workspace, child });
        defer rows.deinit();
        while (rows.next()) |row| try ids.append(allocator, try allocator.dupe(u8, row.text(0)));
        if (rows.err) |err| return err;
    }
    if (ids.items.len == 0) return 0;
    // Never expose the original interim turn to recovery without its hold
    // before the wrap-up and its delivery are durable.
    try conn.execNoArgs("savepoint settle_held_tasks");
    errdefer conn.execNoArgs("rollback to settle_held_tasks; release settle_held_tasks") catch {};
    for (ids.items) |id| {
        try conn.exec("delete from chat_task_holds where task_id=?", .{id});
        try updateTask(conn, id, status, summary, null, result, now);
    }
    try conn.execNoArgs("release settle_held_tasks");
    return ids.items.len;
}

/// A newer task from the same parent replaces any task held for it on that
/// chat: the held one closes with its interim result and without a delivery,
/// since the newer task reports. Tasks other agents send (a worker pinging
/// its orchestrator) leave the parent's held task alone.
fn supersedeHeldTasks(conn: zqlite.Conn, task: []const u8, parent: []const u8) !void {
    const held_sql =
        \\select h.task_id from chat_task_holds h join chat_tasks k on k.task_id=h.task_id
        \\join chat_tasks n on n.task_id=?1 and n.workspace_id=k.workspace_id and n.local_thread_id=k.local_thread_id
        \\join chat_task_origins o on o.task_id=k.task_id and o.parent_thread_id=?2
        \\where k.task_id<>?1
    ;
    try conn.exec("update chat_tasks set status='completed',updated_at_ms=max(updated_at_ms,(select created_at_ms from chat_tasks where task_id=?1)),revision=revision+1 where status in ('running','blocked') and task_id in (" ++ held_sql ++ ")", .{ task, parent });
    try conn.exec("delete from chat_task_holds where task_id in (" ++ held_sql ++ ")", .{ task, parent });
}

/// An explicit progress report from a delegated chat to the parent that asked
/// for `task`. The task stays open; the parent hears one `running` notice per
/// distinct milestone. Returns false when no parent can hear it.
pub fn postMilestone(conn: zqlite.Conn, task: []const u8, summary: []const u8, now: i64) !bool {
    try conn.exec("savepoint chat_task_milestone", .{});
    errdefer conn.execNoArgs("rollback to chat_task_milestone; release chat_task_milestone") catch {};
    try conn.exec("update chat_tasks set summary=?,updated_at_ms=?,revision=revision+1 where task_id=?", .{ summary, now, task });
    try conn.exec(
        \\insert or ignore into chat_deliveries(task_id,link_id,revision,status,summary)
        \\select t.task_id,l.link_id,t.revision,'running',t.summary from chat_tasks t
        \\join chat_links l on l.workspace_id=t.workspace_id and l.local_thread_id=t.local_thread_id
        \\where t.task_id=? and l.delivery_enabled=1 and
    ++ ORIGIN_MATCHES_SQL ++
        \\
        \\and not exists(select 1 from chat_deliveries d where d.task_id=t.task_id and d.link_id=l.link_id and d.status='running' and d.summary=t.summary)
    , .{task});
    const inserted = conn.changes() > 0;
    try conn.execNoArgs("release chat_task_milestone");
    return inserted;
}

/// Messages sent to a busy child queue as separate turns that the provider
/// folds into one run, so they all finish together with the same reply.
/// The parent hears that outcome once, not once per queued message.
const same_run_window_ms: i64 = 30_000;

/// `chat_tasks` as a parent is told of them: a request comes with its number,
/// since by the time the note is read another one may be shown.
const NOTED_TASKS_SQL =
    "(select task_id,workspace_id,local_thread_id,revision,status,updated_at_ms," ++
    "summary||coalesce(case status when 'waiting_approval' then char(10)||'call_id='||(select key from json_each(approval_json) limit 1) end,'') summary from chat_tasks)";

pub fn updateTask(conn: zqlite.Conn, task: []const u8, status: []const u8, summary: []const u8, approval: ?[]const u8, result: ?[]const u8, now: i64) !void {
    try conn.exec("savepoint chat_task_update", .{});
    errdefer conn.execNoArgs("rollback to chat_task_update; release chat_task_update") catch {};
    try conn.exec("update chat_tasks set status=?,summary=?,approval_json=?,result_json=?,updated_at_ms=?,revision=revision+1 where task_id=? and (status<>? or summary<>? or result_json is not ? or approval_json is not ?)", .{ status, summary, approval, result, now, task, status, summary, result, approval });
    if (!std.mem.eql(u8, status, "running")) {
        try conn.exec(
            \\insert or ignore into chat_deliveries(task_id,link_id,revision,status,summary)
            \\select t.task_id,l.link_id,t.revision,t.status,t.summary from
        ++ " " ++ NOTED_TASKS_SQL ++
            \\ t
            \\join chat_links l on l.workspace_id=t.workspace_id and l.local_thread_id=t.local_thread_id
            \\where t.task_id=? and l.delivery_enabled=1 and
        ++ ORIGIN_MATCHES_SQL ++
            \\
            \\and not (t.status='blocked' and exists(select 1 from chat_deliveries d where d.task_id=t.task_id and d.link_id=l.link_id and d.status=t.status and d.summary=t.summary))
            \\and not exists(select 1 from chat_deliveries d join chat_tasks o on o.task_id=d.task_id
            \\ where d.link_id=l.link_id and d.task_id<>t.task_id and d.status=t.status and d.summary=t.summary
            \\ and o.updated_at_ms>=t.updated_at_ms-?)
        , .{ task, same_run_window_ms });
    }
    try conn.execNoArgs("release chat_task_update");
}

/// SQL joining a link (`l`) to its child's latest task (`k`), and the test that
/// the task is still working: running, awaiting approval, or blocked mid-turn.
/// A child whose turn ended blocked has a result, so it no longer counts.
const LATEST_TASK_JOIN_SQL =
    "join chat_tasks k on k.task_id=(select task_id from chat_tasks where workspace_id=l.workspace_id and local_thread_id=l.local_thread_id order by created_at_ms desc,rowid desc limit 1)";
const TASK_WORKING_SQL = "(k.status in ('running','waiting_approval') or (k.status='blocked' and k.result_json is null))";

/// Every chat with linked children working right now, on this machine or
/// another, for the "orchestrating" icon on chat rows. One read covers all
/// listed chats, so no client asks per row. Companions are left out: they
/// have their own crew display. `workspace` limits it to that workspace's
/// chats. Results belong to `arena`, ordered by workspace then thread.
pub fn orchestratingChats(conn: zqlite.Conn, arena: std.mem.Allocator, workspace: ?[]const u8) ![]store_protocol.OrchestratingChat {
    const local_sql = "select " ++ PARENT_WORKSPACE_SQL ++ " ws,l.parent_thread_id parent from chat_links l " ++
        LATEST_TASK_JOIN_SQL ++ " where l.hidden=0 and " ++ TASK_WORKING_SQL;
    const head = "select ws,parent,count(*) from (";
    const tail = ") where (?1 is null or ws=?1)";
    const not_companion = " and not (ws='" ++ companions.HOME_WORKSPACE_ID ++ "' and parent in (select thread_id from companions))";
    const group = " group by ws,parent order by ws,parent";
    const remote_sql = " union all " ++ remote_hosts_store.WORKING_REMOTE_PARENTS_SQL;
    const has_remote = hasRemoteLinksTable(conn);
    const has_companions = hasTable(conn, "companions");
    var rows = try if (has_remote)
        (if (has_companions)
            conn.rows(head ++ local_sql ++ remote_sql ++ tail ++ not_companion ++ group, .{workspace})
        else
            conn.rows(head ++ local_sql ++ remote_sql ++ tail ++ group, .{workspace}))
    else if (has_companions)
        conn.rows(head ++ local_sql ++ tail ++ not_companion ++ group, .{workspace})
    else
        conn.rows(head ++ local_sql ++ tail ++ group, .{workspace});
    defer rows.deinit();
    var out: std.ArrayList(store_protocol.OrchestratingChat) = .empty;
    while (rows.next()) |row| try out.append(arena, .{
        .workspace_id = try arena.dupe(u8, row.text(0)),
        .local_thread_id = try arena.dupe(u8, row.text(1)),
        .working_children = @intCast(@max(0, row.int(2))),
    });
    if (rows.err) |err| return err;
    return out.items;
}

/// Linked children of `parent` whose latest task is still working (the
/// writeTask notion: running, awaiting approval, or blocked mid-turn), plus
/// child results not yet delivered. Zero means the orchestration run settled.
/// `batch_turn` excludes the deliveries being handed over in that turn.
pub fn activeChildCount(conn: zqlite.Conn, workspace: []const u8, parent: []const u8, batch_turn: ?[]const u8) !usize {
    var row = (try conn.row("select (select count(*) from chat_links l " ++ LATEST_TASK_JOIN_SQL ++
        \\ where coalesce(l.parent_workspace_id,l.workspace_id)=?1 and l.parent_thread_id=?2 and l.hidden=0 and l.delivery_enabled=1 and
    ++ " " ++ TASK_WORKING_SQL ++
        \\)
        \\+ (select count(*) from chat_deliveries d join chat_links l on l.link_id=d.link_id
        \\ where coalesce(l.parent_workspace_id,l.workspace_id)=?1 and l.parent_thread_id=?2 and l.delivery_enabled=1 and d.delivered=0
        \\ and (?3 is null or d.parent_turn_id is null or d.parent_turn_id<>?3))
    , .{ workspace, parent, batch_turn })) orelse return 0;
    const local_count: usize = @intCast(@max(0, row.int(0)));
    row.deinit();
    const remote_count: usize = if (hasRemoteLinksTable(conn))
        remote_hosts_store.activeRemoteChildCount(conn, workspace, parent, batch_turn) catch 0
    else
        0;
    return local_count + remote_count;
}

/// A delegated child whose completed result a parent turn just consumed and
/// that no human needs to review. Strings belong to the caller's arena.
pub const AutoReviewCandidate = struct {
    workspace_id: []const u8,
    local_thread_id: []const u8,
    parent_workspace_id: []const u8,
    parent_thread_id: []const u8,
    parent_title: []const u8,
    /// Child `threads.last_activity_at` normalized to milliseconds (0 if unset).
    last_activity_ms: i64,
};

/// Children the completed parent turn `parent_turn` consumed and may mark
/// reviewed on the parent's behalf: a `completed` delivery of a task that
/// parent asked for (origin row), in a chat an agent started (its first turn
/// has an origin), still the chat's latest task, with nothing running or
/// awaiting an answer, unarchived, and not already reviewed at or after the
/// ack `max(now_ms, last activity)`. Human-started chats and human turns
/// never qualify. Callers still exclude companion threads.
pub fn autoReviewCandidates(conn: zqlite.Conn, arena: std.mem.Allocator, parent_turn: []const u8, now_ms: i64) ![]AutoReviewCandidate {
    const activity_ms = "(case when coalesce(t.last_activity_at,0)>=1000000000000 then t.last_activity_at else coalesce(t.last_activity_at,0)*1000 end)";
    const base_sql =
        "select l.workspace_id,l.local_thread_id," ++ PARENT_WORKSPACE_SQL ++ ",l.parent_thread_id,coalesce(pt.title,'')," ++ activity_ms ++
        \\
        \\from chat_deliveries d
        \\join chat_links l on l.link_id=d.link_id
        \\join chat_tasks k on k.task_id=d.task_id
        \\join chat_task_origins o on o.task_id=k.task_id and o.parent_thread_id=l.parent_thread_id
        \\join workspaces w on w.workspace_id=l.workspace_id
        \\join threads t on t.workspace_id=w.id and t.local_thread_id=l.local_thread_id
        \\left join workspaces pw on pw.workspace_id=
        ++ PARENT_WORKSPACE_SQL ++
        \\
        \\left join threads pt on pt.workspace_id=pw.id and pt.local_thread_id=l.parent_thread_id
        \\where d.parent_turn_id=?1 and d.status='completed' and k.status='completed' and t.archived=0
        \\and k.task_id=(select task_id from chat_tasks where workspace_id=l.workspace_id and local_thread_id=l.local_thread_id order by created_at_ms desc,rowid desc limit 1)
        \\and exists(select 1 from chat_task_origins fo where fo.task_id=(select turn_id from chat_turns where workspace_id=l.workspace_id and local_thread_id=l.local_thread_id order by started_at_ms,rowid limit 1))
        \\and not exists(select 1 from chat_turns r where r.workspace_id=l.workspace_id and r.local_thread_id=l.local_thread_id and r.status in ('accepted','running','waiting_approval'))
        \\and (t.reviewed_at_ms is null or t.reviewed_at_ms<max(?2,
        ++ activity_ms ++ "))";
    const open_decisions_sql =
        \\
        \\and not exists(select 1 from companion_decisions q where q.workspace_id=l.workspace_id and q.thread_id=l.local_thread_id and q.status='open')
    ;
    const group_sql = "\ngroup by l.workspace_id,l.local_thread_id order by min(d.rowid)";
    var rows = if (hasTable(conn, "companion_decisions"))
        try conn.rows(base_sql ++ open_decisions_sql ++ group_sql, .{ parent_turn, now_ms })
    else
        try conn.rows(base_sql ++ group_sql, .{ parent_turn, now_ms });
    defer rows.deinit();
    var out: std.ArrayList(AutoReviewCandidate) = .empty;
    while (rows.next()) |row| try out.append(arena, .{
        .workspace_id = try arena.dupe(u8, row.text(0)),
        .local_thread_id = try arena.dupe(u8, row.text(1)),
        .parent_workspace_id = try arena.dupe(u8, row.text(2)),
        .parent_thread_id = try arena.dupe(u8, row.text(3)),
        .parent_title = try arena.dupe(u8, row.text(4)),
        .last_activity_ms = row.int(5),
    });
    if (rows.err) |err| return err;
    return out.items;
}

fn hasTable(conn: zqlite.Conn, name: []const u8) bool {
    var row = (conn.row("select 1 from sqlite_master where type='table' and name=?", .{name}) catch return false) orelse return false;
    row.deinit();
    return true;
}

pub fn writeLinks(conn: zqlite.Conn, s: *std.json.Stringify, workspace: []const u8, parent: []const u8, include_hidden: bool) !void {
    var rows = try conn.rows(
        \\select l.link_id,l.local_thread_id,coalesce(t.title,l.local_thread_id),coalesce(t.provider,0),
        \\ coalesce(k.status,'idle'),coalesce(k.summary,''),k.task_id,coalesce(k.updated_at_ms,0),l.hidden,l.workspace_id,
        \\ coalesce(k.created_at_ms,0)
        \\from chat_links l join workspaces w on w.workspace_id=l.workspace_id
        \\left join threads t on t.workspace_id=w.id and t.local_thread_id=l.local_thread_id
        \\left join chat_tasks k on k.task_id=(select task_id from chat_tasks where workspace_id=l.workspace_id and local_thread_id=l.local_thread_id order by created_at_ms desc,rowid desc limit 1)
        \\where coalesce(l.parent_workspace_id,l.workspace_id)=? and l.parent_thread_id=? and (? or l.hidden=0)
        \\order by coalesce(k.updated_at_ms,0) desc,l.link_id
    , .{ workspace, parent, include_hidden });
    defer rows.deinit();
    try s.beginObject();
    try s.objectField("links");
    try s.beginArray();
    const providers = [_][]const u8{ "opencode", "codex", "cursor", "claude", "pi", "fx", "grok", "muse", "custom_acp", "antigravity" };
    while (rows.next()) |row| {
        const provider: usize = @intCast(@max(0, row.int(3)));
        try s.write(.{ .link_id = row.text(0), .workspace_id = row.text(9), .parent_workspace_id = workspace, .parent_thread_id = parent, .local_thread_id = row.text(1), .title = row.text(2), .provider = if (provider < providers.len) providers[provider] else "unknown", .status = row.text(4), .summary = row.text(5), .turn_id = row.nullableText(6), .started_at_ms = row.int(10), .updated_at_ms = row.int(7), .hidden = row.int(8) != 0 });
    }
    if (rows.err) |err| return err;
    if (hasRemoteLinksTable(conn)) {
        try remote_hosts_store.writeRemoteLinkItems(conn, s, workspace, parent, null, include_hidden);
    }
    try s.endArray();
    // Parent relationships remain navigable even when a parent hides its child row.
    try s.objectField("parents");
    try s.beginArray();
    var parents = try conn.rows(
        \\select l.link_id,l.parent_thread_id,coalesce(t.title,l.parent_thread_id),coalesce(t.provider,0),coalesce(l.parent_workspace_id,l.workspace_id)
        \\from chat_links l join workspaces w on w.workspace_id=coalesce(l.parent_workspace_id,l.workspace_id)
        \\left join threads t on t.workspace_id=w.id and t.local_thread_id=l.parent_thread_id
        \\where l.workspace_id=? and l.local_thread_id=? order by l.parent_thread_id
    , .{ workspace, parent });
    defer parents.deinit();
    while (parents.next()) |row| {
        const provider: usize = @intCast(@max(0, row.int(3)));
        try s.write(.{ .link_id = row.text(0), .workspace_id = row.text(4), .local_thread_id = row.text(1), .title = row.text(2), .provider = if (provider < providers.len) providers[provider] else "unknown" });
    }
    if (parents.err) |err| return err;
    try s.endArray();
    try s.endObject();
}

/// Chats with a decision that is with the user (or that the user left to the
/// companion), and the chats that link the companion to them.
const WAITING_CHATS_SQL =
    \\with recursive waiting(ws,id) as (
    \\ select d.workspace_id,d.thread_id from companion_decisions d where d.runtime_id is null and
    \\  ((d.origin_kind='crew' and d.status in ('open','clarifying')) or (d.origin_kind='question' and d.status='open' and d.topic_key in ('escalated','delegated')))
    \\ union select coalesce(l.parent_workspace_id,l.workspace_id),l.parent_thread_id from chat_links l
    \\  join waiting on l.workspace_id=waiting.ws and l.local_thread_id=waiting.id where l.hidden=0
    \\)
    \\
;

/// `completed_only` keeps a chat whose decision still waits for the user:
/// clearing its link would close that decision.
pub fn clear(conn: zqlite.Conn, workspace: []const u8, parent: []const u8, link_id: ?[]const u8, completed_only: bool) !void {
    const sql =
        \\update chat_links set hidden=1,delivery_enabled=0 where coalesce(parent_workspace_id,workspace_id)=? and parent_thread_id=? and (? is null or link_id=?)
        \\and (not ? or (select status from chat_tasks where workspace_id=chat_links.workspace_id and local_thread_id=chat_links.local_thread_id order by created_at_ms desc,rowid desc limit 1) in ('completed','failed','aborted','interrupted'))
    ;
    const args = .{ workspace, parent, link_id, link_id, completed_only };
    if (completed_only and hasTable(conn, "companion_decisions")) {
        try conn.exec(WAITING_CHATS_SQL ++ sql ++ " and not exists(select 1 from waiting where waiting.ws=chat_links.workspace_id and waiting.id=chat_links.local_thread_id)", args);
    } else try conn.exec(sql, args);
    // Removing a child from the panel unlinks it: queued results are dropped
    // and it stops notifying the parent until the parent delegates to it again.
    try conn.exec("update chat_deliveries set delivered=1 where delivered=0 and link_id in (select link_id from chat_links where coalesce(parent_workspace_id,workspace_id)=? and parent_thread_id=? and hidden=1)", .{ workspace, parent });
    if (hasRemoteLinksTable(conn)) {
        try remote_hosts_store.clearRemoteLinks(conn, workspace, parent, link_id, completed_only);
    }
}

/// Write the MCP task representation from durable state, including its result.
pub fn writeTask(conn: zqlite.Conn, allocator: std.mem.Allocator, s: *std.json.Stringify, task: []const u8) !u64 {
    var row = (try conn.row("select status,summary,revision,approval_json,result_json,strftime('%Y-%m-%dT%H:%M:%fZ',created_at_ms/1000.0,'unixepoch'),strftime('%Y-%m-%dT%H:%M:%fZ',updated_at_ms/1000.0,'unixepoch') from chat_tasks where task_id=?", .{task})) orelse return error.ResourceNotFound;
    defer row.deinit();
    const status = row.text(0);
    const working = std.mem.eql(u8, status, "running") or (std.mem.eql(u8, status, "blocked") and row.nullableText(4) == null);
    const approval = std.mem.eql(u8, status, "waiting_approval");
    const cancelled = std.mem.eql(u8, status, "aborted");
    try s.beginObject();
    try s.objectField("taskId");
    try s.write(task);
    try s.objectField("status");
    try s.write(if (working) "working" else if (approval) "input_required" else if (cancelled) "cancelled" else "completed");
    try s.objectField("statusMessage");
    try s.write(row.text(1));
    try s.objectField("createdAt");
    try s.write(row.text(5));
    try s.objectField("lastUpdatedAt");
    try s.write(row.text(6));
    try s.objectField("ttlMs");
    try s.write(null);
    if (approval) {
        try s.objectField("inputRequests");
        if (row.nullableText(3)) |raw| {
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
            defer parsed.deinit();
            try s.write(parsed.value);
        } else try s.write(.{});
    } else if (!working and !cancelled) {
        try s.objectField("result");
        if (row.nullableText(4)) |raw| {
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
            defer parsed.deinit();
            try s.write(parsed.value);
        } else try s.write(.{ .content = .{.{ .type = "text", .text = row.text(1) }}, .isError = !std.mem.eql(u8, status, "completed") });
    }
    try s.endObject();
    return @intCast(row.int(2));
}

/// A committed wrap-up must never leave its hold behind, even if the
/// process dies immediately after the transcript transaction commits.
pub const TurnOutcome = struct {
    delegated: bool,
    status: []const u8,
    summary: []const u8,
    stopped_by_user: bool,

    pub fn publish(self: TurnOutcome, conn: zqlite.Conn, allocator: std.mem.Allocator, turn: []const u8, workspace: []const u8, thread: []const u8, now: i64) !void {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const working = try activeChildCount(conn, workspace, thread, null) != 0;
        const completed = std.mem.eql(u8, self.status, "completed");
        const result = try std.json.Stringify.valueAlloc(arena, .{ .content = .{.{ .type = "text", .text = self.summary }}, .isError = !completed }, .{});
        if (self.delegated) {
            if (working and completed) {
                try holdTask(conn, turn, self.summary, result, now);
            } else try updateTask(conn, turn, self.status, self.summary, null, result, now);
        }
        if (!working or std.mem.eql(u8, self.status, "blocked") or self.stopped_by_user) {
            _ = try settleHeldTasks(conn, arena, workspace, thread, self.status, self.summary, result, now);
        }
        try conn.exec("update chat_deliveries set delivered=1 where delivered=2 and parent_turn_id=?", .{turn});
        try conn.exec("update remote_deliveries set delivered=1 where delivered=2 and parent_turn_id=?", .{turn});
    }
};

/// Reconcile the small crash window between transcript commit and task
/// publication. A running turn survived the sweep and will publish its own
/// result. A held task's original turn is always interim, even when its last
/// child notification has been consumed or lost. Only the wrap-up settles it.
pub fn recoverTasks(conn: zqlite.Conn, allocator: std.mem.Allocator, now: i64) !void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Pending = struct { id: []const u8, status: []const u8, summary: []const u8, hold: bool };
    var pending: std.ArrayList(Pending) = .empty;
    {
        var rows = try conn.rows(
            \\select k.task_id,
            \\ case when k.status='blocked' and t.status='completed' then 'blocked' else coalesce(t.status,'interrupted') end,
            \\ case when k.status='blocked' then k.summary else coalesce(
            \\ (select m.body from messages m join threads h on h.id=m.thread_id join workspaces w on w.id=h.workspace_id
            \\ where w.workspace_id=k.workspace_id and h.local_thread_id=k.local_thread_id and m.role=1
            \\ and substr(m.message_id,1,length('turn:'||k.task_id||':msg:'))='turn:'||k.task_id||':msg:' order by m.sort_index desc limit 1),
            \\ t.error_message,'Daemon restarted before the task completed') end,
            \\ k.workspace_id,k.local_thread_id
            \\from chat_tasks k left join chat_turns t on t.turn_id=k.task_id
            \\where (k.status in ('running','waiting_approval') or (k.status='blocked' and k.result_json is null))
            \\and t.status is not 'running'
            \\and not exists(select 1 from agent_prompt_queue q where q.turn_id=k.task_id)
            \\and not exists(select 1 from chat_task_holds h where h.task_id=k.task_id)
        , .{});
        defer rows.deinit();
        // Decide holds before publishing any recovered child outcomes so
        // the order of this scan cannot change which parents were waiting.
        while (rows.next()) |row| try pending.append(arena, .{
            .id = try arena.dupe(u8, row.text(0)),
            .status = try arena.dupe(u8, row.text(1)),
            .summary = try arena.dupe(u8, row.text(2)),
            .hold = std.mem.eql(u8, row.text(1), "completed") and try activeChildCount(conn, row.text(3), row.text(4), null) != 0,
        });
        if (rows.err) |err| return err;
    }
    if (pending.items.len == 0) return;
    // A second crash must not settle a child without persisting its
    // parent's recovered hold (or suppressing an interruption notice).
    try conn.execNoArgs("savepoint recover_chat_tasks");
    errdefer conn.execNoArgs("rollback to recover_chat_tasks; release recover_chat_tasks") catch {};
    for (pending.items) |item| {
        const result = try std.json.Stringify.valueAlloc(arena, .{ .content = .{.{ .type = "text", .text = item.summary }}, .isError = !std.mem.eql(u8, item.status, "completed") }, .{});
        if (item.hold) {
            try holdTask(conn, item.id, item.summary, result, now);
            continue;
        }
        try updateTask(conn, item.id, item.status, item.summary, null, result, now);
        // Work cut short by the restart itself is not news for the parent;
        // waking it would start a turn nobody asked for.
        if (std.mem.eql(u8, item.status, "interrupted")) try conn.exec("update chat_deliveries set delivered=1 where task_id=? and delivered=0", .{item.id});
    }
    try conn.execNoArgs("release recover_chat_tasks");
}

test "recoverTasks retains restored turns and holds through the final child notification" {
    const allocator = std.testing.allocator;
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try @import("agent_prompt_queue.zig").initialize(conn);
    try initialize(conn);
    try conn.execNoArgs(
        \\create table chat_turns(turn_id text primary key,status text,error_message text);
        \\create table workspaces(id integer,workspace_id text);
        \\create table threads(id integer,workspace_id integer,local_thread_id text);
        \\create table messages(thread_id integer,role integer,message_id text,sort_index integer,body text);
        \\insert into workspaces values(1,'w');
        \\insert into threads values(1,1,'orch');
        \\insert into messages values(1,1,'turn:dispatch:msg:0',0,'Workers started');
        \\insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id)
        \\values('up','w','parent','orch'),('down','w','orch','worker');
        \\insert into chat_turns values('dispatch','completed',null),('job','running',null);
    );
    try createTask(conn, "dispatch", "w", "orch", "mcp", 1);
    try createTask(conn, "job", "w", "worker", "mcp", 2);

    // The transcript committed, but holdTask had not run yet.
    try recoverTasks(conn, allocator, 3);
    var job = (try conn.row("select status,revision,result_json from chat_tasks where task_id='job'", .{})).?;
    try std.testing.expectEqualStrings("running", job.text(0));
    try std.testing.expectEqual(@as(i64, 1), job.int(1));
    try std.testing.expect(job.nullableText(2) == null);
    job.deinit();
    var held = (try conn.row("select summary from chat_tasks join chat_task_holds using(task_id) where task_id='dispatch'", .{})).?;
    try std.testing.expectEqualStrings("Workers started", held.text(0));
    held.deinit();

    // Reproduce the same window with only an outbox entry left to process.
    try conn.execNoArgs("delete from chat_task_holds; update chat_turns set status='completed' where turn_id='job'");
    try updateTask(conn, "job", "completed", "Worker done", null, "{}", 4);
    try recoverTasks(conn, allocator, 5);
    try std.testing.expect(try postMilestone(conn, "dispatch", "Reviewing result", 6));
    // No pending delivery remains to distinguish a lost notification from
    // an accepted wrap-up. Neither makes the interim answer final.
    try conn.execNoArgs("update chat_deliveries set delivered=1");
    try recoverTasks(conn, allocator, 7);
    var pending = (try conn.row("select status,summary,held_at_ms from chat_tasks join chat_task_holds using(task_id) where task_id='dispatch'", .{})).?;
    try std.testing.expectEqualStrings("running", pending.text(0));
    try std.testing.expectEqualStrings("Reviewing result", pending.text(1));
    try std.testing.expectEqual(@as(i64, 5), pending.int(2));
    pending.deinit();

    // A failed publication must leave the hold intact for the next attempt.
    try conn.execNoArgs(
        \\create trigger reject_wrap_up before insert on chat_deliveries
        \\begin select raise(abort, 'injected delivery failure'); end
    );
    try std.testing.expectError(error.ConstraintTrigger, settleHeldTasks(conn, allocator, "w", "orch", "completed", "Reviewed", "{}", 8));
    try conn.execNoArgs("drop trigger reject_wrap_up");
    try recoverTasks(conn, allocator, 8);
    try std.testing.expectEqual(@as(usize, 1), try settleHeldTasks(conn, allocator, "w", "orch", "completed", "Reviewed", "{}", 8));
    try recoverTasks(conn, allocator, 9);
    var done = (try conn.row("select group_concat(summary) from chat_deliveries where link_id='up' and status='completed'", .{})).?;
    defer done.deinit();
    try std.testing.expectEqualStrings("Reviewed", done.text(0));
}

test "turns folded into one child run notify the parent once" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try ensureParentWorkspaceColumn(conn);
    try initialize(conn);
    try conn.execNoArgs("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l','w','p','c')");
    try createTask(conn, "t1", "w", "c", "verde", 1);
    try createTask(conn, "t2", "w", "c", "verde", 2);
    try createTask(conn, "t3", "w", "c", "verde", 3);
    try updateTask(conn, "t1", "completed", "same reply", null, null, 100_000);
    try updateTask(conn, "t2", "completed", "same reply", null, null, 100_300);
    try updateTask(conn, "t3", "completed", "different reply", null, null, 100_400);
    var folded = (try conn.row("select count(*) from chat_deliveries", .{})).?;
    try std.testing.expectEqual(@as(i64, 2), folded.int(0));
    folded.deinit();
    // A later run that happens to repeat the reply is still news.
    try createTask(conn, "t4", "w", "c", "verde", 4);
    try updateTask(conn, "t4", "completed", "same reply", null, null, 500_000);
    var later = (try conn.row("select count(*) from chat_deliveries where task_id='t4'", .{})).?;
    defer later.deinit();
    try std.testing.expectEqual(@as(i64, 1), later.int(0));
}

test "delegated work notifies only the parent that asked for it" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try ensureParentWorkspaceColumn(conn);
    try initialize(conn);
    try conn.execNoArgs("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l1','w','p1','c'),('l2','w','p2','c')");
    try createTask(conn, "asked", "w", "c", "mcp", 1);
    try setOrigin(conn, "asked", "p1");
    try updateTask(conn, "asked", "completed", "done for p1", null, null, 2);
    var asked = (try conn.row("select group_concat(link_id) from chat_deliveries where task_id='asked'", .{})).?;
    try std.testing.expectEqualStrings("l1", asked.text(0));
    asked.deinit();
    // A human turn in the shared child has no origin and reaches every parent.
    try createTask(conn, "human", "w", "c", "verde", 3);
    try updateTask(conn, "human", "completed", "human asked", null, null, 4);
    var human = (try conn.row("select count(*) from chat_deliveries where task_id='human'", .{})).?;
    try std.testing.expectEqual(@as(i64, 2), human.int(0));
    human.deinit();
    // A resume continues the previous delegated task, so it inherits its parent.
    try createTask(conn, "blocked", "w", "c", "mcp", 5);
    try setOrigin(conn, "blocked", "p2");
    try createTask(conn, "resume:x", "w", "c", "verde", 6);
    try inheritOrigin(conn, "resume:x", "w", "c");
    try updateTask(conn, "resume:x", "completed", "resumed", null, null, 7);
    var resumed = (try conn.row("select group_concat(link_id) from chat_deliveries where task_id='resume:x'", .{})).?;
    defer resumed.deinit();
    try std.testing.expectEqualStrings("l2", resumed.text(0));
}

test "cross-workspace links count, deliver, and clear under the parent's workspace" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try initialize(conn);
    try initialize(conn); // idempotent column add
    try conn.execNoArgs("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id) values('l','child-ws','companion','c','home-ws')");
    try createTask(conn, "t1", "child-ws", "c", "verde", 1);
    try std.testing.expectEqual(@as(usize, 1), try activeChildCount(conn, "home-ws", "companion", null));
    try std.testing.expectEqual(@as(usize, 0), try activeChildCount(conn, "child-ws", "companion", null));
    try updateTask(conn, "t1", "completed", "done", null, null, 2);
    var delivered = (try conn.row("select count(*) from chat_deliveries d join chat_links l on l.link_id=d.link_id where " ++ PARENT_WORKSPACE_SQL ++ "='home-ws'", .{})).?;
    try std.testing.expectEqual(@as(i64, 1), delivered.int(0));
    delivered.deinit();
    try clear(conn, "home-ws", "companion", null, false);
    var hidden = (try conn.row("select hidden from chat_links where link_id='l'", .{})).?;
    defer hidden.deinit();
    try std.testing.expectEqual(@as(i64, 1), hidden.int(0));
}

test "an orchestrator's task waits for its crew and reports the wrap-up once" {
    const allocator = std.testing.allocator;
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try initialize(conn);
    // companion -> orchestrator -> two workers.
    try conn.execNoArgs("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l-orch','w','companion','orch'),('l-w1','w','orch','w1'),('l-w2','w','orch','w2')");
    try createTask(conn, "orch-task", "w", "orch", "mcp", 1);
    try setOrigin(conn, "orch-task", "companion");
    try createTask(conn, "w1-task", "w", "w1", "mcp", 2);
    try setOrigin(conn, "w1-task", "orch");
    try createTask(conn, "w2-task", "w", "w2", "mcp", 3);
    try setOrigin(conn, "w2-task", "orch");
    const Count = struct {
        fn deliveries(c: zqlite.Conn, link_id: []const u8) !i64 {
            var row = (try c.row("select count(*) from chat_deliveries where link_id=?", .{link_id})).?;
            defer row.deinit();
            return row.int(0);
        }
    };
    // The orchestrator yields with its workers running: held, parent not woken.
    try std.testing.expectEqual(@as(usize, 2), try activeChildCount(conn, "w", "orch", null));
    try holdTask(conn, "orch-task", "Dispatched two workers.", "{}", 10);
    try std.testing.expectEqual(@as(i64, 0), try Count.deliveries(conn, "l-orch"));
    try std.testing.expectEqual(@as(usize, 1), try activeChildCount(conn, "w", "companion", null));
    const held = (try heldTask(conn, allocator, "w", "orch")).?;
    defer allocator.free(held);
    try std.testing.expectEqualStrings("orch-task", held);
    // A worker pinging its orchestrator does not supersede the held task.
    try createTask(conn, "ping", "w", "orch", "mcp", 11);
    try setOrigin(conn, "ping", "w1");
    const still_held = (try heldTask(conn, allocator, "w", "orch")).?;
    defer allocator.free(still_held);
    try std.testing.expectEqualStrings("orch-task", still_held);
    // An explicit milestone reaches the companion once, as a running notice.
    try std.testing.expect(try postMilestone(conn, "orch-task", "iOS audit done.", 12));
    try std.testing.expect(!(try postMilestone(conn, "orch-task", "iOS audit done.", 13)));
    var milestone = (try conn.row("select status,summary from chat_deliveries where link_id='l-orch'", .{})).?;
    try std.testing.expectEqualStrings("running", milestone.text(0));
    try std.testing.expectEqualStrings("iOS audit done.", milestone.text(1));
    milestone.deinit();
    try conn.execNoArgs("update chat_deliveries set delivered=1");
    // Workers finish: only the orchestrator hears them, never the companion.
    try updateTask(conn, "w1-task", "completed", "w1 done", null, null, 20);
    try updateTask(conn, "w2-task", "completed", "w2 done", null, null, 21);
    try std.testing.expectEqual(@as(i64, 1), try Count.deliveries(conn, "l-orch"));
    try std.testing.expectEqual(@as(i64, 1), try Count.deliveries(conn, "l-w1"));
    try std.testing.expectEqual(@as(i64, 1), try Count.deliveries(conn, "l-w2"));
    // The wrap-up settles the held task: exactly one done event upward.
    try conn.execNoArgs("update chat_deliveries set delivered=1");
    try std.testing.expectEqual(@as(usize, 0), try activeChildCount(conn, "w", "orch", null));
    try std.testing.expectEqual(@as(usize, 1), try settleHeldTasks(conn, allocator, "w", "orch", "completed", "Both audits done.", null, 30));
    try std.testing.expectEqual(@as(usize, 0), try settleHeldTasks(conn, allocator, "w", "orch", "completed", "Both audits done.", null, 31));
    var done = (try conn.row("select status,summary from chat_deliveries where link_id='l-orch' and delivered=0", .{})).?;
    try std.testing.expectEqualStrings("completed", done.text(0));
    try std.testing.expectEqualStrings("Both audits done.", done.text(1));
    done.deinit();
    try std.testing.expectEqual(@as(i64, 2), try Count.deliveries(conn, "l-orch"));
}

test "a new delegation from the same parent supersedes a held task silently" {
    const allocator = std.testing.allocator;
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try initialize(conn);
    try conn.execNoArgs("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l','w','p','o')");
    try createTask(conn, "first", "w", "o", "mcp", 1);
    try setOrigin(conn, "first", "p");
    try holdTask(conn, "first", "started", null, 2);
    // A blocker during the wrap-up reaches the parent through the held task.
    try updateTask(conn, "first", "blocked", "need a token", null, null, 3);
    var blocked = (try conn.row("select count(*) from chat_deliveries where task_id='first' and status='blocked'", .{})).?;
    try std.testing.expectEqual(@as(i64, 1), blocked.int(0));
    blocked.deinit();
    try createTask(conn, "second", "w", "o", "mcp", 4);
    try setOrigin(conn, "second", "p");
    try std.testing.expect((try heldTask(conn, allocator, "w", "o")) == null);
    var closed = (try conn.row("select status from chat_tasks where task_id='first'", .{})).?;
    defer closed.deinit();
    try std.testing.expectEqualStrings("completed", closed.text(0));
    var count = (try conn.row("select count(*) from chat_deliveries where task_id='first'", .{})).?;
    defer count.deinit();
    try std.testing.expectEqual(@as(i64, 1), count.int(0));
}

test "a worker that ends blocked does not keep its orchestrator's task open" {
    const allocator = std.testing.allocator;
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try initialize(conn);
    // Live shape: an orchestrator dispatches five workers and yields.
    try conn.execNoArgs("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l-orch','w','companion','orch')");
    try createTask(conn, "orch-task", "w", "orch", "mcp", 1);
    try setOrigin(conn, "orch-task", "companion");
    const workers = [_][]const u8{ "w1", "w2", "w3", "w4", "w5" };
    for (workers, 0..) |worker, index| {
        const link_sql = try std.fmt.allocPrint(allocator, "insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l-{s}','w','orch','{s}')", .{ worker, worker });
        defer allocator.free(link_sql);
        try conn.exec(link_sql, .{});
        const task = try std.fmt.allocPrint(allocator, "{s}-task", .{worker});
        defer allocator.free(task);
        try createTask(conn, task, "w", worker, "mcp", @intCast(2 + index));
    }
    try std.testing.expectEqual(@as(usize, 5), try activeChildCount(conn, "w", "orch", null));
    try holdTask(conn, "orch-task", "Dispatched five workers.", "{}", 10);
    // One worker reports a blocker mid-turn, then its turn ends blocked.
    try updateTask(conn, "w5-task", "blocked", "needs a login", null, null, 11);
    // Its undelivered notice is pending work for the orchestrator too.
    try std.testing.expectEqual(@as(usize, 6), try activeChildCount(conn, "w", "orch", null));
    try conn.execNoArgs("update chat_deliveries set delivered=1");
    try std.testing.expectEqual(@as(usize, 5), try activeChildCount(conn, "w", "orch", null));
    try updateTask(conn, "w5-task", "blocked", "needs a login", null, "{}", 12);
    try conn.execNoArgs("update chat_deliveries set delivered=1");
    try std.testing.expectEqual(@as(usize, 4), try activeChildCount(conn, "w", "orch", null));
    for (workers[0..4]) |worker| {
        const task = try std.fmt.allocPrint(allocator, "{s}-task", .{worker});
        defer allocator.free(task);
        try updateTask(conn, task, "completed", "done", null, "{}", 20);
    }
    try conn.execNoArgs("update chat_deliveries set delivered=1");
    // Nothing reached the companion until the crew settled.
    var quiet = (try conn.row("select count(*) from chat_deliveries where link_id='l-orch'", .{})).?;
    try std.testing.expectEqual(@as(i64, 0), quiet.int(0));
    quiet.deinit();
    try std.testing.expectEqual(@as(usize, 0), try activeChildCount(conn, "w", "orch", null));
    try std.testing.expectEqual(@as(usize, 1), try settleHeldTasks(conn, allocator, "w", "orch", "completed", "Four done, one needs a login.", null, 30));
    var done = (try conn.row("select status,summary from chat_deliveries where link_id='l-orch'", .{})).?;
    defer done.deinit();
    try std.testing.expectEqualStrings("completed", done.text(0));
    try std.testing.expectEqualStrings("Four done, one needs a login.", done.text(1));
}

test "writeLinks includes started_at_ms from the latest task row" {
    const allocator = std.testing.allocator;
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try initialize(conn);
    try conn.execNoArgs(
        \\create table workspaces(id integer,workspace_id text);
        \\create table threads(id integer,workspace_id integer,local_thread_id text,title text,provider integer);
        \\insert into workspaces values(1,'w'),(2,'home');
        \\insert into threads values(1,2,'parent','Companion',3),(2,1,'child-a','Task A',3),(3,1,'child-b','Task B',1);
        \\insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id)
        \\values('la','w','parent','child-a','home'),('lb','w','parent','child-b','home');
    );
    try createTask(conn, "old-task", "w", "child-a", "mcp", 1000);
    try updateTask(conn, "old-task", "completed", "first", null, null, 1500);
    try createTask(conn, "latest-task", "w", "child-a", "mcp", 2500);
    try updateTask(conn, "latest-task", "running", "working", null, null, 3000);

    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    var s: std.json.Stringify = .{ .writer = &writer.writer };
    try writeLinks(conn, &s, "home", "parent", false);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, writer.written(), .{});
    defer parsed.deinit();
    const links = parsed.value.object.get("links").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), links.len);
    // Ordered by updated_at_ms desc: child-a (3000) then child-b (0).
    try std.testing.expectEqualStrings("child-a", links[0].object.get("local_thread_id").?.string);
    try std.testing.expectEqual(@as(i64, 2500), links[0].object.get("started_at_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 3000), links[0].object.get("updated_at_ms").?.integer);
    try std.testing.expectEqualStrings("child-b", links[1].object.get("local_thread_id").?.string);
    try std.testing.expectEqual(@as(i64, 0), links[1].object.get("started_at_ms").?.integer);
}

test "orchestratingChats lists normal chats while any linked child is working" {
    const allocator = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try initialize(conn);
    try conn.execNoArgs(
        \\create table companions(thread_id text);
        \\insert into companions values('buddy');
        \\insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id) values
        \\('l-a','w','orch','a',null),('l-b','w','orch','b',null),
        \\('l-crew','w','buddy','crew','verde-companions'),('l-deep','w2','crew','deep','w');
    );
    const H = struct {
        conn: zqlite.Conn,
        arena: std.mem.Allocator,
        fn count(self: @This(), workspace: []const u8, thread: []const u8) !u32 {
            for (try orchestratingChats(self.conn, self.arena, null)) |chat| {
                if (std.mem.eql(u8, chat.workspace_id, workspace) and std.mem.eql(u8, chat.local_thread_id, thread)) return chat.working_children;
            }
            return 0;
        }
    };
    const h: H = .{ .conn = conn, .arena = arena };
    // Linked but idle children never show the icon.
    try std.testing.expectEqual(@as(usize, 0), (try orchestratingChats(conn, arena, null)).len);

    // Nothing here says the parent has a turn: it is idle throughout.
    try createTask(conn, "a1", "w", "a", "mcp", 1);
    try createTask(conn, "b1", "w", "b", "mcp", 1);
    try std.testing.expectEqual(@as(u32, 2), try h.count("w", "orch"));
    try updateTask(conn, "a1", "waiting_approval", "", "{}", null, 2);
    try updateTask(conn, "b1", "blocked", "needs a login", null, null, 2);
    try std.testing.expectEqual(@as(u32, 2), try h.count("w", "orch"));
    // A turn that ended blocked is not working any more.
    try updateTask(conn, "b1", "blocked", "needs a login", null, "{}", 3);
    try std.testing.expectEqual(@as(u32, 1), try h.count("w", "orch"));
    // The last child finishing, failing or being stopped clears it; the next
    // task brings it back.
    for ([_][]const u8{ "completed", "failed", "aborted", "interrupted" }, 0..) |status, index| {
        const task = try std.fmt.allocPrint(arena, "a-{s}", .{status});
        try createTask(conn, task, "w", "a", "mcp", 10 + @as(i64, @intCast(index)));
        try std.testing.expectEqual(@as(u32, 1), try h.count("w", "orch"));
        try updateTask(conn, task, status, "", null, "{}", 20);
        try std.testing.expectEqual(@as(u32, 0), try h.count("w", "orch"));
    }

    // A companion is never listed. The crew chat it started is, for its own
    // child, even though that child lives in another workspace.
    try createTask(conn, "crew-task", "w", "crew", "mcp", 30);
    try std.testing.expectEqual(@as(usize, 0), (try orchestratingChats(conn, arena, null)).len);
    try createTask(conn, "deep-task", "w2", "deep", "mcp", 31);
    try std.testing.expectEqual(@as(u32, 1), try h.count("w", "crew"));
    try std.testing.expectEqual(@as(usize, 1), (try orchestratingChats(conn, arena, "w")).len);
    try std.testing.expectEqual(@as(usize, 0), (try orchestratingChats(conn, arena, "w2")).len);

    // Children on another machine add to the same count.
    try conn.execNoArgs(remote_hosts_store.SCHEMA_SQL);
    try conn.execNoArgs(
        \\insert into remote_links(link_id,parent_workspace_id,parent_thread_id,companion_id,runtime_id,host_label,workspace_id,local_thread_id,created_at_ms,updated_at_ms)
        \\values('r1','w','crew','','rt','Laptop','rw','far',1,1),('r2','verde-companions','buddy','c','rt','Laptop','rw','far2',1,1);
        \\insert into remote_tasks(turn_id,runtime_id,profile_id,host_label,workspace_id,local_thread_id,parent_workspace_id,parent_thread_id,companion_id,state,created_at_ms,updated_at_ms)
        \\values('rt1','rt','p','Laptop','rw','far','w','crew','','unreachable',1,1),('rt2','rt','p','Laptop','rw','far2','verde-companions','buddy','c','running',1,1);
    );
    try std.testing.expectEqual(@as(u32, 2), try h.count("w", "crew"));
    try std.testing.expectEqual(@as(usize, 1), (try orchestratingChats(conn, arena, null)).len);
    try conn.execNoArgs("update remote_tasks set state='completed'");
    try std.testing.expectEqual(@as(u32, 1), try h.count("w", "crew"));

    // Unlinking a child that still works stops counting it.
    try clear(conn, "w", "crew", null, false);
    try std.testing.expectEqual(@as(usize, 0), (try orchestratingChats(conn, arena, null)).len);
}

test "autoReviewCandidates selects only agent-started children whose asked-for result the parent consumed" {
    const allocator = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs(@import("../db/chat_links_schema.zig").SCHEMA_SQL);
    try initialize(conn);
    try conn.execNoArgs(
        \\create table workspaces(id integer,workspace_id text);
        \\create table threads(id integer primary key,workspace_id integer,local_thread_id text,title text,archived integer not null default 0,reviewed_at_ms integer,last_activity_at integer);
        \\create table chat_turns(turn_id text primary key,workspace_id text,local_thread_id text,status text,started_at_ms integer);
        \\create table companion_decisions(workspace_id text,thread_id text,status text);
        \\insert into workspaces values(1,'w');
        \\insert into threads(workspace_id,local_thread_id,title) values(1,'p','Release orchestrator');
    );
    const Fixture = struct {
        c: zqlite.Conn,
        /// A linked child under `parent` whose first turn is `first` (with an
        /// origin when `agent_started`), then a delegated task `task` that
        /// ends with `status` and is consumed by parent turn `pt`.
        fn child(f: @This(), name: []const u8, agent_started: bool, origin: ?[]const u8, status: []const u8) !void {
            try f.c.exec("insert into threads(workspace_id,local_thread_id,title,last_activity_at) values(1,?1,?1,1700000000)", .{name});
            try f.c.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l-'||?1,'w','p',?1)", .{name});
            try f.c.exec("insert into chat_turns values(?1||'-first','w',?1,'completed',1)", .{name});
            if (agent_started) try f.c.exec("insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,status,created_at_ms,updated_at_ms) values(?1||'-first','w',?1,'mcp','completed',1,1)", .{name});
            if (agent_started) try f.c.exec("insert into chat_task_origins values(?1||'-first','p')", .{name});
            try f.c.exec("insert into chat_turns values(?1||'-task','w',?1,'completed',2)", .{name});
            try f.c.exec("insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,status,created_at_ms,updated_at_ms) values(?1||'-task','w',?1,'mcp',?2,2,2)", .{ name, status });
            if (origin) |parent| try f.c.exec("insert into chat_task_origins values(?1||'-task',?2)", .{ name, parent });
            try f.c.exec("insert into chat_deliveries(task_id,link_id,revision,status,summary,delivered,parent_turn_id) values(?1||'-task','l-'||?1,1,?2,'done',1,'pt')", .{ name, status });
        }
    };
    const f: Fixture = .{ .c = conn };
    try f.child("agent", true, "p", "completed");
    try f.child("blocked", true, "p", "blocked");
    try f.child("failed", true, "p", "failed");
    try f.child("human-task", true, null, "completed");
    try f.child("human-chat", false, "p", "completed");
    try f.child("other-parent", true, "q", "completed");
    try f.child("newer-running", true, "p", "completed");
    try conn.execNoArgs("insert into chat_turns values('newer-running-next','w','newer-running','running',3)");
    try f.child("asking", true, "p", "completed");
    try conn.execNoArgs("insert into companion_decisions values('w','asking','open')");
    try f.child("archived", true, "p", "completed");
    try conn.execNoArgs("update threads set archived=1 where local_thread_id='archived'");
    try f.child("reviewed", true, "p", "completed");
    try conn.execNoArgs("update threads set reviewed_at_ms=9000000000000 where local_thread_id='reviewed'");

    const now_ms: i64 = 1_800_000_000_000;
    const picked = try autoReviewCandidates(conn, arena, "pt", now_ms);
    try std.testing.expectEqual(@as(usize, 1), picked.len);
    try std.testing.expectEqualStrings("agent", picked[0].local_thread_id);
    try std.testing.expectEqualStrings("w", picked[0].workspace_id);
    try std.testing.expectEqualStrings("w", picked[0].parent_workspace_id);
    try std.testing.expectEqualStrings("p", picked[0].parent_thread_id);
    try std.testing.expectEqualStrings("Release orchestrator", picked[0].parent_title);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), picked[0].last_activity_ms);
    // Another turn of the same parent consumed nothing.
    try std.testing.expectEqual(@as(usize, 0), (try autoReviewCandidates(conn, arena, "other-turn", now_ms)).len);
    // A newer delegated task supersedes the consumed one.
    try conn.execNoArgs("insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,status,created_at_ms,updated_at_ms) values('agent-again','w','agent','mcp','completed',5,5)");
    try std.testing.expectEqual(@as(usize, 0), (try autoReviewCandidates(conn, arena, "pt", now_ms)).len);
}
