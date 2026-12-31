//! Companion standing rules, commitments and the recovery snapshot
//! (contract R9.1 / R9.3). Rules are explicit, enforced records of what the
//! user told a companion ("for Richetech: manual checks only, no watch or
//! crew link"); commitments are promised follow-ups; the snapshot is the
//! last verified state a companion checkpointed. All three live in the
//! daemon `state.sqlite`, are created at store open and are purged with the
//! companion. The daemon enforces rules before companion actions run
//! (`check`), and the persona builder reads them through
//! `promptContextAlloc`.

const std = @import("std");
const zqlite = @import("zqlite");
const companions = @import("companions.zig");
const caller_token = @import("caller_token.zig");

const HOME = companions.HOME_WORKSPACE_ID;

pub const METHOD_RULE_LIST = "companion.rule.list";
pub const METHOD_RULE_UPSERT = "companion.rule.upsert";
pub const METHOD_RULE_DELETE = "companion.rule.delete";
pub const METHOD_COMMITMENT_LIST = "companion.commitment.list";
pub const METHOD_COMMITMENT_CREATE = "companion.commitment.create";
pub const METHOD_COMMITMENT_UPDATE = "companion.commitment.update";
pub const METHOD_SNAPSHOT_GET = "companion.snapshot.get";
pub const METHOD_SNAPSHOT_SET = "companion.snapshot.set";

pub const READ_METHODS = [_][]const u8{ METHOD_RULE_LIST, METHOD_COMMITMENT_LIST, METHOD_SNAPSHOT_GET };
pub const MUTATING_METHODS = [_][]const u8{
    METHOD_RULE_UPSERT,       METHOD_RULE_DELETE,  METHOD_COMMITMENT_CREATE,
    METHOD_COMMITMENT_UPDATE, METHOD_SNAPSHOT_SET,
};

pub const SCOPES = [_][]const u8{ "global", "workspace", "thread" };
pub const STATUSES = [_][]const u8{ "open", "done", "dropped" };

pub const MAX_RULES: usize = 50;
pub const MAX_RULE_TEXT_BYTES: usize = 500;
pub const MAX_OPEN_COMMITMENTS: usize = 30;
pub const MAX_COMMITMENT_TEXT_BYTES: usize = 500;
pub const MAX_PROMPT_COMMITMENTS: usize = 5;
pub const MAX_TASK_BYTES: usize = 400;
pub const MAX_VERIFIED_STATE_BYTES: usize = 1200;
const MAX_ID_BYTES: usize = 512;

/// Persona bullets for the R9 tools, for the persona builder to include
/// (one bullet per line).
pub const PERSONA_TOOLS_NOTE =
    \\- Standing rules: when the user states a lasting constraint for a project or a chat ("for the website: manual checks only, no watch or crew link"), record it right away with `add_rule` (scope global, workspace or thread, by id; set manual_only / no_watch / no_link to match) and confirm in one line. Fix or drop one with `update_rule` / `remove_rule`. Verde enforces them: a blocked action returns `rule_blocked`, and a link the rule forbids is skipped (`rule_applied`); tell the user instead of working around it.
    \\- Commitments: when you promise the user a later update ("I'll tell you when the Android release is out"), record it with `commit`; when you deliver it (or it no longer applies), call `resolve_commitment` with done or dropped.
    \\- Checkpoints: after you verify something material (a build passed, a release finished, a fix confirmed), call `checkpoint` with the task and the verified state, so you can pick up from it after a model switch or context compaction.
;

/// Validation failures, each mapped to a wire `error.code` by `errorCode`.
pub const Failure = error{
    InvalidParams,
    NotFound,
    NotCompanionThread,
    TooManyRules,
    TooManyCommitments,
};

/// Wire error code for a failure here; null for storage/internal errors.
pub fn errorCode(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidParams => "invalid_params",
        error.NotFound => "not_found",
        error.NotCompanionThread => "not_companion_thread",
        error.TooManyRules => "too_many_rules",
        error.TooManyCommitments => "too_many_commitments",
        else => companions.errorCode(err),
    };
}

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists companion_rules (
    \\ id text primary key,
    \\ companion_id text not null,
    \\ scope text not null,
    \\ workspace_id text,
    \\ thread_id text,
    \\ text text not null,
    \\ manual_only integer not null default 0,
    \\ no_watch integer not null default 0,
    \\ no_link integer not null default 0,
    \\ source_workspace_id text,
    \\ source_thread_id text,
    \\ source_message_id text,
    \\ created_by text not null default 'user',
    \\ created_at_ms integer not null,
    \\ updated_at_ms integer not null,
    \\ runtime_id text
    \\);
    \\create index if not exists companion_rules_companion_idx on companion_rules(companion_id, created_at_ms);
    \\create table if not exists companion_commitments (
    \\ id text primary key,
    \\ companion_id text not null,
    \\ text text not null,
    \\ workspace_id text,
    \\ thread_id text,
    \\ status text not null default 'open',
    \\ source_message_id text,
    \\ created_at_ms integer not null,
    \\ updated_at_ms integer not null,
    \\ resolved_at_ms integer
    \\);
    \\create index if not exists companion_commitments_companion_idx on companion_commitments(companion_id, status);
    \\create table if not exists companion_snapshots (
    \\ companion_id text primary key,
    \\ task text not null,
    \\ verified_state text not null,
    \\ commitment_id text,
    \\ workspace_id text,
    \\ thread_id text,
    \\ verified_at_ms integer not null,
    \\ source_turn_id text,
    \\ updated_at_ms integer not null
    \\);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
    // Additive column for databases created before remote hosts existed.
    var rows = try conn.rows("pragma table_info(companion_rules)", .{});
    var has_runtime_id = false;
    while (rows.next()) |row| {
        if (std.mem.eql(u8, row.text(1), "runtime_id")) has_runtime_id = true;
    }
    const err = rows.err;
    rows.deinit();
    if (err) |e| return e;
    if (!has_runtime_id) {
        try conn.execNoArgs("alter table companion_rules add column runtime_id text");
    }
}

/// Removes every rule, commitment and the snapshot of a companion. Caller
/// owns the transaction.
pub fn purgeCompanion(conn: zqlite.Conn, companion_id: []const u8) !void {
    try conn.exec("delete from companion_rules where companion_id=?", .{companion_id});
    try conn.exec("delete from companion_commitments where companion_id=?", .{companion_id});
    try conn.exec("delete from companion_snapshots where companion_id=?", .{companion_id});
}

// ---- model ----------------------------------------------------------------------

pub const Rule = struct {
    id: []const u8,
    companion_id: []const u8,
    /// "global" | "workspace" | "thread".
    scope: []const u8,
    runtime_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    text: []const u8,
    manual_only: bool = false,
    no_watch: bool = false,
    no_link: bool = false,
    source_workspace_id: ?[]const u8 = null,
    source_thread_id: ?[]const u8 = null,
    source_message_id: ?[]const u8 = null,
    /// "user" | "companion".
    created_by: []const u8 = "user",
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    /// Display label: "Everywhere", the workspace label, or
    /// "<workspace label> › <thread title>".
    scope_label: []const u8 = "",

    /// `manual_only` implies `no_watch` and `no_link` for enforcement.
    pub fn blocksLink(self: Rule) bool {
        return self.no_link or self.manual_only;
    }
    pub fn blocksWatch(self: Rule) bool {
        return self.no_watch or self.manual_only;
    }

    /// Wire shape (contract R9.1): `source` is nested, null ids are omitted.
    pub fn jsonStringify(self: Rule, s: anytype) !void {
        try s.beginObject();
        try s.objectField("id");
        try s.write(self.id);
        try s.objectField("companion_id");
        try s.write(self.companion_id);
        try s.objectField("scope");
        try s.write(self.scope);
        if (self.runtime_id) |value| {
            try s.objectField("runtime_id");
            try s.write(value);
        }
        if (self.workspace_id) |value| {
            try s.objectField("workspace_id");
            try s.write(value);
        }
        if (self.thread_id) |value| {
            try s.objectField("thread_id");
            try s.write(value);
        }
        try s.objectField("text");
        try s.write(self.text);
        try s.objectField("manual_only");
        try s.write(self.manual_only);
        try s.objectField("no_watch");
        try s.write(self.no_watch);
        try s.objectField("no_link");
        try s.write(self.no_link);
        try s.objectField("source");
        try s.beginObject();
        if (self.source_workspace_id) |value| {
            try s.objectField("workspace_id");
            try s.write(value);
        }
        if (self.source_thread_id) |value| {
            try s.objectField("thread_id");
            try s.write(value);
        }
        if (self.source_message_id) |value| {
            try s.objectField("message_id");
            try s.write(value);
        }
        try s.endObject();
        try s.objectField("created_by");
        try s.write(self.created_by);
        try s.objectField("created_at_ms");
        try s.write(self.created_at_ms);
        try s.objectField("updated_at_ms");
        try s.write(self.updated_at_ms);
        try s.objectField("scope_label");
        try s.write(self.scope_label);
        try s.endObject();
    }
};

pub const Commitment = struct {
    id: []const u8,
    companion_id: []const u8,
    text: []const u8,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    /// "open" | "done" | "dropped".
    status: []const u8 = "open",
    source_message_id: ?[]const u8 = null,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    resolved_at_ms: ?i64 = null,
};

pub const Snapshot = struct {
    companion_id: []const u8,
    task: []const u8,
    verified_state: []const u8,
    commitment_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    verified_at_ms: i64 = 0,
    source_turn_id: ?[]const u8 = null,
    updated_at_ms: i64 = 0,
};

// ---- params ---------------------------------------------------------------------

fn optionalString(object: std.json.ObjectMap, name: []const u8) Failure!?[]const u8 {
    return companions.optionalString(object, name) catch error.InvalidParams;
}

fn optionalBool(object: std.json.ObjectMap, name: []const u8) Failure!?bool {
    return companions.optionalBool(object, name) catch error.InvalidParams;
}

/// An optional id param: empty strings read as absent.
fn optionalId(object: std.json.ObjectMap, name: []const u8) Failure!?[]const u8 {
    const value = (try optionalString(object, name)) orelse return null;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed.len > MAX_ID_BYTES) return error.InvalidParams;
    return trimmed;
}

/// The companion a request acts for: `caller_token` (a companion proving
/// itself; must verify to a companion's current thread) wins over
/// `companion_id` (a user client). `by_companion` tells which it was.
pub const Actor = struct {
    companion: companions.Companion,
    by_companion: bool,
};

pub fn resolveActor(conn: zqlite.Conn, arena: std.mem.Allocator, object: std.json.ObjectMap) !Actor {
    if (try optionalId(object, "caller_token")) |token| {
        const caller = (try caller_token.verifyAlloc(arena, token)) orelse return error.NotCompanionThread;
        const companion = (try companions.findByThread(conn, arena, caller.workspace_id, caller.thread_id)) orelse return error.NotCompanionThread;
        return .{ .companion = companion, .by_companion = true };
    }
    const id = (try optionalId(object, "companion_id")) orelse (try optionalId(object, "id")) orelse return error.InvalidParams;
    const companion = (try companions.find(conn, arena, id)) orelse return error.NotFound;
    return .{ .companion = companion, .by_companion = false };
}

/// The companion acting from `thread_id`'s side: the caller token's
/// companion, else the companion whose thread is `parent_thread_id` (a bare
/// parent may restrict an action, never attribute it). Null when neither.
pub fn actingCompanionId(conn: zqlite.Conn, arena: std.mem.Allocator, token: ?[]const u8, parent_workspace_id: ?[]const u8, parent_thread_id: ?[]const u8) !?[]const u8 {
    if (token) |raw| if (raw.len > 0) {
        if (try caller_token.verifyAlloc(arena, raw)) |caller| {
            if (try companions.idForThread(conn, arena, caller.workspace_id, caller.thread_id)) |id| return id;
        }
    };
    const parent = parent_thread_id orelse return null;
    if (parent.len == 0) return null;
    return try companions.idForThread(conn, arena, parent_workspace_id orelse HOME, parent);
}

/// The latest user message on a companion's own thread (default source). What
/// Verde wrote there for the user is not theirs.
pub fn latestUserMessageId(conn: zqlite.Conn, arena: std.mem.Allocator, thread_id: []const u8) !?[]const u8 {
    var row = (try conn.row(
        "select m.message_id from messages m join threads t on t.id=m.thread_id join workspaces w on w.id=t.workspace_id " ++
            "where w.workspace_id=? and t.local_thread_id=? and m.role=0 and m.message_id is not null and m.message_id<>''" ++ @import("delegation_rows.zig").SQL_NOT_OURS ++ " order by m.sort_index desc limit 1",
        .{ HOME, thread_id },
    )) orelse return null;
    defer row.deinit();
    return try arena.dupe(u8, row.text(0));
}

/// Trims and checks free text: non-empty, at most `max` bytes, valid UTF-8,
/// no control characters.
fn cleanText(raw: []const u8, max: usize, allow_newlines: bool) Failure![]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0 or text.len > max) return error.InvalidParams;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidParams;
    for (text) |c| {
        if (c == 0x7F) return error.InvalidParams;
        if (c < 0x20 and !(allow_newlines and (c == '\n' or c == '\t' or c == '\r'))) return error.InvalidParams;
    }
    return text;
}

fn validRuleId(id: []const u8) bool {
    return validHexId(id, "rule_");
}

fn validHexId(id: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, id, prefix) or id.len != prefix.len + 16) return false;
    for (id[prefix.len..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

fn mintId(arena: std.mem.Allocator, prefix: []const u8) ![]const u8 {
    var bytes: [8]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&bytes);
    return std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, std.fmt.bytesToHex(bytes, .lower) });
}

fn isOneOf(names: []const []const u8, value: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, value)) return true;
    return false;
}

fn workspaceExists(conn: zqlite.Conn, workspace_id: []const u8) !bool {
    var row = (try conn.row("select 1 from workspaces where workspace_id=?", .{workspace_id})) orelse return false;
    row.deinit();
    return true;
}

// ---- rules ----------------------------------------------------------------------

const RULE_COLUMNS =
    "r.id,r.companion_id,r.scope,r.workspace_id,r.thread_id,r.text,r.manual_only,r.no_watch,r.no_link," ++
    "r.source_workspace_id,r.source_thread_id,r.source_message_id,r.created_by,r.created_at_ms,r.updated_at_ms," ++
    "w.label,(select t.title from threads t where t.workspace_id=w.id and t.local_thread_id=r.thread_id),r.runtime_id";
const RULE_FROM = " from companion_rules r left join workspaces w on w.workspace_id=r.workspace_id ";
/// Global, then workspace, then thread rules; oldest first within each.
const RULE_ORDER = " order by case r.scope when 'global' then 0 when 'workspace' then 1 else 2 end, r.created_at_ms, r.rowid";

fn dupeOpt(arena: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |text| try arena.dupe(u8, text) else null;
}

fn readRule(arena: std.mem.Allocator, row: anytype) !Rule {
    const scope = try arena.dupe(u8, row.text(2));
    const workspace_id = try dupeOpt(arena, row.nullableText(3));
    const thread_id = try dupeOpt(arena, row.nullableText(4));
    const workspace_label: []const u8 = if (row.nullableText(15)) |label| (if (label.len > 0) label else workspace_id orelse "") else workspace_id orelse "";
    const scope_label: []const u8 = if (std.mem.eql(u8, scope, "global"))
        "Everywhere"
    else if (std.mem.eql(u8, scope, "workspace"))
        try arena.dupe(u8, workspace_label)
    else
        try std.fmt.allocPrint(arena, "{s} › {s}", .{ workspace_label, row.nullableText(16) orelse thread_id orelse "" });
    return .{
        .id = try arena.dupe(u8, row.text(0)),
        .companion_id = try arena.dupe(u8, row.text(1)),
        .scope = scope,
        .runtime_id = try dupeOpt(arena, row.nullableText(17)),
        .workspace_id = workspace_id,
        .thread_id = thread_id,
        .text = try arena.dupe(u8, row.text(5)),
        .manual_only = row.int(6) != 0,
        .no_watch = row.int(7) != 0,
        .no_link = row.int(8) != 0,
        .source_workspace_id = try dupeOpt(arena, row.nullableText(9)),
        .source_thread_id = try dupeOpt(arena, row.nullableText(10)),
        .source_message_id = try dupeOpt(arena, row.nullableText(11)),
        .created_by = try arena.dupe(u8, row.text(12)),
        .created_at_ms = row.int(13),
        .updated_at_ms = row.int(14),
        .scope_label = scope_label,
    };
}

fn queryRules(conn: zqlite.Conn, arena: std.mem.Allocator, comptime where: []const u8, comptime order: []const u8, args: anytype) ![]Rule {
    var out: std.ArrayList(Rule) = .empty;
    var rows = try conn.rows("select " ++ RULE_COLUMNS ++ RULE_FROM ++ where ++ order, args);
    defer rows.deinit();
    while (rows.next()) |row| try out.append(arena, try readRule(arena, row));
    if (rows.err) |err| return err;
    return out.toOwnedSlice(arena);
}

/// Every rule of a companion, oldest first (`companion.rule.list`).
pub fn listRules(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8) ![]Rule {
    return queryRules(conn, arena, "where r.companion_id=?", " order by r.created_at_ms, r.rowid", .{companion_id});
}

pub fn findRule(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, id: []const u8) !?Rule {
    const found = try queryRules(conn, arena, "where r.companion_id=? and r.id=?", "", .{ companion_id, id });
    return if (found.len > 0) found[0] else null;
}

/// Rules that apply to an action on (workspace W, thread T): every global
/// rule, workspace rules for W, and thread rules for (W, T). Ordered global,
/// workspace, thread.
pub fn applicableRules(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, workspace_id: []const u8, thread_id: ?[]const u8) ![]Rule {
    return queryRules(
        conn,
        arena,
        "where r.companion_id=? and (r.scope='global' or (r.runtime_id is null and r.scope='workspace' and r.workspace_id=?) or (r.runtime_id is null and r.scope='thread' and r.workspace_id=? and ? is not null and r.thread_id=?))",
        RULE_ORDER,
        .{ companion_id, workspace_id, workspace_id, thread_id, thread_id },
    );
}

/// Rules that apply to a remote target `(runtime_id, workspace_id, thread_id)`:
/// global rules apply everywhere; workspace/thread rules match only when they
/// were written against that exact `runtime_id`.
pub fn applicableRemoteRules(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, runtime_id: []const u8, workspace_id: []const u8, thread_id: ?[]const u8) ![]Rule {
    return queryRules(
        conn,
        arena,
        "where r.companion_id=? and (r.scope='global' or (r.runtime_id=? and r.scope='workspace' and r.workspace_id=?) or (r.runtime_id=? and r.scope='thread' and r.workspace_id=? and ? is not null and r.thread_id=?))",
        RULE_ORDER,
        .{ companion_id, runtime_id, workspace_id, runtime_id, workspace_id, thread_id, thread_id },
    );
}

/// `companion.rule.upsert` fields. Null means "not given" (keeps the stored
/// value on update).
pub const RuleInput = struct {
    id: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    runtime_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    text: ?[]const u8 = null,
    manual_only: ?bool = null,
    no_watch: ?bool = null,
    no_link: ?bool = null,
    source_workspace_id: ?[]const u8 = null,
    source_thread_id: ?[]const u8 = null,
    source_message_id: ?[]const u8 = null,
};

pub fn parseRuleInput(object: std.json.ObjectMap) Failure!RuleInput {
    return .{
        .id = try optionalId(object, "id"),
        .scope = try optionalId(object, "scope"),
        .runtime_id = try optionalId(object, "runtime_id"),
        .workspace_id = try optionalId(object, "workspace_id"),
        .thread_id = try optionalId(object, "thread_id"),
        .text = try optionalString(object, "text"),
        .manual_only = try optionalBool(object, "manual_only"),
        .no_watch = try optionalBool(object, "no_watch"),
        .no_link = try optionalBool(object, "no_link"),
        .source_workspace_id = try optionalId(object, "source_workspace_id"),
        .source_thread_id = try optionalId(object, "source_thread_id"),
        .source_message_id = try optionalId(object, "source_message_id"),
    };
}

pub const Upserted = struct { rule: Rule, created: bool };

/// Inserts or updates a rule. `created_by` applies to inserts only. Without
/// an id an identical rule (scope, ids, text) is returned unchanged, so a
/// retried add is idempotent; an unknown well-formed id inserts under it.
pub fn upsertRule(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, input: RuleInput, created_by: []const u8, now_ms: i64) !Upserted {
    const existing: ?Rule = if (input.id) |id| blk: {
        if (!validRuleId(id)) return error.InvalidParams;
        break :blk try findRule(conn, arena, companion_id, id);
    } else null;
    if (existing == null) if (input.id) |id| {
        // Rule ids are global: another companion's id is not reusable.
        if (try conn.row("select 1 from companion_rules where id=?", .{id})) |row| {
            row.deinit();
            return error.NotFound;
        }
    };

    const base: Rule = existing orelse .{ .id = "", .companion_id = companion_id, .scope = "", .text = "" };
    const scope = input.scope orelse base.scope;
    if (!isOneOf(&SCOPES, scope)) return error.InvalidParams;
    const text = try cleanText(input.text orelse base.text, MAX_RULE_TEXT_BYTES, false);
    // A scope change drops ids the new scope does not use.
    var runtime_id: ?[]const u8 = input.runtime_id orelse base.runtime_id;
    var workspace_id: ?[]const u8 = input.workspace_id orelse base.workspace_id;
    var thread_id: ?[]const u8 = input.thread_id orelse base.thread_id;
    if (std.mem.eql(u8, scope, "global")) {
        runtime_id = null;
        workspace_id = null;
        thread_id = null;
    } else if (std.mem.eql(u8, scope, "workspace")) {
        thread_id = null;
        const workspace = workspace_id orelse return error.InvalidParams;
        if (runtime_id == null and !try workspaceExists(conn, workspace)) return error.InvalidParams;
    } else {
        const workspace = workspace_id orelse return error.InvalidParams;
        if (thread_id == null) return error.InvalidParams;
        if (runtime_id == null and !try workspaceExists(conn, workspace)) return error.InvalidParams;
    }
    const manual_only = input.manual_only orelse base.manual_only;
    const no_watch = input.no_watch orelse base.no_watch;
    const no_link = input.no_link orelse base.no_link;

    if (existing) |rule| {
        try conn.exec(
            "update companion_rules set scope=?,runtime_id=?,workspace_id=?,thread_id=?,text=?,manual_only=?,no_watch=?,no_link=?," ++
                "source_workspace_id=coalesce(?,source_workspace_id),source_thread_id=coalesce(?,source_thread_id),source_message_id=coalesce(?,source_message_id),updated_at_ms=? where id=?",
            .{ scope, runtime_id, workspace_id, thread_id, text, @as(i64, @intFromBool(manual_only)), @as(i64, @intFromBool(no_watch)), @as(i64, @intFromBool(no_link)), input.source_workspace_id, input.source_thread_id, input.source_message_id, now_ms, rule.id },
        );
        return .{ .rule = (try findRule(conn, arena, companion_id, rule.id)).?, .created = false };
    }

    if (input.id == null) {
        if (try conn.row(
            "select id from companion_rules where companion_id=? and scope=? and coalesce(runtime_id,'')=coalesce(?,'') and coalesce(workspace_id,'')=coalesce(?,'') and coalesce(thread_id,'')=coalesce(?,'') and text=?",
            .{ companion_id, scope, runtime_id, workspace_id, thread_id, text },
        )) |row| {
            defer row.deinit();
            const id = try arena.dupe(u8, row.text(0));
            return .{ .rule = (try findRule(conn, arena, companion_id, id)).?, .created = false };
        }
    }
    {
        var row = (try conn.row("select count(*) from companion_rules where companion_id=?", .{companion_id})).?;
        defer row.deinit();
        if (row.int(0) >= MAX_RULES) return error.TooManyRules;
    }
    const id = input.id orelse try mintId(arena, "rule_");
    try conn.exec(
        "insert into companion_rules(id,companion_id,scope,runtime_id,workspace_id,thread_id,text,manual_only,no_watch,no_link,source_workspace_id,source_thread_id,source_message_id,created_by,created_at_ms,updated_at_ms) values(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        .{ id, companion_id, scope, runtime_id, workspace_id, thread_id, text, @as(i64, @intFromBool(manual_only)), @as(i64, @intFromBool(no_watch)), @as(i64, @intFromBool(no_link)), input.source_workspace_id, input.source_thread_id, input.source_message_id, created_by, now_ms, now_ms },
    );
    return .{ .rule = (try findRule(conn, arena, companion_id, id)).?, .created = true };
}

pub fn deleteRule(conn: zqlite.Conn, companion_id: []const u8, id: []const u8) !bool {
    try conn.exec("delete from companion_rules where companion_id=? and id=?", .{ companion_id, id });
    return conn.changes() > 0;
}

/// What a `companion.rule.delete` result names as `removed`, so a
/// "📌 Rule removed" notice can still say which rule it was after the list
/// no longer has it.
pub const Removed = struct {
    id: []const u8,
    scope: []const u8,
    runtime_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    text: []const u8,
    scope_label: []const u8,
};

/// Deletes a rule and returns what it was (null when there was nothing to delete).
pub fn takeRule(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, id: []const u8) !?Removed {
    const rule = (try findRule(conn, arena, companion_id, id)) orelse return null;
    if (!try deleteRule(conn, companion_id, id)) return null;
    return .{ .id = rule.id, .scope = rule.scope, .runtime_id = rule.runtime_id, .workspace_id = rule.workspace_id, .thread_id = rule.thread_id, .text = rule.text, .scope_label = rule.scope_label };
}

// ---- enforcement ----------------------------------------------------------------

pub const Action = enum {
    /// Creating a crew link (open_chat with a parent, send/steer link).
    link,
    /// Watching a turn (tail_chat_turn, auto-report subscriptions).
    watch,
    /// Creating, changing or running a routine/schedule.
    schedule,
};

/// The rule that stops (or reshapes) an action.
pub const Hit = struct {
    rule_id: []const u8,
    text: []const u8,
};

/// `rule_applied` result field for an action that ran without its link.
pub const Applied = struct {
    rule_id: []const u8,
    text: []const u8,
    effect: []const u8 = "not_linked",
};

pub const BLOCKED_CODE = "rule_blocked";

/// The applicable rule (most specific first) that forbids `action` for this
/// companion on (workspace, thread), or null.
pub fn check(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, workspace_id: []const u8, thread_id: ?[]const u8, action: Action) !?Hit {
    const rules = try applicableRules(conn, arena, companion_id, workspace_id, thread_id);
    var index = rules.len;
    while (index > 0) {
        index -= 1;
        const rule = rules[index];
        const hit = switch (action) {
            .link => rule.blocksLink(),
            .watch => rule.blocksWatch(),
            .schedule => rule.manual_only,
        };
        if (hit) return .{ .rule_id = rule.id, .text = rule.text };
    }
    return null;
}

/// Checks standing rules against a remote target `(runtime_id, workspace_id, thread_id)`.
pub fn checkRemote(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, runtime_id: []const u8, workspace_id: []const u8, thread_id: ?[]const u8, action: Action) !?Hit {
    const rules = try applicableRemoteRules(conn, arena, companion_id, runtime_id, workspace_id, thread_id);
    var index = rules.len;
    while (index > 0) {
        index -= 1;
        const rule = rules[index];
        const hit = switch (action) {
            .link => rule.blocksLink(),
            .watch => rule.blocksWatch(),
            .schedule => rule.manual_only,
        };
        if (hit) return .{ .rule_id = rule.id, .text = rule.text };
    }
    return null;
}

/// A link of (workspace, thread) under `parent_thread_id` that the acting
/// companion's rules forbid: the action runs unlinked and reports this.
/// The acting companion is the caller token's, else the parent's (a bare
/// parent may restrict, never attribute).
pub fn linkBlock(conn: zqlite.Conn, arena: std.mem.Allocator, token: ?[]const u8, parent_workspace_id: ?[]const u8, parent_thread_id: ?[]const u8, workspace_id: []const u8, thread_id: ?[]const u8) !?Applied {
    const companion_id = (try actingCompanionId(conn, arena, token, parent_workspace_id, parent_thread_id)) orelse return null;
    const hit = (try check(conn, arena, companion_id, workspace_id, thread_id, .link)) orelse return null;
    return .{ .rule_id = hit.rule_id, .text = hit.text };
}

/// A companion-proven watch (tail) of a turn on (workspace, thread) that its
/// rules forbid. Its own Companions-workspace threads are never blocked.
pub fn watchBlock(conn: zqlite.Conn, arena: std.mem.Allocator, token: ?[]const u8, workspace_id: []const u8, thread_id: ?[]const u8) !?Hit {
    if (std.mem.eql(u8, workspace_id, HOME)) return null;
    const companion_id = (try actingCompanionId(conn, arena, token, null, null)) orelse return null;
    return check(conn, arena, companion_id, workspace_id, thread_id, .watch);
}

/// A routine/schedule the acting companion's `manual_only` rules forbid on
/// (workspace, thread).
pub fn scheduleBlock(conn: zqlite.Conn, arena: std.mem.Allocator, token: ?[]const u8, parent_workspace_id: ?[]const u8, parent_thread_id: ?[]const u8, workspace_id: []const u8, thread_id: ?[]const u8) !?Hit {
    const companion_id = (try actingCompanionId(conn, arena, token, parent_workspace_id, parent_thread_id)) orelse return null;
    return check(conn, arena, companion_id, workspace_id, thread_id, .schedule);
}

/// `Blocked by rule <rule_id>: <text>`.
pub fn blockedMessageAlloc(arena: std.mem.Allocator, hit: Hit) ![]u8 {
    return std.fmt.allocPrint(arena, "Blocked by rule {s}: {s}", .{ hit.rule_id, hit.text });
}

// ---- commitments ----------------------------------------------------------------

const COMMITMENT_COLUMNS = "id,companion_id,text,workspace_id,thread_id,status,source_message_id,created_at_ms,updated_at_ms,resolved_at_ms";

fn readCommitment(arena: std.mem.Allocator, row: anytype) !Commitment {
    return .{
        .id = try arena.dupe(u8, row.text(0)),
        .companion_id = try arena.dupe(u8, row.text(1)),
        .text = try arena.dupe(u8, row.text(2)),
        .workspace_id = try dupeOpt(arena, row.nullableText(3)),
        .thread_id = try dupeOpt(arena, row.nullableText(4)),
        .status = try arena.dupe(u8, row.text(5)),
        .source_message_id = try dupeOpt(arena, row.nullableText(6)),
        .created_at_ms = row.int(7),
        .updated_at_ms = row.int(8),
        .resolved_at_ms = row.nullableInt(9),
    };
}

/// Open commitments first, newest first; resolved ones only when asked.
/// `limit` 0 = no limit.
pub fn listCommitments(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, include_resolved: bool, limit: usize) ![]Commitment {
    var out: std.ArrayList(Commitment) = .empty;
    var rows = try conn.rows(
        "select " ++ COMMITMENT_COLUMNS ++ " from companion_commitments where companion_id=? and (? or status='open') " ++
            "order by case status when 'open' then 0 else 1 end, created_at_ms desc, rowid desc limit ?",
        .{ companion_id, @as(i64, @intFromBool(include_resolved)), if (limit == 0) @as(i64, -1) else @as(i64, @intCast(limit)) },
    );
    defer rows.deinit();
    while (rows.next()) |row| try out.append(arena, try readCommitment(arena, row));
    if (rows.err) |err| return err;
    return out.toOwnedSlice(arena);
}

pub fn findCommitment(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, id: []const u8) !?Commitment {
    var row = (try conn.row("select " ++ COMMITMENT_COLUMNS ++ " from companion_commitments where companion_id=? and id=?", .{ companion_id, id })) orelse return null;
    defer row.deinit();
    return try readCommitment(arena, row);
}

pub const CommitmentInput = struct {
    text: []const u8,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    source_message_id: ?[]const u8 = null,
};

pub const CreatedCommitment = struct { commitment: Commitment, created: bool };

/// Records an open commitment; the same open text again returns it.
pub fn createCommitment(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, input: CommitmentInput, now_ms: i64) !CreatedCommitment {
    const text = try cleanText(input.text, MAX_COMMITMENT_TEXT_BYTES, false);
    if (input.thread_id != null and input.workspace_id == null) return error.InvalidParams;
    if (try conn.row("select id from companion_commitments where companion_id=? and status='open' and text=?", .{ companion_id, text })) |row| {
        defer row.deinit();
        const id = try arena.dupe(u8, row.text(0));
        return .{ .commitment = (try findCommitment(conn, arena, companion_id, id)).?, .created = false };
    }
    {
        var row = (try conn.row("select count(*) from companion_commitments where companion_id=? and status='open'", .{companion_id})).?;
        defer row.deinit();
        if (row.int(0) >= MAX_OPEN_COMMITMENTS) return error.TooManyCommitments;
    }
    const id = try mintId(arena, "cmt_");
    try conn.exec(
        "insert into companion_commitments(" ++ COMMITMENT_COLUMNS ++ ") values(?,?,?,?,?,'open',?,?,?,null)",
        .{ id, companion_id, text, input.workspace_id, input.thread_id, input.source_message_id, now_ms, now_ms },
    );
    return .{ .commitment = (try findCommitment(conn, arena, companion_id, id)).?, .created = true };
}

/// Changes a commitment's status and/or text. `resolved_at_ms` is set when
/// it leaves `open` and cleared when it is reopened.
pub fn updateCommitment(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, id: []const u8, status: ?[]const u8, text: ?[]const u8, now_ms: i64) !Commitment {
    const current = (try findCommitment(conn, arena, companion_id, id)) orelse return error.NotFound;
    if (status == null and text == null) return error.InvalidParams;
    const next_status = status orelse current.status;
    if (!isOneOf(&STATUSES, next_status)) return error.InvalidParams;
    const next_text = if (text) |raw| try cleanText(raw, MAX_COMMITMENT_TEXT_BYTES, false) else current.text;
    const reopening = std.mem.eql(u8, next_status, "open") and !std.mem.eql(u8, current.status, "open");
    if (reopening) {
        var row = (try conn.row("select count(*) from companion_commitments where companion_id=? and status='open'", .{companion_id})).?;
        defer row.deinit();
        if (row.int(0) >= MAX_OPEN_COMMITMENTS) return error.TooManyCommitments;
    }
    const resolved_at: ?i64 = if (std.mem.eql(u8, next_status, "open"))
        null
    else if (std.mem.eql(u8, current.status, next_status))
        current.resolved_at_ms
    else
        now_ms;
    try conn.exec(
        "update companion_commitments set status=?,text=?,resolved_at_ms=?,updated_at_ms=? where companion_id=? and id=?",
        .{ next_status, next_text, resolved_at, now_ms, companion_id, id },
    );
    return (try findCommitment(conn, arena, companion_id, id)).?;
}

// ---- snapshot -------------------------------------------------------------------

pub const SnapshotInput = struct {
    task: []const u8,
    verified_state: []const u8,
    commitment_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    source_turn_id: ?[]const u8 = null,
};

pub fn getSnapshot(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8) !?Snapshot {
    var row = (try conn.row(
        "select companion_id,task,verified_state,commitment_id,workspace_id,thread_id,verified_at_ms,source_turn_id,updated_at_ms from companion_snapshots where companion_id=?",
        .{companion_id},
    )) orelse return null;
    defer row.deinit();
    return .{
        .companion_id = try arena.dupe(u8, row.text(0)),
        .task = try arena.dupe(u8, row.text(1)),
        .verified_state = try arena.dupe(u8, row.text(2)),
        .commitment_id = try dupeOpt(arena, row.nullableText(3)),
        .workspace_id = try dupeOpt(arena, row.nullableText(4)),
        .thread_id = try dupeOpt(arena, row.nullableText(5)),
        .verified_at_ms = row.int(6),
        .source_turn_id = try dupeOpt(arena, row.nullableText(7)),
        .updated_at_ms = row.int(8),
    };
}

/// Replaces the companion's one recovery snapshot (`checkpoint`). Over-cap
/// task (400 bytes) or verified state (1200 bytes) is refused, not clipped.
pub fn setSnapshot(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, input: SnapshotInput, now_ms: i64) !Snapshot {
    const task = try cleanText(input.task, MAX_TASK_BYTES, true);
    const verified_state = try cleanText(input.verified_state, MAX_VERIFIED_STATE_BYTES, true);
    if (input.commitment_id) |id| if ((try findCommitment(conn, arena, companion_id, id)) == null) return error.NotFound;
    try conn.exec(
        "insert into companion_snapshots(companion_id,task,verified_state,commitment_id,workspace_id,thread_id,verified_at_ms,source_turn_id,updated_at_ms) values(?,?,?,?,?,?,?,?,?) " ++
            "on conflict(companion_id) do update set task=excluded.task,verified_state=excluded.verified_state,commitment_id=excluded.commitment_id," ++
            "workspace_id=excluded.workspace_id,thread_id=excluded.thread_id,verified_at_ms=excluded.verified_at_ms,source_turn_id=excluded.source_turn_id,updated_at_ms=excluded.updated_at_ms",
        .{ companion_id, task, verified_state, input.commitment_id, input.workspace_id, input.thread_id, now_ms, input.source_turn_id, now_ms },
    );
    return (try getSnapshot(conn, arena, companion_id)).?;
}

// ---- prompt context -------------------------------------------------------------

/// Rules, open commitments and the snapshot for a companion's prompt. Owns
/// its memory; free with `deinit`.
pub const PromptContext = struct {
    arena_state: std.heap.ArenaAllocator,
    /// Global, then workspace, then thread rules; oldest first in each.
    rules: []const Rule = &.{},
    /// Open only, newest first, at most `MAX_PROMPT_COMMITMENTS`.
    commitments: []const Commitment = &.{},
    snapshot: ?Snapshot = null,

    pub fn deinit(self: *PromptContext) void {
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// One line per rule: `- [rule_…] <scope label>: <text> (manual only,
    /// no watch, no Crew link)`. "" when there are none.
    pub fn rulesTextAlloc(self: PromptContext, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        for (self.rules) |rule| {
            try out.writer.print("- [{s}] {s}: {s}", .{ rule.id, rule.scope_label, rule.text });
            var flags: [3][]const u8 = undefined;
            var count: usize = 0;
            if (rule.manual_only) {
                flags[count] = "manual only";
                count += 1;
            }
            if (rule.blocksWatch()) {
                flags[count] = "no watch";
                count += 1;
            }
            if (rule.blocksLink()) {
                flags[count] = "no Crew link";
                count += 1;
            }
            if (count > 0) {
                try out.writer.writeAll(" (");
                for (flags[0..count], 0..) |flag, i| {
                    if (i > 0) try out.writer.writeAll(", ");
                    try out.writer.writeAll(flag);
                }
                try out.writer.writeAll(")");
            }
            try out.writer.writeAll("\n");
        }
        return out.toOwnedSlice();
    }

    /// One line per open commitment: `- [cmt_…] <text>`. "" when none.
    pub fn commitmentsTextAlloc(self: PromptContext, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        for (self.commitments) |commitment| try out.writer.print("- [{s}] {s}\n", .{ commitment.id, commitment.text });
        return out.toOwnedSlice();
    }

    /// `<recovery_snapshot verified="<age> ago">` block with the task and
    /// the last verified state; "" without a snapshot.
    pub fn snapshotTextAlloc(self: PromptContext, allocator: std.mem.Allocator, now_ms: i64) ![]u8 {
        const snapshot = self.snapshot orelse return allocator.dupe(u8, "");
        var age_buf: [32]u8 = undefined;
        const age = ageText(&age_buf, now_ms - snapshot.verified_at_ms);
        return std.fmt.allocPrint(
            allocator,
            "<recovery_snapshot verified=\"{s} ago\">\nLast verified state (from your own checkpoint; re-check before relying on it).\ntask: {s}\nverified state: {s}\n</recovery_snapshot>\n",
            .{ age, snapshot.task, snapshot.verified_state },
        );
    }
};

fn ageText(buf: []u8, delta_ms: i64) []const u8 {
    const seconds = @divTrunc(@max(delta_ms, 0), std.time.ms_per_s);
    return (if (seconds < 60)
        std.fmt.bufPrint(buf, "{d}s", .{seconds})
    else if (seconds < 3600)
        std.fmt.bufPrint(buf, "{d}m", .{@divTrunc(seconds, 60)})
    else if (seconds < 86400)
        std.fmt.bufPrint(buf, "{d}h", .{@divTrunc(seconds, 3600)})
    else
        std.fmt.bufPrint(buf, "{d}d", .{@divTrunc(seconds, 86400)})) catch "?";
}

/// The rules, up to 5 open commitments and the snapshot for a companion's
/// prompt. With `workspace_id` null or the Companions workspace (the
/// companion's own thread) every rule is returned, since each constrains
/// actions taken from that thread; any other (workspace, thread) returns the
/// rules applicable to it.
pub fn promptContextAlloc(conn: zqlite.Conn, allocator: std.mem.Allocator, companion_id: []const u8, workspace_id: ?[]const u8, thread_id: ?[]const u8) !PromptContext {
    var ctx: PromptContext = .{ .arena_state = std.heap.ArenaAllocator.init(allocator) };
    errdefer ctx.arena_state.deinit();
    const arena = ctx.arena_state.allocator();
    const own_thread = workspace_id == null or std.mem.eql(u8, workspace_id.?, HOME);
    ctx.rules = if (own_thread)
        try queryRules(conn, arena, "where r.companion_id=?", RULE_ORDER, .{companion_id})
    else
        try applicableRules(conn, arena, companion_id, workspace_id.?, thread_id);
    ctx.commitments = try listCommitments(conn, arena, companion_id, false, MAX_PROMPT_COMMITMENTS);
    ctx.snapshot = try getSnapshot(conn, arena, companion_id);
    return ctx;
}

// ---- tests ----------------------------------------------------------------------

const TestDb = struct {
    tmp: std.testing.TmpDir,
    pref: []u8,
    store: companions_store.Store,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *TestDb) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &path_buf);
        self.pref = try std.testing.allocator.dupe(u8, path_buf[0..len]);
        errdefer std.testing.allocator.free(self.pref);
        const db_path = try std.fs.path.join(std.testing.allocator, &.{ self.pref, "state.sqlite" });
        defer std.testing.allocator.free(db_path);
        self.store = try companions_store.Store.init(std.testing.allocator, db_path);
        self.arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    }

    fn deinit(self: *TestDb) void {
        self.arena_state.deinit();
        self.store.deinit();
        std.testing.allocator.free(self.pref);
        self.tmp.cleanup();
    }

    fn arena(self: *TestDb) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn addWorkspace(self: *TestDb, id: []const u8, label: []const u8) !void {
        _ = try self.store.upsertWorkspace(.{
            .mutation = .{ .request_key = id, .client_id = "test" },
            .workspace = .{ .workspace_id = id, .label = label, .path = id },
        });
    }

    fn companion(self: *TestDb, name: []const u8) !companions.Companion {
        return (try companions.create(&self.store, std.testing.io, self.arena(), self.pref, .{ .name = name, .provider = "codex", .model = "gpt-5" }, 1)).companion;
    }
};

const companions_store = @import("store.zig");

test "companion rules: idempotent upserts, stable ids, validation and limits" {
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const conn = db.store.conn;
    const arena = db.arena();
    try db.addWorkspace("ws-rt", "Richetech");
    const juniper = try db.companion("Juniper");

    const added = try upsertRule(conn, arena, juniper.id, .{ .scope = "workspace", .workspace_id = "ws-rt", .text = "  manual checks only, no watch or crew link ", .manual_only = true }, "companion", 10);
    try std.testing.expect(added.created);
    try std.testing.expect(validRuleId(added.rule.id));
    try std.testing.expectEqualStrings("manual checks only, no watch or crew link", added.rule.text);
    try std.testing.expectEqualStrings("Richetech", added.rule.scope_label);
    try std.testing.expectEqualStrings("companion", added.rule.created_by);
    try std.testing.expect(added.rule.blocksLink() and added.rule.blocksWatch());
    // Stored flags stay as set; manual_only implies the rest for enforcement.
    try std.testing.expect(!added.rule.no_watch and !added.rule.no_link);

    // A retried add returns the same rule.
    const again = try upsertRule(conn, arena, juniper.id, .{ .scope = "workspace", .workspace_id = "ws-rt", .text = "manual checks only, no watch or crew link", .manual_only = true }, "companion", 11);
    try std.testing.expect(!again.created);
    try std.testing.expectEqualStrings(added.rule.id, again.rule.id);

    // Update by id: omitted fields keep their values, created_by is kept.
    const updated = try upsertRule(conn, arena, juniper.id, .{ .id = added.rule.id, .no_link = true }, "user", 12);
    try std.testing.expect(!updated.created);
    try std.testing.expectEqualStrings(added.rule.id, updated.rule.id);
    try std.testing.expect(updated.rule.no_link and updated.rule.manual_only);
    try std.testing.expectEqualStrings("companion", updated.rule.created_by);
    try std.testing.expectEqual(@as(i64, 12), updated.rule.updated_at_ms);
    try std.testing.expectEqual(@as(i64, 10), updated.rule.created_at_ms);

    // A client-chosen well-formed id inserts once, then updates.
    const chosen = try upsertRule(conn, arena, juniper.id, .{ .id = "rule_00112233aabbccdd", .scope = "global", .text = "Never push to main" }, "user", 13);
    try std.testing.expect(chosen.created);
    try std.testing.expectEqualStrings("Everywhere", chosen.rule.scope_label);
    try std.testing.expect(!(try upsertRule(conn, arena, juniper.id, .{ .id = "rule_00112233aabbccdd", .scope = "global", .text = "Never push to main" }, "user", 14)).created);

    // Validation.
    const Bad = struct { input: RuleInput };
    for ([_]Bad{
        .{ .input = .{ .scope = "galaxy", .text = "x" } },
        .{ .input = .{ .scope = "workspace", .text = "x" } },
        .{ .input = .{ .scope = "workspace", .workspace_id = "nope", .text = "x" } },
        .{ .input = .{ .scope = "thread", .workspace_id = "ws-rt", .text = "x" } },
        .{ .input = .{ .scope = "global", .text = "   " } },
        .{ .input = .{ .scope = "global", .text = "a\nb" } },
        .{ .input = .{ .scope = "global", .text = &@as([501]u8, @splat('x')) } },
        .{ .input = .{ .id = "rule_nothex", .scope = "global", .text = "x" } },
    }) |case| try std.testing.expectError(error.InvalidParams, upsertRule(conn, arena, juniper.id, case.input, "user", 20));
    // An unknown id without a scope cannot be inserted.
    try std.testing.expectError(error.InvalidParams, upsertRule(conn, arena, juniper.id, .{ .id = "rule_00112233aabbccde", .text = "x" }, "user", 20));
    // Another companion cannot take over a rule id.
    const otto = try db.companion("Otto");
    try std.testing.expectError(error.NotFound, upsertRule(conn, arena, otto.id, .{ .id = added.rule.id, .scope = "global", .text = "x" }, "user", 21));

    // At most 50 rules per companion.
    var index: usize = (try listRules(conn, arena, juniper.id)).len;
    while (index < MAX_RULES) : (index += 1) {
        _ = try upsertRule(conn, arena, juniper.id, .{ .scope = "global", .text = try std.fmt.allocPrint(arena, "rule {d}", .{index}) }, "user", 30);
    }
    try std.testing.expectError(error.TooManyRules, upsertRule(conn, arena, juniper.id, .{ .scope = "global", .text = "one too many" }, "user", 31));
    try std.testing.expectEqual(@as(usize, 0), (try listRules(conn, arena, otto.id)).len);

    // Delete is idempotent.
    try std.testing.expect(try deleteRule(conn, juniper.id, added.rule.id));
    try std.testing.expect(!try deleteRule(conn, juniper.id, added.rule.id));
    try std.testing.expect(!try deleteRule(conn, otto.id, chosen.rule.id));
    // takeRule hands back what it deleted (for the "Rule removed" notice).
    const doomed = try upsertRule(conn, arena, otto.id, .{ .scope = "workspace", .workspace_id = "ws-rt", .text = "No crew links for Richetech" }, "user", 40);
    try std.testing.expect(try takeRule(conn, arena, juniper.id, doomed.rule.id) == null);
    const taken = (try takeRule(conn, arena, otto.id, doomed.rule.id)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(doomed.rule.id, taken.id);
    try std.testing.expectEqualStrings("workspace", taken.scope);
    try std.testing.expectEqualStrings("ws-rt", taken.workspace_id.?);
    try std.testing.expectEqualStrings("No crew links for Richetech", taken.text);
    try std.testing.expectEqualStrings("Richetech", taken.scope_label);
    try std.testing.expect(try takeRule(conn, arena, otto.id, doomed.rule.id) == null);

    // Remote-scoped rules preserve runtime_id in takeRule's Removed result.
    const remote = try upsertRule(conn, arena, otto.id, .{
        .scope = "workspace",
        .runtime_id = "rt-remote-box",
        .workspace_id = "ws-remote",
        .text = "Manual checks on remote box",
    }, "user", 41);
    const taken_remote = (try takeRule(conn, arena, otto.id, remote.rule.id)) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("rt-remote-box", taken_remote.runtime_id orelse return error.TestExpectedEqual);
}

test "companion rules: applicable resolution, enforcement checks and the wire shape" {
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const conn = db.store.conn;
    const arena = db.arena();
    try db.addWorkspace("ws-rt", "Richetech");
    try db.addWorkspace("ws-other", "Other");
    const juniper = try db.companion("Juniper");

    const global = (try upsertRule(conn, arena, juniper.id, .{ .scope = "global", .text = "Be brief" }, "user", 1)).rule;
    const richetech = (try upsertRule(conn, arena, juniper.id, .{ .scope = "workspace", .workspace_id = "ws-rt", .text = "manual checks only, no watch or crew link", .manual_only = true, .no_watch = true, .no_link = true }, "user", 2)).rule;
    const thread = (try upsertRule(conn, arena, juniper.id, .{ .scope = "thread", .workspace_id = "ws-other", .thread_id = "t-1", .text = "No crew link here", .no_link = true, .source_message_id = "m-9" }, "user", 3)).rule;

    const on_rt = try applicableRules(conn, arena, juniper.id, "ws-rt", "anything");
    try std.testing.expectEqual(@as(usize, 2), on_rt.len);
    try std.testing.expectEqualStrings(global.id, on_rt[0].id);
    try std.testing.expectEqualStrings(richetech.id, on_rt[1].id);
    const on_thread = try applicableRules(conn, arena, juniper.id, "ws-other", "t-1");
    try std.testing.expectEqual(@as(usize, 2), on_thread.len);
    try std.testing.expectEqualStrings(thread.id, on_thread[1].id);
    try std.testing.expectEqual(@as(usize, 1), (try applicableRules(conn, arena, juniper.id, "ws-other", "t-2")).len);
    try std.testing.expectEqual(@as(usize, 1), (try applicableRules(conn, arena, juniper.id, "ws-other", null)).len);

    // Enforcement decisions.
    for ([_]Action{ .link, .watch, .schedule }) |action| {
        const hit = (try check(conn, arena, juniper.id, "ws-rt", "t-x", action)).?;
        try std.testing.expectEqualStrings(richetech.id, hit.rule_id);
    }
    try std.testing.expectEqualStrings(thread.id, (try check(conn, arena, juniper.id, "ws-other", "t-1", .link)).?.rule_id);
    try std.testing.expect((try check(conn, arena, juniper.id, "ws-other", "t-1", .watch)) == null);
    try std.testing.expect((try check(conn, arena, juniper.id, "ws-other", "t-2", .link)) == null);
    try std.testing.expect((try check(conn, arena, juniper.id, "ws-other", null, .schedule)) == null);
    const blocked = try blockedMessageAlloc(arena, .{ .rule_id = richetech.id, .text = richetech.text });
    try std.testing.expect(std.mem.startsWith(u8, blocked, "Blocked by rule rule_"));
    try std.testing.expect(std.mem.endsWith(u8, blocked, ": manual checks only, no watch or crew link"));

    // Wire shape: nested source, null ids omitted.
    const json = try std.json.Stringify.valueAlloc(arena, thread, .{});
    try std.testing.expect(std.mem.indexOf(u8, json, "\"scope\":\"thread\",\"workspace_id\":\"ws-other\",\"thread_id\":\"t-1\",\"text\":\"No crew link here\",\"manual_only\":false,\"no_watch\":false,\"no_link\":true,\"source\":{\"message_id\":\"m-9\"},\"created_by\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, try std.json.Stringify.valueAlloc(arena, global, .{}), "\"scope\":\"global\",\"text\"") != null);

    // Acting companion: a proven token, or a bare parent for restrictions.
    const token = try caller_token.mintAlloc(arena, HOME, juniper.thread_id);
    try std.testing.expectEqualStrings(richetech.id, (try linkBlock(conn, arena, token, null, null, "ws-rt", "c")).?.rule_id);
    try std.testing.expectEqualStrings(richetech.id, (try linkBlock(conn, arena, null, HOME, juniper.thread_id, "ws-rt", "c")).?.rule_id);
    try std.testing.expect((try linkBlock(conn, arena, null, "ws-rt", "plain-parent", "ws-rt", "c")) == null);
    try std.testing.expect((try linkBlock(conn, arena, "vct1.Zm9v.YmFy.00000000000000000000000000000000", null, null, "ws-rt", "c")) == null);
    try std.testing.expect((try watchBlock(conn, arena, token, "ws-rt", "c")) != null);
    try std.testing.expect((try watchBlock(conn, arena, null, "ws-rt", "c")) == null);
    try std.testing.expect((try watchBlock(conn, arena, token, HOME, juniper.thread_id)) == null);
    try std.testing.expect((try scheduleBlock(conn, arena, null, HOME, juniper.thread_id, "ws-rt", null)) != null);
    try std.testing.expect((try scheduleBlock(conn, arena, token, null, null, "ws-other", null)) == null);

    // Prompt context: own thread sees every rule; a target only its own.
    var own = try promptContextAlloc(conn, std.testing.allocator, juniper.id, HOME, juniper.thread_id);
    defer own.deinit();
    try std.testing.expectEqual(@as(usize, 3), own.rules.len);
    const lines = try own.rulesTextAlloc(std.testing.allocator);
    defer std.testing.allocator.free(lines);
    try std.testing.expect(std.mem.indexOf(u8, lines, "] Richetech: manual checks only, no watch or crew link (manual only, no watch, no Crew link)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "] Everywhere: Be brief\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "] Other › t-1: No crew link here (no Crew link)\n") != null);
    var target = try promptContextAlloc(conn, std.testing.allocator, juniper.id, "ws-rt", null);
    defer target.deinit();
    try std.testing.expectEqual(@as(usize, 2), target.rules.len);
}

test "companion commitments and snapshot: caps, idempotence, prompt context, purge on delete" {
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const conn = db.store.conn;
    const arena = db.arena();
    try db.addWorkspace("ws-rt", "Richetech");
    const juniper = try db.companion("Juniper");
    const otto = try db.companion("Otto");

    const first = try createCommitment(conn, arena, juniper.id, .{ .text = "send the user the Android release update", .workspace_id = "ws-rt" }, 10);
    try std.testing.expect(first.created);
    try std.testing.expect(validHexId(first.commitment.id, "cmt_"));
    try std.testing.expect(!(try createCommitment(conn, arena, juniper.id, .{ .text = "send the user the Android release update" }, 11)).created);
    try std.testing.expectError(error.InvalidParams, createCommitment(conn, arena, juniper.id, .{ .text = "" }, 11));
    try std.testing.expectError(error.InvalidParams, createCommitment(conn, arena, juniper.id, .{ .text = "x", .thread_id = "t" }, 11));

    // Resolve, reopen, and the open cap.
    const done = try updateCommitment(conn, arena, juniper.id, first.commitment.id, "done", null, 20);
    try std.testing.expectEqualStrings("done", done.status);
    try std.testing.expectEqual(@as(?i64, 20), done.resolved_at_ms);
    try std.testing.expectError(error.InvalidParams, updateCommitment(conn, arena, juniper.id, first.commitment.id, "finished", null, 21));
    try std.testing.expectError(error.NotFound, updateCommitment(conn, arena, otto.id, first.commitment.id, "done", null, 21));
    const reopened = try updateCommitment(conn, arena, juniper.id, first.commitment.id, "open", "send the Android update", 22);
    try std.testing.expect(reopened.resolved_at_ms == null);
    try std.testing.expectEqualStrings("send the Android update", reopened.text);
    var index: usize = 1;
    while (index < MAX_OPEN_COMMITMENTS) : (index += 1) {
        _ = try createCommitment(conn, arena, juniper.id, .{ .text = try std.fmt.allocPrint(arena, "promise {d}", .{index}) }, 30 + @as(i64, @intCast(index)));
    }
    try std.testing.expectError(error.TooManyCommitments, createCommitment(conn, arena, juniper.id, .{ .text = "one more" }, 100));
    _ = try updateCommitment(conn, arena, juniper.id, first.commitment.id, "dropped", null, 101);
    const more = try createCommitment(conn, arena, juniper.id, .{ .text = "one more" }, 102);
    // A text-only edit is fine at the cap; reopening the dropped one is not.
    _ = try updateCommitment(conn, arena, juniper.id, more.commitment.id, null, "one more", 103);
    try std.testing.expectError(error.TooManyCommitments, updateCommitment(conn, arena, juniper.id, first.commitment.id, "open", null, 104));
    try std.testing.expectEqual(@as(usize, MAX_OPEN_COMMITMENTS), (try listCommitments(conn, arena, juniper.id, false, 0)).len);
    try std.testing.expectEqual(@as(usize, MAX_OPEN_COMMITMENTS + 1), (try listCommitments(conn, arena, juniper.id, true, 0)).len);

    // Snapshot caps (refused, not clipped) and replacement.
    try std.testing.expectError(error.InvalidParams, setSnapshot(conn, arena, juniper.id, .{ .task = &@as([401]u8, @splat('x')), .verified_state = "ok" }, 200));
    try std.testing.expectError(error.InvalidParams, setSnapshot(conn, arena, juniper.id, .{ .task = "release", .verified_state = &@as([1201]u8, @splat('y')) }, 200));
    try std.testing.expectError(error.NotFound, setSnapshot(conn, arena, juniper.id, .{ .task = "release", .verified_state = "ok", .commitment_id = "cmt_0000000000000000" }, 200));
    _ = try setSnapshot(conn, arena, juniper.id, .{ .task = &@as([400]u8, @splat('x')), .verified_state = &@as([1200]u8, @splat('y')) }, 200);
    const snap = try setSnapshot(conn, arena, juniper.id, .{ .task = "Richetech v0.10.0 release", .verified_state = "Android build passed\niOS pending", .commitment_id = first.commitment.id, .workspace_id = "ws-rt" }, 300);
    try std.testing.expectEqualStrings("Richetech v0.10.0 release", snap.task);
    try std.testing.expectEqual(@as(i64, 300), snap.verified_at_ms);

    // Prompt context: up to 5 open commitments, newest first, and the snapshot.
    var ctx = try promptContextAlloc(conn, std.testing.allocator, juniper.id, null, null);
    defer ctx.deinit();
    try std.testing.expectEqual(@as(usize, MAX_PROMPT_COMMITMENTS), ctx.commitments.len);
    try std.testing.expectEqualStrings("one more", ctx.commitments[0].text);
    const block = try ctx.snapshotTextAlloc(std.testing.allocator, 300 + 2 * std.time.ms_per_hour);
    defer std.testing.allocator.free(block);
    try std.testing.expect(std.mem.startsWith(u8, block, "<recovery_snapshot verified=\"2h ago\">\n"));
    try std.testing.expect(std.mem.indexOf(u8, block, "verified state: Android build passed\niOS pending\n</recovery_snapshot>") != null);
    const commitment_lines = try ctx.commitmentsTextAlloc(std.testing.allocator);
    defer std.testing.allocator.free(commitment_lines);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, commitment_lines, "\n- [cmt_") + 1);
    var empty = try promptContextAlloc(conn, std.testing.allocator, otto.id, null, null);
    defer empty.deinit();
    const none = try empty.snapshotTextAlloc(std.testing.allocator, 0);
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    // Deleting the companion purges its rules, commitments and snapshot.
    _ = try upsertRule(conn, arena, juniper.id, .{ .scope = "global", .text = "Be brief" }, "user", 400);
    _ = try upsertRule(conn, arena, otto.id, .{ .scope = "global", .text = "Be brief" }, "user", 400);
    _ = try companions.delete(&db.store, std.testing.io, arena, db.pref, juniper.id);
    for ([_][]const u8{ "companion_rules", "companion_commitments", "companion_snapshots" }) |table| {
        const sql = try std.fmt.allocPrint(arena, "select count(*) from {s} where companion_id=?", .{table});
        var row = (try conn.row(sql, .{juniper.id})).?;
        defer row.deinit();
        try std.testing.expectEqual(@as(i64, 0), row.int(0));
    }
    try std.testing.expectEqual(@as(usize, 1), (try listRules(conn, arena, otto.id)).len);
}

test "companion rules: every R9 method is reachable for paired clients with the right scope" {
    const headless = @import("headless");
    const access = headless.access_protocol;
    for (READ_METHODS) |method| {
        try std.testing.expectEqual(access.scopeBit(.chat_read), access.requiredScopeMaskForRpc(method) orelse return error.PairedMethodUnreachable);
        try std.testing.expect(!headless.isMutatingMethod(method));
    }
    for (MUTATING_METHODS) |method| {
        try std.testing.expectEqual(access.scopeBit(.chat_write), access.requiredScopeMaskForRpc(method) orelse return error.PairedMethodUnreachable);
        try std.testing.expect(headless.isMutatingMethod(method));
    }
}

test "companion rules: global and host-qualified rules apply to remote targets without leaking across hosts" {
    var conn = try zqlite.open(":memory:", zqlite.OpenFlags.Create | zqlite.OpenFlags.EXResCode);
    defer conn.close();
    try conn.execNoArgs("create table workspaces (id integer primary key, workspace_id text unique, label text);");
    try conn.execNoArgs("create table threads (id integer primary key, workspace_id integer, local_thread_id text, title text);");
    try conn.execNoArgs("insert into workspaces(id, workspace_id, label) values(1, 'ws-shared', 'Local Shared');");
    try initialize(conn);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Local workspace rule on ws-shared must NOT match remote host B's ws-shared
    _ = try upsertRule(conn, arena, "cmp_1", .{ .scope = "workspace", .workspace_id = "ws-shared", .text = "Local no link", .no_link = true }, "user", 100);
    try std.testing.expect((try check(conn, arena, "cmp_1", "ws-shared", null, .link)) != null);
    try std.testing.expect((try checkRemote(conn, arena, "cmp_1", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "ws-shared", null, .link)) == null);

    // Host-qualified rule on host B's ws-shared matches host B, NOT local or host C
    _ = try upsertRule(conn, arena, "cmp_1", .{ .scope = "workspace", .runtime_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", .workspace_id = "ws-shared", .text = "Host B no watch", .no_watch = true }, "user", 200);
    try std.testing.expect((try checkRemote(conn, arena, "cmp_1", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "ws-shared", null, .watch)) != null);
    try std.testing.expect((try checkRemote(conn, arena, "cmp_1", "cccccccccccccccccccccccccccccccc", "ws-shared", null, .watch)) == null);
    try std.testing.expect((try check(conn, arena, "cmp_1", "ws-shared", null, .watch)) == null);

    // Global rule matches everywhere (local and every remote host)
    _ = try upsertRule(conn, arena, "cmp_1", .{ .scope = "global", .text = "Global no link", .no_link = true }, "user", 300);
    try std.testing.expect((try checkRemote(conn, arena, "cmp_1", "cccccccccccccccccccccccccccccccc", "ws-any", null, .link)) != null);
}
