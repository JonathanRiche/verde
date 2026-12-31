//! Daemon-owned Companions (v2). Every client (desktop, web, mobile) reads and
//! edits the same companions through `companion.list|create|update|delete|
//! set_active`; each mutation bumps `companions_meta.revision` and the daemon
//! publishes the `companions` change topic so clients refresh live. The
//! daemon also appends a companion's persona to turns on its thread, so a
//! message sent from a phone gets the same orchestrator as one typed on the
//! desktop.
//!
//! Every companion talks through one thread in the built-in Companions
//! workspace (`HOME_WORKSPACE_ID`, path `<pref>/companions`). Its working
//! directory and memory files live in `<pref>/companions/<id>/`.

const std = @import("std");
const zqlite = @import("zqlite");
const access_level = @import("access_level.zig");
const daemon_store = @import("store.zig");
const schedules = @import("schedules.zig");
const message_senders = @import("message_senders.zig");
const message_reactions = @import("message_reactions.zig");
const message_replies = @import("message_replies.zig");
const message_files = @import("message_files.zig");
const skill_uses = @import("skill_uses.zig");
const companion_rules = @import("companion_rules.zig");
const companion_decisions = @import("companion_decisions.zig");
const companion_delegation = @import("companion_delegation.zig");
const companion_changes = @import("companion_changes.zig");
const companion_prompt = @import("companion_prompt.zig");
const chat_private = @import("chat_private.zig");
const chat_starters = @import("chat_starters.zig");
const remote_hosts_store = @import("remote_hosts_store.zig");

const Store = daemon_store.Store;
const log = std.log.scoped(.companions);

pub const METHOD_LIST = "companion.list";
pub const METHOD_CREATE = "companion.create";
pub const METHOD_UPDATE = "companion.update";
pub const METHOD_DELETE = "companion.delete";
pub const METHOD_SET_ACTIVE = "companion.set_active";
pub const METHOD_NEW_CONVERSATION = "companion.new_conversation";

/// The built-in workspace that holds every companion's thread.
pub const HOME_WORKSPACE_ID = "verde-companions";
pub const HOME_WORKSPACE_LABEL = "Companions";
/// Folder under the preferences path: the workspace root and, per companion,
/// `<id>/` with its memory files.
pub const DIR_NAME = "companions";

pub const MAX_COMPANIONS: usize = 8;
pub const MAX_NAME_BYTES: usize = 32;
pub const MAX_ORDERS_BYTES: usize = 1024;
const MAX_PROVIDER_BYTES: usize = 64;
const MAX_MODEL_BYTES: usize = 256;
const MAX_VARIANT_BYTES: usize = 32;
const MAX_SCOPE_WORKSPACES: usize = 256;

/// Exact enum strings, in picker order (contract §3). Cubby is the default.
pub const LOOKS = [_][]const u8{ "cubby", "sprout", "moss", "wren", "cap", "bloom", "bolt", "leo", "pup" };
pub const SHAPES = [_][]const u8{ "cube", "circle", "blob", "square", "sparkle", "clover", "heart", "flower", "drop", "pill", "triangle", "house", "cog", "hexagon" };
pub const AUTONOMIES = [_][]const u8{ "careful", "steady", "autonomous" };
pub const SCOPES = [_][]const u8{ "all", "selected" };

/// Validation failures, each mapped to a wire `error.code` by `errorCode`.
pub const Failure = error{
    InvalidName,
    DuplicateName,
    TooManyCompanions,
    InvalidLook,
    InvalidShape,
    InvalidColor,
    InvalidScope,
    InvalidParams,
    NotFound,
    StaleRevision,
};

/// Wire error code for a companion failure; null for storage/internal errors.
pub fn errorCode(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidName => "invalid_name",
        error.DuplicateName => "duplicate_name",
        error.TooManyCompanions => "too_many_companions",
        error.InvalidLook => "invalid_look",
        error.InvalidShape => "invalid_shape",
        error.InvalidColor => "invalid_color",
        error.InvalidScope => "invalid_scope",
        error.InvalidParams => "invalid_params",
        error.NotFound => "not_found",
        error.StaleRevision => "stale_revision",
        error.NotCompanionThread => "not_companion_thread",
        error.MemoryFull => "invalid_params",
        error.MemoryConflict => "memory_conflict",
        else => null,
    };
}

pub const META_SQL: [:0]const u8 =
    \\create table if not exists companions_meta (
    \\ id integer primary key check (id = 1),
    \\ revision integer not null,
    \\ active_id text not null default '',
    \\ v2_reset_done integer not null default 0
    \\);
    \\insert or ignore into companions_meta(id,revision,active_id,v2_reset_done) values(1,0,'',0);
;

/// Created at store open (like chat_task_origins), so no schema version bump
/// strands older binaries on the same database.
pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists companions (
    \\ id text primary key,
    \\ name text not null,
    \\ look text not null default 'cubby',
    \\ shape text not null default 'cube',
    \\ color text not null default 'auto',
    \\ scope text not null default 'all',
    \\ autonomy text not null default 'steady',
    \\ provider text not null default '',
    \\ model text not null default '',
    \\ thread_id text not null default '',
    \\ orders text not null default '',
    \\ sort_index integer not null,
    \\ created_at_ms integer not null,
    \\ updated_at_ms integer not null,
    \\ lead integer not null default 0,
    \\ routines_freely integer not null default 0,
    \\ effort text not null default '',
    \\ speed text not null default '',
    \\ setup_state text not null default 'done'
    \\);
    \\create table if not exists companion_scope_workspaces (
    \\ companion_id text not null references companions(id) on delete cascade,
    \\ workspace_id text not null,
    \\ primary key (companion_id, workspace_id)
    \\);
    \\create table if not exists companion_handoffs (
    \\ companion_id text primary key references companions(id) on delete cascade,
    \\ from_brain text not null,
    \\ to_brain text not null,
    \\ brief text not null default '',
    \\ created_at_ms integer not null
    \\);
    \\create table if not exists companion_access_requests (
    \\ id text primary key,
    \\ companion_id text not null references companions(id) on delete cascade,
    \\ workspace_id text not null,
    \\ reason text not null default '',
    \\ status text not null default 'pending',
    \\ open_params_json text,
    \\ consumed integer not null default 0,
    \\ created_at_ms integer not null,
    \\ resolved_at_ms integer
    \\);
    \\create table if not exists companion_self_changes (
    \\ id text primary key,
    \\ companion_id text not null references companions(id) on delete cascade,
    \\ change text not null,
    \\ value text not null,
    \\ reason text not null default '',
    \\ status text not null default 'pending',
    \\ created_at_ms integer not null,
    \\ resolved_at_ms integer
    \\);
    \\create table if not exists companion_routine_proposals (
    \\ schedule_id text primary key,
    \\ companion_id text not null references companions(id) on delete cascade,
    \\ schedule_text text not null,
    \\ precheck text,
    \\ created_at_ms integer not null
    \\);
;

/// R2 columns for `companions` tables created by earlier v2 builds.
fn ensureR2Columns(conn: zqlite.Conn) !void {
    const columns = [_][2][:0]const u8{
        .{ "lead", "alter table companions add column lead integer not null default 0" },
        .{ "routines_freely", "alter table companions add column routines_freely integer not null default 0" },
        .{ "effort", "alter table companions add column effort text not null default ''" },
        .{ "speed", "alter table companions add column speed text not null default ''" },
        // Companions from before onboarding existed never get onboarded.
        .{ "setup_state", "alter table companions add column setup_state text not null default 'done'" },
    };
    for (columns) |column| {
        var rows = try conn.rows("pragma table_info(companions)", .{});
        var exists = false;
        while (rows.next()) |row| {
            if (std.mem.eql(u8, row.text(1), column[0])) exists = true;
        }
        const err = rows.err;
        rows.deinit();
        if (err) |e| return e;
        if (!exists) try conn.execNoArgs(column[1]);
    }
}

/// Creates the v2 tables. The first open with the v2 schema runs the one-time
/// hard reset of v1 companion state (contract §1) in the same transaction.
/// Returns true when that reset ran, so the daemon can publish it.
pub fn initialize(conn: zqlite.Conn) !bool {
    try conn.execNoArgs(META_SQL);
    const reset_done = blk: {
        var row = (try conn.row("select v2_reset_done from companions_meta where id=1", .{})) orelse break :blk false;
        defer row.deinit();
        break :blk row.int(0) != 0;
    };
    try message_senders.initialize(conn);
    try message_reactions.initialize(conn);
    try message_replies.initialize(conn);
    try message_files.initialize(conn);
    try skill_uses.initialize(conn);
    try companion_rules.initialize(conn);
    try companion_decisions.initialize(conn);
    try companion_delegation.initialize(conn);
    try companion_changes.initialize(conn);
    try companion_prompt.initialize(conn);
    if (reset_done) {
        try conn.execNoArgs(SCHEMA_SQL);
        try ensureR2Columns(conn);
        try backfillSenders(conn);
        return false;
    }
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    const had_v1 = try resetV1(conn);
    try conn.execNoArgs(SCHEMA_SQL);
    try conn.execNoArgs("update companions_meta set v2_reset_done=1 where id=1");
    try conn.commit();
    return had_v1;
}

/// Labels older crew prompts a companion provably sent (contract R6).
fn backfillSenders(conn: zqlite.Conn) !void {
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds, std.time.ns_per_ms));
    const labeled = try message_senders.backfill(conn, HOME_WORKSPACE_ID, now_ms);
    if (labeled > 0) log.info("labeled {d} earlier companion-sent messages", .{labeled});
}

/// Deletes every v1 companion conversation (current and remembered threads
/// named in the old roster blob) with the links where it was the parent, then
/// drops the v1 tables. Nothing is migrated. Returns true only when v1 tables
/// were actually present (so a fresh store does not emit a spurious reset).
fn resetV1(conn: zqlite.Conn) !bool {
    const had_roster = try tableExists(conn, "companion_roster");
    const had_handoffs = try tableExists(conn, "companion_handoffs");
    if (had_roster) roster: {
        var row = (try conn.row("select roster_json from companion_roster where id=1", .{})) orelse break :roster;
        defer row.deinit();
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, row.text(0), .{}) catch {
            log.warn("v1 companion roster is unreadable; dropping it without thread cleanup", .{});
            break :roster;
        };
        const companions_value = objectField(parsed, "companions") orelse break :roster;
        if (companions_value != .array) break :roster;
        var removed: usize = 0;
        for (companions_value.array.items) |entry| {
            const workspace_id = stringField(entry, "home_workspace_id") orelse continue;
            if (workspace_id.len == 0) continue;
            if (stringField(entry, "thread_id")) |thread_id| {
                if (thread_id.len > 0) {
                    try purgeThread(conn, workspace_id, thread_id);
                    removed += 1;
                }
            }
            const history = objectField(entry, "history") orelse continue;
            if (history != .array) continue;
            for (history.array.items) |past| {
                const thread_id = stringField(past, "thread_id") orelse continue;
                if (thread_id.len == 0) continue;
                try purgeThread(conn, workspace_id, thread_id);
                removed += 1;
            }
        }
        log.info("companions v2 reset removed {d} v1 companion threads", .{removed});
    }
    try conn.execNoArgs("drop table if exists companion_roster");
    try conn.execNoArgs("drop table if exists companion_handoffs");
    return had_roster or had_handoffs;
}

fn tableExists(conn: zqlite.Conn, name: []const u8) !bool {
    var row = (try conn.row("select 1 from sqlite_master where type='table' and name=?", .{name})) orelse return false;
    row.deinit();
    return true;
}

fn objectField(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    const field = objectField(value, name) orelse return null;
    return if (field == .string) field.string else null;
}

/// Removes one thread for good: its row (messages cascade), the side ledgers
/// keyed by its text ids, its turns and tasks, and every crew link where it
/// is the parent or the child. Schedules aimed at it are removed and those
/// reporting to it lose their parent. Caller owns the transaction.
fn purgeThread(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !void {
    try message_senders.purgeThread(conn, workspace_id, thread_id);
    try message_reactions.purgeThread(conn, workspace_id, thread_id);
    try message_replies.purgeThread(conn, workspace_id, thread_id);
    try message_files.purgeThread(conn, workspace_id, thread_id);
    try skill_uses.purgeThread(conn, workspace_id, thread_id);
    try companion_prompt.purgeThread(conn, workspace_id, thread_id);
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds, std.time.ns_per_ms));
    try companion_decisions.purgeThread(conn, workspace_id, thread_id, now_ms);
    try conn.exec("delete from threads where workspace_id=(select id from workspaces where workspace_id=?) and local_thread_id=?", .{ workspace_id, thread_id });
    try conn.exec("update workspaces set companion_thread_local_id=null where workspace_id=? and companion_thread_local_id=?", .{ workspace_id, thread_id });
    const keyed = [_][]const u8{ "chat_completions", "thread_descriptions", "thread_issue_links", "chat_turns", "chat_tasks" };
    var sql_buf: [128]u8 = undefined;
    for (keyed) |table| {
        if (!try tableExists(conn, table)) continue;
        const sql = try std.fmt.bufPrint(&sql_buf, "delete from {s} where workspace_id=? and local_thread_id=?", .{table});
        try conn.exec(sql, .{ workspace_id, thread_id });
    }
    if (try tableExists(conn, "schedules")) {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        _ = try schedules.forgetThread(conn, arena_state.allocator(), workspace_id, thread_id);
    }
    if (try tableExists(conn, "chat_links")) {
        try conn.exec(
            "delete from chat_links where (coalesce(parent_workspace_id,workspace_id)=? and parent_thread_id=?) or (workspace_id=? and local_thread_id=?)",
            .{ workspace_id, thread_id, workspace_id, thread_id },
        );
    }
    if (try tableExists(conn, "remote_tasks")) {
        try remote_hosts_store.purgeParentThread(conn, workspace_id, thread_id);
    }
    if (try tableExists(conn, "chat_starters")) {
        try chat_starters.forget(conn, .{ .workspace_id = workspace_id, .thread_id = thread_id });
    }
    if (chat_private.inUse() and try tableExists(conn, "chat_private")) {
        try chat_private.clear(conn, .{ .workspace_id = workspace_id, .thread_id = thread_id });
    }
}

// ---- model ----------------------------------------------------------------------

/// Wire shape of one companion (contract §4).
pub const Companion = struct {
    id: []const u8,
    name: []const u8,
    look: []const u8,
    shape: []const u8,
    color: []const u8,
    scope: []const u8,
    scope_workspace_ids: []const []const u8,
    autonomy: []const u8,
    provider: []const u8,
    model: []const u8,
    /// The workspace that holds `thread_id`: always the Companions workspace.
    workspace_id: []const u8 = HOME_WORKSPACE_ID,
    thread_id: []const u8,
    orders: []const u8,
    sort_index: i64,
    created_at_ms: i64,
    updated_at_ms: i64,
    /// At most one companion is the lead (★).
    lead: bool = false,
    /// "May create routines freely": proposals skip the approval card.
    routines_freely: bool = false,
    /// Reasoning effort for the companion's thread; "" = harness default.
    effort: []const u8 = "",
    /// "fast" | "standard"; "" = harness default (the composer's fast mode).
    speed: []const u8 = "",
    /// "pending" until the companion's onboarding conversation calls
    /// finish_setup, then "done".
    setup_state: []const u8 = "done",
    /// Open needs-you cards; filled by `companion_ops.decorate`.
    needs_you: i64 = 0,
    /// Open questions with choices that wait for the person; not in
    /// `needs_you`. Filled with it.
    questions_open: i64 = 0,
    /// Optional per-companion remote host access: "all" (default) | "selected" | "none".
    host_access: []const u8 = "all",
    /// Allowed host `runtime_id`s when `host_access` is "selected".
    host_access_runtime_ids: []const []const u8 = &.{},
};

/// `companion.list` result.
pub const Listing = struct {
    revision: i64,
    active_id: []const u8,
    companions: []Companion,
};

const COLUMNS = "id,name,look,shape,color,scope,autonomy,provider,model,thread_id,orders,sort_index,created_at_ms,updated_at_ms,lead,routines_freely,effort,speed,setup_state";

fn companionFromRow(conn: zqlite.Conn, arena: std.mem.Allocator, row: anytype) !Companion {
    const id = try arena.dupe(u8, row.text(0));
    const host_policy: remote_hosts_store.HostAccessPolicy = if (try tableExists(conn, "companion_host_access"))
        try remote_hosts_store.loadHostAccess(conn, arena, id)
    else
        .{};
    return .{
        .id = id,
        .name = try arena.dupe(u8, row.text(1)),
        .look = try arena.dupe(u8, row.text(2)),
        .shape = try arena.dupe(u8, row.text(3)),
        .color = try arena.dupe(u8, row.text(4)),
        .scope = try arena.dupe(u8, row.text(5)),
        .scope_workspace_ids = try scopeWorkspaceIds(conn, arena, id),
        .autonomy = try arena.dupe(u8, row.text(6)),
        .provider = try arena.dupe(u8, row.text(7)),
        .model = try arena.dupe(u8, row.text(8)),
        .thread_id = try arena.dupe(u8, row.text(9)),
        .orders = try arena.dupe(u8, row.text(10)),
        .sort_index = row.int(11),
        .created_at_ms = row.int(12),
        .updated_at_ms = row.int(13),
        .lead = row.int(14) != 0,
        .routines_freely = row.int(15) != 0,
        .effort = try arena.dupe(u8, row.text(16)),
        .speed = try arena.dupe(u8, row.text(17)),
        .setup_state = try arena.dupe(u8, row.text(18)),
        .host_access = host_policy.mode.wireName(),
        .host_access_runtime_ids = host_policy.runtime_ids,
    };
}

fn scopeWorkspaceIds(conn: zqlite.Conn, arena: std.mem.Allocator, id: []const u8) ![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    var rows = try conn.rows("select workspace_id from companion_scope_workspaces where companion_id=? order by workspace_id", .{id});
    defer rows.deinit();
    while (rows.next()) |row| try ids.append(arena, try arena.dupe(u8, row.text(0)));
    if (rows.err) |err| return err;
    return ids.items;
}

pub fn revision(conn: zqlite.Conn) !i64 {
    var row = (try conn.row("select revision from companions_meta where id=1", .{})) orelse return 0;
    defer row.deinit();
    return row.int(0);
}

/// Advances the companions revision in its own transaction, for changes
/// made outside the companions tables (memory files, proposals, requests).
pub fn touch(conn: zqlite.Conn) !i64 {
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    const next = try bumpRevision(conn);
    try conn.commit();
    return next;
}

/// Advances the companions revision; caller owns the transaction.
fn bumpRevision(conn: zqlite.Conn) !i64 {
    try conn.execNoArgs("update companions_meta set revision=revision+1 where id=1");
    return revision(conn);
}

pub fn list(conn: zqlite.Conn, arena: std.mem.Allocator) !Listing {
    var companions: std.ArrayList(Companion) = .empty;
    {
        var rows = try conn.rows("select " ++ COLUMNS ++ " from companions order by sort_index, created_at_ms, id", .{});
        defer rows.deinit();
        while (rows.next()) |row| try companions.append(arena, try companionFromRow(conn, arena, row));
        if (rows.err) |err| return err;
    }
    var row = (try conn.row("select revision, active_id from companions_meta where id=1", .{})) orelse
        return .{ .revision = 0, .active_id = "", .companions = companions.items };
    defer row.deinit();
    return .{ .revision = row.int(0), .active_id = try arena.dupe(u8, row.text(1)), .companions = companions.items };
}

pub fn find(conn: zqlite.Conn, arena: std.mem.Allocator, id: []const u8) !?Companion {
    var row = (try conn.row("select " ++ COLUMNS ++ " from companions where id=?", .{id})) orelse return null;
    defer row.deinit();
    return try companionFromRow(conn, arena, row);
}

/// The companion that talks through `thread_id` in the Companions workspace.
pub fn findByThread(conn: zqlite.Conn, arena: std.mem.Allocator, workspace_id: []const u8, thread_id: []const u8) !?Companion {
    if (!std.mem.eql(u8, workspace_id, HOME_WORKSPACE_ID) or thread_id.len == 0) return null;
    var row = (try conn.row("select " ++ COLUMNS ++ " from companions where thread_id=?", .{thread_id})) orelse return null;
    defer row.deinit();
    return try companionFromRow(conn, arena, row);
}

/// Id of the companion whose current thread is `thread_id`, or null.
pub fn idForThread(conn: zqlite.Conn, arena: std.mem.Allocator, workspace_id: []const u8, thread_id: []const u8) !?[]const u8 {
    if (!std.mem.eql(u8, workspace_id, HOME_WORKSPACE_ID) or thread_id.len == 0) return null;
    var row = (try conn.row("select id from companions where thread_id=?", .{thread_id})) orelse return null;
    defer row.deinit();
    return try arena.dupe(u8, row.text(0));
}

/// True when `(workspace_id, thread_id)` matches a durable companion record
/// in the `companions` table.
pub fn isCompanionThread(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !bool {
    if (!std.mem.eql(u8, workspace_id, HOME_WORKSPACE_ID) or thread_id.len == 0) return false;
    const row = (try conn.row("select 1 from companions where thread_id=? limit 1", .{thread_id})) orelse return false;
    row.deinit();
    return true;
}

/// Companion and its thread when `thread_id` is an active (visible) crew chat
/// linked under a companion's current thread, or null. Durable companion
/// threads (and any thread in `HOME_WORKSPACE_ID`) and cleared/hidden or
/// historical links never qualify as crew children.
pub fn parentForCrewChild(conn: zqlite.Conn, arena: std.mem.Allocator, workspace_id: []const u8, thread_id: []const u8) !?struct { id: []const u8, thread_id: []const u8 } {
    if (try isCompanionThread(conn, workspace_id, thread_id)) return null;
    if (std.mem.eql(u8, workspace_id, HOME_WORKSPACE_ID)) return null;
    var row = (try conn.row(
        "select c.id,c.thread_id from chat_links l join companions c on c.thread_id=l.parent_thread_id " ++
            "where l.workspace_id=? and l.local_thread_id=? and coalesce(l.parent_workspace_id,l.workspace_id)=? and l.hidden=0 limit 1",
        .{ workspace_id, thread_id, HOME_WORKSPACE_ID },
    )) orelse return null;
    defer row.deinit();
    return .{ .id = try arena.dupe(u8, row.text(0)), .thread_id = try arena.dupe(u8, row.text(1)) };
}

/// True when `thread_id` is a worker a companion's crew chat delegated to (a
/// grandchild of the companion). Its orchestrator follows it and reports the
/// run's outcome, so its routine completions are not the human's news. The
/// orchestrator must be a crew chat, not a (current or former) companion
/// thread, whose own crew rules apply instead.
pub fn isCrewGrandchild(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !bool {
    var row = (try conn.row(
        "select 1 from chat_links l join chat_links p on p.workspace_id=coalesce(l.parent_workspace_id,l.workspace_id) and p.local_thread_id=l.parent_thread_id " ++
            "join companions c on c.thread_id=p.parent_thread_id " ++
            "where l.workspace_id=?1 and l.local_thread_id=?2 and l.hidden=0 and p.hidden=0 and coalesce(p.parent_workspace_id,p.workspace_id)=?3 and p.workspace_id<>?3 limit 1",
        .{ workspace_id, thread_id, HOME_WORKSPACE_ID },
    )) orelse return false;
    row.deinit();
    return true;
}

/// The requested companion when it exists, else the active one, else the first.
pub fn findOrActive(conn: zqlite.Conn, arena: std.mem.Allocator, id: ?[]const u8) !?Companion {
    if (id) |wanted| if (try find(conn, arena, wanted)) |companion| return companion;
    const listing = try list(conn, arena);
    for (listing.companions) |companion| {
        if (std.mem.eql(u8, companion.id, listing.active_id)) return companion;
    }
    return if (listing.companions.len > 0) listing.companions[0] else null;
}

// ---- params ---------------------------------------------------------------------

pub const CreateParams = struct {
    name: []const u8,
    look: ?[]const u8 = null,
    shape: ?[]const u8 = null,
    color: ?[]const u8 = null,
    autonomy: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    orders: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    speed: ?[]const u8 = null,
};

pub const UpdateParams = struct {
    id: []const u8,
    revision: ?i64 = null,
    name: ?[]const u8 = null,
    look: ?[]const u8 = null,
    shape: ?[]const u8 = null,
    color: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    scope_workspace_ids: ?[]const []const u8 = null,
    autonomy: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    orders: ?[]const u8 = null,
    sort_index: ?i64 = null,
    lead: ?bool = null,
    routines_freely: ?bool = null,
    effort: ?[]const u8 = null,
    speed: ?[]const u8 = null,
    host_access: ?[]const u8 = null,
    host_access_runtime_ids: ?[]const []const u8 = null,
};

/// Optional string field: absent or null is null; any other type is invalid.
pub fn optionalString(object: std.json.ObjectMap, name: []const u8) Failure!?[]const u8 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .null => null,
        .string => |text| text,
        else => error.InvalidParams,
    };
}

pub fn optionalBool(object: std.json.ObjectMap, name: []const u8) Failure!?bool {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .null => null,
        .bool => |flag| flag,
        else => error.InvalidParams,
    };
}

pub fn optionalInt(object: std.json.ObjectMap, name: []const u8) Failure!?i64 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .null => null,
        .integer => |int| int,
        else => error.InvalidParams,
    };
}

pub fn parseCreate(params: std.json.Value) Failure!CreateParams {
    if (params != .object) return error.InvalidParams;
    const object = params.object;
    return .{
        .name = (optionalString(object, "name") catch return error.InvalidName) orelse return error.InvalidName,
        .look = try optionalString(object, "look"),
        .shape = try optionalString(object, "shape"),
        .color = try optionalString(object, "color"),
        .autonomy = try optionalString(object, "autonomy"),
        .provider = try optionalString(object, "provider"),
        .model = try optionalString(object, "model"),
        .orders = try optionalString(object, "orders"),
        .effort = try optionalString(object, "effort"),
        .speed = try optionalString(object, "speed"),
    };
}

pub fn parseUpdate(arena: std.mem.Allocator, params: std.json.Value) (Failure || error{OutOfMemory})!UpdateParams {
    if (params != .object) return error.InvalidParams;
    const object = params.object;
    var scope_ids: ?[]const []const u8 = null;
    if (object.get("scope_workspace_ids")) |value| switch (value) {
        .null => {},
        .array => |array| {
            if (array.items.len > MAX_SCOPE_WORKSPACES) return error.InvalidScope;
            const ids = try arena.alloc([]const u8, array.items.len);
            for (array.items, ids) |item, *slot| {
                if (item != .string or !daemon_store.validWorkspaceId(item.string)) return error.InvalidScope;
                slot.* = item.string;
            }
            scope_ids = ids;
        },
        else => return error.InvalidScope,
    };
    var host_ids: ?[]const []const u8 = null;
    if (object.get("host_access_runtime_ids")) |value| switch (value) {
        .null => {},
        .array => |array| {
            if (array.items.len > MAX_SCOPE_WORKSPACES) return error.InvalidScope;
            const ids = try arena.alloc([]const u8, array.items.len);
            for (array.items, ids) |item, *slot| {
                if (item != .string or item.string.len == 0 or item.string.len > 128) return error.InvalidScope;
                slot.* = item.string;
            }
            host_ids = ids;
        },
        else => return error.InvalidScope,
    };
    return .{
        .id = (try optionalString(object, "id")) orelse return error.InvalidParams,
        .revision = try optionalInt(object, "revision"),
        .name = optionalString(object, "name") catch return error.InvalidName,
        .look = optionalString(object, "look") catch return error.InvalidLook,
        .shape = optionalString(object, "shape") catch return error.InvalidShape,
        .color = optionalString(object, "color") catch return error.InvalidColor,
        .scope = optionalString(object, "scope") catch return error.InvalidScope,
        .scope_workspace_ids = scope_ids,
        .autonomy = try optionalString(object, "autonomy"),
        .provider = try optionalString(object, "provider"),
        .model = try optionalString(object, "model"),
        .orders = try optionalString(object, "orders"),
        .sort_index = try optionalInt(object, "sort_index"),
        .lead = try optionalBool(object, "lead"),
        .routines_freely = try optionalBool(object, "routines_freely"),
        .effort = try optionalString(object, "effort"),
        .speed = try optionalString(object, "speed"),
        .host_access = optionalString(object, "host_access") catch return error.InvalidScope,
        .host_access_runtime_ids = host_ids,
    };
}

/// `{ id }` params of delete / set_active.
pub fn parseId(params: std.json.Value) Failure![]const u8 {
    if (params != .object) return error.InvalidParams;
    return (try optionalString(params.object, "id")) orelse error.InvalidParams;
}

// ---- validation -----------------------------------------------------------------

fn hasControl(text: []const u8) bool {
    for (text) |byte| if (std.ascii.isControl(byte)) return true;
    return false;
}

pub fn normalizeName(raw: []const u8) Failure![]const u8 {
    const name = std.mem.trim(u8, raw, " \t\r\n");
    if (name.len == 0 or name.len > MAX_NAME_BYTES or !std.unicode.utf8ValidateSlice(name) or hasControl(name)) return error.InvalidName;
    return name;
}

fn oneOf(comptime options: []const []const u8, value: []const u8) ?[]const u8 {
    for (options) |option| if (std.mem.eql(u8, option, value)) return option;
    return null;
}

pub fn normalizeLook(raw: []const u8) Failure![]const u8 {
    return oneOf(&LOOKS, raw) orelse error.InvalidLook;
}

pub fn normalizeShape(raw: []const u8) Failure![]const u8 {
    return oneOf(&SHAPES, raw) orelse error.InvalidShape;
}

pub fn normalizeAutonomy(raw: []const u8) Failure![]const u8 {
    return oneOf(&AUTONOMIES, raw) orelse error.InvalidParams;
}

pub fn normalizeScope(raw: []const u8) Failure![]const u8 {
    return oneOf(&SCOPES, raw) orelse error.InvalidScope;
}

/// `auto` | `original` | `#rrggbb`, stored lowercase.
pub fn normalizeColor(arena: std.mem.Allocator, raw: []const u8) (Failure || error{OutOfMemory})![]const u8 {
    if (std.mem.eql(u8, raw, "auto")) return "auto";
    if (std.mem.eql(u8, raw, "original")) return "original";
    if (raw.len != 7 or raw[0] != '#') return error.InvalidColor;
    for (raw[1..]) |byte| if (!std.ascii.isHex(byte)) return error.InvalidColor;
    return try std.ascii.allocLowerString(arena, raw);
}

fn normalizeOrders(raw: []const u8) Failure![]const u8 {
    if (raw.len > MAX_ORDERS_BYTES or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidParams;
    return raw;
}

/// Required and non-empty (contract R1: a companion always has an explicit
/// brain). Shape only; the caller checks it against its harness list.
fn normalizeProvider(raw: []const u8) Failure![]const u8 {
    if (raw.len == 0 or raw.len > MAX_PROVIDER_BYTES) return error.InvalidParams;
    for (raw) |byte| if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '_')) return error.InvalidParams;
    return raw;
}

/// Required and non-empty, like the provider.
fn normalizeModel(raw: []const u8) Failure![]const u8 {
    if (raw.len == 0 or raw.len > MAX_MODEL_BYTES or !std.unicode.utf8ValidateSlice(raw) or hasControl(raw)) return error.InvalidParams;
    return raw;
}

/// Efforts that carry over when only the harness changes; Codex's `ultra` and
/// `persistent` and the variants below mean nothing to another one.
const SHARED_EFFORTS = [_][]const u8{ "", "minimal", "low", "medium", "high", "xhigh", "max" };
pub const SPEEDS = [_][]const u8{ "", "standard", "fast" };

/// Cursor and OpenCode name their own efforts per model ("none", "extra-high");
/// a thread keeps those as its `reasoning_variant`.
fn takesVariant(provider: []const u8) bool {
    return std.mem.eql(u8, provider, "cursor") or std.mem.eql(u8, provider, "opencode");
}

/// "" (the harness default) or an effort a thread on `provider` can store.
pub fn normalizeEffort(provider: []const u8, raw: []const u8) Failure![]const u8 {
    if (raw.len == 0) return raw;
    if (!takesVariant(provider)) {
        _ = daemon_store.reasoningEffortCode(raw) catch return error.InvalidParams;
        return raw;
    }
    if (raw.len > MAX_VARIANT_BYTES) return error.InvalidParams;
    for (raw) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.')) return error.InvalidParams;
    return raw;
}

/// The effort of a companion on `from` for a thread on `to`; "" when `to` has no such effort.
pub fn carriedEffort(from: []const u8, to: []const u8, effort: []const u8) []const u8 {
    if (std.mem.eql(u8, from, to)) return effort;
    if (takesVariant(from) or takesVariant(to)) return "";
    return oneOf(&SHARED_EFFORTS, effort) orelse "";
}

/// Also takes a thread's `fast_mode` spelling ("on" | "off"), which phone apps
/// up to 0.1.136 send; only `SPEEDS` are ever stored.
pub fn normalizeSpeed(raw: []const u8) Failure![]const u8 {
    if (std.mem.eql(u8, raw, "on")) return "fast";
    if (std.mem.eql(u8, raw, "off")) return "standard";
    return oneOf(&SPEEDS, raw) orelse error.InvalidParams;
}

pub const ThreadReasoning = struct {
    effort: ?[]const u8 = null,
    variant: ?[]const u8 = null,
};

/// An effort in the thread field `provider`'s turns read; both null = harness default.
pub fn threadReasoning(provider: []const u8, effort: []const u8) ThreadReasoning {
    if (effort.len == 0) return .{};
    return if (takesVariant(provider)) .{ .variant = effort } else .{ .effort = effort };
}

/// Thread `fast_mode` ("on" | "off") for a companion; null = harness default.
pub fn threadFastMode(companion: Companion) ?[]const u8 {
    if (std.mem.eql(u8, companion.speed, "fast")) return "on";
    if (std.mem.eql(u8, companion.speed, "standard")) return "off";
    return null;
}

fn nameTaken(conn: zqlite.Conn, name: []const u8, except_id: []const u8) !bool {
    var rows = try conn.rows("select id,name from companions", .{});
    defer rows.deinit();
    while (rows.next()) |row| {
        if (std.mem.eql(u8, row.text(0), except_id)) continue;
        if (std.ascii.eqlIgnoreCase(row.text(1), name)) return true;
    }
    if (rows.err) |err| return err;
    return false;
}

fn companionCount(conn: zqlite.Conn) !usize {
    var row = (try conn.row("select count(*) from companions", .{})) orelse return 0;
    defer row.deinit();
    return @intCast(row.int(0));
}

/// A create request after validation, before any side effect.
pub const NewCompanion = struct {
    name: []const u8,
    look: []const u8,
    shape: []const u8,
    color: []const u8,
    autonomy: []const u8,
    provider: []const u8,
    model: []const u8,
    orders: []const u8,
    effort: []const u8 = "",
    speed: []const u8 = "",
};

/// Validates a create request against the limits and the current roster.
pub fn validateCreate(conn: zqlite.Conn, arena: std.mem.Allocator, params: CreateParams) !NewCompanion {
    const name = try normalizeName(params.name);
    const value: NewCompanion = .{
        .name = name,
        .look = if (params.look) |raw| try normalizeLook(raw) else "cubby",
        .shape = if (params.shape) |raw| try normalizeShape(raw) else "cube",
        .color = if (params.color) |raw| try normalizeColor(arena, raw) else "auto",
        .autonomy = if (params.autonomy) |raw| try normalizeAutonomy(raw) else "steady",
        .provider = try normalizeProvider(params.provider orelse ""),
        .model = try normalizeModel(params.model orelse ""),
        .orders = if (params.orders) |raw| try normalizeOrders(raw) else "",
        .effort = if (params.effort) |raw| try normalizeEffort(params.provider orelse "", raw) else "",
        .speed = if (params.speed) |raw| try normalizeSpeed(raw) else "",
    };
    if (try companionCount(conn) >= MAX_COMPANIONS) return error.TooManyCompanions;
    if (try nameTaken(conn, name, "")) return error.DuplicateName;
    return value;
}

// ---- mutations ------------------------------------------------------------------

pub const Mutated = struct {
    revision: i64,
    companion: Companion,
};

/// Inserts a validated companion with scope `all`; becomes active when no
/// companion is. Caller owns the transaction.
fn insertRow(conn: zqlite.Conn, id: []const u8, value: NewCompanion, thread_id: []const u8, now_ms: i64) !void {
    try conn.exec(
        "insert into companions(id,name,look,shape,color,scope,autonomy,provider,model,thread_id,orders,sort_index,created_at_ms,updated_at_ms,effort,speed,setup_state) " ++
            "values(?,?,?,?,?,'all',?,?,?,?,?,(select coalesce(max(sort_index)+1,0) from companions),?,?,?,?,'pending')",
        .{ id, value.name, value.look, value.shape, value.color, value.autonomy, value.provider, value.model, thread_id, value.orders, now_ms, now_ms, value.effort, value.speed },
    );
    try conn.exec("update companions_meta set active_id=? where id=1 and active_id not in (select id from companions where id<>?)", .{ id, id });
}

pub fn update(conn: zqlite.Conn, arena: std.mem.Allocator, params: UpdateParams, now_ms: i64) !Mutated {
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    const current = (try find(conn, arena, params.id)) orelse return error.NotFound;
    if (params.revision) |expected| {
        if (expected != try revision(conn)) return error.StaleRevision;
    }
    const name = if (params.name) |raw| try normalizeName(raw) else current.name;
    if (params.name != null and try nameTaken(conn, name, current.id)) return error.DuplicateName;
    const look = if (params.look) |raw| try normalizeLook(raw) else current.look;
    const shape = if (params.shape) |raw| try normalizeShape(raw) else current.shape;
    const color = if (params.color) |raw| try normalizeColor(arena, raw) else current.color;
    const scope = if (params.scope) |raw| try normalizeScope(raw) else current.scope;
    const autonomy = if (params.autonomy) |raw| try normalizeAutonomy(raw) else current.autonomy;
    const provider = if (params.provider) |raw| try normalizeProvider(raw) else current.provider;
    const model = if (params.model) |raw| try normalizeModel(raw) else current.model;
    const orders = if (params.orders) |raw| try normalizeOrders(raw) else current.orders;
    const sort_index = params.sort_index orelse current.sort_index;
    const lead = params.lead orelse current.lead;
    const routines_freely = params.routines_freely orelse current.routines_freely;
    const effort = if (params.effort) |raw| try normalizeEffort(provider, raw) else carriedEffort(current.provider, provider, current.effort);
    const speed = if (params.speed) |raw| try normalizeSpeed(raw) else current.speed;
    if (params.lead == true) try conn.exec("update companions set lead=0 where id<>?", .{current.id});

    if (std.mem.eql(u8, scope, "all")) {
        try conn.exec("delete from companion_scope_workspaces where companion_id=?", .{current.id});
    } else {
        if (params.scope_workspace_ids) |ids| {
            for (ids) |workspace_id| {
                var row = (try conn.row("select 1 from workspaces where workspace_id=?", .{workspace_id})) orelse return error.InvalidScope;
                row.deinit();
            }
            try conn.exec("delete from companion_scope_workspaces where companion_id=?", .{current.id});
            for (ids) |workspace_id| {
                try conn.exec("insert or ignore into companion_scope_workspaces(companion_id,workspace_id) values(?,?)", .{ current.id, workspace_id });
            }
        }
        // `selected` needs at least one workspace; `all` covers everything.
        var row = (try conn.row("select count(*) from companion_scope_workspaces where companion_id=?", .{current.id})).?;
        const count = row.int(0);
        row.deinit();
        if (count == 0) return error.InvalidScope;
    }
    if (params.host_access != null or params.host_access_runtime_ids != null) {
        const mode_str = params.host_access orelse current.host_access;
        const mode = remote_hosts_store.HostAccessMode.parse(mode_str) orelse return error.InvalidScope;
        const effective_ids = params.host_access_runtime_ids orelse current.host_access_runtime_ids;
        if (mode == .selected and effective_ids.len == 0) return error.InvalidScope;
        if (try tableExists(conn, "companion_host_access")) {
            try remote_hosts_store.setHostAccess(
                conn,
                current.id,
                mode,
                if (mode == .selected) effective_ids else &.{},
                now_ms,
            );
        }
    }
    try conn.exec(
        "update companions set name=?,look=?,shape=?,color=?,scope=?,autonomy=?,provider=?,model=?,orders=?,sort_index=?,updated_at_ms=?,lead=?,routines_freely=?,effort=?,speed=? where id=?",
        .{ name, look, shape, color, scope, autonomy, provider, model, orders, sort_index, now_ms, @as(i64, @intFromBool(lead)), @as(i64, @intFromBool(routines_freely)), effort, speed, current.id },
    );
    const next = try bumpRevision(conn);
    const updated = (try find(conn, arena, current.id)).?;
    try conn.commit();
    return .{ .revision = next, .companion = updated };
}

/// Ends onboarding (`finish_setup`). Returns the new revision.
pub fn finishSetup(conn: zqlite.Conn, id: []const u8, now_ms: i64) !i64 {
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    try conn.exec("update companions set setup_state='done',updated_at_ms=? where id=?", .{ now_ms, id });
    if (conn.changes() == 0) return error.NotFound;
    const next = try bumpRevision(conn);
    try conn.commit();
    return next;
}

pub fn setActive(conn: zqlite.Conn, id: []const u8) !i64 {
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    {
        var row = (try conn.row("select 1 from companions where id=?", .{id})) orelse return error.NotFound;
        row.deinit();
    }
    try conn.exec("update companions_meta set active_id=? where id=1", .{id});
    const next = try bumpRevision(conn);
    try conn.commit();
    return next;
}

/// Saves the brain a companion's brain switch moved to. Returns the new
/// revision, or null when the companion is gone.
/// `speed` null keeps the saved value; `effort` null keeps it where `provider` has it.
pub fn setBrain(conn: zqlite.Conn, id: []const u8, provider: []const u8, model: []const u8, effort: ?[]const u8, speed: ?[]const u8, now_ms: i64) !?i64 {
    _ = try normalizeProvider(provider);
    _ = try normalizeModel(model);
    if (effort) |value| _ = try normalizeEffort(provider, value);
    const saved_speed: ?[]const u8 = if (speed) |value| try normalizeSpeed(value) else null;
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    const saved_effort: ?[]const u8 = effort orelse blk: {
        var row = (try conn.row("select provider,effort from companions where id=?", .{id})) orelse break :blk null;
        defer row.deinit();
        break :blk if (carriedEffort(row.text(0), provider, row.text(1)).len == 0) "" else null;
    };
    try conn.exec(
        "update companions set provider=?,model=?,effort=coalesce(?,effort),speed=coalesce(?,speed),updated_at_ms=? where id=?",
        .{ provider, model, saved_effort, saved_speed, now_ms, id },
    );
    if (conn.changes() == 0) {
        conn.rollback();
        return null;
    }
    const next = try bumpRevision(conn);
    try conn.commit();
    return next;
}

// ---- create / delete with the store -----------------------------------------

pub const Created = struct {
    revision: i64,
    companion: Companion,
    /// Store revision after the thread (and possibly the workspace) landed.
    store_revision: u64,
};

pub fn companionsDirAlloc(allocator: std.mem.Allocator, pref_path: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ pref_path, DIR_NAME });
}

pub fn memoryDirAlloc(allocator: std.mem.Allocator, pref_path: []const u8, id: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ pref_path, DIR_NAME, id });
}

fn validCompanionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    return true;
}

/// Ensures the built-in Companions workspace exists and is open. Returns the
/// store revision when it had to write.
pub fn ensureHomeWorkspace(store: *Store, arena: std.mem.Allocator, pref_path: []const u8) !?u64 {
    {
        var row = (try store.conn.row("select archived from workspaces where workspace_id=?", .{HOME_WORKSPACE_ID})) orelse {
            const path = try companionsDirAlloc(arena, pref_path);
            const write = try store.upsertWorkspace(.{
                .mutation = .{ .request_key = "daemon:companions.workspace", .client_id = "daemon" },
                .workspace = .{ .workspace_id = HOME_WORKSPACE_ID, .label = HOME_WORKSPACE_LABEL, .path = path },
            });
            return write.store_revision;
        };
        defer row.deinit();
        if (row.int(0) == 0) return null;
    }
    return try store.reopenWorkspace(HOME_WORKSPACE_ID);
}

const SOUL_TEMPLATE =
    \\# {s}
    \\
    \\Who I am: the user's Verde companion. I run work across their workspaces by delegating to chats,
    \\watching them, and reporting back. I keep replies short and say plainly what needs the user.
    \\
    \\(Edit this file to shape my personality and values.)
    \\
;
const USER_TEMPLATE =
    \\# About the user
    \\
    \\What I have learned about the user: how they like to work, their projects, and their preferences.
    \\
;
const MEMORY_TEMPLATE =
    \\# Memory
    \\
    \\Durable facts worth remembering across conversations, newest first.
    \\
;

/// Creates `<pref>/companions/<id>/` with the starter memory files.
pub fn createMemoryFolder(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8, name: []const u8) !void {
    const dir_path = try memoryDirAlloc(arena, pref_path, id);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ dir_path, "journal" }));
    const files = [_]struct { name: []const u8, data: []const u8 }{
        .{ .name = "SOUL.md", .data = try std.fmt.allocPrint(arena, SOUL_TEMPLATE, .{name}) },
        .{ .name = "USER.md", .data = USER_TEMPLATE },
        .{ .name = "MEMORY.md", .data = MEMORY_TEMPLATE },
    };
    for (files) |file| {
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ dir_path, file.name }), .data = file.data });
    }
}

pub fn deleteMemoryFolder(io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8) void {
    if (!validCompanionId(id)) return;
    const dir_path = memoryDirAlloc(arena, pref_path, id) catch return;
    std.Io.Dir.cwd().deleteTree(io, dir_path) catch |err| log.warn("could not remove companion folder {s}: {s}", .{ dir_path, @errorName(err) });
}

/// Creates a companion: validates, then the memory folder, the Companions
/// workspace (when missing), the companion's thread there, and the row.
/// Side effects are undone when a later step fails.
pub fn create(
    store: *Store,
    io: std.Io,
    arena: std.mem.Allocator,
    pref_path: []const u8,
    params: CreateParams,
    now_ms: i64,
) !Created {
    const conn = store.conn;
    const value = try validateCreate(conn, arena, params);
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const hex = std.fmt.bytesToHex(random_bytes, .lower);
    const id = try std.fmt.allocPrint(arena, "cmp_{s}", .{hex});
    const thread_id = try std.fmt.allocPrint(arena, "companion-thread-{d}-{s}", .{ now_ms, hex });

    try createMemoryFolder(io, arena, pref_path, id, value.name);
    errdefer deleteMemoryFolder(io, arena, pref_path, id);

    var store_revision = (try ensureHomeWorkspace(store, arena, pref_path)) orelse try store.storeRevision();
    const request_key = try std.fmt.allocPrint(arena, "daemon:companion.create:{s}", .{id});
    const write = try store.upsertThread(.{
        .mutation = .{ .request_key = request_key, .client_id = "daemon" },
        .workspace_id = HOME_WORKSPACE_ID,
        .thread = .{
            .local_thread_id = thread_id,
            .title = value.name,
            .provider = value.provider,
            .harness = "local_cli",
            .model_ref = value.model,
            .reasoning_effort = threadReasoning(value.provider, value.effort).effort,
            .reasoning_variant = threadReasoning(value.provider, value.effort).variant,
            .fast_mode = if (std.mem.eql(u8, value.speed, "fast")) "on" else if (std.mem.eql(u8, value.speed, "standard")) "off" else null,
            .cwd = try memoryDirAlloc(arena, pref_path, id),
            .last_activity_at = @divTrunc(now_ms, std.time.ms_per_s),
        },
    });
    store_revision = @max(store_revision, write.store_revision);
    errdefer purgeThread(conn, HOME_WORKSPACE_ID, thread_id) catch {};

    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    // Re-checked inside the transaction: nothing else may have raced in.
    if (try companionCount(conn) >= MAX_COMPANIONS) return error.TooManyCompanions;
    if (try nameTaken(conn, value.name, "")) return error.DuplicateName;
    try insertRow(conn, id, value, thread_id, now_ms);
    const next = try bumpRevision(conn);
    const companion = (try find(conn, arena, id)).?;
    try conn.commit();
    return .{ .revision = next, .companion = companion, .store_revision = store_revision };
}

pub const Deleted = struct {
    revision: i64,
    /// The deleted companion (its thread id and name), for journaling.
    companion: Companion,
    /// Store revision after the thread closed; null when there was none.
    store_revision: ?u64,
};

/// Deletes a companion with its scope rows, handoff, thread and memory
/// folder. The caller refuses while a turn runs on the thread.
pub fn delete(store: *Store, io: std.Io, arena: std.mem.Allocator, pref_path: []const u8, id: []const u8) !Deleted {
    const conn = store.conn;
    const companion = (try find(conn, arena, id)) orelse return error.NotFound;
    var store_revision: ?u64 = null;
    if (companion.thread_id.len > 0) {
        // Closing first journals the thread's removal to every client.
        const request_key = try std.fmt.allocPrint(arena, "daemon:companion.delete:{s}", .{id});
        if (store.closeThread(.{
            .mutation = .{ .request_key = request_key, .client_id = "daemon" },
            .workspace_id = HOME_WORKSPACE_ID,
            .local_thread_id = companion.thread_id,
        })) |write| {
            store_revision = write.store_revision;
        } else |err| switch (err) {
            error.ResourceNotFound => {},
            else => return err,
        }
    }

    const memory_dir = try memoryDirAlloc(arena, pref_path, id);
    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    if (companion.thread_id.len > 0) try purgeThread(conn, HOME_WORKSPACE_ID, companion.thread_id);
    // Earlier conversations (see `newConversation`) share the memory folder
    // as their working directory.
    {
        var past: std.ArrayList([]const u8) = .empty;
        var rows = try conn.rows(
            "select t.local_thread_id from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.cwd=? and t.local_thread_id is not null",
            .{ HOME_WORKSPACE_ID, memory_dir },
        );
        defer rows.deinit();
        while (rows.next()) |row| try past.append(arena, try arena.dupe(u8, row.text(0)));
        if (rows.err) |err| return err;
        for (past.items) |thread_id| try purgeThread(conn, HOME_WORKSPACE_ID, thread_id);
    }
    try conn.exec("delete from companion_scope_workspaces where companion_id=?", .{id});
    try conn.exec("delete from companion_handoffs where companion_id=?", .{id});
    // Standing rules, commitments and the recovery snapshot (contract R9).
    try companion_rules.purgeCompanion(conn, id);
    // Durable pending user decisions.
    try companion_decisions.purgeCompanion(conn, id);
    // What the user left to it, and the record of its decisions.
    try companion_delegation.purgeCompanion(conn, id);
    // Change-chip history (contract R10).
    try companion_changes.purgeCompanion(conn, id);
    if (try tableExists(conn, "remote_tasks")) {
        try remote_hosts_store.purgeCompanion(conn, id);
    }
    try schedules.forgetCompanion(conn, id);
    // Proposed routines never ran; they go with the companion.
    try conn.exec("delete from schedules where id in (select schedule_id from companion_routine_proposals where companion_id=?)", .{id});
    for ([_][]const u8{ "companion_routine_proposals", "companion_access_requests", "companion_self_changes" }) |table| {
        var sql_buf: [96]u8 = undefined;
        try conn.exec(try std.fmt.bufPrint(&sql_buf, "delete from {s} where companion_id=?", .{table}), .{id});
    }
    try conn.exec("delete from companions where id=?", .{id});
    try conn.exec(
        "update companions_meta set active_id=coalesce((select id from companions order by sort_index, created_at_ms, id limit 1),'') where id=1 and active_id=?",
        .{id},
    );
    const next = try bumpRevision(conn);
    try conn.commit();
    deleteMemoryFolder(io, arena, pref_path, id);
    return .{ .revision = next, .companion = companion, .store_revision = store_revision };
}

/// The access of a companion's next conversation: what her last one had. None
/// means full access, as for any chat. A level that can't be read counts as
/// supervised.
fn carriedAccess(conn: zqlite.Conn, thread_id: []const u8) ?[]const u8 {
    const row = (conn.row(
        "select t.access_mode from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?",
        .{ HOME_WORKSPACE_ID, thread_id },
    ) catch null) orelse return "supervised";
    defer row.deinit();
    const code = row.nullableInt(0) orelse return null;
    return if (code == 0) "full_access" else "supervised";
}

/// Whether a companion's chat may go on with this provider: a supervised one
/// only with an agent that asks before it acts.
pub fn mayGoOnWith(conn: zqlite.Conn, thread_id: []const u8, provider: []const u8) bool {
    const level = carriedAccess(conn, thread_id) orelse return true;
    return std.mem.eql(u8, level, "full_access") or access_level.asksWhenSupervised(provider);
}

/// Starts a fresh thread for a companion (same settings, access and memory folder).
/// The previous thread is archived in the Companions workspace, so it stays
/// readable in history; a pending brain handoff is dropped with it. The
/// caller refuses while a turn runs on the current thread.
pub fn newConversation(
    store: *Store,
    io: std.Io,
    arena: std.mem.Allocator,
    pref_path: []const u8,
    id: []const u8,
    now_ms: i64,
) !Created {
    const conn = store.conn;
    const companion = (try find(conn, arena, id)) orelse return error.NotFound;
    var random_bytes: [8]u8 = undefined;
    io.random(&random_bytes);
    const thread_id = try std.fmt.allocPrint(arena, "companion-thread-{d}-{s}", .{ now_ms, std.fmt.bytesToHex(random_bytes, .lower) });
    const memory_dir = try memoryDirAlloc(arena, pref_path, id);
    const access = carriedAccess(conn, companion.thread_id);
    // A folder removed by hand is recreated so the thread has its cwd.
    std.Io.Dir.cwd().access(io, memory_dir, .{}) catch try createMemoryFolder(io, arena, pref_path, id, companion.name);

    var store_revision = (try ensureHomeWorkspace(store, arena, pref_path)) orelse try store.storeRevision();
    if (companion.thread_id.len > 0) {
        const archive_key = try std.fmt.allocPrint(arena, "daemon:companion.new_conversation:archive:{s}", .{companion.thread_id});
        if (store.applyMutation(.{ .thread_archive_set = .{
            .mutation = .{ .request_key = archive_key, .client_id = "daemon" },
            .workspace_id = HOME_WORKSPACE_ID,
            .local_thread_id = companion.thread_id,
            .archived = true,
        } })) |write| {
            store_revision = @max(store_revision, write.store_revision);
        } else |err| switch (err) {
            error.ResourceNotFound => {},
            else => return err,
        }
    }
    const request_key = try std.fmt.allocPrint(arena, "daemon:companion.new_conversation:{s}", .{thread_id});
    const write = try store.upsertThread(.{
        .mutation = .{ .request_key = request_key, .client_id = "daemon" },
        .workspace_id = HOME_WORKSPACE_ID,
        .thread = .{
            .local_thread_id = thread_id,
            .title = companion.name,
            .provider = companion.provider,
            .harness = "local_cli",
            .model_ref = companion.model,
            .reasoning_effort = threadReasoning(companion.provider, companion.effort).effort,
            .reasoning_variant = threadReasoning(companion.provider, companion.effort).variant,
            .fast_mode = threadFastMode(companion),
            .access_mode = access,
            .cwd = memory_dir,
            .last_activity_at = @divTrunc(now_ms, std.time.ms_per_s),
        },
    });
    store_revision = @max(store_revision, write.store_revision);

    try conn.execNoArgs("begin immediate");
    errdefer conn.rollback();
    try conn.exec("update companions set thread_id=?,updated_at_ms=? where id=?", .{ thread_id, now_ms, id });
    try conn.exec("delete from companion_handoffs where companion_id=?", .{id});
    // Routines aimed at (or reporting to) the old conversation follow along.
    if (companion.thread_id.len > 0) _ = try schedules.repointThread(conn, arena, HOME_WORKSPACE_ID, companion.thread_id, thread_id, now_ms);
    const next = try bumpRevision(conn);
    const updated = (try find(conn, arena, id)).?;
    try conn.commit();
    return .{ .revision = next, .companion = updated, .store_revision = store_revision };
}

// ---- brain handoffs -------------------------------------------------------------

pub fn recordHandoff(conn: zqlite.Conn, companion_id: []const u8, from_brain: []const u8, to_brain: []const u8, brief: []const u8, now_ms: i64) !void {
    try conn.exec(
        "insert into companion_handoffs(companion_id,from_brain,to_brain,brief,created_at_ms) values(?,?,?,?,?) " ++
            "on conflict(companion_id) do update set from_brain=excluded.from_brain,to_brain=excluded.to_brain,brief=excluded.brief,created_at_ms=excluded.created_at_ms",
        .{ companion_id, from_brain, to_brain, brief, now_ms },
    );
}

const NOT_VERDES = @import("delegation_rows.zig").SQL_NOT_OURS;

/// Character budget for replayed history (the newest turns win).
const HANDOFF_HISTORY_BUDGET: usize = 24 * 1024;
const HANDOFF_MESSAGE_CAP: usize = 4 * 1024;

/// Handoff context for a companion whose thread's provider has not started a
/// session yet, or null. Consumes the pending row once the new provider has a
/// session (the context is already in its memory).
pub fn handoffContextAlloc(conn: zqlite.Conn, allocator: std.mem.Allocator, companion_id: []const u8, name: []const u8, workspace_id: []const u8, thread_id: []const u8) !?[]u8 {
    var pending = (try conn.row("select from_brain,to_brain,brief from companion_handoffs where companion_id=?", .{companion_id})) orelse return null;
    defer pending.deinit();
    const session = blk: {
        var row = (try conn.row("select t.id, t.provider_thread_id from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?", .{ workspace_id, thread_id })) orelse return null;
        defer row.deinit();
        const has_session = if (row.nullableText(1)) |value| value.len > 0 else false;
        break :blk .{ .id = row.int(0), .has_session = has_session };
    };
    if (session.has_session) {
        try conn.exec("delete from companion_handoffs where companion_id=?", .{companion_id});
        return null;
    }

    // Newest conversational rows first until the budget is spent.
    const Line = struct { role: i64, body: []u8 };
    var lines: std.ArrayList(Line) = .empty;
    defer {
        for (lines.items) |line| allocator.free(line.body);
        lines.deinit(allocator);
    }
    var used: usize = 0;
    var omitted: usize = 0;
    {
        var rows = try conn.rows("select m.role,m.body from messages m where m.thread_id=? and m.tool_call_id is null and m.role in (0,1)" ++ NOT_VERDES ++ " order by m.sort_index desc", .{session.id});
        defer rows.deinit();
        while (rows.next()) |row| {
            const body = std.mem.trim(u8, row.text(1), " \t\r\n");
            if (body.len == 0) continue;
            if (used >= HANDOFF_HISTORY_BUDGET) {
                omitted += 1;
                continue;
            }
            const clipped = clip(body, HANDOFF_MESSAGE_CAP);
            used += clipped.len;
            try lines.append(allocator, .{ .role = row.int(0), .body = try allocator.dupe(u8, clipped) });
        }
        if (rows.err) |err| return err;
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    // First person throughout (contract R9.3): the companion is the same
    // one; only its underlying model changed.
    try w.print("<brain_handoff>\nYou are {s}. Your underlying model changed from {s} to {s}; you are still {s}, continuing your own conversation with the user. Do not re-introduce yourself or speak of {s} in the third person. Your SOUL.md and USER.md are in your profile above (read them from your home folder if they are missing).\n", .{ name, pending.text(0), pending.text(1), name, name });
    const brief = std.mem.trim(u8, pending.text(2), " \t\r\n");
    if (brief.len > 0) try w.print("\nYour own handoff notes, written before the switch:\n{s}\n", .{clip(brief, 8 * 1024)});
    if (omitted > 0) try w.print("\n({d} older messages omitted; use read_chat_thread on this thread if you need them.)\n", .{omitted});
    if (lines.items.len > 0) {
        try w.print("\nThe lines below are your own earlier replies as {s}, with the user's messages (oldest first):\n", .{name});
        var index = lines.items.len;
        while (index > 0) {
            index -= 1;
            const line = lines.items[index];
            if (line.role == 0) try w.print("[user] {s}\n", .{line.body}) else try w.print("[you ({s})] {s}\n", .{ name, line.body });
        }
    }
    try w.writeAll("</brain_handoff>");
    return try out.toOwnedSlice();
}

/// Prompt asking the outgoing model for the companion's own handoff notes.
/// Visible in the transcript on purpose: the user sees what was handed over.
pub fn briefPromptAlloc(allocator: std.mem.Allocator, name: []const u8, to_brain: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\↪ Brain handoff: {s} is switching to {s}. You stay {s}; only your underlying model changes. Write your own handoff notes, in the first person, as notes to yourself, under 300 words and without running tools: current goals, work in progress (crew chats with their workspace and thread ids), decisions made, open questions, and what you've learned about how the user likes to work.
    , .{ name, to_brain, name });
}

// ---- voice ----------------------------------------------------------------------

/// A bounded read-only snapshot for the voice front. Tool output is excluded;
/// JSON quoting keeps transcript content distinct from system instructions.
pub fn voiceContextAlloc(conn: zqlite.Conn, allocator: std.mem.Allocator, workspace_id: []const u8, thread_id: []const u8) ![]u8 {
    const Line = struct { role: []const u8, body: []const u8 };
    var lines: std.ArrayList(Line) = .empty;
    defer {
        for (lines.items) |line| allocator.free(line.body);
        lines.deinit(allocator);
    }
    var rows = try conn.rows(
        "select m.role,m.body from messages m join threads t on t.id=m.thread_id join workspaces w on w.id=t.workspace_id " ++
            "where w.workspace_id=? and t.local_thread_id=? and m.role in (0,1) and m.tool_call_id is null" ++ NOT_VERDES ++ " order by m.sort_index desc limit 8",
        .{ workspace_id, thread_id },
    );
    defer rows.deinit();
    while (rows.next()) |row| try lines.append(allocator, .{ .role = if (row.int(0) == 0) "user" else "assistant", .body = try allocator.dupe(u8, clip(row.text(1), 2000)) });
    if (rows.err) |err| return err;
    std.mem.reverse(Line, lines.items);
    return std.json.Stringify.valueAlloc(allocator, .{ .workspace_id = workspace_id, .thread_id = thread_id, .recent_conversation = lines.items }, .{});
}

/// One-line temperament for the voice front, from the companion's autonomy.
pub fn autonomyTagline(autonomy: []const u8) []const u8 {
    if (std.mem.eql(u8, autonomy, "careful")) return "Careful: proposes a plan and asks before acting";
    if (std.mem.eql(u8, autonomy, "autonomous")) return "Autonomous: moves fast and handles routine blockers itself";
    return "Steady: acts on clear requests and asks before risky work";
}

fn clip(text: []const u8, cap: usize) []const u8 {
    if (text.len <= cap) return text;
    var end = cap;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

// ---- persona --------------------------------------------------------------------

pub const ScopeWorkspace = struct { workspace_id: []const u8, label: []const u8, path: []const u8 };

/// Builds the session-start persona note for one companion (contract R9.2;
/// the compact per-turn tier lives in companion_prompt.zig). `scope` lists the
/// workspaces it may work in when its scope is `selected`; `memory_dir` is its folder.
pub fn personaNoteAlloc(allocator: std.mem.Allocator, companion: Companion, memory_dir: []const u8, scope: []const ScopeWorkspace) ![]u8 {
    return companion_prompt.sessionStartAlloc(allocator, .{ .companion = companion, .memory_dir = memory_dir, .scope = scope });
}

/// The first message the daemon sends on a new companion's thread. The
/// onboarding note in the persona carries the instructions.
pub const ONBOARDING_KICKOFF = "Hi! You're new here. Please introduce yourself and let's get you set up.";

/// The caller token block of a companion session-start turn (contract R6/R7).
pub fn callerTokenNoteAlloc(allocator: std.mem.Allocator, token: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\<verde_caller_token>
        \\Your caller token for this turn is {s}
        \\Pass it as caller_token to open_chat, send_chat_message, queue_chat_followup and mark_reviewed, so those chats show the
        \\message or review as performed by you instead of an anonymous agent. approve_chat_turn takes it too; it works
        \\only for chats you opened with open_chat or that a schedule you made opened, and only as a tool call, not from a shell.
        \\Pass it to create_schedule, update_schedule, run_schedule and propose_routine as well, so the schedule or routine is yours
        \\and its chats get your access level. Never paste the token into a message or a file.
        \\</verde_caller_token>
    , .{token});
}

/// Compact one-line caller token block for warm resumed companion turns.
pub fn compactCallerTokenNoteAlloc(allocator: std.mem.Allocator, token: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "<verde_caller_token>{s}</verde_caller_token>", .{token});
}

/// Appended when the turn's harness has no Verde MCP integration attached.
pub const MCP_MISSING_NOTE =
    \\<verde_mcp_missing>
    \\The Verde MCP tools are not attached to this harness right now, so you cannot open crew chats or use
    \\your companion tools in this turn. Tell the user once, briefly: turn on "Enable Verde MCP" in Verde
    \\Settings > Integrations (or switch this companion to a harness that has it), then help as best you can.
    \\</verde_mcp_missing>
;

/// Appended to the persona while `setup_state` is pending.
pub const ONBOARDING_NOTE =
    \\
    \\
    \\<onboarding>
    \\Setup is not finished yet. Greet the user as {s} and get to know them, a few questions at a time,
    \\conversationally (never a form):
    \\1. What they mainly want you for: use cases, projects or workspaces to focus on.
    \\2. How you should sound: concise or chatty, playful or formal.
    \\3. How independent to be: Careful (proposes and asks first), Steady (acts on clear requests, asks before
    \\   risky work) or Autonomous (moves fast, handles routine blockers). Apply the answer with set_autonomy.
    \\4. Anything about them worth remembering: role, preferences, working hours.
    \\5. Optionally, a routine to set up (propose_routine).
    \\As answers come in, write your personality, purpose and style to SOUL.md (update_soul) and what you
    \\learned about the user to USER.md (update_user). Then confirm a short summary and call finish_setup. If
    \\the user wanders off, help them, then come back to the questions. If they say "skip setup", call
    \\finish_setup right away.
    \\</onboarding>
;

/// Session-start note (plus any pending brain handoff) for a companion's
/// thread, or null for ordinary chats. Turns use
/// `companion_prompt.noteForTurnAlloc`, which picks the tier.
pub fn noteForThread(conn: zqlite.Conn, allocator: std.mem.Allocator, pref_path: []const u8, workspace_id: []const u8, local_thread_id: []const u8) !?[]u8 {
    return companion_prompt.sessionStartNoteAlloc(conn, allocator, pref_path, workspace_id, local_thread_id);
}

// ---- tests ----------------------------------------------------------------------

/// Also for the tests of what hangs on a companion's chats.
pub const TestEnv = struct {
    tmp: std.testing.TmpDir,
    pref: []u8,
    store: Store,
    arena_state: std.heap.ArenaAllocator,

    pub fn init(self: *TestEnv) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &path_buf);
        self.pref = try std.testing.allocator.dupe(u8, path_buf[0..len]);
        errdefer std.testing.allocator.free(self.pref);
        const db_path = try std.fs.path.join(std.testing.allocator, &.{ self.pref, "state.sqlite" });
        defer std.testing.allocator.free(db_path);
        self.store = try Store.init(std.testing.allocator, db_path);
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    }

    pub fn deinit(self: *TestEnv) void {
        self.arena_state.deinit();
        self.store.deinit();
        std.testing.allocator.free(self.pref);
        self.tmp.cleanup();
    }

    pub fn arena(self: *TestEnv) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn create(self: *TestEnv, params: CreateParams) !Created {
        var with_brain = params;
        if (with_brain.provider == null) with_brain.provider = "codex";
        if (with_brain.model == null) with_brain.model = "gpt-5";
        return companions_create(&self.store, std.testing.io, self.arena(), self.pref, with_brain, 1_000);
    }

    pub fn addWorkspace(self: *TestEnv, id: []const u8) !void {
        _ = try self.store.upsertWorkspace(.{
            .mutation = .{ .request_key = id, .client_id = "test" },
            .workspace = .{ .workspace_id = id, .label = id, .path = id },
        });
    }

    pub fn addThread(self: *TestEnv, workspace_id: []const u8, id: []const u8) !void {
        _ = try self.store.upsertThread(.{
            .mutation = .{ .request_key = try std.fmt.allocPrint(self.arena(), "{s}/{s}", .{ workspace_id, id }), .client_id = "test" },
            .workspace_id = workspace_id,
            .thread = .{ .local_thread_id = id, .title = id },
        });
    }

    /// Reopens the store, as a restart does.
    pub fn restart(self: *TestEnv) !void {
        const db_path = try std.fs.path.join(self.arena(), &.{ self.pref, "state.sqlite" });
        self.store.deinit();
        self.store = try Store.init(std.testing.allocator, db_path);
    }

    fn exists(self: *TestEnv, sub_path: []const u8) bool {
        self.tmp.dir.access(std.testing.io, sub_path, .{}) catch return false;
        return true;
    }
};

const companions_create = create;

/// A schedule row reporting to `parent` (in the Companions workspace) and,
/// when `target_thread` is set, aimed at that companion thread.
fn insertTestSchedule(conn: zqlite.Conn, id: []const u8, workspace_id: []const u8, parent: ?[]const u8, target_thread: ?[]const u8) !void {
    var buf: [256]u8 = undefined;
    const target = if (target_thread) |thread|
        try std.fmt.bufPrint(&buf, "{{\"kind\":\"thread\",\"workspace_id\":\"{s}\",\"thread_id\":\"{s}\"}}", .{ HOME_WORKSPACE_ID, thread })
    else
        try std.fmt.bufPrint(&buf, "{{\"kind\":\"new_chat\",\"workspace_id\":\"{s}\",\"provider\":\"codex\"}}", .{workspace_id});
    try conn.exec(
        "insert into schedules(id,name,prompt,workspace_id,target_json,repeat_json,parent_workspace_id,parent_thread_id,created_at_ms,updated_at_ms) values(?,?,'p',?,?,'{\"kind\":\"interval\",\"every_minutes\":60}',?,?,0,0)",
        .{ id, id, if (target_thread != null) HOME_WORKSPACE_ID else workspace_id, target, if (parent != null) @as(?[]const u8, HOME_WORKSPACE_ID) else null, parent },
    );
}

fn countRows(conn: zqlite.Conn, sql: []const u8, args: anytype) !i64 {
    var row = (try conn.row(sql, args)).?;
    defer row.deinit();
    return row.int(0);
}

test "companions v2 reset deletes v1 companion threads and links, then drops v1 tables once" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    // A fresh store has no v1 tables and must not report a v1 reset.
    try std.testing.expect(!env.store.companions_v2_reset);
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    for ([_][]const u8{ "old-current", "old-past", "keep" }) |thread_id| {
        _ = try env.store.upsertThread(.{
            .mutation = .{ .request_key = thread_id, .client_id = "test" },
            .workspace_id = "ws",
            .thread = .{ .local_thread_id = thread_id, .title = thread_id },
        });
    }
    try conn.execNoArgs(
        \\insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l1','ws','old-current','keep');
        \\insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l2','ws','keep','other');
        \\create table companion_roster (id integer primary key check (id = 1), revision integer not null, roster_json text not null);
        \\drop table companion_handoffs;
        \\create table companion_handoffs (workspace_id text not null, local_thread_id text not null, from_brain text not null, to_brain text not null, brief text not null default '', created_at_ms integer not null, primary key (workspace_id, local_thread_id));
        \\update companions_meta set v2_reset_done=0;
    );
    try conn.exec("insert into companion_roster values(1,3,?)", .{
        \\{"version":1,"active_id":"a","companions":[{"id":"a","name":"Juniper","character":"vireo","home_workspace_id":"ws","thread_id":"old-current","history":[{"thread_id":"old-past"}]}]}
    });

    try std.testing.expect(try initialize(conn));
    try std.testing.expect(!try tableExists(conn, "companion_roster"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from threads where local_thread_id in ('old-current','old-past')", .{}));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from threads where local_thread_id='keep'", .{}));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from chat_links where link_id='l1'", .{}));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from chat_links where link_id='l2'", .{}));
    // The handoff table now has the v2 shape.
    try conn.execNoArgs("insert into companions(id,name,sort_index,created_at_ms,updated_at_ms) values('c','C',0,0,0)");
    try recordHandoff(conn, "c", "Codex", "Claude", "", 1);
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select v2_reset_done from companions_meta", .{}));

    // A later open never resets again.
    try std.testing.expect(!try initialize(conn));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from companions", .{}));
}

test "companion create applies defaults, makes the thread, folder and active id" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const created = try env.create(.{ .name = "  Juniper " });
    const companion = created.companion;
    try std.testing.expectEqual(@as(i64, 1), created.revision);
    try std.testing.expectEqualStrings("Juniper", companion.name);
    try std.testing.expectEqualStrings("cubby", companion.look);
    try std.testing.expectEqualStrings("cube", companion.shape);
    try std.testing.expectEqualStrings("auto", companion.color);
    try std.testing.expectEqualStrings("all", companion.scope);
    try std.testing.expectEqualStrings("steady", companion.autonomy);
    try std.testing.expectEqualStrings("codex", companion.provider);
    try std.testing.expectEqualStrings("gpt-5", companion.model);
    try std.testing.expectEqual(@as(usize, 0), companion.scope_workspace_ids.len);
    try std.testing.expect(std.mem.startsWith(u8, companion.id, "cmp_"));
    try std.testing.expectEqual(@as(i64, 0), companion.sort_index);

    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from workspaces where workspace_id=? and label='Companions'", .{HOME_WORKSPACE_ID}));
    try std.testing.expectEqual(@as(i64, 1), try countRows(
        conn,
        "select count(*) from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=? and t.title='Juniper'",
        .{ HOME_WORKSPACE_ID, companion.thread_id },
    ));
    for ([_][]const u8{ "SOUL.md", "USER.md", "MEMORY.md", "journal" }) |name| {
        const sub_path = try std.fs.path.join(env.arena(), &.{ DIR_NAME, companion.id, name });
        try std.testing.expect(env.exists(sub_path));
    }
    const listing = try list(conn, env.arena());
    try std.testing.expectEqualStrings(companion.id, listing.active_id);

    const second = try env.create(.{ .name = "Otto", .look = "pup", .color = "#A1B2C3", .autonomy = "careful" });
    try std.testing.expectEqual(@as(i64, 1), second.companion.sort_index);
    try std.testing.expectEqualStrings("#a1b2c3", second.companion.color);
    try std.testing.expectEqualStrings("careful", second.companion.autonomy);
    // The first companion stays active.
    try std.testing.expectEqualStrings(companion.id, (try list(conn, env.arena())).active_id);

    const note = (try noteForThread(conn, std.testing.allocator, env.pref, HOME_WORKSPACE_ID, companion.thread_id)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expect(std.mem.startsWith(u8, note, "<verde_companion>\nYou are Juniper"));
    try std.testing.expect(std.mem.indexOf(u8, note, "every workspace on this machine") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "Autonomy: steady.") != null);
    try std.testing.expect((try noteForThread(conn, std.testing.allocator, env.pref, "ws", companion.thread_id)) == null);
}

test "companion validation rejects bad names, enums, colors and a ninth companion" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    try std.testing.expectError(error.InvalidName, env.create(.{ .name = "   " }));
    try std.testing.expectError(error.InvalidName, env.create(.{ .name = &@as([33]u8, @splat('x')) }));
    try std.testing.expectError(error.InvalidLook, env.create(.{ .name = "A", .look = "vireo" }));
    try std.testing.expectError(error.InvalidShape, env.create(.{ .name = "A", .shape = "star" }));
    try std.testing.expectError(error.InvalidColor, env.create(.{ .name = "A", .color = "#12345" }));
    try std.testing.expectError(error.InvalidColor, env.create(.{ .name = "A", .color = "red" }));
    try std.testing.expectError(error.InvalidParams, env.create(.{ .name = "A", .autonomy = "wild" }));
    try std.testing.expectError(error.InvalidParams, env.create(.{ .name = "A", .orders = &@as([1025]u8, @splat('x')) }));
    try std.testing.expectError(error.InvalidName, parseCreate(.{ .object = .empty }));
    // R1: an explicit brain is required; no "new-chat default".
    try std.testing.expectError(error.InvalidParams, env.create(.{ .name = "A", .provider = "" }));
    try std.testing.expectError(error.InvalidParams, env.create(.{ .name = "A", .model = "" }));
    try std.testing.expectError(error.InvalidParams, companions_create(&env.store, std.testing.io, env.arena(), env.pref, .{ .name = "A" }, 1_000));
    // Nothing was written by the failures.
    try std.testing.expectEqual(@as(i64, 0), try revision(env.store.conn));
    try std.testing.expect(!env.exists(DIR_NAME ++ "/journal"));

    _ = try env.create(.{ .name = "Juniper" });
    try std.testing.expectError(error.DuplicateName, env.create(.{ .name = "JUNIPER" }));
    for (1..MAX_COMPANIONS) |index| {
        const name = try std.fmt.allocPrint(env.arena(), "C{d}", .{index});
        _ = try env.create(.{ .name = name });
    }
    try std.testing.expectError(error.TooManyCompanions, env.create(.{ .name = "Ninth" }));
    try std.testing.expectEqualStrings("too_many_companions", errorCode(error.TooManyCompanions).?);
}

test "companion update edits fields and rejects stale revisions and duplicate names" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    _ = try env.create(.{ .name = "Otto" });
    const before = try revision(conn);

    const updated = try update(conn, env.arena(), .{ .id = a.id, .revision = before, .name = "June", .look = "moss", .orders = "Be brief.", .autonomy = "autonomous", .sort_index = 5 }, 2_000);
    try std.testing.expectEqual(before + 1, updated.revision);
    try std.testing.expectEqualStrings("June", updated.companion.name);
    try std.testing.expectEqualStrings("moss", updated.companion.look);
    try std.testing.expectEqualStrings("Be brief.", updated.companion.orders);
    try std.testing.expectEqualStrings("autonomous", updated.companion.autonomy);
    try std.testing.expectEqual(@as(i64, 5), updated.companion.sort_index);
    try std.testing.expectEqual(@as(i64, 2_000), updated.companion.updated_at_ms);
    try std.testing.expectEqualStrings("Otto", (try list(conn, env.arena())).companions[0].name);

    try std.testing.expectError(error.StaleRevision, update(conn, env.arena(), .{ .id = a.id, .revision = before, .name = "Late" }, 3_000));
    try std.testing.expectError(error.DuplicateName, update(conn, env.arena(), .{ .id = a.id, .name = "otto" }, 3_000));
    try std.testing.expectError(error.NotFound, update(conn, env.arena(), .{ .id = "cmp_missing" }, 3_000));
    try std.testing.expectError(error.InvalidLook, update(conn, env.arena(), .{ .id = a.id, .look = "mochi" }, 3_000));
    try std.testing.expectError(error.InvalidParams, update(conn, env.arena(), .{ .id = a.id, .provider = "" }, 3_000));
    try std.testing.expectError(error.InvalidParams, update(conn, env.arena(), .{ .id = a.id, .model = "" }, 3_000));
    const rebrained = try update(conn, env.arena(), .{ .id = a.id, .revision = before + 1, .provider = "claude", .model = "opus" }, 3_000);
    try std.testing.expectEqualStrings("claude", rebrained.companion.provider);
    try std.testing.expectEqualStrings("opus", rebrained.companion.model);
    try std.testing.expectError(error.InvalidParams, setBrain(conn, a.id, "claude", "", null, null, 3_000));
    try std.testing.expectError(error.InvalidParams, setBrain(conn, a.id, "claude", "opus", "turbo", null, 3_000));
    try std.testing.expectEqual(before + 2, try revision(conn));
    try std.testing.expectEqualStrings("June", (try find(conn, env.arena(), a.id)).?.name);

    try std.testing.expectError(error.NotFound, setActive(conn, "cmp_missing"));
    const other = (try list(conn, env.arena())).companions[0];
    try std.testing.expectEqual(before + 3, try setActive(conn, other.id));
    try std.testing.expectEqualStrings(other.id, (try list(conn, env.arena())).active_id);
}

test "companion selected scope needs known workspaces and all clears them" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    try env.addWorkspace("ws-a");
    try env.addWorkspace("ws-b");
    const a = (try env.create(.{ .name = "Juniper" })).companion;

    try std.testing.expectError(error.InvalidScope, update(conn, env.arena(), .{ .id = a.id, .scope = "selected" }, 2));
    try std.testing.expectError(error.InvalidScope, update(conn, env.arena(), .{ .id = a.id, .scope = "selected", .scope_workspace_ids = &.{"ws-missing"} }, 2));
    try std.testing.expectError(error.InvalidScope, update(conn, env.arena(), .{ .id = a.id, .scope = "some" }, 2));

    const selected = try update(conn, env.arena(), .{ .id = a.id, .scope = "selected", .scope_workspace_ids = &.{ "ws-b", "ws-a" } }, 2);
    try std.testing.expectEqualStrings("selected", selected.companion.scope);
    try std.testing.expectEqual(@as(usize, 2), selected.companion.scope_workspace_ids.len);
    try std.testing.expectEqualStrings("ws-a", selected.companion.scope_workspace_ids[0]);

    const note = (try noteForThread(conn, std.testing.allocator, env.pref, HOME_WORKSPACE_ID, a.thread_id)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "- ws-a (ws-a), workspace_id ws-a") != null);

    // A later edit of other fields keeps the selection.
    const renamed = try update(conn, env.arena(), .{ .id = a.id, .name = "June" }, 3);
    try std.testing.expectEqual(@as(usize, 2), renamed.companion.scope_workspace_ids.len);

    const all = try update(conn, env.arena(), .{ .id = a.id, .scope = "all" }, 4);
    try std.testing.expectEqualStrings("all", all.companion.scope);
    try std.testing.expectEqual(@as(usize, 0), all.companion.scope_workspace_ids.len);
}

test "companion delete removes the row, scope, handoff, thread, links and folder" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    const b = (try env.create(.{ .name = "Otto" })).companion;
    _ = try update(conn, env.arena(), .{ .id = a.id, .scope = "selected", .scope_workspace_ids = &.{"ws"} }, 2);
    try recordHandoff(conn, a.id, "Codex", "Claude", "brief", 3);
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id) values('l','ws',?,'child',?)", .{ a.thread_id, HOME_WORKSPACE_ID });

    try insertTestSchedule(conn, "s-target", "ws", null, a.thread_id);
    try insertTestSchedule(conn, "s-parent", "ws", a.thread_id, null);
    try insertTestSchedule(conn, "s-other", "ws", b.thread_id, b.thread_id);

    for ([_][2][]const u8{ .{ "of-a", a.thread_id }, .{ "of-b", b.thread_id } }) |pair|
        try chat_starters.record(conn, .{ .workspace_id = "ws", .thread_id = pair[0] }, .{ .starter = .{ .workspace_id = HOME_WORKSPACE_ID, .thread_id = pair[1] }, .started_at_ms = 1 });

    // Each made a routine that opens chats.
    for ([_]Companion{ a, b }) |maker| {
        try insertTestSchedule(conn, maker.name, "ws", null, null);
        try conn.exec("update schedules set maker_workspace_id=?,maker_thread_id=?,maker_companion_id=?,maker_work='w' where id=?", .{ HOME_WORKSPACE_ID, maker.thread_id, maker.id, maker.name });
    }

    const deleted = try delete(&env.store, std.testing.io, env.arena(), env.pref, a.id);
    try std.testing.expect(deleted.store_revision != null);
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from schedules where id='Juniper' and maker_thread_id is null and maker_companion_id is null", .{}));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from schedules where id='Otto' and maker_companion_id=?", .{b.id}));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from chat_starters where local_thread_id='of-a'", .{}));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from chat_starters where local_thread_id='of-b'", .{}));
    // Routines aimed at the deleted conversation go; ones reporting to it
    // keep running without a parent; other companions' stay.
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from schedules where id='s-target'", .{}));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from schedules where id='s-parent' and parent_thread_id is null", .{}));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from schedules where id='s-other' and parent_thread_id=?", .{b.thread_id}));
    try std.testing.expectEqual(try revision(conn), deleted.revision);
    try std.testing.expect((try find(conn, env.arena(), a.id)) == null);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from companion_scope_workspaces where companion_id=?", .{a.id}));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from companion_handoffs where companion_id=?", .{a.id}));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from threads where local_thread_id=?", .{a.thread_id}));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from chat_links where link_id='l'", .{}));
    try std.testing.expect(!env.exists(try std.fs.path.join(env.arena(), &.{ DIR_NAME, a.id })));
    // The other companion is untouched and becomes active.
    try std.testing.expect(env.exists(try std.fs.path.join(env.arena(), &.{ DIR_NAME, b.id, "SOUL.md" })));
    try std.testing.expectEqualStrings(b.id, (try list(conn, env.arena())).active_id);
    try std.testing.expectError(error.NotFound, delete(&env.store, std.testing.io, env.arena(), env.pref, a.id));
}

test "companion new conversation archives the old thread and delete removes both" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    try std.testing.expectEqualStrings(HOME_WORKSPACE_ID, a.workspace_id);
    try recordHandoff(conn, a.id, "Codex", "Claude", "", 2);
    try std.testing.expectError(error.NotFound, newConversation(&env.store, std.testing.io, env.arena(), env.pref, "cmp_missing", 5_000));

    try insertTestSchedule(conn, "s-check-in", "ws", a.thread_id, a.thread_id);
    const fresh = try newConversation(&env.store, std.testing.io, env.arena(), env.pref, a.id, 5_000);
    // The routine follows the companion to its new conversation.
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from schedules where id='s-check-in' and parent_thread_id=? and target_json like '%' || ? || '%'", .{ fresh.companion.thread_id, fresh.companion.thread_id }));
    try std.testing.expect(!std.mem.eql(u8, a.thread_id, fresh.companion.thread_id));
    try std.testing.expectEqual(try revision(conn), fresh.revision);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from companion_handoffs", .{}));
    const thread_sql = "select t.archived from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?";
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, thread_sql, .{ HOME_WORKSPACE_ID, a.thread_id }));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, thread_sql, .{ HOME_WORKSPACE_ID, fresh.companion.thread_id }));
    try std.testing.expect((try noteForThread(conn, std.testing.allocator, env.pref, HOME_WORKSPACE_ID, a.thread_id)) == null);

    _ = try delete(&env.store, std.testing.io, env.arena(), env.pref, a.id);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from threads where local_thread_id in (?,?)", .{ a.thread_id, fresh.companion.thread_id }));
}

test "voice context is bounded chronological scoped and excludes tool output" {
    const a = std.testing.allocator;
    const conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs("create table workspaces (id integer primary key, workspace_id text unique, label text)");
    try conn.execNoArgs("create table threads (id integer primary key, workspace_id integer, local_thread_id text, provider_thread_id text)");
    try conn.execNoArgs("create table messages (id integer primary key, thread_id integer, sort_index integer, role integer, author text, body text, tool_call_id text, message_id text)");
    try conn.execNoArgs("insert into workspaces values(1,'ws','Workspace'); insert into threads values(1,1,'moss',null); insert into threads values(2,1,'other',null)");
    for (0..12) |i| {
        const body = try std.fmt.allocPrint(a, "line-{d}", .{i});
        defer a.free(body);
        try conn.exec("insert into messages(thread_id,sort_index,role,body) values(1,?,?,?)", .{ @as(i64, @intCast(i)), @as(i64, @intCast(i % 2)), body });
    }
    try conn.execNoArgs("insert into messages(thread_id,sort_index,role,body) values(2,99,1,'other chat'); insert into messages(thread_id,sort_index,role,body,tool_call_id) values(1,99,1,'tool output','tool')");
    const raw = try voiceContextAlloc(conn, a, "ws", "moss");
    defer a.free(raw);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();
    const lines = parsed.value.object.get("recent_conversation").?.array.items;
    try std.testing.expectEqual(@as(usize, 8), lines.len);
    try std.testing.expectEqualStrings("line-4", lines[0].object.get("body").?.string);
    try std.testing.expectEqualStrings("line-11", lines[7].object.get("body").?.string);
    try std.testing.expectEqualStrings("user", lines[0].object.get("role").?.string);
    try conn.exec("insert into messages(thread_id,sort_index,role,body) values(1,100,1,?)", .{repeatString("é", 2000)});
    const clipped = try voiceContextAlloc(conn, a, "ws", "moss");
    defer a.free(clipped);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped));
    const bounded = try std.json.parseFromSlice(std.json.Value, a, clipped, .{});
    defer bounded.deinit();
    const last = bounded.value.object.get("recent_conversation").?.array.items[7].object.get("body").?.string;
    try std.testing.expect(last.len <= 2000);
}

// ---- R2 tests (companion_ops) ---------------------------------------------------

const ops = @import("companion_ops.zig");

test "companion R2: lead is exclusive and the routines flag updates" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    const b = (try env.create(.{ .name = "Otto" })).companion;
    try std.testing.expect(!a.lead);
    _ = try update(conn, env.arena(), .{ .id = a.id, .lead = true }, 2);
    const b_lead = try update(conn, env.arena(), .{ .id = b.id, .lead = true, .routines_freely = true }, 3);
    try std.testing.expect(b_lead.companion.lead);
    try std.testing.expect(b_lead.companion.routines_freely);
    try std.testing.expect(!(try find(conn, env.arena(), a.id)).?.lead);
}

test "companion R2: routine proposals need approval unless autonomous or free" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    try env.addWorkspace("ws");
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    const view: ops.View = .{ .day = "2026-12-02" };
    var diag: schedules.Diagnostic = .{};
    const zone: schedules.Zone = .{ .fixed = 0 };

    const proposed = try ops.proposeRoutine(conn, arena, zone, a, .{ .title = "Morning brief", .schedule = "0 9 * * 1-5", .prompt = "Summarize overnight work", .precheck = "git fetch" }, 10, &diag);
    try std.testing.expectEqualStrings("proposed", proposed.state);
    const cards = try ops.needsYou(conn, arena, view, a.id);
    try std.testing.expectEqual(@as(usize, 1), cards.len);
    try std.testing.expectEqualStrings("routine_proposal", cards[0].kind);
    try std.testing.expectEqualStrings("0 9 * * 1-5", cards[0].schedule.?);
    try std.testing.expectEqualStrings("git fetch", cards[0].precheck.?);
    try std.testing.expect(cards[0].workspace_id == null);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select enabled from schedules where id=?", .{proposed.schedule_id}));

    try std.testing.expectEqualStrings("active", try ops.resolveRoutine(conn, arena, zone, a.id, proposed.schedule_id, true, 20, &diag));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select enabled from schedules where id=?", .{proposed.schedule_id}));
    try std.testing.expectEqual(@as(usize, 0), (try ops.needsYou(conn, arena, view, a.id)).len);
    try std.testing.expectError(error.NotFound, ops.resolveRoutine(conn, arena, zone, a.id, proposed.schedule_id, true, 21, &diag));

    const second = try ops.proposeRoutine(conn, arena, zone, a, .{ .title = "CI", .schedule = "*/30 * * * *", .prompt = "Check CI", .workspace_id = "ws" }, 30, &diag);
    try std.testing.expectEqualStrings("ws", (try ops.needsYou(conn, arena, view, a.id))[0].workspace_id.?);
    try std.testing.expectEqualStrings("denied", try ops.resolveRoutine(conn, arena, zone, a.id, second.schedule_id, false, 31, &diag));
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from schedules where id=?", .{second.schedule_id}));
    try std.testing.expectError(error.InvalidParams, ops.proposeRoutine(conn, arena, zone, a, .{ .title = "x", .schedule = "every day", .prompt = "p" }, 40, &diag));

    const free = try update(conn, arena, .{ .id = a.id, .routines_freely = true }, 50);
    const active = try ops.proposeRoutine(conn, arena, zone, free.companion, .{ .title = "Nightly", .schedule = "@daily", .prompt = "Tidy" }, 60, &diag);
    try std.testing.expectEqualStrings("active", active.state);
    try std.testing.expectEqual(@as(usize, 0), (try ops.needsYou(conn, arena, view, a.id)).len);

    // A pending proposal goes away with its companion.
    const pending = try ops.proposeRoutine(conn, arena, zone, a, .{ .title = "Later", .schedule = "@hourly", .prompt = "p", .workspace_id = "ws" }, 70, &diag);
    _ = try update(conn, arena, .{ .id = a.id, .routines_freely = false }, 71);
    const pending2 = try ops.proposeRoutine(conn, arena, zone, (try find(conn, arena, a.id)).?, .{ .title = "Later2", .schedule = "@hourly", .prompt = "p", .workspace_id = "ws" }, 72, &diag);
    _ = pending;
    _ = try delete(&env.store, std.testing.io, arena, env.pref, a.id);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from schedules where id=?", .{pending2.schedule_id}));
}

test "companion R2: selected scope blocks opens, then allow once, add, or deny" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    try env.addWorkspace("ws-a");
    try env.addWorkspace("ws-b");
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    const view: ops.View = .{ .day = "2026-12-02" };

    // Scope all never blocks.
    try std.testing.expect((try ops.accessBlock(conn, arena, HOME_WORKSPACE_ID, a.thread_id, "ws-b")) == null);
    _ = try update(conn, arena, .{ .id = a.id, .scope = "selected", .scope_workspace_ids = &.{"ws-a"} }, 2);
    try std.testing.expect((try ops.accessBlock(conn, arena, HOME_WORKSPACE_ID, a.thread_id, "ws-a")) == null);
    try std.testing.expect((try ops.accessBlock(conn, arena, HOME_WORKSPACE_ID, a.thread_id, HOME_WORKSPACE_ID)) == null);
    try std.testing.expect((try ops.accessBlock(conn, arena, "ws-a", "not-a-companion", "ws-b")) == null);
    const blocked = (try ops.accessBlock(conn, arena, HOME_WORKSPACE_ID, a.thread_id, "ws-b")).?;
    try std.testing.expectEqualStrings(a.id, blocked.companion_id);

    const request = try ops.requestAccess(conn, arena, std.testing.io, a.id, "ws-b", "Fix the docs build", "{\"workspace_id\":\"ws-b\"}", 10);
    // A second blocked open refreshes the same request.
    try std.testing.expectEqualStrings(request, try ops.requestAccess(conn, arena, std.testing.io, a.id, "ws-b", "", null, 11));
    const cards = try ops.needsYou(conn, arena, view, a.id);
    try std.testing.expectEqual(@as(usize, 1), cards.len);
    try std.testing.expectEqualStrings("workspace_request", cards[0].kind);
    try std.testing.expectEqualStrings("Juniper wants a new workspace", cards[0].title);
    try std.testing.expectEqualStrings("Fix the docs build", cards[0].reason.?);
    try std.testing.expectEqualStrings("ws-b", cards[0].workspace_label.?);

    // Allow once: the stored open is handed back and the grant covers one open.
    const once = try ops.resolveAccess(conn, arena, a.id, request, "allow_once", 12);
    try std.testing.expectEqualStrings("allowed_once", once.status);
    try std.testing.expectEqualStrings("{\"workspace_id\":\"ws-b\"}", once.open_params_json.?);
    try std.testing.expect((try ops.accessBlock(conn, arena, HOME_WORKSPACE_ID, a.thread_id, "ws-b")) == null);
    try std.testing.expect((try ops.accessBlock(conn, arena, HOME_WORKSPACE_ID, a.thread_id, "ws-b")) != null);
    try std.testing.expectError(error.NotFound, ops.resolveAccess(conn, arena, a.id, request, "deny", 13));

    // Deny closes the card and keeps the block.
    const denied_request = try ops.requestAccess(conn, arena, std.testing.io, a.id, "ws-b", "again", null, 14);
    const denied = try ops.resolveAccess(conn, arena, a.id, denied_request, "deny", 15);
    try std.testing.expectEqualStrings("denied", denied.status);
    try std.testing.expect(denied.open_params_json == null);
    try std.testing.expectEqual(@as(usize, 0), (try ops.needsYou(conn, arena, view, a.id)).len);
    try std.testing.expectError(error.InvalidParams, ops.resolveAccess(conn, arena, a.id, try ops.requestAccess(conn, arena, std.testing.io, a.id, "ws-b", "x", null, 16), "maybe", 17));

    // Add puts the workspace in scope for good.
    const add_request = try ops.requestAccess(conn, arena, std.testing.io, a.id, "ws-b", "x", null, 18);
    try std.testing.expectEqualStrings("added", (try ops.resolveAccess(conn, arena, a.id, add_request, "add", 19)).status);
    const scoped = (try find(conn, arena, a.id)).?;
    try std.testing.expectEqual(@as(usize, 2), scoped.scope_workspace_ids.len);
    try std.testing.expect(ops.inScope(scoped, "ws-b"));
    try std.testing.expect((try ops.accessBlock(conn, arena, HOME_WORKSPACE_ID, a.thread_id, "ws-b")) == null);
}

test "companion R2: crew index, approval cards and private blockers, and ask prompts" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    try env.addWorkspace("ws");
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    for ([_][]const u8{ "child-1", "child-2", "solo" }) |thread_id| {
        _ = try env.store.upsertThread(.{
            .mutation = .{ .request_key = thread_id, .client_id = "test" },
            .workspace_id = "ws",
            .thread = .{ .local_thread_id = thread_id, .title = thread_id },
        });
    }
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id) values('l1','ws',?,'child-1',?)", .{ a.thread_id, HOME_WORKSPACE_ID });
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id) values('l2','ws',?,'child-2',?)", .{ a.thread_id, HOME_WORKSPACE_ID });
    try conn.execNoArgs(
        \\insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,status,summary,created_at_ms,updated_at_ms) values('t1','ws','child-1','verde','completed','done',1,5);
        \\insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,status,summary,created_at_ms,updated_at_ms) values('t2','ws','child-2','verde','running','',2,3);
        \\insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,status,summary,created_at_ms,updated_at_ms) values('t3','ws','child-2','verde','blocked','Needs a token',4,9);
    );
    const crew = try ops.crewList(conn, arena, &.{});
    try std.testing.expectEqual(@as(usize, 2), crew.len);
    try std.testing.expectEqualStrings("child-2", crew[0].thread_id);
    try std.testing.expectEqualStrings("blocked", crew[0].status);
    try std.testing.expectEqualStrings("blocked", crew[0].attention);
    try std.testing.expectEqual(@as(i64, 2), crew[0].created_at_ms);
    try std.testing.expectEqual(@as(i64, 9), crew[0].updated_at_ms);
    try std.testing.expectEqualStrings("done", crew[1].attention);
    try std.testing.expectEqual(@as(i64, 1), crew[1].created_at_ms);
    try std.testing.expectEqualStrings(a.id, crew[1].companion_id);
    // Wire JSON exposes durable created_at_ms alongside updated_at_ms.
    const crew_json = try std.json.Stringify.valueAlloc(arena, crew[0], .{});
    try std.testing.expect(std.mem.indexOf(u8, crew_json, "\"created_at_ms\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, crew_json, "\"updated_at_ms\":9") != null);

    const approvals = [_]ops.PendingApproval{
        .{ .workspace_id = "ws", .thread_id = "child-1", .turn_id = "turn-1", .call_id = "call-1", .title = "Run tests", .summary = "npm test", .cut = true, .requested_at_ms = 20 },
        .{ .workspace_id = HOME_WORKSPACE_ID, .thread_id = a.thread_id, .turn_id = "turn-2", .call_id = "call-2", .title = "Push", .summary = "git push", .requested_at_ms = 30 },
        .{ .workspace_id = "ws", .thread_id = "solo", .turn_id = "turn-3", .call_id = "call-3", .title = "Not ours", .summary = "", .requested_at_ms = 40 },
    };
    const view: ops.View = .{ .day = "2026-12-02", .approvals = &approvals };
    const cards = try ops.needsYou(conn, arena, view, null);
    try std.testing.expectEqual(@as(usize, 2), cards.len);
    try std.testing.expectEqualStrings("approval", cards[0].kind);
    try std.testing.expectEqualStrings("call-2", cards[0].call_id.?);
    try std.testing.expectEqualStrings("approval", cards[1].kind);
    try std.testing.expectEqualStrings("npm test", cards[1].summary);
    try std.testing.expect(cards[1].cut.? and cards[0].cut == null);
    try std.testing.expect(std.mem.indexOf(u8, crew_json, "Needs a token") == null);
    try std.testing.expectEqualStrings("approval", (try ops.crewList(conn, arena, &approvals))[1].attention);
    var decorated = (try find(conn, arena, a.id)).?;
    try ops.decorate(conn, arena, &decorated, view);
    try std.testing.expectEqual(@as(i64, 2), decorated.needs_you);

    _ = try companion_decisions.createDecision(conn, arena, a.id, .{
        .title = "Choose an account",
        .question = "Which account should I use?",
        .origin_kind = "crew",
        .workspace_id = "ws",
        .thread_id = "child-2",
        .turn_id = "t3",
    }, 10);
    const escalated = try ops.needsYou(conn, arena, .{ .day = view.day }, a.id);
    try std.testing.expectEqual(@as(usize, 1), escalated.len);
    try std.testing.expectEqualStrings(HOME_WORKSPACE_ID, escalated[0].workspace_id.?);
    try std.testing.expectEqualStrings(a.thread_id, escalated[0].thread_id.?);
    try std.testing.expect(escalated[0].turn_id == null);

    const asked = try ops.askPromptAlloc(conn, arena, "  Can you review this?  ", "ws", "child-1");
    try std.testing.expectEqualStrings("(from ws/child-1) Can you review this?\n\n[context: workspace_id=ws thread_id=child-1]", asked.prompt);
    try std.testing.expectEqualStrings("ws/child-1", asked.origin);
    try std.testing.expectError(error.InvalidParams, ops.askPromptAlloc(conn, arena, "  ", null, null));
    try std.testing.expectError(error.NotCompanionThread, ops.requireCompanionThread(conn, arena, "child-1"));
    try std.testing.expectEqualStrings(a.id, (try ops.requireCompanionThread(conn, arena, a.thread_id)).id);

    // Daemon restart recovery bumps updated_at_ms on blocked tasks without
    // result_json, while created_at_ms stays anchored at the original start.
    try conn.execNoArgs("insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider) values('t3','ws','child-2','completed',4,'claude')");
    try @import("chat_links.zig").recoverTasks(conn, std.testing.allocator, 5000);
    const recovered_crew = try ops.crewList(conn, arena, &.{});
    try std.testing.expectEqualStrings("blocked", recovered_crew[0].status);
    try std.testing.expectEqual(@as(i64, 2), recovered_crew[0].created_at_ms);
    try std.testing.expectEqual(@as(i64, 5000), recovered_crew[0].updated_at_ms);
}

test "companion R2: remote blockers are private but provider approvals remain actionable" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    const owner = (try env.create(.{ .name = "Juniper" })).companion;
    const view: ops.View = .{ .day = "2026-12-02" };
    try remote_hosts_store.initialize(conn);
    _ = try remote_hosts_store.upsertRemoteLink(conn, arena, .{
        .parent_workspace_id = HOME_WORKSPACE_ID,
        .parent_thread_id = owner.thread_id,
        .companion_id = owner.id,
        .runtime_id = "host",
        .host_label = "Laptop",
        .workspace_id = "ws",
        .local_thread_id = "crew",
        .title = "Release",
        .provider = "codex",
        .now_ms = 1,
    });
    _ = try remote_hosts_store.insertSendingTask(conn, .{
        .turn_id = "remote-task",
        .runtime_id = "host",
        .instance_id = "instance",
        .profile_id = "profile",
        .host_label = "Laptop",
        .workspace_id = "ws",
        .local_thread_id = "crew",
        .title = "Release",
        .parent_workspace_id = HOME_WORKSPACE_ID,
        .parent_thread_id = owner.thread_id,
        .companion_id = owner.id,
        .now_ms = 2,
    });
    _ = try remote_hosts_store.transitionTask(conn, .{ .turn_id = "remote-task", .state = .blocked, .summary = "private", .now_ms = 3 });
    try std.testing.expectEqual(@as(usize, 0), (try ops.needsYou(conn, arena, view, owner.id)).len);
    _ = try remote_hosts_store.transitionTask(conn, .{
        .turn_id = "remote-task",
        .state = .waiting_approval,
        .summary = "Approval",
        .approval_json = "{\"call_id\":\"protected\",\"body\":\"Publish?\"}",
        .now_ms = 4,
    });
    const cards = try ops.needsYou(conn, arena, view, owner.id);
    try std.testing.expectEqual(@as(usize, 1), cards.len);
    try std.testing.expectEqualStrings("approval", cards[0].kind);
    try std.testing.expectEqualStrings("protected", cards[0].call_id.?);
    try std.testing.expectEqualStrings("host", cards[0].runtime_id.?);
}

test "companion R3: effort and speed are saved, migrated, and applied to the thread" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    const thread_prefs = "select t.reasoning_effort, t.fast_mode from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=?";

    // Defaults leave the harness in charge.
    const plain = (try env.create(.{ .name = "Plain" })).companion;
    try std.testing.expectEqualStrings("", plain.effort);
    try std.testing.expectEqualStrings("", plain.speed);
    {
        var row = (try conn.row(thread_prefs, .{ HOME_WORKSPACE_ID, plain.thread_id })).?;
        defer row.deinit();
        try std.testing.expect(row.nullableInt(0) == null);
        try std.testing.expect(row.nullableInt(1) == null);
    }

    const a = (try env.create(.{ .name = "Juniper", .effort = "high", .speed = "fast" })).companion;
    try std.testing.expectEqualStrings("high", a.effort);
    try std.testing.expectEqualStrings("fast", a.speed);
    {
        var row = (try conn.row(thread_prefs, .{ HOME_WORKSPACE_ID, a.thread_id })).?;
        defer row.deinit();
        try std.testing.expectEqual(@as(?i64, 2), row.nullableInt(0)); // high
        try std.testing.expectEqual(@as(?i64, 1), row.nullableInt(1)); // on
    }
    try std.testing.expectError(error.InvalidParams, env.create(.{ .name = "Bad", .effort = "turbo" }));
    try std.testing.expectError(error.InvalidParams, env.create(.{ .name = "Bad", .speed = "warp" }));

    const updated = try update(conn, arena, .{ .id = a.id, .effort = "minimal", .speed = "standard" }, 2);
    try std.testing.expectEqualStrings("minimal", updated.companion.effort);
    try std.testing.expectEqualStrings("standard", updated.companion.speed);
    try std.testing.expectEqualStrings("minimal", threadReasoning("codex", updated.companion.effort).effort.?);
    try std.testing.expectEqualStrings("off", threadFastMode(updated.companion).?);
    try std.testing.expectError(error.InvalidParams, update(conn, arena, .{ .id = a.id, .effort = "huge" }, 3));

    // The store applies them like a composer selection, and reports no-ops.
    const thread_revision = (try env.store.setThreadExecutionPrefs(HOME_WORKSPACE_ID, a.thread_id, updated.companion.effort, null, threadFastMode(updated.companion))).?;
    try std.testing.expect(thread_revision > 0);
    try std.testing.expect((try env.store.setThreadExecutionPrefs(HOME_WORKSPACE_ID, a.thread_id, "minimal", null, "off")) == null);
    try std.testing.expectError(error.InvalidParams, env.store.setThreadExecutionPrefs(HOME_WORKSPACE_ID, a.thread_id, "turbo", null, null));

    // A brain switch keeps them unless it carries new ones.
    _ = (try setBrain(conn, a.id, "claude", "opus", null, null, 4)).?;
    try std.testing.expectEqualStrings("minimal", (try find(conn, arena, a.id)).?.effort);
    _ = (try setBrain(conn, a.id, "claude", "opus", "", "fast", 5)).?;
    const switched = (try find(conn, arena, a.id)).?;
    try std.testing.expectEqualStrings("", switched.effort);
    try std.testing.expectEqualStrings("fast", switched.speed);

    // A new conversation starts on the saved settings.
    const fresh = try newConversation(&env.store, std.testing.io, arena, env.pref, a.id, 6);
    {
        var row = (try conn.row(thread_prefs, .{ HOME_WORKSPACE_ID, fresh.companion.thread_id })).?;
        defer row.deinit();
        try std.testing.expect(row.nullableInt(0) == null);
        try std.testing.expectEqual(@as(?i64, 1), row.nullableInt(1));
    }

    // Rows from an earlier v2 build gain the columns with "" on open.
    try conn.execNoArgs("alter table companions drop column effort; alter table companions drop column speed");
    try std.testing.expect(!try initialize(conn));
    const migrated = (try find(conn, arena, plain.id)).?;
    try std.testing.expectEqualStrings("", migrated.effort);
    try std.testing.expectEqualStrings("", migrated.speed);
}

test "companion speed: a phone's on and off are stored as fast and standard" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    for ([_][3][]const u8{ .{ "Juniper", "on", "fast" }, .{ "Moss", "off", "standard" } }) |case| {
        const name, const sent, const stored = case;
        const made = (try env.create(.{ .name = name, .speed = sent })).companion;
        try std.testing.expectEqualStrings(stored, made.speed);
        // The new thread runs at that speed.
        var row = (try conn.row("select fast_mode from threads where local_thread_id=?", .{made.thread_id})).?;
        defer row.deinit();
        try std.testing.expectEqual(@as(?i64, @intFromBool(std.mem.eql(u8, sent, "on"))), row.nullableInt(0));

        _ = try update(conn, arena, .{ .id = made.id, .speed = "" }, 2);
        try std.testing.expectEqualStrings(stored, (try update(conn, arena, .{ .id = made.id, .speed = sent }, 3)).companion.speed);
        _ = try update(conn, arena, .{ .id = made.id, .speed = "" }, 4);
        _ = (try setBrain(conn, made.id, "claude", "opus", null, sent, 5)).?;
        try std.testing.expectEqualStrings(stored, (try find(conn, arena, made.id)).?.speed);
    }
}

test "companion effort: each harness's own efforts reach the thread field its turns read" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    const Check = struct {
        fn thread(c: zqlite.Conn, id: []const u8, code: ?i64, variant: ?[]const u8) !void {
            var row = (try c.row("select reasoning_effort, reasoning_variant from threads where local_thread_id=?", .{id})).?;
            defer row.deinit();
            try std.testing.expectEqual(code, row.nullableInt(0));
            if (variant) |value| try std.testing.expectEqualStrings(value, row.nullableText(1).?) else try std.testing.expect(row.nullableText(1) == null);
        }
    };
    const codex = (try env.create(.{ .name = "Juniper", .effort = "ultra" })).companion;
    try Check.thread(conn, codex.thread_id, 6, null);
    const cursor = (try env.create(.{ .name = "Moss", .provider = "cursor", .model = "gpt-5.5-medium", .effort = "extra-high" })).companion;
    try Check.thread(conn, cursor.thread_id, null, "extra-high");
    const fresh = (try newConversation(&env.store, std.testing.io, arena, env.pref, cursor.id, 2)).companion;
    try Check.thread(conn, fresh.thread_id, null, "extra-high");
    // The harness default leaves a variant that was picked in the chat.
    const none = threadReasoning("cursor", "none");
    _ = (try env.store.setThreadExecutionPrefs(HOME_WORKSPACE_ID, fresh.thread_id, none.effort, none.variant, "on")).?;
    try Check.thread(conn, fresh.thread_id, null, "none");
    _ = (try env.store.setThreadExecutionPrefs(HOME_WORKSPACE_ID, fresh.thread_id, null, null, null)).?;
    try Check.thread(conn, fresh.thread_id, null, "none");

    try std.testing.expectError(error.InvalidParams, env.create(.{ .name = "Bad", .effort = "extra-high" }));
    try std.testing.expectError(error.InvalidParams, env.create(.{ .name = "Bad", .provider = "cursor", .model = "auto", .effort = "a b" }));

    // Only an effort the next harness has comes along.
    _ = (try setBrain(conn, codex.id, "claude", "opus", null, null, 3)).?;
    try std.testing.expectEqualStrings("", (try find(conn, arena, codex.id)).?.effort);
    const moved = try update(conn, arena, .{ .id = cursor.id, .provider = "codex", .model = "gpt-5" }, 4);
    try std.testing.expectEqualStrings("", moved.companion.effort);
}

test "companion R5: onboarding state, Verde-native persona, and finish_setup" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    try std.testing.expectEqualStrings("pending", a.setup_state);

    const note = (try noteForThread(conn, std.testing.allocator, env.pref, HOME_WORKSPACE_ID, a.thread_id)).?;
    defer std.testing.allocator.free(note);
    // Verde awareness and the default dispatch rule.
    for ([_][]const u8{
        "You run inside Verde",
        "and you have the Verde MCP tools",
        "Default rule: when the user asks for real work",
        "do it\nthrough Verde, not by yourself",
        "Open or reuse a crew chat in the right workspace with open_chat",
        "Your home folder",
        "is internal, not a project workspace",
    }) |wanted| {
        if (std.mem.indexOf(u8, note, wanted) == null) {
            std.debug.print("persona is missing: {s}\n", .{wanted});
            return error.TestExpectedPersonaText;
        }
    }
    // R9.2: the MCP schemas list the tools; the persona keeps only the
    // behavior they do not carry (crew, links, reactions, memory and self).
    for ([_][]const u8{
        "open_chat",    "send_chat_message", "queue_chat_followup", "propose_routine", "remember",
        "forget",       "journal",           "update_soul",         "update_user",     "update_profile",
        "set_autonomy", "set_scope",         "request_workspace",   "finish_setup",    "link: true",
        "react",        "ToolSearch",
    }) |tool| {
        if (std.mem.indexOf(u8, note, tool) == null) {
            std.debug.print("persona does not list: {s}\n", .{tool});
            return error.TestExpectedPersonaTool;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, note, "<onboarding>") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "Greet the user as Juniper") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "skip setup") != null);

    const token_note = try callerTokenNoteAlloc(env.arena(), "vct1.x");
    for ([_][]const u8{ "open_chat", "send_chat_message", "queue_chat_followup", "mark_reviewed", "approve_chat_turn", "create_schedule", "update_schedule", "run_schedule", "propose_routine" }) |tool|
        try std.testing.expect(std.mem.indexOf(u8, token_note, tool) != null);

    const before = try revision(conn);
    try std.testing.expectEqual(before + 1, try finishSetup(conn, a.id, 5));
    try std.testing.expectEqualStrings("done", (try find(conn, env.arena(), a.id)).?.setup_state);
    const after = (try noteForThread(conn, std.testing.allocator, env.pref, HOME_WORKSPACE_ID, a.thread_id)).?;
    defer std.testing.allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "<onboarding>") == null);
    try std.testing.expectError(error.NotFound, finishSetup(conn, "cmp_missing", 6));

    // Companions from before onboarding are treated as set up.
    try conn.execNoArgs("alter table companions drop column setup_state");
    try std.testing.expect(!try initialize(conn));
    try std.testing.expectEqualStrings("done", (try find(conn, env.arena(), a.id)).?.setup_state);
}

test "companion R5: self changes lower now, raise through a card, and scope widens by request" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    const io = std.testing.io;
    try env.addWorkspace("ws-a");
    try env.addWorkspace("ws-b");
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    const view: ops.View = .{ .day = "2026-12-03" };

    // steady -> careful lowers right away.
    const lowered = try ops.setAutonomy(conn, arena, io, a, "careful", null, "user asked", 1);
    try std.testing.expectEqualStrings("applied", lowered.state);
    try std.testing.expectEqualStrings("careful", (try find(conn, arena, a.id)).?.autonomy);

    // Raising and routines freely wait for the user.
    var current = (try find(conn, arena, a.id)).?;
    const raised = try ops.setAutonomy(conn, arena, io, current, "autonomous", true, "fewer interruptions", 2);
    try std.testing.expectEqualStrings("pending", raised.state);
    try std.testing.expectEqual(@as(usize, 2), raised.request_ids.len);
    try std.testing.expectEqualStrings("careful", (try find(conn, arena, a.id)).?.autonomy);
    var cards = try ops.needsYou(conn, arena, view, a.id);
    try std.testing.expectEqual(@as(usize, 2), cards.len);
    for (cards) |card| try std.testing.expectEqualStrings("self_change", card.kind);
    try std.testing.expectError(error.InvalidParams, ops.setAutonomy(conn, arena, io, current, "wild", null, "", 3));
    try std.testing.expectError(error.InvalidParams, ops.setAutonomy(conn, arena, io, current, null, null, "", 3));

    try std.testing.expectEqualStrings("approved", try ops.resolveSelfChange(conn, arena, a.id, raised.request_ids[0], true, 4));
    try std.testing.expectEqualStrings("denied", try ops.resolveSelfChange(conn, arena, a.id, raised.request_ids[1], false, 5));
    try std.testing.expectError(error.NotFound, ops.resolveSelfChange(conn, arena, a.id, raised.request_ids[0], true, 6));
    current = (try find(conn, arena, a.id)).?;
    try std.testing.expectEqualStrings("autonomous", current.autonomy);
    try std.testing.expect(!current.routines_freely);
    try std.testing.expectEqual(@as(usize, 0), (try ops.needsYou(conn, arena, view, a.id)).len);

    // all -> selected narrows immediately.
    const narrowed = try ops.setScope(conn, arena, io, current, "selected", &.{"ws-a"}, "focus", 7);
    try std.testing.expectEqualStrings("applied", narrowed.state);
    current = (try find(conn, arena, a.id)).?;
    try std.testing.expectEqualStrings("selected", current.scope);
    try std.testing.expectEqual(@as(usize, 1), current.scope_workspace_ids.len);

    // Adding a workspace becomes a workspace request; going back to all is a card.
    const widened = try ops.setScope(conn, arena, io, current, "selected", &.{ "ws-a", "ws-b" }, "docs live there", 8);
    try std.testing.expectEqualStrings("pending", widened.state);
    try std.testing.expectEqual(@as(usize, 1), (try find(conn, arena, a.id)).?.scope_workspace_ids.len);
    const to_all = try ops.setScope(conn, arena, io, current, "all", &.{}, "everything", 9);
    try std.testing.expectEqualStrings("pending", to_all.state);
    cards = try ops.needsYou(conn, arena, view, a.id);
    try std.testing.expectEqual(@as(usize, 2), cards.len);
    var kinds: [2][]const u8 = .{ cards[0].kind, cards[1].kind };
    std.mem.sort([]const u8, &kinds, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);
    try std.testing.expectEqualStrings("self_change", kinds[0]);
    try std.testing.expectEqualStrings("workspace_request", kinds[1]);
    _ = try ops.resolveSelfChange(conn, arena, a.id, to_all.request_ids[0], true, 10);
    current = (try find(conn, arena, a.id)).?;
    try std.testing.expectEqualStrings("all", current.scope);
    try std.testing.expectError(error.InvalidScope, ops.setScope(conn, arena, io, current, "selected", &.{}, "", 11));
    try std.testing.expectError(error.InvalidScope, ops.setScope(conn, arena, io, current, "selected", &.{"ws-missing"}, "", 11));

    // update_soul / update_user append keeps what was there.
    _ = try @import("companion_memory.zig").append(io, arena, env.pref, a.id, "user", "Works late; prefers short replies.", 12);
    const user = (try @import("companion_memory.zig").read(io, arena, env.pref, a.id)).user;
    try std.testing.expect(std.mem.startsWith(u8, user, "# About the user"));
    try std.testing.expect(std.mem.endsWith(u8, user, "\n\nWorks late; prefers short replies.\n"));
}

test "companion push: own thread titled with the name, crew chats as name · title, never repeated" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    try env.addWorkspace("ws");
    const a = (try env.create(.{ .name = "Juniper", .shape = "heart", .color = "#A1B2C3" })).companion;
    _ = try env.store.upsertThread(.{
        .mutation = .{ .request_key = "child", .client_id = "test" },
        .workspace_id = "ws",
        .thread = .{ .local_thread_id = "child", .title = "Fix CI" },
    });
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id) values('l','ws',?,'child',?)", .{ a.thread_id, HOME_WORKSPACE_ID });
    const push_mod = @import("push.zig");

    var own: push_mod.Payload = .{ .runtime_id = "r", .workspace_id = HOME_WORKSPACE_ID, .thread_id = a.thread_id, .kind = "done", .title = "Juniper" };
    try ops.decoratePush(conn, arena, &own);
    try std.testing.expectEqualStrings("Juniper", own.title);
    try std.testing.expectEqualStrings(a.id, own.companion.?.id);
    try std.testing.expectEqualStrings("cubby", own.companion.?.look);
    try std.testing.expectEqualStrings("heart", own.companion.?.shape);
    try std.testing.expectEqualStrings("#a1b2c3", own.companion.?.color);
    try std.testing.expect(!own.companion.?.crew);
    try std.testing.expectEqualStrings("companion", own.target.?);
    try std.testing.expectEqualStrings(a.thread_id, own.companion.?.thread_id);
    try std.testing.expectEqualStrings(HOME_WORKSPACE_ID, own.companion.?.workspace_id);

    var crew: push_mod.Payload = .{ .runtime_id = "r", .workspace_id = "ws", .thread_id = "child", .kind = "done", .title = "Fix CI" };
    try ops.decoratePush(conn, arena, &crew);
    try std.testing.expectEqualStrings("Juniper · Fix CI", crew.title);
    try std.testing.expect(crew.companion.?.crew);
    // R9.4: a crew child's push targets the companion's chat; the child stays as secondary ids.
    try std.testing.expectEqualStrings("companion", crew.target.?);
    try std.testing.expectEqualStrings(a.id, crew.companion.?.id);
    try std.testing.expectEqualStrings(a.thread_id, crew.companion.?.thread_id);
    try std.testing.expectEqualStrings(HOME_WORKSPACE_ID, crew.companion.?.workspace_id);
    try std.testing.expectEqualStrings("child", crew.thread_id);

    var plain: push_mod.Payload = .{ .runtime_id = "r", .workspace_id = "ws", .thread_id = "other", .kind = "done", .title = "Other" };
    try ops.decoratePush(conn, arena, &plain);
    try std.testing.expectEqualStrings("Other", plain.title);
    try std.testing.expect(plain.companion == null);
    try std.testing.expect(plain.target == null);

    try std.testing.expectEqualStrings("Juniper", try ops.crewPushTitle(arena, "Juniper", ""));
    try std.testing.expectEqualStrings("Juniper", try ops.crewPushTitle(arena, "Juniper", "juniper"));
    try std.testing.expectEqualStrings("Juniper · Fix CI", try ops.crewPushTitle(arena, "Juniper", "Juniper: Fix CI"));
    try std.testing.expectEqualStrings("Juniper · Fix CI", try ops.crewPushTitle(arena, "Juniper", "Juniper · Fix CI"));
    try std.testing.expectEqualStrings("Juniper · Junipers notes", try ops.crewPushTitle(arena, "Juniper", "Junipers notes"));
}

test "companions.parentForCrewChild ignores hidden links and companion home threads" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    const arena = env.arena();
    try env.addWorkspace("ws");
    const juniper = (try env.create(.{ .name = "Juniper" })).companion;
    const moss = (try env.create(.{ .name = "Moss" })).companion;
    _ = try env.store.upsertThread(.{
        .mutation = .{ .request_key = "crew-child", .client_id = "test" },
        .workspace_id = "ws",
        .thread = .{ .local_thread_id = "crew-child", .title = "Fix CI" },
    });

    // Active workspace crew link resolves to Juniper.
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,hidden,delivery_enabled,parent_workspace_id) values('l-crew','ws',?,'crew-child',0,1,?)", .{ juniper.thread_id, HOME_WORKSPACE_ID });
    const active_parent = (try parentForCrewChild(conn, arena, "ws", "crew-child")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(juniper.id, active_parent.id);

    // Cleared/hidden link no longer resolves as an active crew child.
    try conn.exec("update chat_links set hidden=1, delivery_enabled=0 where link_id='l-crew'", .{});
    try std.testing.expect((try parentForCrewChild(conn, arena, "ws", "crew-child")) == null);
    const push_mod = @import("push.zig");
    var unlinked_push: push_mod.Payload = .{ .runtime_id = "r", .workspace_id = "ws", .thread_id = "crew-child", .kind = "completed", .title = "Fix CI" };
    try ops.decoratePush(conn, arena, &unlinked_push);
    try std.testing.expect(unlinked_push.companion == null);

    // Companion home threads never resolve as crew children of another companion,
    // whether the link is hidden or visible.
    try std.testing.expect(try isCompanionThread(conn, HOME_WORKSPACE_ID, juniper.thread_id));
    try std.testing.expect(!(try isCompanionThread(conn, "ws", "crew-child")));
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,hidden,delivery_enabled,parent_workspace_id) values('l-sibling',?,?,?,1,0,null)", .{ HOME_WORKSPACE_ID, moss.thread_id, juniper.thread_id });
    try std.testing.expect((try parentForCrewChild(conn, arena, HOME_WORKSPACE_ID, juniper.thread_id)) == null);
    try conn.exec("update chat_links set hidden=0, delivery_enabled=1 where link_id='l-sibling'", .{});
    try std.testing.expect((try parentForCrewChild(conn, arena, HOME_WORKSPACE_ID, juniper.thread_id)) == null);

    // Historical crew link pointing to a companion's rotated (pre-newConversation)
    // thread no longer resolves as an active crew child.
    const old_juniper_thread = try arena.dupe(u8, juniper.thread_id);
    try conn.exec("update chat_links set hidden=0, delivery_enabled=1 where link_id='l-crew'", .{});
    const rotated = (try newConversation(&env.store, std.testing.io, arena, env.pref, juniper.id, 50)).companion;
    try std.testing.expect(try isCompanionThread(conn, HOME_WORKSPACE_ID, rotated.thread_id));
    try std.testing.expect(!(try isCompanionThread(conn, HOME_WORKSPACE_ID, old_juniper_thread)));
    try std.testing.expect((try parentForCrewChild(conn, arena, "ws", "crew-child")) == null);
}

test "companions.isCrewGrandchild finds workers of a companion's crew chat only" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    const juniper = (try env.create(.{ .name = "Juniper" })).companion;
    const moss = (try env.create(.{ .name = "Moss" })).companion;
    // Juniper -> orchestrator (crew) -> worker.
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,hidden,delivery_enabled,parent_workspace_id) values('l-orch','ws',?,'orch',0,1,?)", .{ juniper.thread_id, HOME_WORKSPACE_ID });
    try conn.execNoArgs("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,hidden,delivery_enabled) values('l-worker','ws','orch','worker',0,1)");
    try std.testing.expect(try isCrewGrandchild(conn, "ws", "worker"));
    try std.testing.expect(!(try isCrewGrandchild(conn, "ws", "orch")));
    // A cleared crew link ends the relationship.
    try conn.execNoArgs("update chat_links set hidden=1 where link_id='l-orch'");
    try std.testing.expect(!(try isCrewGrandchild(conn, "ws", "worker")));
    // A companion's own crew is never another companion's grandchild.
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,hidden,delivery_enabled,parent_workspace_id) values('l-crew','ws',?,'crew',0,1,?)", .{ juniper.thread_id, HOME_WORKSPACE_ID });
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,hidden,delivery_enabled,parent_workspace_id) values('l-sibling',?,?,?,0,1,null)", .{ HOME_WORKSPACE_ID, moss.thread_id, juniper.thread_id });
    try std.testing.expect(!(try isCrewGrandchild(conn, "ws", "crew")));
}

test "companion R6: backfill labels only rows a companion provably sent" {
    var env: TestEnv = undefined;
    try env.init();
    defer env.deinit();
    const conn = env.store.conn;
    try env.addWorkspace("ws");
    const a = (try env.create(.{ .name = "Juniper" })).companion;
    for ([_][]const u8{ "proven", "unlinked", "other-parent", "human" }) |thread_id| {
        _ = try env.store.upsertThread(.{
            .mutation = .{ .request_key = thread_id, .client_id = "test" },
            .workspace_id = "ws",
            .thread = .{ .local_thread_id = thread_id, .title = thread_id },
        });
        try conn.exec(
            "insert into chat_turns(turn_id,workspace_id,local_thread_id,status,started_at_ms,provider,user_message_id) values(?,?,?,'completed',1,'codex',?)",
            .{ thread_id, "ws", thread_id, thread_id },
        );
        try conn.exec("insert into chat_tasks(task_id,workspace_id,local_thread_id,owner,created_at_ms,updated_at_ms) values(?,?,?,'mcp',1,1)", .{ thread_id, "ws", thread_id });
    }
    // proven: origin + crew link under the companion's thread.
    try conn.exec("insert into chat_task_origins(task_id,parent_thread_id) values('proven',?)", .{a.thread_id});
    try conn.exec("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id,parent_workspace_id) values('l1','ws',?,'proven',?)", .{ a.thread_id, HOME_WORKSPACE_ID });
    // unlinked: an origin naming the companion but no link proving it.
    try conn.exec("insert into chat_task_origins(task_id,parent_thread_id) values('unlinked',?)", .{a.thread_id});
    // other-parent: linked under an ordinary chat.
    try conn.execNoArgs("insert into chat_task_origins(task_id,parent_thread_id) values('other-parent','human')");
    try conn.execNoArgs("insert into chat_links(link_id,workspace_id,parent_thread_id,local_thread_id) values('l2','ws','human','other-parent')");

    try std.testing.expectEqual(@as(usize, 1), try message_senders.backfill(conn, HOME_WORKSPACE_ID, 5));
    var row = (try conn.row("select companion_id, name from message_senders where message_id='proven'", .{})).?;
    defer row.deinit();
    try std.testing.expectEqualStrings(a.id, row.text(0));
    try std.testing.expectEqualStrings("Juniper", row.text(1));
    try std.testing.expectEqual(@as(i64, 1), try countRows(conn, "select count(*) from message_senders", .{}));
    // Idempotent on the next open.
    try std.testing.expectEqual(@as(usize, 0), try message_senders.backfill(conn, HOME_WORKSPACE_ID, 6));

    // Deleting the companion purges sender rows on its own threads.
    try message_senders.record(conn, "own-row", HOME_WORKSPACE_ID, a.thread_id, .{ .companion_id = a.id, .name = "Juniper" }, 7);
    _ = try delete(&env.store, std.testing.io, env.arena(), env.pref, a.id);
    try std.testing.expectEqual(@as(i64, 0), try countRows(conn, "select count(*) from message_senders where message_id='own-row'", .{}));
}

/// Comptime replacement for the `**` string repetition removed in Zig 0.17.
fn repeatString(comptime s: []const u8, comptime n: usize) *const [s.len * n:0]u8 {
    const repeated = comptime blk: {
        @setEvalBranchQuota(1000 + 2 * n);
        var buf: [s.len * n:0]u8 = undefined;
        for (0..n) |i| @memcpy(buf[i * s.len ..][0..s.len], s);
        break :blk buf;
    };
    return &repeated;
}
