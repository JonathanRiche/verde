//! What the user leaves to a companion, and what became of its decisions.
//!
//! - `companion_delegations`: standing "let <companion> decide" preferences.
//!   Each names one companion, one host, one workspace and one narrow decision
//!   type; there is no way to write a broad one (`validType`, `realWorkspace`).
//! - `companion_decision_audit`: who decided what and why, newest
//!   `MAX_AUDIT_ROWS` per companion. It never holds a private crew form.
//! - `judge`: whether a companion may pass a question on to the user. The
//!   request handlers call it, not the ledger, so what is already on a card
//!   never depends on it. It checks the shape of a reason, not its truth: a
//!   companion can call a routine question irreversible, and only the audit
//!   shows that.
//!
//! A preference answers no approval and permits nothing: every other gate still
//! applies to what the companion does with its decision. Caller holds the store
//! mutex.

const std = @import("std");
const zqlite = @import("zqlite");
const delegation_event = @import("headless").delegation_event;
const chat_private = @import("chat_private.zig");
const companions = @import("companions.zig");

const Allocator = std.mem.Allocator;
const HOME = companions.HOME_WORKSPACE_ID;

pub const METHOD_LIST = "companion.delegation.list";
pub const METHOD_UPSERT = "companion.delegation.upsert";
pub const METHOD_DELETE = "companion.delegation.delete";
pub const METHOD_AUDIT_LIST = "companion.decision.audit.list";
pub const METHOD_AUDIT_RECORD = "companion.decision.audit.record";

pub const READ_METHODS = [_][]const u8{ METHOD_LIST, METHOD_AUDIT_LIST };
pub const MUTATING_METHODS = [_][]const u8{ METHOD_UPSERT, METHOD_DELETE, METHOD_AUDIT_RECORD };

/// The `contract` of a companion's tools that know the escalation fields.
pub const CONTRACT = delegation_event.CONTRACT;

pub const MIN_TYPE_BYTES: usize = 3;
pub const MAX_TYPE_BYTES: usize = 48;
pub const MAX_LABEL_BYTES: usize = 80;
pub const MAX_NOTE_BYTES: usize = 400;
pub const MAX_AUDIT_TITLE_BYTES: usize = 160;
pub const MAX_AUDIT_ROWS: i64 = 1000;
pub const MAX_AUDIT_PAGE: usize = 100;
const DEFAULT_AUDIT_PAGE: usize = 50;
const MAX_ID_BYTES: usize = 512;
/// How long the same refusal without a card counts as the same one.
const REFUSAL_REPEATS_MS: i64 = std.time.ms_per_day;

/// Stands for a crew question that the companion gave no title of its own.
pub const CREW_TITLE = "Crew question";

const GENERIC_TOKENS = [_][]const u8{
    "all",   "any",     "every",    "everything", "anything",  "general",  "misc",
    "other", "default", "defaults", "decision",   "decisions", "question", "questions",
};
const PROTECTED_TOKENS = [_][]const u8{
    "approval", "permission", "access",  "credential", "password", "secret", "payment", "purchase",
    "billing",  "publish",    "release", "deploy",     "delete",   "merge",  "push",    "rule",
    "autonomy", "scope",      "legal",   "identity",   "account",
};

pub const Failure = error{ InvalidParams, InvalidDecisionType, ScopeRequired, StaleDelegation, NotFound, ScopeChanged };

pub fn errorCode(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidParams => "invalid_params",
        error.InvalidDecisionType => "invalid_decision_type",
        error.ScopeRequired => "scope_required",
        error.StaleDelegation => "conflict",
        error.NotFound => "not_found",
        error.ScopeChanged => "scope_changed",
        else => companions.errorCode(err),
    };
}

pub fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidDecisionType => "This kind of decision can't be left to a companion for good. Name one narrow kind, such as \"gameplay-defaults\".",
        error.ScopeRequired => "A preference needs one existing workspace.",
        error.StaleDelegation => "This preference was changed or added elsewhere. Reload it and try again.",
        error.NotFound => "This preference or companion no longer exists.",
        error.ScopeChanged => "What would be remembered has changed since this card was shown. Look at it again.",
        else => "invalid params for a companion's decision preferences",
    };
}

const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists companion_delegations (
    \\ id text primary key,
    \\ companion_id text not null,
    \\ runtime_id text not null default '',
    \\ workspace_id text not null,
    \\ decision_type text not null,
    \\ label text not null,
    \\ enabled integer not null default 1,
    \\ revision integer not null default 1,
    \\ source_decision_id text,
    \\ created_at_ms integer not null,
    \\ updated_at_ms integer not null,
    \\ unique(companion_id,runtime_id,workspace_id,decision_type)
    \\);
    \\create table if not exists companion_decision_audit (
    \\ id text primary key,
    \\ companion_id text not null,
    \\ event text not null,
    \\ runtime_id text not null default '',
    \\ workspace_id text not null default '',
    \\ decision_type text not null default '',
    \\ delegation_id text,
    \\ decision_id text,
    \\ title text not null,
    \\ summary text not null default '',
    \\ reason text not null default '',
    \\ source_thread_id text,
    \\ source_message_id text,
    \\ created_at_ms integer not null
    \\);
    \\create index if not exists companion_decision_audit_idx on companion_decision_audit(companion_id,created_at_ms desc,id);
;

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
}

pub fn purgeCompanion(conn: zqlite.Conn, companion_id: []const u8) !void {
    try conn.exec("delete from companion_delegations where companion_id=?", .{companion_id});
    try conn.exec("delete from companion_decision_audit where companion_id=?", .{companion_id});
}

// ---- types and reasons ------------------------------------------------------

/// Whether a decision type is narrow enough to be remembered. One that isn't
/// only costs the "remember" offer.
pub fn validType(name: []const u8) bool {
    if (name.len < MIN_TYPE_BYTES or name.len > MAX_TYPE_BYTES) return false;
    var specific = false;
    var tokens = std.mem.splitScalar(u8, name, '-');
    while (tokens.next()) |token| {
        if (token.len == 0) return false;
        for (token) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'z')) return false;
        if (isProtected(token)) return false;
        if (!isOneOf(&GENERIC_TOKENS, token)) specific = true;
    }
    return specific;
}

/// "releases" is a release: a plural must not get round the list.
fn isProtected(token: []const u8) bool {
    if (isOneOf(&PROTECTED_TOKENS, token)) return true;
    if (!std.mem.endsWith(u8, token, "s")) return false;
    if (isOneOf(&PROTECTED_TOKENS, token[0 .. token.len - 1])) return true;
    return std.mem.endsWith(u8, token, "es") and isOneOf(&PROTECTED_TOKENS, token[0 .. token.len - 2]);
}

pub const Reason = delegation_event.Reason;

pub fn protectedReason(name: []const u8) bool {
    const reason = std.meta.stringToEnum(Reason, name) orelse return false;
    return reason.protected();
}

// ---- judge ------------------------------------------------------------------

pub const Input = struct {
    /// It may neither answer nor act itself, so it may always ask.
    supervised: bool = false,
    /// While it gets to know the user it asks them about themselves.
    setup_pending: bool = false,
    /// False for a tool from before these checks.
    contract: bool = true,
    autonomy: []const u8,
    reason: []const u8 = "",
    evidence: []const u8 = "",
    what_changed: []const u8 = "",
    /// `rule_id` names a rule that applies here.
    rule_applies: bool = false,
    /// The same question from the same chat was left to it or answered before.
    decided_before: bool = false,
    /// An enabled preference covers this decision.
    preference: bool = false,
};

pub const Refusal = enum {
    reason_required,
    rule_not_found,
    already_decided,
    delegated_by_preference,
    evidence_required,
    autonomy_decide,
};

pub const Verdict = union(enum) {
    /// With the reason the audit keeps.
    allow: []const u8,
    refuse: Refusal,
};

pub const UNSPECIFIED = "unspecified";

/// Whether a companion may put this question to the user.
pub fn judge(input: Input) Verdict {
    if (input.supervised) return .{ .allow = @tagName(Reason.not_permitted) };
    if (input.setup_pending) return .{ .allow = if (std.meta.stringToEnum(Reason, input.reason)) |reason| @tagName(reason) else @tagName(Reason.user_fact) };
    if (!input.contract) return .{ .allow = UNSPECIFIED };
    const named = std.meta.stringToEnum(Reason, input.reason);
    if (named == .explicit_rule and !input.rule_applies) return .{ .refuse = .rule_not_found };
    if (input.decided_before and input.what_changed.len == 0) return .{ .refuse = .already_decided };
    const reason = named orelse return .{ .refuse = .reason_required };
    if (reason.protected()) return .{ .allow = @tagName(reason) };
    if (input.preference) return .{ .refuse = .delegated_by_preference };
    if (std.mem.eql(u8, input.autonomy, "autonomous")) return .{ .refuse = .autonomy_decide };
    if (reason == .uncertain and !std.mem.eql(u8, input.autonomy, "careful") and input.evidence.len == 0) return .{ .refuse = .evidence_required };
    return .{ .allow = @tagName(reason) };
}

const DECIDE_NOW = "Decide it with your evidence, then record the outcome: for a crew form call answer_question with answers and decision_summary, otherwise record_decision with outcome \"decided\".";
const ESCALATE_ONLY = "Escalate only for a user-only fact, an explicit rule, irreversible or external risk, or a required approval.";

/// What the companion reads as the result of its tool call. `earlier` is the
/// decision that `already_decided` is about.
pub fn refusalAlloc(arena: Allocator, refusal: Refusal, autonomy: []const u8, earlier: ?Earlier) ![]const u8 {
    return switch (refusal) {
        .reason_required => "Nothing was sent to the user. Pass escalation_reason: user_fact, explicit_rule, irreversible, external_effect, required_approval, not_permitted, user_asked, material_tradeoff or uncertain.",
        .rule_not_found => "Nothing was sent to the user. escalation_reason explicit_rule needs the rule_id of a standing rule that applies to this workspace or chat, and this one doesn't. Use the id from your rules, or decide it yourself.",
        .already_decided => if (earlier) |one| try std.fmt.allocPrint(
            arena,
            "Nothing was sent to the user: this question was {s} before ({s}).{s}{s} Go by that only if it is about the same situation. If something is different now, ask again with what_changed.",
            .{ if (one.answer == null) "left to you" else "decided", one.id, if (one.answer != null) " The answer was: " else "", one.answer orelse "" },
        ) else "Nothing was sent to the user: this question was decided before. If the situation is different now, ask again with what_changed.",
        .delegated_by_preference => "Nothing was sent to the user: they asked you to decide this kind of question in this workspace yourself. " ++ DECIDE_NOW ++ " " ++ ESCALATE_ONLY,
        .evidence_required => "Nothing was sent to the user. If you are uncertain, pass evidence: what you checked and what is still open. Otherwise " ++ "decide it yourself. " ++ ESCALATE_ONLY,
        .autonomy_decide => try std.fmt.allocPrint(arena, "Nothing was sent to the user. You are {s} and this is routine. {s} {s}", .{ autonomy, DECIDE_NOW, ESCALATE_ONLY }),
    };
}

pub const Earlier = struct {
    id: []const u8,
    /// Null while it is still open and left to the companion.
    answer: ?[]const u8 = null,
};

// ---- preferences ------------------------------------------------------------

pub const Delegation = struct {
    id: []const u8,
    companion_id: []const u8,
    /// "" is this machine.
    runtime_id: []const u8 = "",
    workspace_id: []const u8,
    workspace_label: []const u8 = "",
    decision_type: []const u8,
    label: []const u8,
    enabled: bool = true,
    revision: i64 = 1,
    source_decision_id: ?[]const u8 = null,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
};

/// What one preference covers.
pub const Scope = struct {
    companion_id: []const u8,
    runtime_id: []const u8 = "",
    workspace_id: []const u8,
    decision_type: []const u8,
};

const COLUMNS = "p.id,p.companion_id,p.runtime_id,p.workspace_id,p.decision_type,p.label,p.enabled,p.revision,p.source_decision_id,p.created_at_ms,p.updated_at_ms," ++
    "coalesce((select w.label from workspaces w where p.runtime_id='' and w.workspace_id=p.workspace_id),'')";

fn read(arena: Allocator, row: anytype) !Delegation {
    const workspace_id = try arena.dupe(u8, row.text(3));
    return .{
        .id = try arena.dupe(u8, row.text(0)),
        .companion_id = try arena.dupe(u8, row.text(1)),
        .runtime_id = try arena.dupe(u8, row.text(2)),
        .workspace_id = workspace_id,
        .decision_type = try arena.dupe(u8, row.text(4)),
        .label = try arena.dupe(u8, row.text(5)),
        .enabled = row.int(6) != 0,
        .revision = row.int(7),
        .source_decision_id = if (row.nullableText(8)) |id| try arena.dupe(u8, id) else null,
        .created_at_ms = row.int(9),
        .updated_at_ms = row.int(10),
        .workspace_label = if (row.text(11).len > 0) try arena.dupe(u8, row.text(11)) else workspace_id,
    };
}

pub fn list(conn: zqlite.Conn, arena: Allocator, companion_id: ?[]const u8) ![]Delegation {
    var out: std.ArrayList(Delegation) = .empty;
    var rows = try conn.rows("select " ++ COLUMNS ++ " from companion_delegations p where (?1 is null or p.companion_id=?1) order by p.companion_id,p.created_at_ms,p.id", .{companion_id});
    defer rows.deinit();
    while (rows.next()) |row| try out.append(arena, try read(arena, row));
    if (rows.err) |err| return err;
    return out.items;
}

pub fn find(conn: zqlite.Conn, arena: Allocator, companion_id: []const u8, id: []const u8) !?Delegation {
    var row = (try conn.row("select " ++ COLUMNS ++ " from companion_delegations p where p.companion_id=? and p.id=?", .{ companion_id, id })) orelse return null;
    defer row.deinit();
    return try read(arena, row);
}

fn findScope(conn: zqlite.Conn, arena: Allocator, scope: Scope) !?Delegation {
    var row = (try conn.row(
        "select " ++ COLUMNS ++ " from companion_delegations p where p.companion_id=? and p.runtime_id=? and p.workspace_id=? and p.decision_type=?",
        .{ scope.companion_id, scope.runtime_id, scope.workspace_id, scope.decision_type },
    )) orelse return null;
    defer row.deinit();
    return try read(arena, row);
}

/// The enabled preference for exactly this companion, host, workspace and type.
pub fn matching(conn: zqlite.Conn, arena: Allocator, scope: Scope) !?Delegation {
    if (scope.workspace_id.len == 0 or !validType(scope.decision_type)) return null;
    const found = (try findScope(conn, arena, scope)) orelse return null;
    return if (found.enabled) found else null;
}

pub const Workspace = struct { label: []const u8 };

/// A workspace a preference may name: one of this machine that is still open,
/// or one on a paired machine where this companion has worked. Never the
/// companions' own.
pub fn realWorkspace(conn: zqlite.Conn, arena: Allocator, companion_id: []const u8, runtime_id: []const u8, workspace_id: []const u8) !?Workspace {
    if (workspace_id.len == 0 or std.mem.eql(u8, workspace_id, HOME)) return null;
    if (runtime_id.len == 0) {
        var row = (try conn.row("select label from workspaces where workspace_id=? and archived=0", .{workspace_id})) orelse return null;
        defer row.deinit();
        return .{ .label = try arena.dupe(u8, if (row.text(0).len > 0) row.text(0) else workspace_id) };
    }
    if (!try hasTable(conn, "remote_links")) return null;
    var row = (try conn.row("select host_label from remote_links where companion_id=? and runtime_id=? and workspace_id=? limit 1", .{ companion_id, runtime_id, workspace_id })) orelse return null;
    defer row.deinit();
    return .{ .label = if (row.text(0).len > 0) try std.fmt.allocPrint(arena, "{s} on {s}", .{ workspace_id, row.text(0) }) else try arena.dupe(u8, workspace_id) };
}

/// "gameplay-defaults" as people read it.
pub fn labelForAlloc(arena: Allocator, decision_type: []const u8) ![]const u8 {
    const label = try arena.dupe(u8, decision_type);
    std.mem.replaceScalar(u8, label, '-', ' ');
    return label;
}

pub const UpsertInput = struct {
    id: ?[]const u8 = null,
    scope: Scope,
    label: ?[]const u8 = null,
    enabled: ?bool = null,
    /// What the client last saw. A different one is a conflict.
    revision: ?i64 = null,
    source_decision_id: ?[]const u8 = null,
};

pub const Upserted = struct { item: Delegation, created: bool, changed: bool };

/// Adds or changes a preference and logs it. With `id` it changes that one and
/// nothing else about its scope can collide with another. Caller owns the
/// transaction, if any.
pub fn upsert(conn: zqlite.Conn, arena: Allocator, input: UpsertInput, now: i64) !Upserted {
    const scope = input.scope;
    if (!validType(scope.decision_type)) return error.InvalidDecisionType;
    _ = (try realWorkspace(conn, arena, scope.companion_id, scope.runtime_id, scope.workspace_id)) orelse return error.ScopeRequired;
    const label = if (input.label) |raw| try cleanLine(raw, MAX_LABEL_BYTES) else null;
    const same = try findScope(conn, arena, scope);
    if (input.id) |id| {
        const before = (try find(conn, arena, scope.companion_id, id)) orelse return error.NotFound;
        if (input.revision) |seen| if (seen != before.revision) return error.StaleDelegation;
        if (same) |other| if (!std.mem.eql(u8, other.id, id)) return error.StaleDelegation;
        const moved = !std.mem.eql(u8, before.decision_type, scope.decision_type);
        const next_label = label orelse if (moved) try labelForAlloc(arena, scope.decision_type) else before.label;
        const enabled = input.enabled orelse before.enabled;
        const unchanged = same != null and enabled == before.enabled and std.mem.eql(u8, next_label, before.label);
        if (unchanged) return .{ .item = before, .created = false, .changed = false };
        try conn.exec(
            "update companion_delegations set runtime_id=?,workspace_id=?,decision_type=?,label=?,enabled=?,revision=revision+1,updated_at_ms=? where id=? and companion_id=?",
            .{ scope.runtime_id, scope.workspace_id, scope.decision_type, next_label, @as(i64, @intFromBool(enabled)), now, id, scope.companion_id },
        );
        const item = (try find(conn, arena, scope.companion_id, id)).?;
        try recordPreference(conn, arena, .preference_changed, item, now);
        return .{ .item = item, .created = false, .changed = true };
    }
    if (same != null) return error.StaleDelegation;
    const id = try mintId(arena, "dlg_");
    try conn.exec(
        "insert into companion_delegations(id,companion_id,runtime_id,workspace_id,decision_type,label,enabled,source_decision_id,created_at_ms,updated_at_ms) values(?,?,?,?,?,?,?,?,?,?)",
        .{ id, scope.companion_id, scope.runtime_id, scope.workspace_id, scope.decision_type, label orelse try labelForAlloc(arena, scope.decision_type), @as(i64, @intFromBool(input.enabled orelse true)), input.source_decision_id, now, now },
    );
    const item = (try find(conn, arena, scope.companion_id, id)).?;
    try recordPreference(conn, arena, .preference_created, item, now);
    return .{ .item = item, .created = true, .changed = true };
}

/// "Remember for similar decisions" on a card. One that is there already is
/// switched on again.
pub fn remember(conn: zqlite.Conn, arena: Allocator, scope: Scope, source_decision_id: []const u8, now: i64) !Delegation {
    const same = try findScope(conn, arena, scope);
    return (try upsert(conn, arena, .{
        .id = if (same) |one| one.id else null,
        .scope = scope,
        .enabled = true,
        .source_decision_id = source_decision_id,
    }, now)).item;
}

pub fn delete(conn: zqlite.Conn, arena: Allocator, companion_id: []const u8, id: []const u8, now: i64) !bool {
    const item = (try find(conn, arena, companion_id, id)) orelse return false;
    try conn.exec("delete from companion_delegations where companion_id=? and id=?", .{ companion_id, id });
    try recordPreference(conn, arena, .preference_revoked, item, now);
    return true;
}

fn recordPreference(conn: zqlite.Conn, arena: Allocator, event: Event, item: Delegation, now: i64) !void {
    try record(conn, arena, .{
        .companion_id = item.companion_id,
        .event = event,
        .runtime_id = item.runtime_id,
        .workspace_id = item.workspace_id,
        .decision_type = item.decision_type,
        .delegation_id = item.id,
        .decision_id = item.source_decision_id,
        .title = item.label,
        .summary = if (event == .preference_revoked) "" else if (item.enabled) "On" else "Off",
    }, now);
}

// ---- audit ------------------------------------------------------------------

pub const Event = enum {
    delegated_once,
    decided_delegated,
    decided_by_preference,
    decided_autonomy,
    resolved_by_companion,
    escalated,
    escalation_refused,
    returned,
    review_stalled,
    preference_created,
    preference_changed,
    preference_revoked,
};

pub const Entry = struct {
    companion_id: []const u8,
    event: Event,
    runtime_id: []const u8 = "",
    workspace_id: []const u8 = "",
    decision_type: []const u8 = "",
    delegation_id: ?[]const u8 = null,
    decision_id: ?[]const u8 = null,
    /// What the companion or the user calls it, or `CREW_TITLE`.
    title: []const u8,
    /// The companion's own words.
    summary: []const u8 = "",
    reason: []const u8 = "",
    source_thread_id: ?[]const u8 = null,
    source_message_id: ?[]const u8 = null,
};

pub fn record(conn: zqlite.Conn, arena: Allocator, entry: Entry, now: i64) !void {
    const title = try lineAlloc(arena, if (entry.title.len > 0) entry.title else CREW_TITLE, MAX_AUDIT_TITLE_BYTES);
    const summary = try lineAlloc(arena, entry.summary, MAX_NOTE_BYTES);
    if (entry.event == .escalation_refused) {
        // An agent that tries again is told the same, and once is enough to know.
        if (try conn.row(
            \\select 1 from companion_decision_audit where companion_id=?1 and event='escalation_refused' and reason=?2 and decision_id is ?3
            \\ and (?3 is not null or (title=?4 and created_at_ms>?5)) limit 1
        , .{ entry.companion_id, entry.reason, entry.decision_id, title, now - REFUSAL_REPEATS_MS })) |row| {
            row.deinit();
            return;
        }
    }
    try conn.exec(
        "insert into companion_decision_audit(id,companion_id,event,runtime_id,workspace_id,decision_type,delegation_id,decision_id,title,summary,reason,source_thread_id,source_message_id,created_at_ms) values(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        .{ try mintId(arena, "aud_"), entry.companion_id, @tagName(entry.event), entry.runtime_id, entry.workspace_id, entry.decision_type, entry.delegation_id, entry.decision_id, title, summary, entry.reason, entry.source_thread_id, entry.source_message_id, now },
    );
    try conn.exec(
        \\delete from companion_decision_audit where companion_id=?1 and rowid in
        \\ (select rowid from companion_decision_audit where companion_id=?1 order by created_at_ms desc,id desc limit -1 offset ?2)
    , .{ entry.companion_id, MAX_AUDIT_ROWS });
}

/// The audit never stands in the way of what it is about.
pub fn note(conn: zqlite.Conn, arena: Allocator, entry: Entry, now: i64) void {
    record(conn, arena, entry, now) catch |err|
        std.log.scoped(.companion_delegation).warn("decision audit not written: {s}", .{@errorName(err)});
}

pub const AuditItem = struct {
    id: []const u8,
    companion_id: []const u8,
    event: []const u8,
    runtime_id: []const u8 = "",
    workspace_id: []const u8 = "",
    workspace_label: ?[]const u8 = null,
    decision_type: []const u8 = "",
    delegation_id: ?[]const u8 = null,
    decision_id: ?[]const u8 = null,
    title: []const u8,
    summary: []const u8 = "",
    reason: []const u8 = "",
    source_thread_id: ?[]const u8 = null,
    source_message_id: ?[]const u8 = null,
    created_at_ms: i64 = 0,
};

pub const AuditPage = struct { items: []AuditItem, has_more: bool };

pub const AuditFilter = struct {
    companion_id: ?[]const u8 = null,
    before_ms: ?i64 = null,
    before_id: ?[]const u8 = null,
    limit: usize = DEFAULT_AUDIT_PAGE,
};

/// Newest first. `before_ms` and `before_id` are the last item of the page
/// before.
pub fn auditList(conn: zqlite.Conn, arena: Allocator, filter: AuditFilter) !AuditPage {
    if (filter.limit == 0 or filter.limit > MAX_AUDIT_PAGE) return error.InvalidParams;
    var out: std.ArrayList(AuditItem) = .empty;
    var rows = try conn.rows(
        \\select a.id,a.companion_id,a.event,a.runtime_id,a.workspace_id,a.decision_type,a.delegation_id,a.decision_id,a.title,a.summary,a.reason,
        \\ a.source_thread_id,a.source_message_id,a.created_at_ms,(select w.label from workspaces w where a.runtime_id='' and w.workspace_id=a.workspace_id)
        \\from companion_decision_audit a where (?1 is null or a.companion_id=?1)
        \\ and (?2 is null or a.created_at_ms<?2 or (a.created_at_ms=?2 and ?3 is not null and a.id<?3))
        \\order by a.created_at_ms desc,a.id desc limit ?4
    , .{ filter.companion_id, filter.before_ms, filter.before_id, @as(i64, @intCast(filter.limit + 1)) });
    defer rows.deinit();
    var has_more = false;
    while (rows.next()) |row| {
        if (out.items.len == filter.limit) {
            has_more = true;
            break;
        }
        var item: AuditItem = .{
            .id = try arena.dupe(u8, row.text(0)),
            .companion_id = try arena.dupe(u8, row.text(1)),
            .event = try arena.dupe(u8, row.text(2)),
            .runtime_id = try arena.dupe(u8, row.text(3)),
            .workspace_id = try arena.dupe(u8, row.text(4)),
            .decision_type = try arena.dupe(u8, row.text(5)),
            .delegation_id = try dupeOpt(arena, row.nullableText(6)),
            .decision_id = try dupeOpt(arena, row.nullableText(7)),
            .title = try arena.dupe(u8, row.text(8)),
            .summary = try arena.dupe(u8, row.text(9)),
            .reason = try arena.dupe(u8, row.text(10)),
            .source_thread_id = try dupeOpt(arena, row.nullableText(11)),
            .source_message_id = try dupeOpt(arena, row.nullableText(12)),
            .created_at_ms = row.int(13),
            .workspace_label = try dupeOpt(arena, row.nullableText(14)),
        };
        if (item.source_thread_id) |thread| {
            const workspace = if (item.workspace_id.len > 0) item.workspace_id else HOME;
            if (isHidden(conn, arena, workspace, thread)) {
                item.source_thread_id = null;
                item.source_message_id = null;
            }
        }
        try out.append(arena, item);
    }
    if (rows.err) |err| return err;
    return .{ .items = out.items, .has_more = has_more };
}

/// Whether a chat is private, and so is left out of what goes to every device
/// and to other agents. True as well when nobody can tell.
pub fn isHidden(conn: zqlite.Conn, arena: Allocator, workspace_id: []const u8, thread_id: []const u8) bool {
    return !chat_private.mayBeTold(conn, arena, .unproven_agent, .{ .workspace_id = workspace_id, .thread_id = thread_id });
}

// ---- helpers ----------------------------------------------------------------

fn isOneOf(names: []const []const u8, value: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, value)) return true;
    return false;
}

fn dupeOpt(arena: Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |text| try arena.dupe(u8, text) else null;
}

fn hasTable(conn: zqlite.Conn, name: []const u8) !bool {
    var row = (try conn.row("select 1 from sqlite_master where type='table' and name=?", .{name})) orelse return false;
    row.deinit();
    return true;
}

fn mintId(arena: Allocator, prefix: []const u8) ![]const u8 {
    var bytes: [8]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&bytes);
    return std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, std.fmt.bytesToHex(bytes, .lower) });
}

fn cleanLine(raw: []const u8, max: usize) ![]const u8 {
    const text = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (text.len == 0 or text.len > max or !std.unicode.utf8ValidateSlice(text)) return error.InvalidParams;
    for (text) |c| if (c < 0x20 or c == 0x7F) return error.InvalidParams;
    return text;
}

/// `text` on one line, cut to `max` bytes.
pub fn lineAlloc(arena: Allocator, text: []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
    while (words.next()) |word| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, word);
        if (out.items.len > max) break;
    }
    if (out.items.len <= max) return out.items;
    var end = max;
    while (end > 0 and (out.items[end] & 0xC0) == 0x80) end -= 1;
    return std.mem.trimEnd(u8, out.items[0..end], " ");
}

/// A note of the companion's own (`evidence`, `decision_summary`, …), "" when
/// absent.
pub fn noteParam(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return "";
    if (value == .null) return "";
    if (value != .string) return error.InvalidParams;
    const text = std.mem.trim(u8, value.string, &std.ascii.whitespace);
    if (text.len > MAX_NOTE_BYTES or !std.unicode.utf8ValidateSlice(text)) return error.InvalidParams;
    return text;
}

pub fn idParam(object: std.json.ObjectMap, name: []const u8) !?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value == .null) return null;
    if (value != .string or value.string.len > MAX_ID_BYTES) return error.InvalidParams;
    const text = std.mem.trim(u8, value.string, &std.ascii.whitespace);
    return if (text.len == 0) null else text;
}

/// The escalation fields a companion's tool sends along.
pub const Claim = struct {
    contract: bool = false,
    /// "" when it isn't one that can be remembered.
    decision_type: []const u8 = "",
    reason: []const u8 = "",
    rule_id: []const u8 = "",
    evidence: []const u8 = "",
    summary: []const u8 = "",
    what_changed: []const u8 = "",
    about_runtime_id: []const u8 = "",
    about_workspace_id: []const u8 = "",

    pub fn parse(object: std.json.ObjectMap, own_runtime_id: []const u8) !Claim {
        const decision_type = (try idParam(object, "decision_type")) orelse "";
        const runtime = (try idParam(object, "about_runtime_id")) orelse "";
        const contract = object.get("contract") orelse std.json.Value.null;
        if (contract != .null and contract != .integer) return error.InvalidParams;
        return .{
            .contract = contract == .integer and contract.integer >= CONTRACT,
            .decision_type = if (validType(decision_type)) decision_type else "",
            .reason = try noteParam(object, "escalation_reason"),
            .rule_id = (try idParam(object, "rule_id")) orelse "",
            .evidence = try noteParam(object, "evidence"),
            .summary = try noteParam(object, "decision_summary"),
            .what_changed = try noteParam(object, "what_changed"),
            .about_runtime_id = if (std.mem.eql(u8, runtime, own_runtime_id)) "" else runtime,
            .about_workspace_id = (try idParam(object, "about_workspace_id")) orelse "",
        };
    }
};

// ---- tests --------------------------------------------------------------------

const testing = std.testing;

test "companion delegation: only narrow, unprotected decision types can be remembered" {
    for ([_][]const u8{ "gameplay-defaults", "ui-copy", "asset-names", "level2-layout", "abc", "general-gameplay", "abc-def" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(validType(name));
    }
    for ([_][]const u8{
        "",              "ab",              "all",           "any-decision",                                        "general-questions", "misc-other",  "default",   "defaults",   "everything",
        "Gameplay",      "game play",       "game_play",     "-game",                                               "game-",             "ga--me",
        "gäme",
        "release-notes", "releases-notes",  "ship-deploys",  "file-access",                                         "accesses-list",     "merge-order", "auto-push", "rules-text", "account-name",
        "legal-copy",    "delete-old-logs", "scopes-naming", "gameplay-defaults-that-are-much-too-long-to-be-kept",
    }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(!validType(name));
    }
}

test "companion delegation: judge decides every case of the table in order" {
    const levels = [_][]const u8{ "autonomous", "steady", "careful" };
    inline for (@typeInfo(Reason).@"enum".field_names) |name| {
        const reason = @field(Reason, name);
        for (levels) |autonomy| {
            errdefer std.debug.print("{s} {s}\n", .{ autonomy, name });
            const plain = judge(.{ .autonomy = autonomy, .reason = name, .rule_applies = true });
            const covered = judge(.{ .autonomy = autonomy, .reason = name, .rule_applies = true, .evidence = "checked", .preference = true });
            const proven = judge(.{ .autonomy = autonomy, .reason = name, .rule_applies = true, .evidence = "checked" });
            if (reason.protected()) {
                for ([_]Verdict{ plain, covered, proven }) |verdict| try testing.expectEqualStrings(name, verdict.allow);
                continue;
            }
            try testing.expectEqual(Refusal.delegated_by_preference, covered.refuse);
            if (std.mem.eql(u8, autonomy, "autonomous")) {
                try testing.expectEqual(Refusal.autonomy_decide, plain.refuse);
                try testing.expectEqual(Refusal.autonomy_decide, proven.refuse);
            } else {
                try testing.expectEqualStrings(name, proven.allow);
                if (reason == .uncertain and std.mem.eql(u8, autonomy, "steady"))
                    try testing.expectEqual(Refusal.evidence_required, plain.refuse)
                else
                    try testing.expectEqualStrings(name, plain.allow);
            }
        }
    }
    for (levels) |autonomy| for ([_][]const u8{ "", "because", "User_Fact" }) |reason|
        try testing.expectEqual(Refusal.reason_required, judge(.{ .autonomy = autonomy, .reason = reason }).refuse);

    // Each check goes before the ones below it.
    const all: Input = .{ .supervised = true, .setup_pending = true, .contract = false, .autonomy = "autonomous", .reason = "explicit_rule", .decided_before = true, .preference = true };
    try testing.expectEqualStrings("not_permitted", judge(all).allow);
    var input = all;
    input.supervised = false;
    try testing.expectEqualStrings("explicit_rule", judge(input).allow);
    input.setup_pending = false;
    try testing.expectEqualStrings(UNSPECIFIED, judge(input).allow);
    input.contract = true;
    try testing.expectEqual(Refusal.rule_not_found, judge(input).refuse);
    input.rule_applies = true;
    try testing.expectEqual(Refusal.already_decided, judge(input).refuse);
    input.what_changed = "The deadline moved.";
    try testing.expectEqualStrings("explicit_rule", judge(input).allow);
    input.reason = "uncertain";
    try testing.expectEqual(Refusal.delegated_by_preference, judge(input).refuse);
    input.preference = false;
    try testing.expectEqual(Refusal.autonomy_decide, judge(input).refuse);
}

const TestDb = struct {
    env: companions.TestEnv,
    moss: []const u8,
    otto: []const u8,

    fn init(self: *TestDb) !void {
        try self.env.init();
        errdefer self.env.deinit();
        for ([_][]const u8{ "game", "site" }) |id| try self.env.addWorkspace(id);
        self.moss = (try self.env.create(.{ .name = "Moss" })).companion.id;
        self.otto = (try self.env.create(.{ .name = "Otto" })).companion.id;
    }

    fn deinit(self: *TestDb) void {
        self.env.deinit();
    }
};

test "companion delegation: a preference covers one companion, host, workspace and type" {
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const conn = db.env.store.conn;
    const a = db.env.arena();
    const scope: Scope = .{ .companion_id = db.moss, .workspace_id = "game", .decision_type = "gameplay-defaults" };

    for ([_][]const u8{ "", "all", "release-notes" }) |bad|
        try testing.expectError(error.InvalidDecisionType, upsert(conn, a, .{ .scope = .{ .companion_id = db.moss, .workspace_id = "game", .decision_type = bad } }, 10));
    for ([_][]const u8{ "", HOME, "all", "gone" }) |bad|
        try testing.expectError(error.ScopeRequired, upsert(conn, a, .{ .scope = .{ .companion_id = db.moss, .workspace_id = bad, .decision_type = "gameplay-defaults" } }, 10));
    try testing.expectError(error.ScopeRequired, upsert(conn, a, .{ .scope = .{ .companion_id = db.moss, .runtime_id = "other", .workspace_id = "game", .decision_type = "gameplay-defaults" } }, 10));

    const made = try upsert(conn, a, .{ .scope = scope }, 10);
    try testing.expect(made.created);
    try testing.expectEqualStrings("gameplay defaults", made.item.label);
    try testing.expectEqualStrings(made.item.id, (try matching(conn, a, scope)).?.id);
    for ([_]Scope{
        .{ .companion_id = db.otto, .workspace_id = "game", .decision_type = "gameplay-defaults" },
        .{ .companion_id = db.moss, .workspace_id = "site", .decision_type = "gameplay-defaults" },
        .{ .companion_id = db.moss, .workspace_id = "game", .decision_type = "game-defaults" },
        .{ .companion_id = db.moss, .runtime_id = "other", .workspace_id = "game", .decision_type = "gameplay-defaults" },
    }) |other| try testing.expect(try matching(conn, a, other) == null);

    try testing.expectError(error.StaleDelegation, upsert(conn, a, .{ .scope = scope }, 11));
    try testing.expectError(error.StaleDelegation, upsert(conn, a, .{ .id = made.item.id, .scope = scope, .enabled = false, .revision = 7 }, 11));
    const off = try upsert(conn, a, .{ .id = made.item.id, .scope = scope, .enabled = false, .revision = 1 }, 12);
    try testing.expectEqual(@as(i64, 2), off.item.revision);
    try testing.expect(try matching(conn, a, scope) == null);
    const on = try remember(conn, a, scope, "dec_1", 13);
    try testing.expectEqualStrings(made.item.id, on.id);
    try testing.expect(on.enabled);

    // Another one can't take over this scope.
    const second = try upsert(conn, a, .{ .scope = .{ .companion_id = db.moss, .workspace_id = "site", .decision_type = "gameplay-defaults" } }, 14);
    try testing.expectError(error.StaleDelegation, upsert(conn, a, .{ .id = second.item.id, .scope = scope }, 15));
    try testing.expect(!try delete(conn, a, db.otto, made.item.id, 16));
    try testing.expect(try delete(conn, a, db.moss, made.item.id, 16));
    try testing.expect(try matching(conn, a, scope) == null);
    try testing.expectEqual(@as(usize, 1), (try list(conn, a, db.moss)).len);
    try testing.expectEqual(@as(usize, 0), (try list(conn, a, db.otto)).len);

    var events: std.ArrayList(u8) = .empty;
    for ((try auditList(conn, a, .{ .companion_id = db.moss })).items) |item| try events.print(a, "{s} ", .{item.event});
    try testing.expectEqualStrings("preference_revoked preference_created preference_changed preference_changed preference_created ", events.items);
    try purgeCompanion(conn, db.moss);
    try testing.expectEqual(@as(usize, 0), (try list(conn, a, null)).len);
    try testing.expectEqual(@as(usize, 0), (try auditList(conn, a, .{})).items.len);
}

test "companion delegation: the audit pages, keeps the newest thousand and hides a private chat" {
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const conn = db.env.store.conn;
    const a = db.env.arena();
    try conn.execNoArgs("begin");
    for (0..1005) |n| try record(conn, a, .{ .companion_id = db.moss, .event = .decided_autonomy, .title = try std.fmt.allocPrint(a, "n{d}", .{n}) }, @intCast(100 + n / 3));
    try conn.commit();
    try record(conn, a, .{ .companion_id = db.otto, .event = .decided_autonomy, .title = "his" }, 1);

    var seen: usize = 0;
    var cursor: AuditFilter = .{ .companion_id = db.moss, .limit = 97 };
    while (true) {
        const page = try auditList(conn, a, cursor);
        seen += page.items.len;
        if (!page.has_more) break;
        const last = page.items[page.items.len - 1];
        cursor.before_ms = last.created_at_ms;
        cursor.before_id = last.id;
    }
    try testing.expectEqual(@as(usize, 1000), seen);
    try testing.expectError(error.InvalidParams, auditList(conn, a, .{ .limit = 101 }));

    // The same refusal of one card is one row, whatever it is asked again with.
    for (0..3) |_| try record(conn, a, .{ .companion_id = db.otto, .event = .escalation_refused, .decision_id = "dec_1", .title = "x", .reason = "autonomy_decide" }, 2);
    try record(conn, a, .{ .companion_id = db.otto, .event = .escalation_refused, .decision_id = "dec_1", .title = "x", .reason = "rule_not_found" }, 3);
    try testing.expectEqual(@as(usize, 3), (try auditList(conn, a, .{ .companion_id = db.otto })).items.len);

    try record(conn, a, .{ .companion_id = db.otto, .event = .escalated, .workspace_id = "game", .title = "line\none", .summary = "two\r\nlines", .source_thread_id = "secret", .source_message_id = "m" }, 9);
    const open = (try auditList(conn, a, .{ .companion_id = db.otto, .limit = 1 })).items[0];
    try testing.expectEqualStrings("line one", open.title);
    try testing.expectEqualStrings("two lines", open.summary);
    try testing.expectEqualStrings("secret", open.source_thread_id.?);
    try chat_private.set(conn, .{ .workspace_id = "game", .thread_id = "secret" }, 10);
    defer chat_private.forgetSeenForTest(.unknown);
    const shut = (try auditList(conn, a, .{ .companion_id = db.otto, .limit = 1 })).items[0];
    try testing.expect(shut.source_thread_id == null and shut.source_message_id == null);
}

test "companion delegation: a claim keeps only a usable type and this machine's own name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parse = struct {
        fn one(arena: Allocator, text: []const u8) !Claim {
            return Claim.parse((try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).object, "here");
        }
    }.one;
    const old = try parse(a, "{}");
    try testing.expect(!old.contract);
    const claim = try parse(a, "{\"contract\":1,\"decision_type\":\"release-notes\",\"escalation_reason\":\" uncertain \",\"about_runtime_id\":\"here\",\"about_workspace_id\":\"game\"}");
    try testing.expect(claim.contract);
    try testing.expectEqualStrings("", claim.decision_type);
    try testing.expectEqualStrings("uncertain", claim.reason);
    try testing.expectEqualStrings("", claim.about_runtime_id);
    try testing.expectError(error.InvalidParams, parse(a, "{\"contract\":\"1\"}"));
    try testing.expectError(error.InvalidParams, parse(a, "{\"evidence\":7}"));
}
