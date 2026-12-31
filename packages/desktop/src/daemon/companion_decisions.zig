//! Companion durable pending user decisions (missed-decision follow-up).
//!
//! Tracks real actionable decisions waiting on the user across turns,
//! restarts, context compactions, brain switches, and surfaces (desktop, web,
//! iOS, Android) without creating a second inbox:
//! - Open, unsnoozed decisions surface as `kind = "decision"` cards in the
//!   existing `Needs you` list (`companion.needs_you.list`) and deduplicate
//!   against raw `blocked` crew cards for the same target chat.
//! - On every companion turn, `planResurface` decides which open decisions
//!   should be resurfaced briefly right now (status recap, returning to topic,
//!   clarifying, or genuinely blocked after cooldown) versus kept quietly in
//!   context so unrelated parallel work keeps moving uninterrupted.
//! - Unrelated replies or silence never resolve a decision or authorize an
//!   action. Resolution is atomic and records a deterministic continuation key
//!   so routing an answer back to waiting work executes at most once.

const std = @import("std");
const zqlite = @import("zqlite");
const companions = @import("companions.zig");
const companion_rules = @import("companion_rules.zig");

const HOME = companions.HOME_WORKSPACE_ID;

pub const METHOD_LIST = "companion.decision.list";
pub const METHOD_CREATE = "companion.decision.create";
pub const METHOD_UPDATE = "companion.decision.update";
pub const METHOD_RESOLVE = "companion.decision.resolve";
pub const METHOD_SETTINGS_GET = "companion.decision.settings.get";
pub const METHOD_SETTINGS_SET = "companion.decision.settings.set";

pub const READ_METHODS = [_][]const u8{ METHOD_LIST, METHOD_SETTINGS_GET };
pub const MUTATING_METHODS = [_][]const u8{
    METHOD_CREATE,
    METHOD_UPDATE,
    METHOD_RESOLVE,
    METHOD_SETTINGS_SET,
};

pub const DEFAULT_USER_SCOPE = "local";
pub const STATUSES = [_][]const u8{ "open", "clarifying", "resolved", "dismissed", "obsolete" };
pub const ORIGIN_KINDS = [_][]const u8{ "companion", "crew", "routine", "approval" };

pub const MAX_OPEN_DECISIONS: usize = 40;
pub const MAX_PROMPT_DECISIONS: usize = 6;
pub const MAX_TITLE_BYTES: usize = 160;
pub const MAX_QUESTION_BYTES: usize = 800;
pub const MAX_WAITING_BYTES: usize = 400;
pub const MAX_RELEVANCE_BYTES: usize = 400;
pub const MAX_TOPIC_BYTES: usize = 120;
pub const MAX_ANSWER_BYTES: usize = 1600;
pub const MAX_NOTE_BYTES: usize = 500;
pub const MAX_USER_SCOPE_BYTES: usize = 128;
const MAX_ID_BYTES: usize = 512;

pub const DEFAULT_SNOOZE_MS: i64 = 2 * std.time.ms_per_hour;
pub const MAX_SNOOZE_MS: i64 = 30 * std.time.ms_per_day;
pub const DEFAULT_MIN_REMINDER_INTERVAL_MS: i64 = 15 * std.time.ms_per_min;
pub const DEFAULT_MIN_INTERVENING_TURNS: i64 = 2;

/// Concise persona bullets explaining the pending-decision lifecycle.
pub const PERSONA_TOOLS_NOTE =
    \\- Pending decisions: ask_user already tracks a structured form. For decisions requested in prose, use `record_decision` (include title, ask, why, and origin_kind crew plus workspace_id/thread_id/turn_id if crew work is waiting on it).
    \\- Keep unrelated work moving: never treat silence or unrelated replies about other topics as approval or resolution. Resurface due items briefly in one grouped note when `<pending_decisions>` marks them due; leave quietly-tracked items alone unless the user asks or answers them.
    \\- Resolving decisions: when the user gives a clear natural-language answer, call `resolve_decision` once (with the exact answer; Verde routes it back to waiting work at most once. In a supervised chat Verde only saves it: send it yourself as the result says). If an answer is ambiguous or could apply to multiple open decisions, call `update_decision` with `action: "clarify"` and ask one short clarifying question without acting. Call `update_decision` with `action: "snooze"`, `"dismiss"`, or `"retire"` when the user defers/drops an item or the underlying work is obsolete. Crew decisions stay open when the crew moves on, so retire those nobody needs any more, and reword one with `action: "edit"` instead of recording it again.
    \\- Crew questions: a supervised chat can't answer for a chat with full access. Pass such a question to the user with `answer_question` and `escalate: true`.
;

pub const Failure = error{
    InvalidParams,
    NotFound,
    NotCompanionThread,
    TooManyDecisions,
    DecisionClosed,
};

pub fn errorCode(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidParams => "invalid_params",
        error.NotFound => "not_found",
        error.NotCompanionThread => "not_companion_thread",
        error.TooManyDecisions => "too_many_decisions",
        error.DecisionClosed => "decision_closed",
        else => companion_rules.errorCode(err),
    };
}

pub const SCHEMA_SQL: [:0]const u8 =
    \\create table if not exists companion_decisions (
    \\ id text primary key,
    \\ companion_id text not null,
    \\ user_scope text not null default 'local',
    \\ status text not null default 'open',
    \\ title text not null,
    \\ question text not null,
    \\ waiting_on text not null default '',
    \\ relevance text not null default '',
    \\ topic_key text not null default '',
    \\ origin_kind text not null default 'companion',
    \\ runtime_id text,
    \\ workspace_id text,
    \\ thread_id text,
    \\ turn_id text,
    \\ source_message_id text,
    \\ blocking integer not null default 0,
    \\ snoozed_until_ms integer,
    \\ last_reminded_at_ms integer,
    \\ remind_count integer not null default 0,
    \\ last_reminded_turn integer not null default 0,
    \\ clarification_note text,
    \\ resolution_answer text,
    \\ resolution_message_id text,
    \\ continuation_key text,
    \\ continuation_dispatched_at_ms integer,
    \\ continuation_turn_id text,
    \\ continuation_state text not null default 'none',
    \\ continuation_attempts integer not null default 0,
    \\ continuation_last_error text,
    \\ continuation_next_retry_at_ms integer,
    \\ created_at_ms integer not null,
    \\ updated_at_ms integer not null,
    \\ resolved_at_ms integer
    \\);
    \\create index if not exists companion_decisions_companion_idx on companion_decisions(companion_id, user_scope, status, updated_at_ms);
    \\create index if not exists companion_decisions_target_idx on companion_decisions(companion_id, workspace_id, thread_id, status);
    \\create table if not exists companion_decision_prefs (
    \\ companion_id text not null,
    \\ user_scope text not null default 'local',
    \\ reminders_enabled integer not null default 1,
    \\ push_reminders_enabled integer not null default 1,
    \\ quiet_hours_enabled integer not null default 0,
    \\ quiet_start_min integer not null default 1320,
    \\ quiet_end_min integer not null default 480,
    \\ min_reminder_interval_ms integer not null default 900000,
    \\ min_intervening_turns integer not null default 2,
    \\ updated_at_ms integer not null default 0,
    \\ primary key (companion_id, user_scope)
    \\);
;

pub const MAX_CONTINUATION_ATTEMPTS: i64 = 12;

pub fn continuationRetryBackoffMs(attempts: i64) i64 {
    const clamped: u6 = @intCast(@min(@max(attempts - 1, 0), 6));
    return @min(@as(i64, 1_000) << clamped, 60_000);
}

fn hasColumn(conn: zqlite.Conn, table: []const u8, column: []const u8) !bool {
    var sql_buf: [128]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&sql_buf, "pragma table_info({s})", .{table}, 0);
    var rows = try conn.rows(sql, .{});
    defer rows.deinit();
    while (rows.next()) |row| {
        if (std.mem.eql(u8, row.text(1), column)) return true;
    }
    if (rows.err) |err| return err;
    return false;
}

pub fn initialize(conn: zqlite.Conn) !void {
    try conn.execNoArgs(SCHEMA_SQL);
    if (!try hasColumn(conn, "companion_decisions", "delegated_at_ms")) {
        try conn.execNoArgs("alter table companion_decisions add column delegated_at_ms integer");
    }
    if (!try hasColumn(conn, "companion_decisions", "continuation_state")) {
        try conn.execNoArgs("alter table companion_decisions add column continuation_state text not null default 'none'");
    }
    if (!try hasColumn(conn, "companion_decisions", "continuation_attempts")) {
        try conn.execNoArgs("alter table companion_decisions add column continuation_attempts integer not null default 0");
    }
    if (!try hasColumn(conn, "companion_decisions", "continuation_last_error")) {
        try conn.execNoArgs("alter table companion_decisions add column continuation_last_error text");
    }
    if (!try hasColumn(conn, "companion_decisions", "continuation_next_retry_at_ms")) {
        try conn.execNoArgs("alter table companion_decisions add column continuation_next_retry_at_ms integer");
    }
    // What the companion said about passing it on, and what it is about.
    inline for (.{
        .{ "decision_type", "text not null default ''" },
        .{ "escalation_reason", "text not null default ''" },
        .{ "escalation_rule_id", "text" },
        .{ "about_runtime_id", "text not null default ''" },
        .{ "about_workspace_id", "text not null default ''" },
        .{ "delegation_id", "text" },
        // A form as its agent worded it (`chat_questions.askKeyAlloc`).
        .{ "ask_key", "text not null default ''" },
    }) |column| {
        if (!try hasColumn(conn, "companion_decisions", column[0]))
            try conn.execNoArgs("alter table companion_decisions add column " ++ column[0] ++ " " ++ column[1]);
    }
    try conn.execNoArgs("create index if not exists companion_questions_idx on companion_decisions(thread_id,turn_id,status) where origin_kind='question'");
    try conn.execNoArgs("create index if not exists companion_decisions_continuation_idx on companion_decisions(status, continuation_state, continuation_next_retry_at_ms)");
    // Normalize pre-migration dispatched rows so retry sweeps never treat them as pending.
    try conn.execNoArgs("update companion_decisions set continuation_state='dispatched' where status='resolved' and continuation_dispatched_at_ms is not null and continuation_state='none'");
}

/// Removes every decision and reminder preference of a companion.
pub fn purgeCompanion(conn: zqlite.Conn, companion_id: []const u8) !void {
    try conn.exec("delete from companion_decisions where companion_id=?", .{companion_id});
    try conn.exec("delete from companion_decision_prefs where companion_id=?", .{companion_id});
}

/// Retires active decisions whose target work was a thread that has been purged.
pub fn purgeThread(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8, now_ms: i64) !void {
    try conn.exec(
        "update companion_decisions set status='obsolete', resolved_at_ms=?, updated_at_ms=?, snoozed_until_ms=null " ++
            "where workspace_id=? and thread_id=? and status in ('open','clarifying')",
        .{ now_ms, now_ms, workspace_id, thread_id },
    );
}

// ---- model ----------------------------------------------------------------------

pub const Decision = struct {
    id: []const u8,
    companion_id: []const u8,
    user_scope: []const u8 = DEFAULT_USER_SCOPE,
    /// "open" | "clarifying" | "resolved" | "dismissed" | "obsolete".
    status: []const u8 = "open",
    title: []const u8,
    question: []const u8,
    waiting_on: []const u8 = "",
    relevance: []const u8 = "",
    topic_key: []const u8 = "",
    /// "companion" | "crew" | "routine" | "approval".
    origin_kind: []const u8 = "companion",
    runtime_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
    source_message_id: ?[]const u8 = null,
    blocking: bool = false,
    snoozed_until_ms: ?i64 = null,
    last_reminded_at_ms: ?i64 = null,
    remind_count: i64 = 0,
    last_reminded_turn: i64 = 0,
    clarification_note: ?[]const u8 = null,
    resolution_answer: ?[]const u8 = null,
    resolution_message_id: ?[]const u8 = null,
    continuation_key: ?[]const u8 = null,
    continuation_dispatched_at_ms: ?i64 = null,
    continuation_turn_id: ?[]const u8 = null,
    /// "none" | "pending" | "held" | "dispatched" | "failed" | `NOT_SENT`.
    continuation_state: []const u8 = "none",
    continuation_attempts: i64 = 0,
    continuation_last_error: ?[]const u8 = null,
    continuation_next_retry_at_ms: ?i64 = null,
    created_at_ms: i64 = 0,
    updated_at_ms: i64 = 0,
    resolved_at_ms: ?i64 = null,
    delegated_at_ms: ?i64 = null,
    /// Derived display label (workspace label when known; never stored).
    workspace_label: []const u8 = "",

    pub fn isActive(self: Decision) bool {
        return std.mem.eql(u8, self.status, "open") or std.mem.eql(u8, self.status, "clarifying");
    }

    pub fn isSnoozedAt(self: Decision, now_ms: i64) bool {
        const until = self.snoozed_until_ms orelse return false;
        return until > now_ms;
    }

    pub fn groupKey(self: Decision) []const u8 {
        if (self.topic_key.len > 0) return self.topic_key;
        if (self.workspace_label.len > 0) return self.workspace_label;
        if (self.workspace_id) |ws| if (ws.len > 0) return ws;
        return "General";
    }
};

pub const Settings = struct {
    companion_id: []const u8,
    user_scope: []const u8 = DEFAULT_USER_SCOPE,
    reminders_enabled: bool = true,
    push_reminders_enabled: bool = true,
    quiet_hours_enabled: bool = false,
    /// Minutes since local midnight (0..1439). Default 22:00.
    quiet_start_min: i64 = 22 * 60,
    /// Minutes since local midnight (0..1439). Default 08:00.
    quiet_end_min: i64 = 8 * 60,
    min_reminder_interval_ms: i64 = DEFAULT_MIN_REMINDER_INTERVAL_MS,
    min_intervening_turns: i64 = DEFAULT_MIN_INTERVENING_TURNS,
    updated_at_ms: i64 = 0,

    /// Whether a new question stays without a push or cue. It still counts.
    pub fn silent(self: Settings, local_minute_of_day: ?u16) bool {
        return !self.reminders_enabled or !self.push_reminders_enabled or self.inQuietHours(local_minute_of_day);
    }

    pub fn inQuietHours(self: Settings, local_minute_of_day: ?u16) bool {
        if (!self.quiet_hours_enabled) return false;
        const minute: i64 = @intCast(local_minute_of_day orelse return false);
        if (self.quiet_start_min == self.quiet_end_min) return true;
        if (self.quiet_start_min < self.quiet_end_min) {
            return minute >= self.quiet_start_min and minute < self.quiet_end_min;
        }
        // Overnight window (e.g. 22:00 -> 08:00).
        return minute >= self.quiet_start_min or minute < self.quiet_end_min;
    }
};

pub const SettingsPatch = struct {
    reminders_enabled: ?bool = null,
    push_reminders_enabled: ?bool = null,
    quiet_hours_enabled: ?bool = null,
    quiet_start_min: ?i64 = null,
    quiet_end_min: ?i64 = null,
    min_reminder_interval_ms: ?i64 = null,
    min_intervening_turns: ?i64 = null,
};

pub const CreateInput = struct {
    user_scope: ?[]const u8 = null,
    title: []const u8,
    question: []const u8,
    waiting_on: []const u8 = "",
    relevance: []const u8 = "",
    topic_key: []const u8 = "",
    origin_kind: []const u8 = "companion",
    runtime_id: ?[]const u8 = null,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    turn_id: ?[]const u8 = null,
    source_message_id: ?[]const u8 = null,
    blocking: bool = false,
};

pub const CreatedDecision = struct {
    decision: Decision,
    created: bool,
};

pub const UpdateInput = struct {
    user_scope: ?[]const u8 = null,
    /// "snooze" | "unsnooze" | "dismiss" | "clarify" | "retire" | "obsolete" | "edit" | "mark_reminded".
    action: []const u8,
    snooze_ms: ?i64 = null,
    snoozed_until_ms: ?i64 = null,
    note: ?[]const u8 = null,
    title: ?[]const u8 = null,
    question: ?[]const u8 = null,
    waiting_on: ?[]const u8 = null,
    relevance: ?[]const u8 = null,
    topic_key: ?[]const u8 = null,
    blocking: ?bool = null,
    current_turn: ?i64 = null,
};

/// `continuation_state` of an answer that a supervised chat gave. Verde keeps it
/// and never sends it: that chat does, as a message of its own.
pub const NOT_SENT = "not_sent";

pub const ResolveInput = struct {
    user_scope: ?[]const u8 = null,
    answer: []const u8,
    source_message_id: ?[]const u8 = null,
    /// When true (default) and the decision names a target (workspace_id, thread_id),
    /// caller routes the answer back to that waiting thread exactly once.
    route_to_target: bool = true,
    /// A supervised chat answers: `NOT_SENT` instead of routing.
    held: bool = false,
    /// The user answers: their answer takes the place of one that is `NOT_SENT`.
    by_user: bool = false,
    /// An inline reply outside the companion conversation still needs a recipient.
    fallback_thread: ?[]const u8 = null,
};

pub const ResolveResult = struct {
    decision: Decision,
    already_resolved: bool,
    should_dispatch_continuation: bool,
};

pub const ListFilter = struct {
    user_scope: []const u8 = DEFAULT_USER_SCOPE,
    workspace_id: ?[]const u8 = null,
    thread_id: ?[]const u8 = null,
    include_resolved: bool = false,
    include_stale: bool = false,
    include_snoozed: bool = true,
    include_timed_out_questions: bool = false,
    now_ms: i64 = 0,
    limit: usize = 0,
};

// ---- helpers --------------------------------------------------------------------

fn isOneOf(names: []const []const u8, value: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, value)) return true;
    return false;
}

fn cleanText(raw: []const u8, max: usize, allow_newlines: bool, allow_empty: bool) Failure![]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) {
        if (allow_empty) return "";
        return error.InvalidParams;
    }
    if (text.len > max) return error.InvalidParams;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidParams;
    for (text) |c| {
        if (c == 0x7F) return error.InvalidParams;
        if (c < 0x20 and !(allow_newlines and (c == '\n' or c == '\t' or c == '\r'))) return error.InvalidParams;
    }
    return text;
}

pub fn normalizeUserScope(raw: ?[]const u8) Failure![]const u8 {
    const value = raw orelse return DEFAULT_USER_SCOPE;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return DEFAULT_USER_SCOPE;
    if (trimmed.len > MAX_USER_SCOPE_BYTES) return error.InvalidParams;
    for (trimmed) |c| {
        if (c < 0x21 or c > 0x7e) return error.InvalidParams;
    }
    return trimmed;
}

fn cleanOptionalId(raw: ?[]const u8) Failure!?[]const u8 {
    const value = raw orelse return null;
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (trimmed.len > MAX_ID_BYTES) return error.InvalidParams;
    return trimmed;
}

pub fn validDecisionId(id: []const u8) bool {
    if (!std.mem.startsWith(u8, id, "dec_") or id.len != 4 + 16) return false;
    for (id[4..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn mintId(arena: std.mem.Allocator) ![]const u8 {
    var bytes: [8]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&bytes);
    return std.fmt.allocPrint(arena, "dec_{s}", .{std.fmt.bytesToHex(bytes, .lower)});
}

fn dupeOpt(arena: std.mem.Allocator, value: ?[]const u8) !?[]const u8 {
    return if (value) |text| try arena.dupe(u8, text) else null;
}

const DECISION_COLUMNS =
    "d.id,d.companion_id,d.user_scope,d.status,d.title,d.question,d.waiting_on,d.relevance,d.topic_key," ++
    "d.origin_kind,d.runtime_id,d.workspace_id,d.thread_id,d.turn_id,d.source_message_id,d.blocking," ++
    "d.snoozed_until_ms,d.last_reminded_at_ms,d.remind_count,d.last_reminded_turn,d.clarification_note," ++
    "d.resolution_answer,d.resolution_message_id,d.continuation_key,d.continuation_dispatched_at_ms," ++
    "d.continuation_turn_id,d.continuation_state,d.continuation_attempts,d.continuation_last_error," ++
    "d.continuation_next_retry_at_ms,d.created_at_ms,d.updated_at_ms,d.resolved_at_ms,coalesce(w.label,''),d.delegated_at_ms";

// Structured forms share this ledger. Live waiting forms are polled by their
// original turn and excluded here; timed-out forms are surfaced explicitly for
// continuation dispatch, `<pending_decisions>`, and companion resolution.
const DECISION_ALL_FROM = " from companion_decisions d left join workspaces w on w.workspace_id=d.workspace_id where ";
const DECISION_FROM = " from companion_decisions d left join workspaces w on w.workspace_id=d.workspace_id where d.origin_kind<>'question' and ";

fn readDecision(arena: std.mem.Allocator, row: anytype) !Decision {
    return .{
        .id = try arena.dupe(u8, row.text(0)),
        .companion_id = try arena.dupe(u8, row.text(1)),
        .user_scope = try arena.dupe(u8, row.text(2)),
        .status = try arena.dupe(u8, row.text(3)),
        .title = try arena.dupe(u8, row.text(4)),
        .question = try arena.dupe(u8, row.text(5)),
        .waiting_on = try arena.dupe(u8, row.text(6)),
        .relevance = try arena.dupe(u8, row.text(7)),
        .topic_key = try arena.dupe(u8, row.text(8)),
        .origin_kind = try arena.dupe(u8, row.text(9)),
        .runtime_id = try dupeOpt(arena, row.nullableText(10)),
        .workspace_id = try dupeOpt(arena, row.nullableText(11)),
        .thread_id = try dupeOpt(arena, row.nullableText(12)),
        .turn_id = try dupeOpt(arena, row.nullableText(13)),
        .source_message_id = try dupeOpt(arena, row.nullableText(14)),
        .blocking = row.int(15) != 0,
        .snoozed_until_ms = row.nullableInt(16),
        .last_reminded_at_ms = row.nullableInt(17),
        .remind_count = row.int(18),
        .last_reminded_turn = row.int(19),
        .clarification_note = try dupeOpt(arena, row.nullableText(20)),
        .resolution_answer = try dupeOpt(arena, row.nullableText(21)),
        .resolution_message_id = try dupeOpt(arena, row.nullableText(22)),
        .continuation_key = try dupeOpt(arena, row.nullableText(23)),
        .continuation_dispatched_at_ms = row.nullableInt(24),
        .continuation_turn_id = try dupeOpt(arena, row.nullableText(25)),
        .continuation_state = try arena.dupe(u8, row.text(26)),
        .continuation_attempts = row.int(27),
        .continuation_last_error = try dupeOpt(arena, row.nullableText(28)),
        .continuation_next_retry_at_ms = row.nullableInt(29),
        .created_at_ms = row.int(30),
        .updated_at_ms = row.int(31),
        .resolved_at_ms = row.nullableInt(32),
        .workspace_label = try arena.dupe(u8, row.text(33)),
        .delegated_at_ms = row.nullableInt(34),
    };
}

// ---- settings -------------------------------------------------------------------

pub fn getSettings(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, user_scope_raw: ?[]const u8) !Settings {
    const user_scope = try normalizeUserScope(user_scope_raw);
    var row = (try conn.row(
        "select reminders_enabled,push_reminders_enabled,quiet_hours_enabled,quiet_start_min,quiet_end_min,min_reminder_interval_ms,min_intervening_turns,updated_at_ms " ++
            "from companion_decision_prefs where companion_id=? and user_scope=?",
        .{ companion_id, user_scope },
    )) orelse return .{
        .companion_id = try arena.dupe(u8, companion_id),
        .user_scope = try arena.dupe(u8, user_scope),
    };
    defer row.deinit();
    return .{
        .companion_id = try arena.dupe(u8, companion_id),
        .user_scope = try arena.dupe(u8, user_scope),
        .reminders_enabled = row.int(0) != 0,
        .push_reminders_enabled = row.int(1) != 0,
        .quiet_hours_enabled = row.int(2) != 0,
        .quiet_start_min = row.int(3),
        .quiet_end_min = row.int(4),
        .min_reminder_interval_ms = row.int(5),
        .min_intervening_turns = row.int(6),
        .updated_at_ms = row.int(7),
    };
}

pub fn setSettings(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, user_scope_raw: ?[]const u8, patch: SettingsPatch, now_ms: i64) !Settings {
    const user_scope = try normalizeUserScope(user_scope_raw);
    var current = try getSettings(conn, arena, companion_id, user_scope);
    if (patch.reminders_enabled) |v| current.reminders_enabled = v;
    if (patch.push_reminders_enabled) |v| current.push_reminders_enabled = v;
    if (patch.quiet_hours_enabled) |v| current.quiet_hours_enabled = v;
    if (patch.quiet_start_min) |v| {
        if (v < 0 or v >= 24 * 60) return error.InvalidParams;
        current.quiet_start_min = v;
    }
    if (patch.quiet_end_min) |v| {
        if (v < 0 or v >= 24 * 60) return error.InvalidParams;
        current.quiet_end_min = v;
    }
    if (patch.min_reminder_interval_ms) |v| {
        if (v < 0 or v > 7 * std.time.ms_per_day) return error.InvalidParams;
        current.min_reminder_interval_ms = v;
    }
    if (patch.min_intervening_turns) |v| {
        if (v < 0 or v > 100) return error.InvalidParams;
        current.min_intervening_turns = v;
    }
    current.updated_at_ms = now_ms;
    try conn.exec(
        "insert into companion_decision_prefs(companion_id,user_scope,reminders_enabled,push_reminders_enabled,quiet_hours_enabled,quiet_start_min,quiet_end_min,min_reminder_interval_ms,min_intervening_turns,updated_at_ms) " ++
            "values(?,?,?,?,?,?,?,?,?,?) on conflict(companion_id,user_scope) do update set " ++
            "reminders_enabled=excluded.reminders_enabled,push_reminders_enabled=excluded.push_reminders_enabled," ++
            "quiet_hours_enabled=excluded.quiet_hours_enabled,quiet_start_min=excluded.quiet_start_min," ++
            "quiet_end_min=excluded.quiet_end_min,min_reminder_interval_ms=excluded.min_reminder_interval_ms," ++
            "min_intervening_turns=excluded.min_intervening_turns,updated_at_ms=excluded.updated_at_ms",
        .{
            companion_id,
            user_scope,
            @as(i64, @intFromBool(current.reminders_enabled)),
            @as(i64, @intFromBool(current.push_reminders_enabled)),
            @as(i64, @intFromBool(current.quiet_hours_enabled)),
            current.quiet_start_min,
            current.quiet_end_min,
            current.min_reminder_interval_ms,
            current.min_intervening_turns,
            now_ms,
        },
    );
    return current;
}

// ---- CRUD -----------------------------------------------------------------------

pub fn findDecision(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, user_scope_raw: ?[]const u8, id: []const u8) !?Decision {
    const user_scope = try normalizeUserScope(user_scope_raw);
    var row = (try conn.row(
        "select " ++ DECISION_COLUMNS ++ DECISION_FROM ++ "d.companion_id=? and d.user_scope=? and d.id=?",
        .{ companion_id, user_scope, id },
    )) orelse return null;
    defer row.deinit();
    return try readDecision(arena, row);
}

/// Reads any decision row regardless of `origin_kind`, used by the durable
/// continuation outbox so resolved `ask_user` forms route identically to prose
/// decisions.
pub fn findDecisionRow(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, user_scope_raw: ?[]const u8, id: []const u8) !?Decision {
    const user_scope = try normalizeUserScope(user_scope_raw);
    var row = (try conn.row(
        "select " ++ DECISION_COLUMNS ++ DECISION_ALL_FROM ++ "d.companion_id=? and d.user_scope=? and d.id=?",
        .{ companion_id, user_scope, id },
    )) orelse return null;
    defer row.deinit();
    return try readDecision(arena, row);
}

fn questionPromptText(arena: std.mem.Allocator, raw_json: []const u8, waiting_on: []const u8) ![]const u8 {
    if (waiting_on.len > 0) return waiting_on;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw_json, .{}) catch return raw_json;
    if (parsed == .array and parsed.array.items.len > 0 and parsed.array.items[0] == .object) {
        if (parsed.array.items[0].object.get("question")) |v| {
            if (v == .string and v.string.len > 0) return try arena.dupe(u8, v.string);
        }
    }
    return raw_json;
}

fn projectTimedOutQuestion(arena: std.mem.Allocator, d: Decision) !Decision {
    var out = d;
    out.question = try questionPromptText(arena, d.question, d.waiting_on);
    out.waiting_on = "";
    out.topic_key = "";
    return out;
}

fn timedOutQuestionOwned(conn: zqlite.Conn, arena: std.mem.Allocator, d: Decision, companion_id: []const u8) !bool {
    const ws = d.workspace_id orelse return false;
    const thread = d.thread_id orelse return false;
    // Its own question stays its own in a new conversation.
    if (std.mem.eql(u8, ws, HOME)) return true;
    const parent = (try @import("chat_questions.zig").crewOwner(conn, arena, ws, thread)) orelse return false;
    return std.mem.eql(u8, parent.id, companion_id);
}

fn findTimedOutQuestionDecision(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, user_scope: []const u8, id: []const u8) !?Decision {
    var row = (try conn.row(
        "select " ++ DECISION_COLUMNS ++ " " ++
            "from companion_decisions d " ++
            "join chat_turns t on t.turn_id=d.turn_id and t.local_thread_id=d.thread_id and t.workspace_id=d.workspace_id " ++
            "join workspaces w on w.workspace_id=d.workspace_id " ++
            "join threads h on h.workspace_id=w.id and h.local_thread_id=d.thread_id " ++
            "join companions c on c.id=d.companion_id " ++
            "where d.origin_kind='question' and d.companion_id=? and d.user_scope=? and d.id=? " ++
            "and d.topic_key in ('human','escalated') " ++
            "and t.status not in ('running','waiting_approval','aborted') " ++
            "and (d.status<>'open' or ((h.archived=0 or d.workspace_id='" ++ HOME ++ "') and w.archived=0 and not exists(select 1 from chat_turn_recovery r where r.turn_id=t.turn_id and r.cancelled=1)))",
        .{ companion_id, user_scope, id },
    )) orelse return null;
    defer row.deinit();
    const d = try readDecision(arena, row);
    if (d.isActive() and !try timedOutQuestionOwned(conn, arena, d, companion_id)) return null;
    return try projectTimedOutQuestion(arena, d);
}

fn findDecisionForCompanion(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, user_scope: []const u8, id: []const u8) !?Decision {
    if (try findDecision(conn, arena, companion_id, user_scope, id)) |d| return d;
    return findTimedOutQuestionDecision(conn, arena, companion_id, user_scope, id);
}

pub fn listDecisions(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, filter: ListFilter) ![]Decision {
    const user_scope = try normalizeUserScope(filter.user_scope);
    var out: std.ArrayList(Decision) = .empty;
    var rows = try conn.rows(
        "select " ++ DECISION_COLUMNS ++ DECISION_FROM ++
            "d.companion_id=? and d.user_scope=? " ++
            "and (? or d.status in ('open','clarifying')) " ++
            "and (? or d.snoozed_until_ms is null or d.snoozed_until_ms <= ?) " ++
            "and (? is null or d.workspace_id=?) " ++
            "and (? is null or d.thread_id=?) " ++
            "order by case when d.status in ('open','clarifying') then 0 else 1 end, d.blocking desc, d.updated_at_ms desc, d.rowid desc limit ?",
        .{
            companion_id,
            user_scope,
            @as(i64, @intFromBool(filter.include_resolved)),
            @as(i64, @intFromBool(filter.include_snoozed)),
            filter.now_ms,
            filter.workspace_id,
            filter.workspace_id,
            filter.thread_id,
            filter.thread_id,
            if (filter.limit == 0) @as(i64, -1) else @as(i64, @intCast(filter.limit)),
        },
    );
    defer rows.deinit();
    while (rows.next()) |row| {
        const d = try readDecision(arena, row);
        if (filter.include_stale or !d.isActive() or !try isStaleCrew(conn, arena, d)) try out.append(arena, d);
    }
    if (rows.err) |err| return err;
    if (filter.include_timed_out_questions and (filter.limit == 0 or out.items.len < filter.limit)) {
        const remaining: i64 = if (filter.limit == 0) -1 else @intCast(filter.limit - out.items.len);
        var qrows = try conn.rows(
            "select " ++ DECISION_COLUMNS ++ " " ++
                "from companion_decisions d " ++
                "join chat_turns t on t.turn_id=d.turn_id and t.local_thread_id=d.thread_id and t.workspace_id=d.workspace_id " ++
                "join workspaces w on w.workspace_id=d.workspace_id " ++
                "join threads h on h.workspace_id=w.id and h.local_thread_id=d.thread_id " ++
                "join companions c on c.id=d.companion_id " ++
                "where d.origin_kind='question' and d.companion_id=? and d.user_scope=? " ++
                "and d.topic_key in ('human','escalated') " ++
                "and t.status not in ('running','waiting_approval','aborted') " ++
                "and (? or d.status='open') " ++
                "and (d.status<>'open' or ((h.archived=0 or d.workspace_id='" ++ HOME ++ "') and w.archived=0 and not exists(select 1 from chat_turn_recovery r where r.turn_id=t.turn_id and r.cancelled=1))) " ++
                "and (? or d.snoozed_until_ms is null or d.snoozed_until_ms <= ?) " ++
                "and (? is null or d.workspace_id=?) " ++
                "and (? is null or d.thread_id=?) " ++
                "order by case when d.status='open' then 0 else 1 end, d.updated_at_ms desc, d.rowid desc limit ?",
            .{
                companion_id,
                user_scope,
                @as(i64, @intFromBool(filter.include_resolved)),
                @as(i64, @intFromBool(filter.include_snoozed)),
                filter.now_ms,
                filter.workspace_id,
                filter.workspace_id,
                filter.thread_id,
                filter.thread_id,
                remaining,
            },
        );
        defer qrows.deinit();
        while (qrows.next()) |qrow| {
            const d = try readDecision(arena, qrow);
            if (d.isActive() and !try timedOutQuestionOwned(conn, arena, d, companion_id)) continue;
            try out.append(arena, try projectTimedOutQuestion(arena, d));
        }
        if (qrows.err) |err| return err;
    }
    return out.toOwnedSlice(arena);
}

/// Infers the paired remote host `runtime_id` for a crew `(workspace_id, thread_id)`
/// when no local thread matches and a unique `remote_links` row owns that target.
pub fn inferRemoteRuntimeId(
    conn: zqlite.Conn,
    arena: std.mem.Allocator,
    companion_id: []const u8,
    workspace_id: []const u8,
    thread_id: []const u8,
) !?[]const u8 {
    if (std.mem.eql(u8, workspace_id, HOME)) return null;
    if (try conn.row(
        "select 1 from threads t join workspaces w on w.id=t.workspace_id where w.workspace_id=? and t.local_thread_id=? limit 1",
        .{ workspace_id, thread_id },
    )) |local| {
        local.deinit();
        return null;
    }
    var visible = (try conn.row(
        "select min(runtime_id), count(distinct runtime_id) from remote_links where (?='' or companion_id=?) and workspace_id=? and local_thread_id=? and hidden=0",
        .{ companion_id, companion_id, workspace_id, thread_id },
    )) orelse return null;
    defer visible.deinit();
    if (visible.int(1) == 1) {
        if (visible.nullableText(0)) |rid| if (rid.len > 0) return try arena.dupe(u8, rid);
    }
    if (visible.int(1) > 1) return null;
    var any_link = (try conn.row(
        "select min(runtime_id), count(distinct runtime_id) from remote_links where (?='' or companion_id=?) and workspace_id=? and local_thread_id=?",
        .{ companion_id, companion_id, workspace_id, thread_id },
    )) orelse return null;
    defer any_link.deinit();
    if (any_link.int(1) == 1) {
        if (any_link.nullableText(0)) |rid| if (rid.len > 0) return try arena.dupe(u8, rid);
    }
    return null;
}

/// Whether the crew chat that would get the answer is no longer this
/// companion's. Ending a turn or starting another one doesn't close a decision:
/// a crew often goes on, or yields, while the user has yet to answer.
pub fn isStaleCrew(conn: zqlite.Conn, arena: std.mem.Allocator, d: Decision) !bool {
    if (!std.mem.eql(u8, d.origin_kind, "crew")) return false;
    const ws = d.workspace_id orelse return false;
    const thread = d.thread_id orelse return false;
    if (d.runtime_id) |runtime| {
        // Older remote decisions could name a target before the first
        // remote task was sent. Clearing a known link leaves a hidden row.
        var remote = (try conn.row(
            "select hidden from remote_links where runtime_id=? and workspace_id=? and local_thread_id=? and companion_id=? order by hidden limit 1",
            .{ runtime, ws, thread, d.companion_id },
        )) orelse return d.turn_id != null;
        defer remote.deinit();
        return remote.int(0) != 0;
    }
    if (try conn.row("select 1 from chat_links where workspace_id=? and local_thread_id=? limit 1", .{ ws, thread })) |linked| {
        linked.deinit();
        const owner = (try @import("chat_questions.zig").crewOwner(conn, arena, ws, thread)) orelse return true;
        return !std.mem.eql(u8, owner.id, d.companion_id);
    }
    return false;
}

/// Active, unsnoozed decisions for Needs You across one companion or all companions.
pub fn activeForNeedsYou(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: ?[]const u8, user_scope_raw: ?[]const u8, now_ms: i64) ![]Decision {
    const user_scope = try normalizeUserScope(user_scope_raw);
    var out: std.ArrayList(Decision) = .empty;
    var rows = try conn.rows(
        "select " ++ DECISION_COLUMNS ++ DECISION_FROM ++
            "d.delegated_at_ms is null and d.user_scope=? and (? is null or d.companion_id=?) " ++
            "and d.status in ('open','clarifying') " ++
            "and (d.snoozed_until_ms is null or d.snoozed_until_ms <= ?) " ++
            "order by d.blocking desc, d.updated_at_ms desc, d.rowid desc",
        .{ user_scope, companion_id, companion_id, now_ms },
    );
    defer rows.deinit();
    while (rows.next()) |row| {
        const d = try readDecision(arena, row);
        if (!try isStaleCrew(conn, arena, d)) try out.append(arena, d);
    }
    if (rows.err) |err| return err;
    return out.toOwnedSlice(arena);
}

/// True when any active decision (including snoozed) already tracks this crew
/// chat, so `companion_ops.needsYou` suppresses a duplicate synthetic `blocked` card.
pub fn hasTrackedCrewDecision(conn: zqlite.Conn, companion_id: []const u8, workspace_id: []const u8, thread_id: []const u8) !bool {
    var row = (try conn.row(
        "select 1 from companion_decisions where origin_kind<>'question' and companion_id=? and workspace_id=? and thread_id=? and status in ('open','clarifying') limit 1",
        .{ companion_id, workspace_id, thread_id },
    )) orelse return false;
    row.deinit();
    return true;
}

/// Whether this question is on a card already, or was settled before: left to
/// the companion or answered.
pub fn sameQuestion(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, input: CreateInput) !struct { open: bool = false, earlier: ?@import("companion_delegation.zig").Earlier = null } {
    const user_scope = try normalizeUserScope(input.user_scope);
    const title = try cleanText(input.title, MAX_TITLE_BYTES, false, false);
    const question = try cleanText(input.question, MAX_QUESTION_BYTES, true, false);
    const row = (try conn.row(
        "select id,case when status='resolved' then resolution_answer end,status in ('open','clarifying') and delegated_at_ms is null from companion_decisions " ++
            "where origin_kind<>'question' and companion_id=? and user_scope=? and (status in ('open','clarifying','resolved')) " ++
            "and lower(title)=lower(?) and lower(question)=lower(?) and workspace_id is ? and thread_id is ? " ++
            "order by status in ('open','clarifying') desc,rowid desc limit 1",
        .{ companion_id, user_scope, title, question, try cleanOptionalId(input.workspace_id), try cleanOptionalId(input.thread_id) },
    )) orelse return .{};
    defer row.deinit();
    if (row.int(2) != 0) return .{ .open = true };
    return .{ .earlier = .{ .id = try arena.dupe(u8, row.text(0)), .answer = try dupeOpt(arena, row.nullableText(1)) } };
}

/// Records an open pending user decision, deduplicating identical active items
/// for the same companion, user scope, target chat and title+question.
pub fn createDecision(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, input: CreateInput, now_ms: i64) !CreatedDecision {
    const user_scope = try normalizeUserScope(input.user_scope);
    const title = try cleanText(input.title, MAX_TITLE_BYTES, false, false);
    const question = try cleanText(input.question, MAX_QUESTION_BYTES, true, false);
    const waiting_on = try cleanText(input.waiting_on, MAX_WAITING_BYTES, false, true);
    const relevance = try cleanText(input.relevance, MAX_RELEVANCE_BYTES, true, true);
    if (std.mem.count(u8, relevance, "\n") > 1) return error.InvalidParams;
    const topic_key = try cleanText(input.topic_key, MAX_TOPIC_BYTES, false, true);
    const origin_kind = try cleanText(input.origin_kind, 32, false, false);
    if (!isOneOf(&ORIGIN_KINDS, origin_kind)) return error.InvalidParams;
    var runtime_id = try cleanOptionalId(input.runtime_id);
    const workspace_id = try cleanOptionalId(input.workspace_id);
    const thread_id = try cleanOptionalId(input.thread_id);
    var turn_id = try cleanOptionalId(input.turn_id);
    const source_message_id = try cleanOptionalId(input.source_message_id);
    if (thread_id != null and workspace_id == null) return error.InvalidParams;
    if (runtime_id == null and workspace_id != null and thread_id != null) {
        runtime_id = try inferRemoteRuntimeId(conn, arena, companion_id, workspace_id.?, thread_id.?);
    }

    // Do not merge identical wording from different children or attach a
    // new blocker to the ID of an obsolete card a phone may still display.
    if (std.mem.eql(u8, origin_kind, "crew") and workspace_id != null and thread_id != null) {
        if (turn_id == null and runtime_id == null) {
            if (try conn.row("select task_id from chat_tasks where workspace_id=? and local_thread_id=? order by created_at_ms desc,rowid desc limit 1", .{ workspace_id, thread_id })) |row| {
                defer row.deinit();
                turn_id = try arena.dupe(u8, row.text(0));
            }
        }
        const prior = try listDecisions(conn, arena, companion_id, .{ .user_scope = user_scope, .workspace_id = workspace_id, .thread_id = thread_id, .include_stale = true });
        for (prior) |d| if (try isStaleCrew(conn, arena, d)) {
            _ = try updateDecision(conn, arena, companion_id, d.id, .{ .user_scope = user_scope, .action = "retire" }, now_ms);
        };
    }
    // Dedupe: exact normalized title + question while active. Anything else is a
    // decision of its own and must not overwrite an unanswered one.
    if (try conn.row(
        "select id from companion_decisions where origin_kind<>'question' and companion_id=? and user_scope=? and status in ('open','clarifying') and lower(title)=lower(?) and lower(question)=lower(?) and workspace_id is ? and thread_id is ? and runtime_id is ? limit 1",
        .{ companion_id, user_scope, title, question, workspace_id, thread_id, runtime_id },
    )) |row| {
        defer row.deinit();
        const existing_id = try arena.dupe(u8, row.text(0));
        try conn.exec(
            "update companion_decisions set waiting_on=case when ?<>'' then ? else waiting_on end, relevance=case when ?<>'' then ? else relevance end, blocking=case when ?=1 then 1 else blocking end, turn_id=coalesce(?,turn_id), updated_at_ms=? where id=?",
            .{ waiting_on, waiting_on, relevance, relevance, @as(i64, @intFromBool(input.blocking)), turn_id, now_ms, existing_id },
        );
        return .{ .decision = (try findDecision(conn, arena, companion_id, user_scope, existing_id)).?, .created = false };
    }

    {
        var count_row = (try conn.row(
            "select count(*) from companion_decisions where origin_kind<>'question' and companion_id=? and user_scope=? and status in ('open','clarifying')",
            .{ companion_id, user_scope },
        )).?;
        defer count_row.deinit();
        if (count_row.int(0) >= MAX_OPEN_DECISIONS) return error.TooManyDecisions;
    }

    const id = try mintId(arena);
    try conn.exec(
        "insert into companion_decisions(id,companion_id,user_scope,status,title,question,waiting_on,relevance,topic_key,origin_kind,runtime_id,workspace_id,thread_id,turn_id,source_message_id,blocking,created_at_ms,updated_at_ms) " ++
            "values(?,?,?,'open',?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
        .{
            id,
            companion_id,
            user_scope,
            title,
            question,
            waiting_on,
            relevance,
            topic_key,
            origin_kind,
            runtime_id,
            workspace_id,
            thread_id,
            turn_id,
            source_message_id,
            @as(i64, @intFromBool(input.blocking)),
            now_ms,
            now_ms,
        },
    );
    return .{ .decision = (try findDecision(conn, arena, companion_id, user_scope, id)).?, .created = true };
}

/// A delegation that never reached the companion. `turn_id` names it by its
/// time, so a later one stays.
pub fn returnUndelivered(conn: zqlite.Conn, id: []const u8, turn_id: []const u8, now_ms: i64) !bool {
    const colon = std.mem.findScalarLast(u8, turn_id, ':') orelse return false;
    const at = std.fmt.parseInt(i64, turn_id[colon + 1 ..], 10) catch return false;
    try conn.exec("update companion_decisions set delegated_at_ms=null,updated_at_ms=? where id=? and delegated_at_ms=? and origin_kind<>'question' and status in ('open','clarifying')", .{ now_ms, id, at });
    return conn.changes() == 1;
}

/// Mutates an active decision: snooze, unsnooze, dismiss, clarify, retire/obsolete, edit, mark_reminded.
pub fn updateDecision(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, id: []const u8, input: UpdateInput, now_ms: i64) !Decision {
    const user_scope = try normalizeUserScope(input.user_scope);
    const current = (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)) orelse return error.NotFound;
    const is_question = std.mem.eql(u8, current.origin_kind, "question");

    if (std.mem.eql(u8, input.action, "dismiss")) {
        if (!current.isActive()) {
            if (std.mem.eql(u8, current.status, "dismissed")) return current;
            return error.DecisionClosed;
        }
        try conn.exec(
            "update companion_decisions set status='dismissed', snoozed_until_ms=null, resolved_at_ms=?, updated_at_ms=? where id=? and companion_id=? and user_scope=?",
            .{ now_ms, now_ms, id, companion_id, user_scope },
        );
        return (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)).?;
    }

    if (std.mem.eql(u8, input.action, "retire") or std.mem.eql(u8, input.action, "obsolete")) {
        if (!current.isActive()) {
            if (std.mem.eql(u8, current.status, "obsolete")) return current;
            return error.DecisionClosed;
        }
        const note = if (input.note) |raw| try cleanText(raw, MAX_NOTE_BYTES, false, true) else null;
        try conn.exec(
            "update companion_decisions set status='obsolete', snoozed_until_ms=null, clarification_note=coalesce(?,clarification_note), resolved_at_ms=?, updated_at_ms=? where id=? and companion_id=? and user_scope=?",
            .{ note, now_ms, now_ms, id, companion_id, user_scope },
        );
        return (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)).?;
    }

    if (!current.isActive()) return error.DecisionClosed;

    if (std.mem.eql(u8, input.action, "snooze")) {
        const until = if (input.snoozed_until_ms) |ts| blk: {
            if (ts <= now_ms or ts - now_ms > MAX_SNOOZE_MS) return error.InvalidParams;
            break :blk ts;
        } else blk: {
            const dur = input.snooze_ms orelse DEFAULT_SNOOZE_MS;
            if (dur <= 0 or dur > MAX_SNOOZE_MS) return error.InvalidParams;
            break :blk now_ms + dur;
        };
        try conn.exec(
            "update companion_decisions set snoozed_until_ms=?, updated_at_ms=? where id=? and companion_id=? and user_scope=?",
            .{ until, now_ms, id, companion_id, user_scope },
        );
        return (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)).?;
    }

    if (std.mem.eql(u8, input.action, "unsnooze")) {
        try conn.exec(
            "update companion_decisions set snoozed_until_ms=null, updated_at_ms=? where id=? and companion_id=? and user_scope=?",
            .{ now_ms, id, companion_id, user_scope },
        );
        return (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)).?;
    }

    if (std.mem.eql(u8, input.action, "clarify")) {
        const note = try cleanText(input.note orelse return error.InvalidParams, MAX_NOTE_BYTES, true, false);
        // Keep structured forms in status='open' so their interactive card remains answerable.
        const next_status: []const u8 = if (is_question) "open" else "clarifying";
        try conn.exec(
            "update companion_decisions set status=?, delegated_at_ms=null, clarification_note=?, snoozed_until_ms=null, updated_at_ms=? where id=? and companion_id=? and user_scope=?",
            .{ next_status, note, now_ms, id, companion_id, user_scope },
        );
        return (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)).?;
    }

    if (std.mem.eql(u8, input.action, "mark_reminded")) {
        const turn = input.current_turn orelse current.last_reminded_turn;
        try conn.exec(
            "update companion_decisions set last_reminded_at_ms=?, remind_count=remind_count+1, last_reminded_turn=?, updated_at_ms=? where id=? and companion_id=? and user_scope=?",
            .{ now_ms, turn, now_ms, id, companion_id, user_scope },
        );
        return (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)).?;
    }

    if (std.mem.eql(u8, input.action, "edit")) {
        const title = if (input.title) |v| try cleanText(v, MAX_TITLE_BYTES, false, false) else current.title;
        const relevance = if (input.relevance) |v| try cleanText(v, MAX_RELEVANCE_BYTES, false, true) else current.relevance;
        const blocking = input.blocking orelse current.blocking;
        if (is_question) {
            // Preserve the structured form JSON (`question`) and routing tag (`topic_key`).
            const ask = if (input.question) |v| try cleanText(v, MAX_QUESTION_BYTES, true, false) else if (input.waiting_on) |v| try cleanText(v, MAX_WAITING_BYTES, false, true) else current.question;
            try conn.exec(
                "update companion_decisions set title=?,waiting_on=?,relevance=?,blocking=?,updated_at_ms=? where id=? and companion_id=? and user_scope=?",
                .{ title, ask, relevance, @as(i64, @intFromBool(blocking)), now_ms, id, companion_id, user_scope },
            );
        } else {
            const question = if (input.question) |v| try cleanText(v, MAX_QUESTION_BYTES, true, false) else current.question;
            const waiting_on = if (input.waiting_on) |v| try cleanText(v, MAX_WAITING_BYTES, false, true) else current.waiting_on;
            const topic_key = if (input.topic_key) |v| try cleanText(v, MAX_TOPIC_BYTES, false, true) else current.topic_key;
            try conn.exec(
                "update companion_decisions set title=?,question=?,waiting_on=?,relevance=?,topic_key=?,blocking=?,updated_at_ms=? where id=? and companion_id=? and user_scope=?",
                .{ title, question, waiting_on, relevance, topic_key, @as(i64, @intFromBool(blocking)), now_ms, id, companion_id, user_scope },
            );
        }
        return (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)).?;
    }

    return error.InvalidParams;
}

/// Atomically resolves an open/clarifying decision with a clear user answer.
/// Persists a durable `continuation_state = 'pending'` outbox entry (never
/// pre-claiming `continuation_dispatched_at_ms` before delivery) so a crash or
/// transient dispatch failure retries safely with the deterministic
/// `continuation_key` (`decision:<id>`), while already-dispatched decisions
/// return `already_resolved = true, should_dispatch_continuation = false`.
pub fn resolveDecision(conn: zqlite.Conn, arena: std.mem.Allocator, companion_id: []const u8, id: []const u8, input: ResolveInput, now_ms: i64) !ResolveResult {
    const user_scope = try normalizeUserScope(input.user_scope);
    const answer = try cleanText(input.answer, MAX_ANSWER_BYTES, true, false);
    const source_message_id = try cleanOptionalId(input.source_message_id);

    const existing = (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)) orelse return error.NotFound;
    const is_question = std.mem.eql(u8, existing.origin_kind, "question");
    const direct_companion_question = is_question and std.mem.eql(u8, existing.workspace_id orelse "", HOME);
    if (std.mem.eql(u8, existing.status, "resolved")) {
        if (input.by_user and !input.held and input.route_to_target and std.mem.eql(u8, existing.continuation_state, NOT_SENT) and !try isStaleCrew(conn, arena, existing)) {
            try conn.exec(
                "update companion_decisions set resolution_answer=?,resolution_message_id=?,delegated_at_ms=null," ++
                    "continuation_state='pending',continuation_next_retry_at_ms=?,resolved_at_ms=?,updated_at_ms=? where id=?",
                .{ answer, source_message_id, now_ms, now_ms, now_ms, existing.id },
            );
            const taken_over = (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)) orelse return error.NotFound;
            return .{ .decision = taken_over, .already_resolved = false, .should_dispatch_continuation = true };
        }
        const pending_retry = input.route_to_target and
            !input.held and
            !direct_companion_question and
            existing.workspace_id != null and
            existing.thread_id != null and
            existing.continuation_dispatched_at_ms == null and
            std.mem.eql(u8, existing.continuation_state, "pending");
        return .{ .decision = existing, .already_resolved = true, .should_dispatch_continuation = pending_retry };
    }
    if (!existing.isActive() or try isStaleCrew(conn, arena, existing)) return error.DecisionClosed;

    const continuation_key = try std.fmt.allocPrint(arena, "decision:{s}", .{id});
    const fallback = if (existing.thread_id == null and existing.runtime_id == null) input.fallback_thread else null;
    const has_target = fallback != null or (existing.workspace_id != null and existing.thread_id != null);
    const has_receiver = has_target and !direct_companion_question;
    const want_dispatch = input.route_to_target and !input.held and has_receiver;
    const cont_state: []const u8 = if (want_dispatch) "pending" else if (input.held and has_receiver) NOT_SENT else "none";
    const next_retry: ?i64 = if (want_dispatch) now_ms else null;
    try conn.exec(
        "update companion_decisions set status='resolved', resolution_answer=?, resolution_message_id=?, " ++
            "workspace_id=case when ? is null then workspace_id else ? end,thread_id=coalesce(?,thread_id), " ++
            "continuation_key=?, continuation_state=?, continuation_attempts=0, continuation_last_error=null, " ++
            "continuation_next_retry_at_ms=?, snoozed_until_ms=null, resolved_at_ms=?, updated_at_ms=? " ++
            "where id=? and companion_id=? and user_scope=? and status in ('open','clarifying')",
        .{ answer, source_message_id, fallback, HOME, fallback, continuation_key, cont_state, next_retry, now_ms, now_ms, id, companion_id, user_scope },
    );
    const updated = (try findDecisionForCompanion(conn, arena, companion_id, user_scope, id)) orelse return error.NotFound;
    if (conn.changes() == 0) {
        const pending_retry = input.route_to_target and
            !input.held and
            !direct_companion_question and
            updated.workspace_id != null and
            updated.thread_id != null and
            updated.continuation_dispatched_at_ms == null and
            std.mem.eql(u8, updated.continuation_state, "pending");
        return .{ .decision = updated, .already_resolved = true, .should_dispatch_continuation = pending_retry };
    }
    const should_dispatch = want_dispatch and updated.continuation_dispatched_at_ms == null;
    return .{
        .decision = updated,
        .already_resolved = false,
        .should_dispatch_continuation = should_dispatch,
    };
}

/// What the chat that resolved a decision has to do itself, or null when Verde
/// takes care of the answer or nobody waits for it. `own_thread` is the
/// companion's chat.
pub fn notSentNote(conn: zqlite.Conn, arena: std.mem.Allocator, d: Decision, own_thread: []const u8) !?[]const u8 {
    if (!std.mem.eql(u8, d.continuation_state, NOT_SENT)) return null;
    const workspace = d.workspace_id orelse return null;
    const thread = d.thread_id orelse return null;
    if (std.mem.eql(u8, workspace, HOME) and std.mem.eql(u8, thread, own_thread))
        return "The answer is saved. This decision belongs to your own chat, so nothing was sent: go on with it now.";
    const host = d.runtime_id orelse try inferRemoteRuntimeId(conn, arena, d.companion_id, workspace, thread);
    const there = if (host) |id| try std.fmt.allocPrint(arena, ", host {s}", .{id}) else "";
    return try std.fmt.allocPrint(arena, "The answer is saved, but Verde hasn't passed it on: a supervised chat sends it itself. The chat that waits for it doesn't know it until you send it there, so do that now. Use send_chat_message with workspace_id {s}, local_thread_id {s}{s}, and say which question it answers.", .{ workspace, thread, there });
}

/// Records confirmed delivery of the single continuation for a resolved
/// decision. Returns true only for the first caller so retries or restarts
/// never double-ack or double-route work.
pub fn claimContinuationDispatch(conn: zqlite.Conn, companion_id: []const u8, user_scope_raw: ?[]const u8, id: []const u8, turn_id: ?[]const u8, now_ms: i64) !bool {
    const user_scope = try normalizeUserScope(user_scope_raw);
    try conn.exec(
        "update companion_decisions set continuation_state='dispatched', continuation_dispatched_at_ms=?, " ++
            "continuation_turn_id=coalesce(?,continuation_turn_id), continuation_last_error=null, " ++
            "continuation_next_retry_at_ms=null, updated_at_ms=? " ++
            "where id=? and companion_id=? and user_scope=? and status='resolved' and continuation_dispatched_at_ms is null",
        .{ now_ms, turn_id, now_ms, id, companion_id, user_scope },
    );
    return conn.changes() > 0;
}

pub fn markContinuationDispatched(conn: zqlite.Conn, companion_id: []const u8, user_scope_raw: ?[]const u8, id: []const u8, turn_id: ?[]const u8, now_ms: i64) !bool {
    return claimContinuationDispatch(conn, companion_id, user_scope_raw, id, turn_id, now_ms);
}

/// Records a transient dispatch failure for a pending continuation and schedules
/// an exponential backoff retry until `MAX_CONTINUATION_ATTEMPTS`, after which
/// the continuation transitions to `failed`. Returns true if it remains pending.
pub fn scheduleContinuationRetry(conn: zqlite.Conn, companion_id: []const u8, user_scope_raw: ?[]const u8, id: []const u8, err_text: []const u8, now_ms: i64) !bool {
    const user_scope = try normalizeUserScope(user_scope_raw);
    var row = (try conn.row(
        "select continuation_attempts from companion_decisions where id=? and companion_id=? and user_scope=? and status='resolved' and continuation_state='pending' and continuation_dispatched_at_ms is null",
        .{ id, companion_id, user_scope },
    )) orelse return false;
    const next_attempts = row.int(0) + 1;
    row.deinit();

    const trimmed = std.mem.trim(u8, err_text, " \t\r\n");
    const bounded = if (trimmed.len > 240) trimmed[0..240] else trimmed;
    if (next_attempts >= MAX_CONTINUATION_ATTEMPTS) {
        if (try handOverToCompanion(conn, companion_id, user_scope, id, bounded, now_ms)) return true;
        try conn.exec(
            "update companion_decisions set continuation_state='failed', continuation_attempts=?, " ++
                "continuation_last_error=?, continuation_next_retry_at_ms=null, updated_at_ms=? " ++
                "where id=? and companion_id=? and user_scope=? and status='resolved' and continuation_state='pending' and continuation_dispatched_at_ms is null",
            .{ next_attempts, bounded, now_ms, id, companion_id, user_scope },
        );
        return false;
    }
    const next_retry_ms = now_ms + continuationRetryBackoffMs(next_attempts);
    try conn.exec(
        "update companion_decisions set continuation_attempts=?, continuation_last_error=?, " ++
            "continuation_next_retry_at_ms=?, updated_at_ms=? " ++
            "where id=? and companion_id=? and user_scope=? and status='resolved' and continuation_state='pending' and continuation_dispatched_at_ms is null",
        .{ next_attempts, bounded, next_retry_ms, now_ms, id, companion_id, user_scope },
    );
    return conn.changes() > 0;
}

/// Keeps a pending continuation queued while its target thread is busy running
/// another turn, without consuming retry attempts or failing permanently.
pub fn scheduleContinuationWaitForIdle(conn: zqlite.Conn, companion_id: []const u8, user_scope_raw: ?[]const u8, id: []const u8, err_text: []const u8, now_ms: i64) !bool {
    const user_scope = try normalizeUserScope(user_scope_raw);
    const trimmed = std.mem.trim(u8, err_text, " \t\r\n");
    const bounded = if (trimmed.len > 240) trimmed[0..240] else trimmed;
    try conn.exec(
        "update companion_decisions set continuation_last_error=?, continuation_next_retry_at_ms=?, updated_at_ms=? " ++
            "where id=? and companion_id=? and user_scope=? and status='resolved' and continuation_state='pending' and continuation_dispatched_at_ms is null",
        .{ bounded, now_ms + 5_000, now_ms, id, companion_id, user_scope },
    );
    return conn.changes() > 0;
}

/// Immediately wakes any pending continuations targeting `(workspace_id, thread_id)`
/// once that thread finishes a turn, bypassing backoff wait.
pub fn wakePendingContinuationsForThread(conn: zqlite.Conn, workspace_id: []const u8, thread_id: []const u8) !bool {
    try conn.exec(
        "update companion_decisions set continuation_next_retry_at_ms=0 " ++
            "where status='resolved' and continuation_state='pending' and continuation_dispatched_at_ms is null " ++
            "and runtime_id is null and workspace_id=? and thread_id=?",
        .{ workspace_id, thread_id },
    );
    return conn.changes() > 0;
}

/// Starts the note of an answer that went to the companion instead.
const HANDED_OVER = "Not delivered to chat ";

/// Sends an answer that its crew chat can't get to the companion's own chat, so
/// that it isn't lost without anybody knowing. False when it has none to go to.
/// A send without an answer may have arrived, so it isn't repeated from here on.
fn handOverToCompanion(conn: zqlite.Conn, companion_id: []const u8, user_scope: []const u8, id: []const u8, reason: []const u8, now_ms: i64) !bool {
    if (try conn.row("select 1 from sqlite_master where type='table' and name='remote_tasks'", .{})) |table| {
        table.deinit();
        try conn.exec(
            "update remote_tasks set attempts=max(attempts,?) where state='sending' and turn_id=(select continuation_key from companion_decisions where id=? and companion_id=? and user_scope=?)",
            .{ @import("remote_hosts_store.zig").MAX_SEND_RETRY_ATTEMPTS, id, companion_id, user_scope },
        );
    }
    try conn.exec(
        "update companion_decisions set clarification_note='" ++ HANDED_OVER ++ "'||thread_id||' in workspace '||workspace_id||coalesce(' on '||runtime_id,'')||': '||?, " ++
            "workspace_id=?, thread_id=(select thread_id from companions where id=companion_id), runtime_id=null, " ++
            "continuation_attempts=0, continuation_last_error=?, continuation_next_retry_at_ms=?, updated_at_ms=? " ++
            "where id=? and companion_id=? and user_scope=? and origin_kind<>'question' and workspace_id<>? and thread_id is not null and status='resolved' and continuation_state='pending' " ++
            "and continuation_dispatched_at_ms is null and exists(select 1 from companions where id=companion_id and thread_id<>'')",
        .{ reason, HOME, reason, now_ms, now_ms, id, companion_id, user_scope, HOME },
    );
    return conn.changes() > 0;
}

/// Permanently fails a pending continuation (e.g. target thread archived/deleted
/// or remote host revoked/forbidden) so retry loops stop cleanly.
/// Returns true when the companion's own chat gets the answer instead.
pub fn markContinuationFailed(conn: zqlite.Conn, companion_id: []const u8, user_scope_raw: ?[]const u8, id: []const u8, err_text: []const u8, now_ms: i64) !bool {
    const user_scope = try normalizeUserScope(user_scope_raw);
    const trimmed = std.mem.trim(u8, err_text, " \t\r\n");
    const bounded = if (trimmed.len > 240) trimmed[0..240] else trimmed;
    if (try handOverToCompanion(conn, companion_id, user_scope, id, bounded, now_ms)) return true;
    try conn.exec(
        "update companion_decisions set continuation_state='failed', continuation_last_error=?, " ++
            "continuation_next_retry_at_ms=null, updated_at_ms=? " ++
            "where id=? and companion_id=? and user_scope=? and status='resolved' and continuation_state='pending' and continuation_dispatched_at_ms is null",
        .{ bounded, now_ms, id, companion_id, user_scope },
    );
    return false;
}

/// Lists resolved decisions whose continuation outbox entry is pending and due
/// at `now_ms`.
pub fn listPendingContinuations(conn: zqlite.Conn, arena: std.mem.Allocator, now_ms: i64, limit: usize) ![]Decision {
    var out: std.ArrayList(Decision) = .empty;
    var rows = try conn.rows(
        "select " ++ DECISION_COLUMNS ++ DECISION_ALL_FROM ++
            "d.status='resolved' and d.continuation_state='pending' and d.continuation_dispatched_at_ms is null " ++
            "and coalesce(d.continuation_next_retry_at_ms, 0) <= ? " ++
            "order by coalesce(d.continuation_next_retry_at_ms, 0) asc, coalesce(d.resolved_at_ms, d.updated_at_ms) asc, d.rowid asc limit ?",
        .{ now_ms, if (limit == 0) @as(i64, -1) else @as(i64, @intCast(limit)) },
    );
    defer rows.deinit();
    while (rows.next()) |row| try out.append(arena, try readDecision(arena, row));
    if (rows.err) |err| return err;
    return out.toOwnedSlice(arena);
}

/// Fast due-check for the daemon scheduler thread.
pub fn hasPendingContinuationsDue(conn: zqlite.Conn, now_ms: i64) !bool {
    var row = (try conn.row(
        "select 1 from companion_decisions where ((status='resolved' and continuation_dispatched_at_ms is null) or (status='open' and origin_kind='question')) " ++
            "and continuation_state in ('pending','held') and coalesce(continuation_next_retry_at_ms, 0) <= ? limit 1",
        .{now_ms},
    )) orelse return false;
    row.deinit();
    return true;
}

pub fn formatQuestionAnswersAlloc(arena: std.mem.Allocator, questions_json: []const u8, answers_json: []const u8) !?[]u8 {
    const qs = std.json.parseFromSliceLeaky(std.json.Value, arena, questions_json, .{}) catch return null;
    const ans = std.json.parseFromSliceLeaky(std.json.Value, arena, answers_json, .{}) catch return null;
    if (qs != .array or ans != .array or ans.array.items.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (qs.array.items) |q| {
        if (q != .object) continue;
        const qid = if (q.object.get("id")) |v| (if (v == .string) v.string else continue) else continue;
        const qtext = if (q.object.get("question")) |v| (if (v == .string and v.string.len > 0) v.string else qid) else qid;
        const answer = for (ans.array.items) |item| {
            if (item == .object) {
                if (item.object.get("id")) |v| if (v == .string and std.mem.eql(u8, v.string, qid)) break item;
            }
        } else continue;
        try w.print("- {s} ({s}): ", .{ qtext, qid });
        var first = true;
        if (answer.object.get("selected")) |sel| if (sel == .array) {
            const opts: []const std.json.Value = if (q.object.get("options")) |o| (if (o == .array) o.array.items else &.{}) else &.{};
            for (sel.array.items) |sid_val| {
                if (sid_val != .string) continue;
                const sid = sid_val.string;
                const label = for (opts) |opt| {
                    if (opt == .object) {
                        if (opt.object.get("id")) |ov| if (ov == .string and std.mem.eql(u8, ov.string, sid)) {
                            if (opt.object.get("label")) |lv| if (lv == .string and lv.string.len > 0) break lv.string;
                        };
                    }
                } else sid;
                if (!first) try w.writeAll(", ");
                first = false;
                if (std.mem.eql(u8, label, sid)) {
                    try w.writeAll(label);
                } else {
                    try w.print("{s} [{s}]", .{ label, sid });
                }
            }
        };
        if (answer.object.get("other")) |other| if (other == .string and other.string.len > 0) {
            if (!first) try w.writeAll(", ");
            first = false;
            try w.print("Other: {s}", .{other.string});
        };
        if (answer.object.get("text")) |txt| if (txt == .string and txt.string.len > 0) {
            if (!first) try w.writeAll(", ");
            first = false;
            try w.writeAll(txt.string);
        };
        try w.writeAll("\n");
    }
    const written = std.mem.trimEnd(u8, out.written(), "\n");
    if (written.len == 0) return null;
    return try arena.dupe(u8, written);
}

/// Canonical prompt sent to a waiting local or remote thread when its
/// pending decision is resolved.
pub fn formatContinuationPromptAlloc(arena: std.mem.Allocator, decision: Decision) ![]u8 {
    const source = if (decision.delegated_at_ms != null) "The companion decided this delegated item" else "The user answered this pending decision";
    const raw = decision.resolution_answer orelse "";
    const formatted = if (std.mem.eql(u8, decision.origin_kind, "question"))
        (try formatQuestionAnswersAlloc(arena, decision.question, raw)) orelse raw
    else
        raw;
    const note = decision.clarification_note orelse "";
    if (std.mem.eql(u8, decision.workspace_id orelse "", HOME) and std.mem.startsWith(u8, note, HANDED_OVER)) return std.fmt.allocPrint(
        arena,
        "[Verde answer not delivered: {s} ({s})]\nQuestion: {s}\n{s}:\n{s}\n\n{s}\nIt may still have arrived there: read that chat before you send the answer again. If the work no longer needs it, tell the user what happens now.",
        .{ decision.title, decision.id, decision.question, source, formatted, note },
    );
    return std.fmt.allocPrint(
        arena,
        "[Verde decision resolved: {s} ({s})]\n{s}:\n{s}\n\nContinue the waiting work using this decision.",
        .{ decision.title, decision.id, source, formatted },
    );
}

/// Closes what waits on a crew chat that its companion no longer has, however
/// deep the chat was linked, so obsolete items do not keep resurfacing. A chat
/// that was never linked, or whose owner is ambiguous, stays as it is.
pub fn retireUnlinkedCrewDecisions(conn: zqlite.Conn, arena: std.mem.Allocator, now_ms: i64) !usize {
    var gone: std.ArrayList([]const u8) = .empty;
    {
        var rows = try conn.rows(
            "select d.id,d.companion_id,d.workspace_id,d.thread_id from companion_decisions d " ++
                "where d.runtime_id is null and d.origin_kind in ('crew','question') and d.status in ('open','clarifying') and d.companion_id<>'' and d.workspace_id<>? " ++
                "and exists(select 1 from chat_links l where l.workspace_id=d.workspace_id and l.local_thread_id=d.thread_id)",
            .{HOME},
        );
        defer rows.deinit();
        while (rows.next()) |row| {
            const owner = @import("chat_questions.zig").resolveOwner(conn, arena, row.text(2), row.text(3)) catch |err| switch (err) {
                error.InvalidState => continue,
                else => return err,
            };
            if (owner) |one| if (std.mem.eql(u8, one.id, row.text(1))) continue;
            try gone.append(arena, try arena.dupe(u8, row.text(0)));
        }
        if (rows.err) |err| return err;
    }
    for (gone.items) |id| try conn.exec(
        "update companion_decisions set status='obsolete', snoozed_until_ms=null, resolved_at_ms=?, updated_at_ms=?, " ++
            "clarification_note=coalesce(clarification_note, 'Linked crew chat was cleared') where id=?",
        .{ now_ms, now_ms, id },
    );
    return gone.items.len;
}

// ---- resurfacing policy ---------------------------------------------------------

pub const ResurfaceReason = enum {
    status_recap,
    returning_to_topic,
    clarifying,
    genuinely_blocked,
    restart_recovery,
};

pub const DueItem = struct {
    decision: Decision,
    reason: ResurfaceReason,
};

pub const ResurfacePlan = struct {
    due: []const DueItem = &.{},
    quiet: []const Decision = &.{},
    snoozed_count: usize = 0,
    push_allowed: bool = false,
};

pub const ResurfaceInput = struct {
    incoming_prompt: []const u8 = "",
    turn_id: []const u8 = "",
    current_turn: i64 = 0,
    now_ms: i64 = 0,
    is_session_start: bool = false,
    local_minute_of_day: ?u16 = null,
    /// Host/app notification switch (e.g. desktop `notifications_enabled`).
    notifications_enabled: bool = true,
};

pub fn isStatusRecapPrompt(prompt: []const u8) bool {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len == 0) return false;
    const phrases = [_][]const u8{
        "status",
        "recap",
        "catch up",
        "catch-up",
        "what happened",
        "what's open",
        "whats open",
        "what is open",
        "what needs me",
        "needs me",
        "needs my",
        "pending decision",
        "open decision",
        "anything waiting",
        "waiting on me",
        "while i was away",
        "summary",
    };
    for (phrases) |phrase| {
        if (containsIgnoreCase(trimmed, phrase)) return true;
    }
    return false;
}

/// Pure deterministic planner deciding which open decisions resurface now vs
/// stay tracked quietly. Respects snooze, dismiss/resolved/obsolete exclusion,
/// cooldowns/duplicate suppression, quiet hours, and notification settings.
pub fn planResurface(
    arena: std.mem.Allocator,
    decisions: []const Decision,
    settings: Settings,
    input: ResurfaceInput,
) !ResurfacePlan {
    var due: std.ArrayList(DueItem) = .empty;
    var quiet: std.ArrayList(Decision) = .empty;
    var snoozed_count: usize = 0;

    const is_child_event = std.mem.startsWith(u8, input.turn_id, "child-event:") or std.mem.startsWith(u8, input.turn_id, "remote-child-event:") or
        std.mem.startsWith(u8, input.turn_id, @import("headless").delegation_event.TURN_PREFIX);
    const is_recap = !is_child_event and isStatusRecapPrompt(input.incoming_prompt);
    const in_quiet = settings.inQuietHours(input.local_minute_of_day);
    const proactive_allowed = settings.reminders_enabled and input.notifications_enabled and !in_quiet;

    for (decisions) |decision| {
        if (!decision.isActive() or decision.delegated_at_ms != null) continue;
        if (decision.isSnoozedAt(input.now_ms)) {
            snoozed_count += 1;
            continue;
        }
        if (due.items.len + quiet.items.len >= MAX_PROMPT_DECISIONS) break;

        // Dedupe by id defensively.
        var seen = false;
        for (due.items) |existing| if (std.mem.eql(u8, existing.decision.id, decision.id)) {
            seen = true;
            break;
        };
        if (seen) continue;

        const on_topic = !is_child_event and promptMatchesDecision(input.incoming_prompt, decision);
        const turn_delta = input.current_turn - decision.last_reminded_turn;
        const recently_reminded = decision.remind_count > 0 and
            ((decision.last_reminded_turn > 0 and turn_delta < settings.min_intervening_turns) or
                (decision.last_reminded_at_ms != null and input.now_ms - decision.last_reminded_at_ms.? < settings.min_reminder_interval_ms));

        if (is_recap) {
            try due.append(arena, .{ .decision = decision, .reason = .status_recap });
        } else if (std.mem.eql(u8, decision.status, "clarifying") and !is_child_event and std.mem.trim(u8, input.incoming_prompt, " \t\r\n").len > 0) {
            try due.append(arena, .{ .decision = decision, .reason = .clarifying });
        } else if (on_topic and (decision.remind_count == 0 or turn_delta >= 1)) {
            try due.append(arena, .{ .decision = decision, .reason = .returning_to_topic });
        } else if (proactive_allowed and !recently_reminded and decision.blocking) {
            // Genuinely blocked work: resurface after restart/session-start or after intervening turns.
            if (input.is_session_start or (decision.remind_count == 0 and input.current_turn >= 1) or turn_delta >= settings.min_intervening_turns) {
                try due.append(arena, .{ .decision = decision, .reason = if (input.is_session_start) .restart_recovery else .genuinely_blocked });
            } else {
                try quiet.append(arena, decision);
            }
        } else if (proactive_allowed and input.is_session_start and !recently_reminded and !is_child_event) {
            try due.append(arena, .{ .decision = decision, .reason = .restart_recovery });
        } else {
            try quiet.append(arena, decision);
        }
    }

    return .{
        .due = due.items,
        .quiet = quiet.items,
        .snoozed_count = snoozed_count,
        .push_allowed = proactive_allowed and settings.push_reminders_enabled,
    };
}

/// Formats `<pending_decisions>` for companion prompt injection, grouping due
/// items by topic/workspace and listing quietly-tracked items separately.
pub fn formatPromptBlockAlloc(allocator: std.mem.Allocator, plan: ResurfacePlan) ![]u8 {
    if (plan.due.len == 0 and plan.quiet.len == 0) return allocator.dupe(u8, "");
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("<pending_decisions>\n");
    if (plan.due.len > 0) {
        try w.writeAll("Resurface briefly now (grouped; do not nag or repeat answered items):\n");
        var emitted = try allocator.alloc(bool, plan.due.len);
        defer allocator.free(emitted);
        @memset(emitted, false);
        for (plan.due, 0..) |first, i| {
            if (emitted[i]) continue;
            const group = first.decision.groupKey();
            try w.print("[{s}]\n", .{group});
            for (plan.due[i..], i..) |item, j| {
                if (emitted[j] or !std.ascii.eqlIgnoreCase(item.decision.groupKey(), group)) continue;
                emitted[j] = true;
                const d = item.decision;
                try w.print("- [{s}] ({s}{s}) {s}: {s}", .{
                    d.id,
                    @tagName(item.reason),
                    if (d.blocking) ", blocking" else "",
                    d.title,
                    d.question,
                });
                if (d.waiting_on.len > 0) try w.print(" | waiting: {s}", .{d.waiting_on});
                if (d.relevance.len > 0) try w.print(" | why: {s}", .{d.relevance});
                if (d.workspace_id) |ws| {
                    try w.print(" | origin: {s}", .{ws});
                    if (d.thread_id) |tid| try w.print("/{s}", .{tid});
                }
                if (d.clarification_note) |note| if (std.mem.eql(u8, d.status, "clarifying")) {
                    try w.print(" | clarifying: {s}", .{note});
                };
                try w.writeAll("\n");
            }
        }
    }
    if (plan.quiet.len > 0) {
        try w.writeAll("Tracked quietly (do NOT interrupt unrelated work; resolve only if the user clearly answers them):\n");
        for (plan.quiet) |d| {
            try w.print("- [{s}] [{s}] {s}", .{ d.id, d.groupKey(), d.title });
            if (d.waiting_on.len > 0) try w.print(" (waiting: {s})", .{d.waiting_on});
            try w.writeAll("\n");
        }
    }
    try w.writeAll("</pending_decisions>\n");
    return out.toOwnedSlice();
}

/// Loads decisions + settings, computes the resurface plan, marks due items as
/// reminded so consecutive turns do not nag, and returns the formatted block.
pub fn promptBlockForTurnAlloc(
    conn: zqlite.Conn,
    allocator: std.mem.Allocator,
    companion_id: []const u8,
    input: ResurfaceInput,
    record_reminders: bool,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = try getSettings(conn, arena, companion_id, DEFAULT_USER_SCOPE);
    const active = try listDecisions(conn, arena, companion_id, .{
        .user_scope = DEFAULT_USER_SCOPE,
        .include_resolved = false,
        .include_snoozed = true,
        .include_timed_out_questions = true,
        .now_ms = input.now_ms,
        .limit = MAX_OPEN_DECISIONS,
    });
    if (active.len == 0) return allocator.dupe(u8, "");
    const plan = try planResurface(arena, active, settings, input);
    if (record_reminders and plan.due.len > 0) {
        for (plan.due) |item| {
            _ = updateDecision(conn, arena, companion_id, item.decision.id, .{
                .action = "mark_reminded",
                .current_turn = input.current_turn,
            }, input.now_ms) catch {};
        }
    }
    return formatPromptBlockAlloc(allocator, plan);
}

// ---- natural-language reply safety classifier -----------------------------------

pub const ReplyClassification = union(enum) {
    /// Empty/whitespace message: never resolves or authorizes anything.
    silence,
    /// Message is about unrelated work (e.g. topics B/C): never resolves.
    unrelated,
    /// Ambiguous / hedged / multi-target without disambiguation: ask to clarify.
    ambiguous: []const u8,
    /// User asked to snooze a decision.
    snooze: []const u8,
    /// User asked to dismiss/drop a decision.
    dismiss: []const u8,
    /// Clear, unambiguous natural-language answer for one specific decision.
    clear_answer: []const u8,
};

/// Deterministic safety classifier for natural-language replies against open
/// decisions. Guarantees silence, unrelated messages, and ambiguous replies
/// never silently resolve or authorize an action.
pub fn classifyReply(reply: []const u8, open_decisions: []const Decision) ReplyClassification {
    const trimmed = std.mem.trim(u8, reply, " \t\r\n");
    if (trimmed.len == 0) return .silence;
    if (open_decisions.len == 0) return .unrelated;

    // Collect active decisions only.
    var active_count: usize = 0;
    var single_active: ?Decision = null;
    var matched_count: usize = 0;
    var matched_decision: ?Decision = null;
    for (open_decisions) |d| {
        if (!d.isActive()) continue;
        active_count += 1;
        single_active = d;
        if (promptMatchesDecision(trimmed, d)) {
            matched_count += 1;
            matched_decision = d;
        }
    }
    if (active_count == 0) return .unrelated;

    // Snooze / dismiss cues.
    const is_snooze = containsAnyWordOrPhrase(trimmed, &.{ "snooze", "remind me later", "later today", "not now", "ask me later", "hold off" });
    const is_dismiss = containsAnyWordOrPhrase(trimmed, &.{ "dismiss", "never mind", "nevermind", "drop that", "skip it", "cancel that decision", "forget about" });
    if (is_snooze) {
        if (matched_count == 1) return .{ .snooze = matched_decision.?.id };
        if (active_count == 1) return .{ .snooze = single_active.?.id };
        return .{ .ambiguous = "Multiple open decisions exist; clarify which one to snooze." };
    }
    if (is_dismiss) {
        if (matched_count == 1) return .{ .dismiss = matched_decision.?.id };
        if (active_count == 1) return .{ .dismiss = single_active.?.id };
        return .{ .ambiguous = "Multiple open decisions exist; clarify which one to dismiss." };
    }

    // Hedging / ambiguous phrasing must ALWAYS clarify, never authorize.
    const is_hedged = containsAnyWordOrPhrase(trimmed, &.{ "maybe", "not sure", "unsure", "let me think", "hmm", "depends", "either way", "whatever", "which one", "what were the options" });
    if (is_hedged) {
        if (matched_count >= 1 or active_count == 1) {
            return .{ .ambiguous = "Reply is tentative or asks a question; ask for a clear decision before acting." };
        }
        return .unrelated;
    }

    const has_decisive = containsAnyWordOrPhrase(trimmed, &.{
        "yes",
        "approve",
        "approved",
        "go ahead",
        "ship it",
        "proceed",
        "do it",
        "confirmed",
        "confirm",
        "no,",
        "deny",
        "reject",
        "don't",
        "do not",
        "wait",
        "option ",
        "use ",
        "pick ",
        "choose ",
    }) or std.ascii.eqlIgnoreCase(trimmed, "no");

    if (matched_count == 1) {
        if (has_decisive) return .{ .clear_answer = matched_decision.?.id };
        // Mentions topic without a decisive answer (e.g. "what about A?").
        if (std.mem.indexOfScalar(u8, trimmed, '?') != null) {
            return .{ .ambiguous = "User asked about the topic without deciding; summarize options and ask for a clear answer." };
        }
        return .unrelated;
    }
    if (matched_count > 1) {
        return .{ .ambiguous = "Reply references multiple open decisions; clarify each one before acting." };
    }

    // No explicit topic match:
    if (has_decisive) {
        // Bare decisive reply ("yes", "go ahead", "approve") with multiple open decisions is ambiguous!
        if (active_count > 1) {
            return .{ .ambiguous = "Multiple decisions are open and the reply does not name which one; ask to clarify." };
        }
        // Single active decision: only count short direct replies or replies when clarifying.
        if (trimmed.len <= 80 or std.mem.eql(u8, single_active.?.status, "clarifying")) {
            return .{ .clear_answer = single_active.?.id };
        }
        return .unrelated;
    }

    return .unrelated;
}

// ---- topic matching helpers -----------------------------------------------------

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn containsAnyWordOrPhrase(text: []const u8, phrases: []const []const u8) bool {
    for (phrases) |phrase| {
        if (containsWholePhraseIgnoreCase(text, phrase)) return true;
    }
    return false;
}

fn containsWholePhraseIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) {
        const rel = std.ascii.findIgnoreCase(haystack[start..], needle) orelse return false;
        const pos = start + rel;
        const end = pos + needle.len;
        const left_ok = pos == 0 or !std.ascii.isAlphanumeric(haystack[pos - 1]);
        const right_ok = end == haystack.len or !std.ascii.isAlphanumeric(needle[needle.len - 1]) or !std.ascii.isAlphanumeric(haystack[end]);
        if (left_ok and right_ok) return true;
        start = pos + 1;
    }
    return false;
}

fn isStopword(word: []const u8) bool {
    const stops = [_][]const u8{
        "the",      "and",    "for",   "with",    "that",   "this",   "from",  "into",   "about",  "what", "when", "where",
        "which",    "should", "would", "could",   "have",   "has",    "will",  "want",   "need",   "your", "our",  "just",
        "now",      "then",   "also",  "still",   "please", "thanks", "check", "update", "status", "work", "task", "chat",
        "decision", "open",   "wait",  "waiting", "before", "after",
    };
    for (stops) |stop| if (std.ascii.eqlIgnoreCase(word, stop)) return true;
    return false;
}

/// True when `prompt` mentions the decision's id, topic_key, workspace label,
/// thread_id, or a distinctive token (>= 4 chars, non-stopword) from its title.
pub fn promptMatchesDecision(prompt: []const u8, decision: Decision) bool {
    const trimmed = std.mem.trim(u8, prompt, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (containsWholePhraseIgnoreCase(trimmed, decision.id)) return true;
    if (decision.topic_key.len >= 2 and containsWholePhraseIgnoreCase(trimmed, decision.topic_key)) return true;
    if (decision.workspace_label.len >= 3 and containsWholePhraseIgnoreCase(trimmed, decision.workspace_label)) return true;
    if (decision.thread_id) |tid| if (tid.len >= 4 and containsWholePhraseIgnoreCase(trimmed, tid)) return true;

    // Check distinctive tokens in title.
    var it = std.mem.tokenizeAny(u8, decision.title, " \t\r\n.,:;!?/()[]{}'\"-_");
    while (it.next()) |token| {
        if (token.len < 4 or isStopword(token)) continue;
        if (containsWholePhraseIgnoreCase(trimmed, token)) return true;
    }
    return false;
}

// ---- tests ----------------------------------------------------------------------

const Store = @import("store.zig").Store;

const TestDb = struct {
    tmp: std.testing.TmpDir,
    pref: []u8,
    store: Store,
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
        self.store = try Store.init(std.testing.allocator, db_path);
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

    fn reopen(self: *TestDb) !void {
        self.store.deinit();
        const db_path = try std.fs.path.join(std.testing.allocator, &.{ self.pref, "state.sqlite" });
        defer std.testing.allocator.free(db_path);
        self.store = try Store.init(std.testing.allocator, db_path);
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

test "companion decisions: unanswered A, intervening B/C, restart, reminder, late answer, exactly-once continuation" {
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    try db.addWorkspace("ws-alpha", "Alpha");
    const juniper = try db.companion("Juniper");

    // 1. Companion records decision A waiting on user for crew thread A.
    const created = try createDecision(db.store.conn, db.arena(), juniper.id, .{
        .title = "Cut Alpha internal release",
        .question = "Should we publish Alpha v1.4 to Play internal testing now or wait for iOS?",
        .waiting_on = "Release crew chat paused before uploading bundle",
        .relevance = "Play review takes ~2 hours",
        .topic_key = "alpha-release",
        .origin_kind = "crew",
        .workspace_id = "ws-alpha",
        .thread_id = "crew-alpha-1",
        .blocking = true,
    }, 1_000);
    try std.testing.expect(created.created);
    try std.testing.expect(validDecisionId(created.decision.id));

    // Duplicate creation for same crew chat refreshes instead of duplicating.
    const dup = try createDecision(db.store.conn, db.arena(), juniper.id, .{
        .title = "Cut Alpha internal release",
        .question = "Should we publish Alpha v1.4 to Play internal testing now or wait for iOS?",
        .origin_kind = "crew",
        .workspace_id = "ws-alpha",
        .thread_id = "crew-alpha-1",
        .blocking = true,
    }, 1_100);
    try std.testing.expect(!dup.created);
    try std.testing.expectEqualStrings(created.decision.id, dup.decision.id);

    // 2. Intervening unrelated replies B and C never resolve A and keep B/C moving.
    const open_before = try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .now_ms = 2_000 });
    try std.testing.expectEqual(ReplyClassification.silence, classifyReply("   ", open_before));
    try std.testing.expectEqual(ReplyClassification.unrelated, classifyReply("Let's start refactoring the billing parser for task B", open_before));
    try std.testing.expectEqual(ReplyClassification.unrelated, classifyReply("Also check CI flakes on repo C", open_before));
    try std.testing.expectEqualStrings("open", (try findDecision(db.store.conn, db.arena(), juniper.id, null, created.decision.id)).?.status);

    // On turn 1 (blocking, first reminder): prompt marks A due and records remind_count=1.
    const t1_block = try promptBlockForTurnAlloc(db.store.conn, std.testing.allocator, juniper.id, .{
        .incoming_prompt = "Start task B",
        .current_turn = 1,
        .now_ms = 2_000,
    }, true);
    defer std.testing.allocator.free(t1_block);
    try std.testing.expect(std.mem.indexOf(u8, t1_block, "Resurface briefly now") != null);
    try std.testing.expect(std.mem.indexOf(u8, t1_block, created.decision.id) != null);

    // On immediate next turn 2 (unrelated C): suppressed to Tracked quietly (no nagging!).
    const t2_block = try promptBlockForTurnAlloc(db.store.conn, std.testing.allocator, juniper.id, .{
        .incoming_prompt = "Check CI flakes on repo C",
        .current_turn = 2,
        .now_ms = 3_000,
    }, true);
    defer std.testing.allocator.free(t2_block);
    try std.testing.expect(std.mem.indexOf(u8, t2_block, "Resurface briefly now") == null);
    try std.testing.expect(std.mem.indexOf(u8, t2_block, "Tracked quietly") != null);
    try std.testing.expect(std.mem.indexOf(u8, t2_block, created.decision.id) != null);

    // 3. Simulate daemon restart (close & reopen SQLite database).
    try db.reopen();
    const after_restart = (try findDecision(db.store.conn, db.arena(), juniper.id, null, created.decision.id)).?;
    try std.testing.expectEqualStrings("open", after_restart.status);
    try std.testing.expectEqual(@as(i64, 1), after_restart.remind_count);

    // 4. After restart, returning to status recap resurfaces A cleanly.
    const recap_block = try promptBlockForTurnAlloc(db.store.conn, std.testing.allocator, juniper.id, .{
        .incoming_prompt = "Give me a quick status recap, what needs me?",
        .current_turn = 4,
        .now_ms = 20 * std.time.ms_per_min,
        .is_session_start = true,
    }, true);
    defer std.testing.allocator.free(recap_block);
    try std.testing.expect(std.mem.indexOf(u8, recap_block, "Resurface briefly now") != null);
    try std.testing.expect(std.mem.indexOf(u8, recap_block, "Cut Alpha internal release") != null);

    // 5. Ambiguous reply triggers clarification without resolving or authorizing.
    const open_after_restart = try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .now_ms = 21 * std.time.ms_per_min });
    try std.testing.expect(classifyReply("maybe later, not sure yet about Alpha", open_after_restart) == .ambiguous);
    const clarifying = try updateDecision(db.store.conn, db.arena(), juniper.id, created.decision.id, .{
        .action = "clarify",
        .note = "Asked whether to upload Play internal now or wait for iOS",
    }, 21 * std.time.ms_per_min);
    try std.testing.expectEqualStrings("clarifying", clarifying.status);

    // 6. Late clear natural-language answer resolves A once and claims exactly-once continuation.
    const open_clarifying = try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .now_ms = 22 * std.time.ms_per_min });
    const classified = classifyReply("Yes, go ahead and publish Alpha v1.4 to Play internal now.", open_clarifying);
    try std.testing.expect(classified == .clear_answer);
    try std.testing.expectEqualStrings(created.decision.id, classified.clear_answer);

    const res1 = try resolveDecision(db.store.conn, db.arena(), juniper.id, created.decision.id, .{
        .answer = "Publish Alpha v1.4 to Play internal now",
        .source_message_id = "msg-late-answer",
        .route_to_target = true,
    }, 22 * std.time.ms_per_min);
    try std.testing.expect(!res1.already_resolved);
    try std.testing.expect(res1.should_dispatch_continuation);
    try std.testing.expectEqualStrings("resolved", res1.decision.status);
    try std.testing.expect(try claimContinuationDispatch(db.store.conn, juniper.id, null, created.decision.id, "decision-turn-1", 22 * std.time.ms_per_min));
    // Second claim or second resolve NEVER dispatches a duplicate continuation!
    try std.testing.expect(!try claimContinuationDispatch(db.store.conn, juniper.id, null, created.decision.id, "decision-turn-2", 22 * std.time.ms_per_min + 1));
    const res2 = try resolveDecision(db.store.conn, db.arena(), juniper.id, created.decision.id, .{
        .answer = "Publish Alpha v1.4 to Play internal now",
        .route_to_target = true,
    }, 22 * std.time.ms_per_min + 2);
    try std.testing.expect(res2.already_resolved);
    try std.testing.expect(!res2.should_dispatch_continuation);

    // 7. No reminder after resolution, even on status recap.
    const after_res_block = try promptBlockForTurnAlloc(db.store.conn, std.testing.allocator, juniper.id, .{
        .incoming_prompt = "Any pending decisions or status recap?",
        .current_turn = 10,
        .now_ms = 60 * std.time.ms_per_min,
        .is_session_start = true,
    }, true);
    defer std.testing.allocator.free(after_res_block);
    try std.testing.expectEqual(@as(usize, 0), after_res_block.len);
}

test "companion decisions: a database from before escalation reasons opens twice and keeps its cards" {
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const juniper = try db.companion("Juniper");
    const conn = db.store.conn;
    const id = (try createDecision(conn, db.arena(), juniper.id, .{ .title = "Old", .question = "Which one?" }, 1)).decision.id;
    const added = [_][]const u8{ "decision_type", "escalation_reason", "escalation_rule_id", "about_runtime_id", "about_workspace_id", "delegation_id", "ask_key" };
    inline for (added) |name| try conn.execNoArgs("alter table companion_decisions drop column " ++ name);
    // As the version before writes it, before and after this one opened it.
    const old_insert = "insert into companion_decisions(id,companion_id,title,question,created_at_ms,updated_at_ms) values(?,?,'T','Q',2,2)";
    try conn.exec(old_insert, .{ "dec_old1", juniper.id });
    for (0..2) |_| try initialize(conn);
    try conn.exec(old_insert, .{ "dec_old2", juniper.id });
    for ([_][]const u8{ id, "dec_old1", "dec_old2" }) |one| {
        const kept = (try findDecisionRow(conn, db.arena(), juniper.id, null, one)).?;
        try std.testing.expect(kept.isActive());
    }
    var row = (try conn.row("select count(*) from companion_decisions where decision_type='' and escalation_reason='' and about_workspace_id='' and delegation_id is null", .{})).?;
    defer row.deinit();
    try std.testing.expectEqual(@as(i64, 3), row.int(0));
}

test "companion decisions: parallel items grouping, snooze, dismiss, quiet hours, notification settings, and scoping" {
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    try db.addWorkspace("ws-alpha", "Alpha");
    try db.addWorkspace("ws-beta", "Beta");
    const juniper = try db.companion("Juniper");
    const otto = try db.companion("Otto");

    // Two parallel items under Juniper in Alpha (same topic group) + one in Beta + one under Otto + one under another user scope.
    const a1 = (try createDecision(db.store.conn, db.arena(), juniper.id, .{
        .title = "Approve Alpha Play notes",
        .question = "Approve release notes for Play?",
        .topic_key = "alpha-release",
        .workspace_id = "ws-alpha",
        .blocking = true,
    }, 100)).decision;
    const a2 = (try createDecision(db.store.conn, db.arena(), juniper.id, .{
        .title = "Enable Alpha crash alerts",
        .question = "Turn on Sentry alerts for Alpha?",
        .topic_key = "alpha-release",
        .workspace_id = "ws-alpha",
    }, 200)).decision;
    const b1 = (try createDecision(db.store.conn, db.arena(), juniper.id, .{
        .title = "Choose Beta cache backend",
        .question = "Redis or SQLite for Beta cache?",
        .topic_key = "beta-cache",
        .workspace_id = "ws-beta",
    }, 300)).decision;
    // Different companion (Otto)
    _ = try createDecision(db.store.conn, db.arena(), otto.id, .{
        .title = "Otto private decision",
        .question = "Should Otto archive old branches?",
        .workspace_id = "ws-alpha",
    }, 400);
    // Different user scope under Juniper
    _ = try createDecision(db.store.conn, db.arena(), juniper.id, .{
        .user_scope = "user_bob",
        .title = "Bob scoped decision",
        .question = "Approve Bob's deploy?",
        .workspace_id = "ws-alpha",
    }, 500);

    // Strict scoping: Juniper/local sees 3; Juniper/ws-beta sees 1; Otto/local sees 1; Juniper/user_bob sees 1.
    try std.testing.expectEqual(@as(usize, 3), (try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .now_ms = 1_000 })).len);
    try std.testing.expectEqual(@as(usize, 1), (try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .workspace_id = "ws-beta", .now_ms = 1_000 })).len);
    try std.testing.expectEqual(@as(usize, 1), (try listDecisions(db.store.conn, db.arena(), otto.id, .{ .now_ms = 1_000 })).len);
    try std.testing.expectEqual(@as(usize, 1), (try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .user_scope = "user_bob", .now_ms = 1_000 })).len);

    // Bare "yes" with 3 open decisions is ambiguous (never resolves randomly!).
    const juniper_open = try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .now_ms = 1_000 });
    try std.testing.expect(classifyReply("yes, go ahead", juniper_open) == .ambiguous);
    // Specific reply targeting Beta resolves ONLY Beta!
    const beta_ans = classifyReply("Use SQLite for the Beta cache backend", juniper_open);
    try std.testing.expect(beta_ans == .clear_answer);
    try std.testing.expectEqualStrings(b1.id, beta_ans.clear_answer);

    // Grouping: status recap groups both alpha-release items under one [alpha-release] heading.
    const recap_plan = try planResurface(db.arena(), juniper_open, try getSettings(db.store.conn, db.arena(), juniper.id, null), .{
        .incoming_prompt = "status recap",
        .current_turn = 1,
        .now_ms = 1_000,
    });
    const recap_text = try formatPromptBlockAlloc(std.testing.allocator, recap_plan);
    defer std.testing.allocator.free(recap_text);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recap_text, "[alpha-release]\n"));
    try std.testing.expect(std.mem.indexOf(u8, recap_text, a1.id) != null);
    try std.testing.expect(std.mem.indexOf(u8, recap_text, a2.id) != null);
    try std.testing.expect(std.mem.indexOf(u8, recap_text, "Otto private decision") == null);
    try std.testing.expect(std.mem.indexOf(u8, recap_text, "Bob scoped decision") == null);

    // Snooze a1 for 2h: hidden from Needs You & resurfacing until expiry, then returns!
    _ = try updateDecision(db.store.conn, db.arena(), juniper.id, a1.id, .{ .action = "snooze", .snooze_ms = 2 * std.time.ms_per_hour }, 1_000);
    try std.testing.expectEqual(@as(usize, 2), (try activeForNeedsYou(db.store.conn, db.arena(), juniper.id, null, 1_000 + std.time.ms_per_hour)).len);
    try std.testing.expectEqual(@as(usize, 3), (try activeForNeedsYou(db.store.conn, db.arena(), juniper.id, null, 1_000 + 2 * std.time.ms_per_hour)).len);

    // Dismiss a2: permanently removed from active list and cannot be resolved into an action.
    _ = try updateDecision(db.store.conn, db.arena(), juniper.id, a2.id, .{ .action = "dismiss" }, 2_000);
    try std.testing.expectError(error.DecisionClosed, resolveDecision(db.store.conn, db.arena(), juniper.id, a2.id, .{ .answer = "yes" }, 2_100));

    // Notification settings & quiet hours suppress proactive nudges and push alerts.
    const quiet_settings = try setSettings(db.store.conn, db.arena(), juniper.id, null, .{
        .quiet_hours_enabled = true,
        .quiet_start_min = 22 * 60,
        .quiet_end_min = 8 * 60,
    }, 3_000);
    try std.testing.expect(quiet_settings.inQuietHours(23 * 60));
    try std.testing.expect(quiet_settings.inQuietHours(2 * 60));
    try std.testing.expect(!quiet_settings.inQuietHours(10 * 60));

    const open_after_snooze = try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .now_ms = 3 * std.time.ms_per_hour });
    const quiet_plan = try planResurface(db.arena(), open_after_snooze, quiet_settings, .{
        .incoming_prompt = "working on something else",
        .current_turn = 5,
        .now_ms = 3 * std.time.ms_per_hour,
        .local_minute_of_day = 23 * 60,
    });
    try std.testing.expectEqual(@as(usize, 0), quiet_plan.due.len);
    try std.testing.expect(!quiet_plan.push_allowed);

    // Disabling reminders_enabled also suppresses proactive nudges while allowing explicit topic/recap.
    const muted_settings = try setSettings(db.store.conn, db.arena(), juniper.id, null, .{
        .reminders_enabled = false,
        .quiet_hours_enabled = false,
    }, 4_000);
    const muted_plan = try planResurface(db.arena(), open_after_snooze, muted_settings, .{
        .incoming_prompt = "working on something else",
        .current_turn = 6,
        .now_ms = 4 * std.time.ms_per_hour,
    });
    try std.testing.expectEqual(@as(usize, 0), muted_plan.due.len);
    try std.testing.expect(!muted_plan.push_allowed);

    // Purging companion deletes all its decisions and prefs without touching Otto.
    _ = try companions.delete(&db.store, std.testing.io, db.arena(), db.pref, juniper.id);
    try std.testing.expectEqual(@as(usize, 0), (try listDecisions(db.store.conn, db.arena(), juniper.id, .{ .include_resolved = true, .now_ms = 5_000 })).len);
    try std.testing.expectEqual(@as(usize, 1), (try listDecisions(db.store.conn, db.arena(), otto.id, .{ .now_ms = 5_000 })).len);
}

test "companion decisions: every method is reachable for paired clients with the right scope" {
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

test "companion decisions: inline replies route once, delegation hides until clarified" {
    const cards = @import("decision_cards.zig");
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const a = db.arena();
    const c = db.store.conn;
    const owner = try db.companion("Juniper");
    const d = (try createDecision(c, a, owner.id, .{ .title = "Pick a date", .question = "When should I send it?", .relevance = "The draft is ready." }, 10)).decision;
    const json = struct {
        fn value(arena: std.mem.Allocator, input: anytype) !std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, arena, try std.json.Stringify.valueAlloc(arena, input, .{}), .{});
        }
    }.value;
    const delegate = try json(a, .{ .id = d.id, .action = "delegate", .answers = .{} });
    const reply = try json(a, .{ .id = d.id, .answers = .{.{ .id = "answer", .text = "Friday" }} });
    const result = (try cards.answer(c, a, delegate, 20)).?;
    try std.testing.expect(result.delegate != null and result.dispatch == null);
    try std.testing.expectEqual(@as(usize, 0), (try cards.withDecisions(c, a, null, &.{}, 21)).len);
    try std.testing.expectError(error.InvalidState, cards.answer(c, a, reply, 21));
    _ = try updateDecision(c, a, owner.id, d.id, .{ .action = "clarify", .note = "Which day is best?" }, 22);
    try std.testing.expectEqual(@as(usize, 1), (try cards.withDecisions(c, a, null, &.{}, 23)).len);
    const target = (try cards.answer(c, a, reply, 24)).?.dispatch.?;
    try std.testing.expectEqualStrings(owner.thread_id, target.thread_id.?);
    try std.testing.expectEqualStrings(HOME, target.workspace_id.?);
    try std.testing.expectEqualStrings("Friday", target.resolution_answer.?);
    try std.testing.expectEqual(@as(usize, 0), (try cards.withDecisions(c, a, null, &.{}, 25)).len);
    const history = try cards.withDecisions(c, a, owner.thread_id, &.{}, 25);
    try std.testing.expectEqualStrings("resolved", history[0].status);
    try std.testing.expectEqualStrings("Friday", history[0].answers.?.array.items[0].object.get("text").?.string);
    try std.testing.expectEqualStrings(target.continuation_key.?, (try findDecision(c, a, owner.id, null, d.id)).?.continuation_key.?);
}

test "companion decisions: a crew card stays open while its chat moves on, until its link is cleared" {
    const links = @import("chat_links.zig");
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const a = db.arena();
    const c = db.store.conn;
    try db.addWorkspace("alpha", "Alpha");
    const owner = try db.companion("Juniper");
    _ = try db.store.upsertThread(.{
        .mutation = .{ .request_key = "child", .client_id = "test" },
        .workspace_id = "alpha",
        .thread = .{ .local_thread_id = "child", .title = "Child", .provider = "claude", .harness = "local_cli" },
    });
    try links.linkAcross(c, std.testing.allocator, HOME, owner.thread_id, "alpha", "child");
    try links.createTask(c, "first", "alpha", "child", owner.thread_id, 1);
    try links.updateTask(c, "first", "blocked", "private detail", null, null, 2);
    const input: CreateInput = .{ .origin_kind = "crew", .title = "Select a date", .question = "Which day?", .workspace_id = "alpha", .thread_id = "child" };
    const d = (try createDecision(c, a, owner.id, input, 10)).decision;
    try std.testing.expectEqualStrings("first", d.turn_id.?);
    try std.testing.expectEqual(@as(usize, 1), (try activeForNeedsYou(c, a, null, null, 10)).len);

    // The crew's turn ends, and it goes on with something else.
    try links.updateTask(c, "first", "completed", "done", null, null, 10);
    try std.testing.expectEqual(@as(usize, 1), (try activeForNeedsYou(c, a, null, null, 11)).len);
    try links.createTask(c, "second", "alpha", "child", owner.thread_id, 11);
    try std.testing.expectEqual(@as(usize, 1), (try activeForNeedsYou(c, a, null, null, 12)).len);
    try std.testing.expectEqual(@as(usize, 1), (try listDecisions(c, a, owner.id, .{})).len);

    // The same question again refreshes the card; another one gets its own.
    const again = try createDecision(c, a, owner.id, input, 13);
    try std.testing.expect(!again.created);
    try std.testing.expectEqualStrings(d.id, again.decision.id);
    try std.testing.expectEqualStrings("second", again.decision.turn_id.?);
    var other = input;
    other.title = "Select a room";
    other.question = "Which room?";
    const room = try createDecision(c, a, owner.id, other, 14);
    try std.testing.expect(room.created);
    try std.testing.expectEqualStrings("Which day?", (try findDecision(c, a, owner.id, null, d.id)).?.question);

    const answered = try resolveDecision(c, a, owner.id, d.id, .{ .answer = "Monday" }, 15);
    try std.testing.expect(answered.should_dispatch_continuation);
    try std.testing.expectEqualStrings("child", answered.decision.thread_id.?);

    // Clearing finished chats keeps the one with an open decision.
    try links.updateTask(c, "second", "completed", "done", null, null, 15);
    try links.clear(c, HOME, owner.thread_id, null, true);
    try std.testing.expectEqual(@as(usize, 1), (try activeForNeedsYou(c, a, null, null, 16)).len);

    // A chat that is no longer the companion's can't get an answer.
    try links.clear(c, HOME, owner.thread_id, null, false);
    try std.testing.expectEqual(@as(usize, 0), (try activeForNeedsYou(c, a, null, null, 16)).len);
    try std.testing.expectError(error.DecisionClosed, resolveDecision(c, a, owner.id, room.decision.id, .{ .answer = "Blue" }, 17));
}

test "companion decisions: a cleared remote link invalidates the card and its submission" {
    const remote = @import("remote_hosts_store.zig");
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const a = db.arena();
    const c = db.store.conn;
    const owner = try db.companion("Juniper");
    const link = try remote.upsertRemoteLink(c, a, .{
        .parent_workspace_id = HOME,
        .parent_thread_id = owner.thread_id,
        .companion_id = owner.id,
        .runtime_id = "remote",
        .host_label = "Remote",
        .workspace_id = "alpha",
        .local_thread_id = "child",
        .title = "Child",
        .provider = "codex",
        .now_ms = 1,
    });
    const d = (try createDecision(c, a, owner.id, .{ .origin_kind = "crew", .title = "Pick an export", .question = "Which format?", .runtime_id = "remote", .workspace_id = "alpha", .thread_id = "child" }, 2)).decision;
    try std.testing.expectEqual(@as(usize, 1), (try activeForNeedsYou(c, a, null, null, 3)).len);
    try remote.clearRemoteLinks(c, HOME, owner.thread_id, link, false);
    try std.testing.expectEqual(@as(usize, 0), (try activeForNeedsYou(c, a, null, null, 4)).len);
    try std.testing.expectError(error.DecisionClosed, resolveDecision(c, a, owner.id, d.id, .{ .answer = "JSON" }, 5));
}

test "companion decisions: remote crew infers runtime_id and stays active when blocked turn yields" {
    const remote = @import("remote_hosts_store.zig");
    var db: TestDb = undefined;
    try db.init();
    defer db.deinit();
    const a = db.arena();
    const c = db.store.conn;
    const owner = try db.companion("Moss");
    const link = try remote.upsertRemoteLink(c, a, .{
        .parent_workspace_id = HOME,
        .parent_thread_id = owner.thread_id,
        .companion_id = owner.id,
        .runtime_id = "rt_richetech",
        .host_label = "richetech",
        .workspace_id = "ws_remote",
        .local_thread_id = "remote-thread-1",
        .title = "Preview theme",
        .provider = "claude",
        .now_ms = 10,
    });
    // Remote worker reported blocked, then yielded (remote_tasks.state = 'completed').
    try c.exec(
        "insert into remote_tasks(turn_id,runtime_id,instance_id,profile_id,host_label,workspace_id,local_thread_id,title,parent_workspace_id,parent_thread_id,companion_id,state,summary,created_at_ms,updated_at_ms) " ++
            "values('remote-turn-1','rt_richetech','','p','richetech','ws_remote','remote-thread-1','Preview',?,?,?,'completed','Waiting on login',20,25)",
        .{ HOME, owner.thread_id, owner.id },
    );
    try c.exec(
        "insert into remote_deliveries(task_id,link_id,revision,status,summary,host_label,runtime_id,workspace_id,local_thread_id,title,delivered) " ++
            "values('remote-turn-1',?,2,'blocked','Need Shopify login','richetech','rt_richetech','ws_remote','remote-thread-1','Preview',1)",
        .{link},
    );

    // Omitting runtime_id still infers rt_richetech from remote_links.
    const created = (try createDecision(c, a, owner.id, .{
        .origin_kind = "crew",
        .title = "Approve Shopify login",
        .question = "Approve device code QQDD-VGCW?",
        .workspace_id = "ws_remote",
        .thread_id = "remote-thread-1",
        .turn_id = "remote-turn-1",
        .blocking = true,
    }, 30)).decision;
    try std.testing.expectEqualStrings("rt_richetech", created.runtime_id.?);
    try std.testing.expect(!try isStaleCrew(c, a, created));
    try std.testing.expectEqual(@as(usize, 1), (try activeForNeedsYou(c, a, owner.id, null, 35)).len);

    // It also stays when the turn ended without a block, or another one began.
    try c.exec("delete from remote_deliveries where task_id='remote-turn-1'", .{});
    try std.testing.expect(!try isStaleCrew(c, a, created));
    try c.exec(
        "insert into remote_tasks(turn_id,runtime_id,instance_id,profile_id,host_label,workspace_id,local_thread_id,title,parent_workspace_id,parent_thread_id,companion_id,state,summary,created_at_ms,updated_at_ms) " ++
            "values('remote-turn-2','rt_richetech','','p','richetech','ws_remote','remote-thread-1','Preview',?,?,?,'running','',36,36)",
        .{ HOME, owner.thread_id, owner.id },
    );
    try std.testing.expectEqual(@as(usize, 1), (try activeForNeedsYou(c, a, owner.id, null, 37)).len);

    // Clearing finished chats keeps it as well.
    try c.exec("update remote_tasks set state='completed' where turn_id='remote-turn-2'", .{});
    try remote.clearRemoteLinks(c, HOME, owner.thread_id, null, true);
    try std.testing.expectEqual(@as(usize, 1), (try activeForNeedsYou(c, a, owner.id, null, 38)).len);

    // Resolving queues a remote continuation instead of failing as a missing local thread.
    const res = try resolveDecision(c, a, owner.id, created.id, .{ .answer = "Approved" }, 40);
    try std.testing.expect(res.should_dispatch_continuation);
    try std.testing.expectEqualStrings("rt_richetech", res.decision.runtime_id.?);
    try std.testing.expectEqualStrings("pending", res.decision.continuation_state);

    // That computer refuses for good: the companion gets the answer, once, and
    // a send that may have arrived isn't repeated.
    try c.exec(
        "insert into remote_tasks(turn_id,runtime_id,instance_id,profile_id,host_label,workspace_id,local_thread_id,title,parent_workspace_id,parent_thread_id,companion_id,state,summary,attempts,created_at_ms,updated_at_ms) " ++
            "values(?,'rt_richetech','','p','richetech','ws_remote','remote-thread-1','Preview',?,?,?,'sending','',1,40,40)",
        .{ res.decision.continuation_key.?, HOME, owner.thread_id, owner.id },
    );
    try std.testing.expect(try markContinuationFailed(c, owner.id, null, created.id, "access revoked", 41));
    const handed = (try listPendingContinuations(c, a, 41, 0))[0];
    try std.testing.expectEqualStrings(owner.thread_id, handed.thread_id.?);
    try std.testing.expect(handed.runtime_id == null);
    try std.testing.expectEqualStrings("sending", (try remote.findRemoteTask(c, a, res.decision.continuation_key.?)).?.state);
    try std.testing.expect(!try remote.bumpSendAttempt(c, res.decision.continuation_key.?, 42, "again"));
    const told = try formatContinuationPromptAlloc(a, handed);
    for ([_][]const u8{ "Approved", "Approve device code QQDD-VGCW?", "chat remote-thread-1 in workspace ws_remote on rt_richetech: access revoked" }) |part|
        try std.testing.expect(std.mem.indexOf(u8, told, part) != null);
    try std.testing.expect(!try markContinuationFailed(c, owner.id, null, created.id, "archived", 42));
    try std.testing.expectEqualStrings("failed", (try findDecision(c, a, owner.id, null, created.id)).?.continuation_state);
}
